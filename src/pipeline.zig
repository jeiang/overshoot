//! The emulation pipeline. Every buffer is allocated in `init`; `process_preview` and
//! `process_still` never allocate or fail.
//!
//! Plane layout: one slab holds planes P0-P6 of `output_width_max * output_height_max` floats.
//! Stages alternate between a result set R and a free set F, which are {P0,P1,P2} and
//! {P3,P4,P5} in either order; P6 is scratch. A still pipeline aliases its RGBA `f16` staging
//! buffer onto P3 onward (consumed by the remap into P0-P2), and every pipeline writes its RGBA8
//! output into the bytes of F1 (consumed by noise reduction before the output stage). A photo's
//! JPEG then goes into the bytes of R, which the output stage was the last to read.

const std = @import("std");
const assert = std.debug.assert;
const profiles = @import("profiles.zig");
const exposure = @import("exposure.zig");
const exif = @import("exif.zig");
const blocks = @import("blocks.zig");
const filters = @import("filters.zig");
const jpeg = @import("jpeg.zig");
const look_module = @import("look.zig");
const workers_module = @import("workers.zig");
const Workers = workers_module.Workers;
const Rows = workers_module.Rows;
const band_count = workers_module.band_count;
const lanes = filters.lanes;
const V = filters.V;
const U = filters.U;
const splat = filters.splat;
const Camera = profiles.Camera;
const Geometry = look_module.Geometry;
const Look = look_module.Look;
const Size = look_module.Size;

pub const staging_width_max: u32 = 4032;
pub const staging_height_max: u32 = 3024;
pub const still_width_max: u32 = 4608;
pub const still_height_max: u32 = 3456;
const plane_count: u32 = 7;
const bloom_plane_count: u32 = 5;
const tone_lut_size: u32 = 4096;
/// Bloom planes are this many times smaller than the image, so one vector spans one bloom texel.
const bloom_scale: u32 = 8;
/// The meter reads every eighth pixel of every eighth row.
const meter_spacing: u32 = 8;

comptime {
    assert(lanes == bloom_scale);
    for (profiles.all.values) |profile| {
        assert(profile.native_width <= still_width_max);
        assert(profile.native_height <= still_height_max);
    }
    // The staging buffer must fit in planes P3-P6.
    const staging_bytes = @as(u64, staging_width_max) * staging_height_max * 4 * 2;
    assert(staging_bytes <= 4 * @as(u64, still_width_max) * still_height_max * 4);
}

pub const Kind = enum { preview, still };

pub const Options = struct {
    kind: Kind,
    output_width_max: u32,
    output_height_max: u32,
    thread_count: u32,
};

pub const Frame = struct {
    camera: Camera,
    zoom: f32,
    capture: exposure.Capture,
    focal_length_35mm_capture: f32,
    temperature_k: f32,
    seed: u32,
    /// A preview frame of a movie, in the size that the camera records.
    movie: bool,
};

pub const SourceBgra8 = struct {
    pixels: [*]const u8,
    width: u32,
    height: u32,
    row_bytes: u32,
};

pub const Result = struct {
    virtual: exposure.Virtual,
    output_width: u32,
    output_height: u32,
    /// Valid until the next `process_*` call. A photo's may be drawn on before it is encoded.
    output_rgba: []u8,
};

pub const PhotoInfo = struct {
    /// EXIF orientation.
    orientation: u16,
    /// "yyyy:MM:dd HH:mm:ss".
    timestamp: *const [19]u8,
    flash_mode: exif.FlashMode,
};

pub const Pipeline = struct {
    gpa: std.mem.Allocator,
    options: Options,
    slab: []f32,
    plane_capacity: usize,
    bloom: []f32,
    bloom_capacity: usize,
    column_excess: []f32,
    tone_lut: [tone_lut_size]f32,
    workers: Workers,
    busy: bool,
    /// The last photo and its camera, until the next one.
    photo: ?struct { camera: Camera, result: Result },

    pub fn init(pipeline: *Pipeline, gpa: std.mem.Allocator, options: Options) !void {
        assert(options.output_width_max > 0);
        assert(options.output_height_max > 0);
        assert(options.thread_count <= workers_module.thread_count_max);
        if (options.kind == .still) {
            assert(options.output_width_max >= still_width_max);
            assert(options.output_height_max >= still_height_max);
        }
        const plane_capacity = @as(usize, options.output_width_max) * options.output_height_max;
        const bloom_capacity = @as(usize, @divCeil(options.output_width_max, bloom_scale)) *
            @divCeil(options.output_height_max, bloom_scale);
        const slab = try gpa.alloc(f32, plane_count * plane_capacity);
        errdefer gpa.free(slab);
        const bloom = try gpa.alloc(f32, bloom_plane_count * bloom_capacity);
        errdefer gpa.free(bloom);
        // Photos have no smear.
        const column_count_max = if (options.kind == .preview)
            @max(options.output_width_max, options.output_height_max)
        else
            0;
        const column_excess = try gpa.alloc(f32, band_count * column_count_max);
        errdefer gpa.free(column_excess);
        pipeline.* = .{
            .gpa = gpa,
            .options = options,
            .slab = slab,
            .plane_capacity = plane_capacity,
            .bloom = bloom,
            .bloom_capacity = bloom_capacity,
            .column_excess = column_excess,
            .tone_lut = undefined,
            .workers = undefined,
            .busy = false,
            .photo = null,
        };
        try pipeline.workers.init(options.thread_count);
    }

    pub fn deinit(pipeline: *Pipeline) void {
        assert(!pipeline.busy);
        assert(pipeline.slab.len == plane_count * pipeline.plane_capacity);
        pipeline.workers.deinit();
        pipeline.gpa.free(pipeline.column_excess);
        pipeline.gpa.free(pipeline.bloom);
        pipeline.gpa.free(pipeline.slab);
        pipeline.* = undefined;
    }

    /// The RGBA `f16` linear sRGB buffer that `process_still` reads, aliased onto P3 onward.
    pub fn staging(pipeline: *Pipeline, width: u32, height: u32) []f16 {
        assert(pipeline.options.kind == .still);
        assert(width > 0 and width <= staging_width_max);
        assert(height > 0 and height <= staging_height_max);
        const base: [*]f16 = @ptrCast(pipeline.slab[3 * pipeline.plane_capacity ..].ptr);
        return base[0 .. @as(usize, width) * height * 4];
    }

    fn plane(pipeline: *Pipeline, index: u32, width: u32, height: u32) []f32 {
        assert(index < plane_count);
        assert(@as(usize, width) * height <= pipeline.plane_capacity);
        return pipeline.slab[index * pipeline.plane_capacity ..][0 .. @as(usize, width) * height];
    }

    fn bloom_plane(pipeline: *Pipeline, index: u32, width: u32, height: u32) []f32 {
        assert(index < bloom_plane_count);
        assert(@as(usize, width) * height <= pipeline.bloom_capacity);
        return pipeline.bloom[index * pipeline.bloom_capacity ..][0 .. @as(usize, width) * height];
    }

    pub fn process_preview(
        pipeline: *Pipeline,
        source: SourceBgra8,
        frame: *const Frame,
    ) Result {
        assert(pipeline.options.kind == .preview);
        const decoder: SourceSrgb8 = .init(&source);
        const size = preview_size(source, frame, .{
            .width = pipeline.options.output_width_max,
            .height = pipeline.options.output_height_max,
        });
        const resolved = resolve_look(SourceSrgb8, &decoder, frame, size, .preview);
        return process(SourceSrgb8, pipeline, &decoder, &resolved, 0);
    }

    pub fn process_still(
        pipeline: *Pipeline,
        source_width: u32,
        source_height: u32,
        frame: *const Frame,
    ) Result {
        assert(pipeline.options.kind == .still);
        assert(!frame.movie);
        const profile = profiles.profile_for(frame.camera);
        const decoder: SourceF16 = .{
            .pixels = pipeline.staging(source_width, source_height),
            .width = source_width,
            .height = source_height,
        };
        const size: Size = .{ .width = profile.native_width, .height = profile.native_height };
        const resolved = resolve_look(SourceF16, &decoder, frame, size, .still);
        const shake_px = exposure.shake_length_px(
            profile,
            &resolved.virtual,
            &frame.capture,
            size.width,
        );
        const result = process(SourceF16, pipeline, &decoder, &resolved, shake_px);
        pipeline.photo = .{ .camera = frame.camera, .result = result };
        return result;
    }

    /// The last photo as the file its camera would write. Valid until the next `process_still`.
    pub fn encode_jpeg(pipeline: *Pipeline, info: *const PhotoInfo) error{NoSpaceLeft}![]const u8 {
        assert(pipeline.options.kind == .still);
        assert(!pipeline.busy);
        const result = pipeline.photo.?.result;
        const profile = profiles.profile_for(pipeline.photo.?.camera);
        var buffer: [exif.payload_bytes_max]u8 = undefined;
        const block = exif.write(profile, &result.virtual, &.{
            .orientation = info.orientation,
            .timestamp = info.timestamp,
            .flash_mode = info.flash_mode,
            .width = result.output_width,
            .height = result.output_height,
        }, &buffer);
        // The three planes of R lie together, before or after those of F.
        const planes = 3 * pipeline.plane_capacity;
        const output_in_first_half = @intFromPtr(result.output_rgba.ptr) <
            @intFromPtr(pipeline.slab[planes..].ptr);
        const target = pipeline.slab[if (output_in_first_half) planes else 0..][0..planes];
        return jpeg.encode(&.{
            .rgba = result.output_rgba,
            .width = result.output_width,
            .height = result.output_height,
        }, &profile.jpeg.tables, profile.jpeg.subsampling, block, std.mem.sliceAsBytes(target));
    }
};

/// How a preview frame should look, without rendering it.
pub fn preview_look(source: SourceBgra8, frame: *const Frame, box: Size) Resolved {
    const decoder: SourceSrgb8 = .init(&source);
    return resolve_look(SourceSrgb8, &decoder, frame, preview_size(source, frame, box), .preview);
}

/// The viewfinder fits the box. A movie has its own size, turned as the source is.
fn preview_size(source: SourceBgra8, frame: *const Frame, box: Size) Size {
    assert(source.width > 0);
    assert(source.height > 0);
    const profile = profiles.profile_for(frame.camera);
    if (!frame.movie) return look_module.fitted_size(profile, box.width, box.height);
    const movie = profile.movie.?;
    return if (source.height > source.width)
        .{ .width = movie.height, .height = movie.width }
    else
        .{ .width = movie.width, .height = movie.height };
}

pub const Resolved = struct { look: Look, virtual: exposure.Virtual };

/// Meters the source and decides every number the passes need.
fn resolve_look(
    comptime Source: type,
    source: *const Source,
    frame: *const Frame,
    output: Size,
    kind: Kind,
) Resolved {
    assert_frame_valid(frame);
    const profile = profiles.profile_for(frame.camera);
    const source_size: Size = .{ .width = source.width, .height = source.height };
    var geometry = look_module.geometry(
        profile,
        frame.zoom,
        frame.focal_length_35mm_capture,
        source_size,
        output,
    );
    const spacing = look_module.diagonal(source_size) * geometry.crop /
        look_module.diagonal(output);
    geometry.supersample = @intFromFloat(
        std.math.clamp(@ceil(spacing - Source.spacing_slack), 1, 4),
    );
    const metered = meter(Source, source, &geometry);
    const gain = metered.gain_for(profile.meter_target);
    var capture = frame.capture;
    if (kind != .still) capture.iso /= metered.hidden_light();
    const virtual = exposure.program(profile, frame.zoom, &capture, gain);
    const look = look_module.resolve(profile, &virtual, &metered, &geometry, &.{
        .zoom = frame.zoom,
        .temperature_k = frame.temperature_k,
        .seed = frame.seed,
        .picture = if (kind == .still) .photo else if (frame.movie) .movie else .viewfinder,
    });
    return .{ .look = look, .virtual = virtual };
}

fn assert_frame_valid(frame: *const Frame) void {
    assert(@backingInt(frame.camera) < profiles.camera_count);
    assert(frame.zoom >= 0 and frame.zoom <= 1);
    assert(std.math.isFinite(frame.focal_length_35mm_capture));
    assert(frame.focal_length_35mm_capture > 0);
    assert(std.math.isFinite(frame.temperature_k));
    assert(frame.temperature_k >= 0);
    assert(std.math.isFinite(frame.capture.exposure_time_s));
    assert(std.math.isFinite(frame.capture.iso));
    assert(std.math.isFinite(frame.capture.aperture));
}

const PlaneSet = [3][]f32;

fn plane_set(pipeline: *Pipeline, first: u32, width: u32, height: u32) PlaneSet {
    assert(first == 0 or first == 3);
    assert(width > 0 and height > 0);
    return .{
        pipeline.plane(first, width, height),
        pipeline.plane(first + 1, width, height),
        pipeline.plane(first + 2, width, height),
    };
}

/// Runs every pass. A shake shorter than a pixel is no shake.
fn process(
    comptime Source: type,
    pipeline: *Pipeline,
    source: *const Source,
    resolved: *const Resolved,
    shake_px: f32,
) Result {
    assert(!pipeline.busy);
    pipeline.busy = true;
    defer pipeline.busy = false;
    const look = &resolved.look;
    const width = look.geometry.output_width;
    const height = look.geometry.output_height;
    var r = plane_set(pipeline, 0, width, height);
    var f = plane_set(pipeline, 3, width, height);
    const remap: Remap(Source) = .init(source, r, &look.geometry);
    run_stage(pipeline, &remap);
    if (shake_px >= 1) {
        run_shake(pipeline, r, f, width, height, shake_px, look.seed);
        std.mem.swap(PlaneSet, &r, &f);
    }
    const scratch = pipeline.plane(6, width, height);
    run_lens_blur(pipeline, look, r, f, scratch);
    const excess = if (look.smear[0] > 0) run_excess(pipeline, look, r[1]) else null;
    run_bloom(pipeline, look, r);
    run_mega(pipeline, look, .{ r, f }, excess);
    finish(pipeline, look, .{ r, f }, scratch);
    const output = std.mem.sliceAsBytes(f[1]);
    assert(output.len == @as(usize, width) * height * 4);
    if (look.block_steps[0][0] > 0) {
        assert(height % blocks.square_size == 0);
        const block_pass: BlockPass = .{
            .rgba = output,
            .width = width,
            .height = height / blocks.square_size,
            .look = look,
        };
        run_stage(pipeline, &block_pass);
    }
    return .{
        .virtual = resolved.virtual,
        .output_width = width,
        .output_height = height,
        .output_rgba = output,
    };
}

/// Blurs R in place, more toward the corners.
fn run_lens_blur(
    pipeline: *Pipeline,
    look: *const Look,
    r: PlaneSet,
    f: PlaneSet,
    scratch: []f32,
) void {
    const width = look.geometry.output_width;
    const height = look.geometry.output_height;
    const sigma_center = look.blur_sigma_px_center;
    const sigma_added = look.blur_sigma_px_corner_added;
    assert(sigma_center >= 0);
    assert(sigma_added >= 0);
    // Below the smallest sigma both blurs only copy, which is usual at the viewfinder's scale.
    if (@max(sigma_center, sigma_added) < filters.sigma_px_min) return;
    for (r, f) |r_c, f_c| {
        blur_plane(pipeline, r_c, f_c, scratch, width, height, sigma_center, null);
        blur_plane(pipeline, f_c, r_c, scratch, width, height, sigma_added, .{ .original = f_c });
    }
}

/// Noise reduction, sharpening, grain and RGBA8 output: YCbCr in F becomes RGBA8 in the bytes of
/// F1.
fn finish(pipeline: *Pipeline, look: *const Look, sets: [2]PlaneSet, scratch: []f32) void {
    const r = sets[0];
    const f = sets[1];
    const width = look.geometry.output_width;
    const height = look.geometry.output_height;
    assert(scratch.len == r[0].len);
    for (f[1..], r[1..]) |source, target| {
        blur_plane(pipeline, source, target, scratch, width, height, look.nr_chroma_sigma_px, null);
    }
    const sigma_pass: SigmaPass = .{
        .source = f[0],
        .target = r[0],
        .width = width,
        .height = height,
        .threshold = look.nr_luma_threshold,
    };
    run_stage(pipeline, &sigma_pass);
    // Sharpening: F0 holds the blurred luma; the output stage applies the unsharp mask.
    const sharpen = look.sharpen_sigma_px >= filters.sigma_px_min;
    if (sharpen) {
        blur_plane(pipeline, r[0], f[0], scratch, width, height, look.sharpen_sigma_px, null);
    }
    const output_pass: OutputPass = .{
        .luma = r[0],
        .blurred = if (sharpen) f[0] else r[0],
        .cb = r[1],
        .cr = r[2],
        .look = look,
        .out = std.mem.sliceAsBytes(f[1]),
        .width = width,
        .height = height,
    };
    run_stage(pipeline, &output_pass);
}

fn Stage(comptime Context: type) type {
    return struct {
        fn function(opaque_context: *const anyopaque, band_index: u32) void {
            const context: *const Context = @ptrCast(@alignCast(opaque_context));
            const rows = workers_module.band_rows(band_index, context.height);
            context.run(rows, band_index);
        }
    };
}

fn run_stage(pipeline: *Pipeline, context: anytype) void {
    const Context = @TypeOf(context.*);
    assert(context.height > 0);
    assert(pipeline.busy);
    pipeline.workers.run(.{ .function = Stage(Context).function, .context = context });
}

/// The vector at `index`; lanes past the end of the row read as 0.
fn load(row: []const f32, index: usize) V {
    assert(index < row.len);
    if (index + lanes <= row.len) return row[index..][0..lanes].*;
    var values: [lanes]f32 = @splat(0);
    @memcpy(values[0 .. row.len - index], row[index..]);
    return values;
}

/// Writes the vector at `index`, without the lanes past the end of the row.
fn store(
    comptime T: type,
    comptime len: u32,
    row: []T,
    index: usize,
    values: @Vector(len, T),
) void {
    assert(index < row.len);
    if (index + len <= row.len) {
        row[index..][0..len].* = values;
    } else {
        const array: [len]T = values;
        @memcpy(row[index..], array[0 .. row.len - index]);
    }
}

// Remap: lens distortion, chromatic aberration, zoom crop and resampling.

const srgb_to_linear_table: [256]f32 = blk: {
    @setEvalBranchQuota(256 * 1000);
    var table: [256]f32 = undefined;
    for (&table, 0..) |*entry, index| {
        const v: f32 = @as(f32, @floatFromInt(index)) / 255;
        entry.* = if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
    }
    break :blk table;
};

const SourceSrgb8 = struct {
    pixels: [*]const u8,
    width: u32,
    height: u32,
    row_bytes: u32,

    /// The viewfinder drops a sample per axis when that spaces samples at most 30% wider than the
    /// source pixels.
    const spacing_slack: f32 = 0.3;

    fn init(source: *const SourceBgra8) SourceSrgb8 {
        assert(source.width > 0 and source.height > 0);
        assert(source.row_bytes >= source.width * 4);
        return .{
            .pixels = source.pixels,
            .width = source.width,
            .height = source.height,
            .row_bytes = source.row_bytes,
        };
    }

    fn texels(source: *const SourceSrgb8, x: U, y: U, channel: u32) V {
        assert(@reduce(.Max, x) < source.width);
        assert(@reduce(.Max, y) < source.height);
        assert(channel < 3);
        // BGRA byte order: red is byte 2, blue is byte 0.
        const offsets: [lanes]u32 = y * @as(U, @splat(source.row_bytes)) +
            x * @as(U, @splat(4)) + @as(U, @splat(2 - channel));
        var values: [lanes]f32 = undefined;
        for (&values, offsets) |*value, offset| {
            value.* = srgb_to_linear_table[source.pixels[offset]];
        }
        return values;
    }
};

const SourceF16 = struct {
    pixels: []const f16,
    width: u32,
    height: u32,

    const spacing_slack: f32 = 0;

    fn texels(source: *const SourceF16, x: U, y: U, channel: u32) V {
        assert(@reduce(.Max, x) < source.width);
        assert(@reduce(.Max, y) < source.height);
        assert(channel < 3);
        const offsets: [lanes]u32 = (y * @as(U, @splat(source.width)) + x) *
            @as(U, @splat(4)) + @as(U, @splat(channel));
        var values: [lanes]f16 = undefined;
        for (&values, offsets) |*value, offset| value.* = source.pixels[offset];
        return @floatCast(@as(@Vector(lanes, f16), values));
    }
};

/// Bilinear samples of one channel at continuous source coordinates, clamped to the edges.
fn sample_source(comptime Source: type, source: *const Source, x: V, y: V, channel: u32) V {
    assert(source.width > 0);
    assert(source.height > 0);
    const x_last: U = @splat(source.width - 1);
    const y_last: U = @splat(source.height - 1);
    const fx = @min(@max(x - splat(0.5), splat(0)), @as(V, @floatFromInt(x_last)));
    const fy = @min(@max(y - splat(0.5), splat(0)), @as(V, @floatFromInt(y_last)));
    const x0: U = @intFromFloat(fx);
    const y0: U = @intFromFloat(fy);
    const x1 = @min(x0 + @as(U, @splat(1)), x_last);
    const y1 = @min(y0 + @as(U, @splat(1)), y_last);
    const tx = fx - @as(V, @floatFromInt(x0));
    const ty = fy - @as(V, @floatFromInt(y0));
    const a = source.texels(x0, y0, channel);
    const b = source.texels(x1, y0, channel);
    const c = source.texels(x0, y1, channel);
    const d = source.texels(x1, y1, channel);
    const top = a + (b - a) * tx;
    const bottom = c + (d - c) * tx;
    return top + (bottom - top) * ty;
}

/// Where the lens puts the source: output pixels to source pixels.
const Projection = struct {
    output_half: [2]f32,
    source_half: [2]f32,
    /// Half-diagonals of the source per output pixel.
    scale: f32,
    /// The distortion for a radius in output pixels.
    k1: f32,

    fn init(shape: *const Geometry) Projection {
        assert(shape.crop > 0);
        const output: Size = .{ .width = shape.output_width, .height = shape.output_height };
        const source: Size = .{ .width = shape.source_width, .height = shape.source_height };
        const half_diagonal = look_module.diagonal(output) / 2;
        return .{
            .output_half = half(output),
            .source_half = half(source),
            .scale = look_module.diagonal(source) / 2 * shape.crop / half_diagonal,
            .k1 = shape.distortion_k1 / (half_diagonal * half_diagonal),
        };
    }

    fn half(size: Size) [2]f32 {
        assert(size.width > 0 and size.height > 0);
        return .{
            @as(f32, @floatFromInt(size.width)) / 2,
            @as(f32, @floatFromInt(size.height)) / 2,
        };
    }

    /// Offsets from the source's centre, before each channel's own magnification.
    fn offsets(projection: *const Projection, x: V, y: f32) [2]V {
        const u = x - splat(projection.output_half[0]);
        const v = y - projection.output_half[1];
        const radial = splat(1) + splat(projection.k1) * (u * u + splat(v * v));
        const factor = radial * splat(projection.scale);
        return .{ u * factor, splat(v) * factor };
    }
};

fn Remap(comptime Source: type) type {
    return struct {
        source: *const Source,
        out: PlaneSet,
        width: u32,
        height: u32,
        projection: Projection,
        /// Red, green and blue magnify differently: chromatic aberration.
        channel_scale: [3]f32,
        supersample: u32,

        const Self = @This();

        fn init(source: *const Source, out: PlaneSet, shape: *const Geometry) Self {
            assert(out[0].len == @as(usize, shape.output_width) * shape.output_height);
            assert(source.width == shape.source_width);
            assert(source.height == shape.source_height);
            const aberration = shape.chromatic_aberration;
            return .{
                .source = source,
                .out = out,
                .width = shape.output_width,
                .height = shape.output_height,
                .projection = .init(shape),
                .channel_scale = .{ 1 + aberration, 1, 1 - aberration },
                .supersample = shape.supersample,
            };
        }

        fn run(remap: *const Self, rows: Rows, band_index: u32) void {
            assert(band_index < band_count);
            assert(rows.end <= remap.height);
            const centre = remap.projection.source_half;
            const ss = remap.supersample;
            const ss_f: f32 = @floatFromInt(ss);
            const weight = splat(1 / (ss_f * ss_f));
            for (rows.begin..rows.end) |y| {
                var x: u32 = 0;
                while (x < remap.width) : (x += lanes) {
                    const columns = splat(@floatFromInt(x)) + std.simd.iota(f32, lanes);
                    var sum: [3]V = @splat(splat(0));
                    for (0..ss * ss) |sample| {
                        const sample_x: f32 = @floatFromInt(sample % ss);
                        const sample_y: f32 = @floatFromInt(sample / ss);
                        const offset_x, const offset_y = remap.projection.offsets(
                            columns + splat((sample_x + 0.5) / ss_f),
                            @as(f32, @floatFromInt(y)) + (sample_y + 0.5) / ss_f,
                        );
                        for (&sum, remap.channel_scale, 0..) |*total, scale, c| {
                            const sx = splat(centre[0]) + offset_x * splat(scale);
                            const sy = splat(centre[1]) + offset_y * splat(scale);
                            total.* += sample_source(Source, remap.source, sx, sy, @intCast(c));
                        }
                    }
                    for (remap.out, sum) |out, total| {
                        const row = out[y * remap.width ..][0..remap.width];
                        store(f32, lanes, row, x, total * weight);
                    }
                }
            }
        }
    };
}

/// Reads a sparse grid of the output's pixels straight from the source.
fn meter(
    comptime Source: type,
    source: *const Source,
    shape: *const Geometry,
) look_module.Metered {
    assert(shape.output_width > 0);
    assert(shape.output_height > 0);
    const projection: Projection = .init(shape);
    const size: Size = .{ .width = shape.output_width, .height = shape.output_height };
    const half_diagonal = look_module.diagonal(size) / 2;
    // The weight is three times higher in the centre than at the edges.
    const falloff = -1 / (2 * 0.3 * 0.3 * half_diagonal * half_diagonal);
    var metered: look_module.Metered = .{};
    var sums: [3]f64 = @splat(0);
    var count: f64 = 0;
    var y: u32 = 0;
    while (y < size.height) : (y += meter_spacing) {
        var x: u32 = 0;
        while (x < size.width) : (x += meter_spacing * lanes) {
            const columns = splat(@floatFromInt(x)) +
                std.simd.iota(f32, lanes) * splat(meter_spacing);
            const inside = columns < splat(@floatFromInt(size.width));
            const centre_x = columns + splat(0.5);
            const centre_y = @as(f32, @floatFromInt(y)) + 0.5;
            const offset_x, const offset_y = projection.offsets(centre_x, centre_y);
            const sx = splat(projection.source_half[0]) + offset_x;
            const sy = splat(projection.source_half[1]) + offset_y;
            var rgb: [3]V = undefined;
            for (&rgb, &sums, 0..) |*channel, *sum, c| {
                const values = sample_source(Source, source, sx, sy, @intCast(c));
                channel.* = @select(f32, inside, values, splat(0));
                sum.* += @reduce(.Add, channel.*);
            }
            count += @floatFromInt(std.simd.countTrues(inside));
            const dx = centre_x - splat(projection.output_half[0]);
            const dy = centre_y - projection.output_half[1];
            const weight = splat(1) + splat(2) *
                @exp((dx * dx + splat(dy * dy)) * splat(falloff));
            const luminances: [lanes]f32 = luminance_of(rgb);
            const weights: [lanes]f32 = @select(f32, inside, weight, splat(0));
            for (luminances, weights) |luminance, w| metered.add(luminance, w);
        }
    }
    assert(count > 0);
    for (&metered.means, sums) |*mean, sum| mean.* = @floatCast(sum / count);
    return metered;
}

fn luminance_of(rgb: [3]V) V {
    return splat(0.2126) * rgb[0] + splat(0.7152) * rgb[1] + splat(0.0722) * rgb[2];
}

// Shake and blur.

const ShakePass = struct {
    source: PlaneSet,
    target: PlaneSet,
    width: u32,
    height: u32,
    dx: f32,
    dy: f32,
    samples: u32,

    fn run(shake: *const ShakePass, rows: Rows, band_index: u32) void {
        assert(band_index < band_count);
        assert(shake.samples >= 2);
        const steps: f32 = @floatFromInt(shake.samples - 1);
        const weight = 1 / @as(f32, @floatFromInt(shake.samples));
        for (rows.begin..rows.end) |y| {
            for (shake.source, shake.target) |source, target| {
                const out = target[y * shake.width ..][0..shake.width];
                @memset(out, 0);
                for (0..shake.samples) |k| {
                    const t = @as(f32, @floatFromInt(k)) / steps - 0.5;
                    const shift = [2]f32{ t * shake.dx, t * shake.dy };
                    filters.add_shifted_row(source, out, shake.height, @intCast(y), shift, weight);
                }
            }
        }
    }
};

fn run_shake(
    pipeline: *Pipeline,
    source: PlaneSet,
    target: PlaneSet,
    width: u32,
    height: u32,
    length: f32,
    seed: u32,
) void {
    assert(length >= 1);
    assert(std.math.isFinite(length));
    const hash = filters.noise_channel(filters.noise_position(seed, @splat(0), 0), 9)[0];
    const angle = 2 * std.math.pi * (@as(f32, @floatFromInt(hash)) / 4294967296.0);
    const shake: ShakePass = .{
        .source = source,
        .target = target,
        .width = width,
        .height = height,
        .dx = length * @cos(angle),
        .dy = length * @sin(angle),
        .samples = @min(@as(u32, @intFromFloat(@ceil(length))) + 1, 64),
    };
    run_stage(pipeline, &shake);
}

const BlurPass = struct {
    source: []const f32,
    target: []f32,
    width: u32,
    height: u32,
    kernel: *const filters.Kernel,
    radius: u32,
    horizontal: bool,
    blend: ?filters.BlendRadial,

    fn run(blur: *const BlurPass, rows: Rows, band_index: u32) void {
        assert(band_index < band_count);
        assert(rows.end <= blur.height);
        if (blur.horizontal) {
            filters.blur_rows_horizontal(
                blur.source,
                blur.target,
                blur.width,
                rows.begin,
                rows.end,
                blur.kernel,
                blur.radius,
            );
        } else {
            filters.blur_rows_vertical(
                blur.source,
                blur.target,
                blur.width,
                blur.height,
                rows.begin,
                rows.end,
                blur.kernel,
                blur.radius,
                blur.blend,
            );
        }
    }
};

/// Gaussian blur of `source` into `target` through `scratch`, row-parallel in both passes.
fn blur_plane(
    pipeline: *Pipeline,
    source: []const f32,
    target: []f32,
    scratch: []f32,
    width: u32,
    height: u32,
    sigma_px: f32,
    blend: ?filters.BlendRadial,
) void {
    assert(source.len == @as(usize, width) * height);
    assert(target.len == source.len);
    var kernel: filters.Kernel = undefined;
    const radius = filters.gaussian_kernel(sigma_px, &kernel);
    var pass: BlurPass = .{
        .source = source,
        .target = scratch[0..source.len],
        .width = width,
        .height = height,
        .kernel = &kernel,
        .radius = radius,
        .horizontal = true,
        .blend = null,
    };
    run_stage(pipeline, &pass);
    pass.source = scratch[0..source.len];
    pass.target = target;
    pass.horizontal = false;
    pass.blend = blend;
    run_stage(pipeline, &pass);
}

// Smear and bloom.

/// How far each column of the sensor is overexposed on average. The columns run along the picture's
/// short side, whichever way the camera is held.
const ExcessPass = struct {
    green: []const f32,
    width: u32,
    height: u32,
    gain: f32,
    column_excess: []f32,

    fn run(pass: *const ExcessPass, rows: Rows, band_index: u32) void {
        assert(band_index < band_count);
        assert(rows.end <= pass.height);
        const turned = pass.height > pass.width;
        const column_count = @max(pass.width, pass.height);
        const excess = pass.column_excess[band_index * column_count ..][0..column_count];
        @memset(excess, 0);
        for (rows.begin..rows.end) |y| {
            for (pass.green[y * pass.width ..][0..pass.width], 0..) |g, x| {
                excess[if (turned) y else x] += @max(g * pass.gain - 1, 0);
            }
        }
    }
};

fn run_excess(pipeline: *Pipeline, look: *const Look, green: []const f32) []const f32 {
    const width = look.geometry.output_width;
    const height = look.geometry.output_height;
    const column_count = @max(width, height);
    assert(pipeline.column_excess.len >= band_count * column_count);
    const pass: ExcessPass = .{
        .green = green,
        .width = width,
        .height = height,
        .gain = look.gain,
        .column_excess = pipeline.column_excess,
    };
    run_stage(pipeline, &pass);
    const excess = pipeline.column_excess[0..column_count];
    for (1..band_count) |band| {
        const more = pipeline.column_excess[band * column_count ..][0..column_count];
        for (excess, more) |*sum, e| sum.* += e;
    }
    const length: f32 = @floatFromInt(@min(width, height));
    for (excess) |*sum| sum.* /= length;
    return excess;
}

const BloomDownsample = struct {
    planes: PlaneSet,
    width: u32,
    image_height: u32,
    bloom: PlaneSet,
    bloom_width: u32,
    /// Bloom rows, which the bands split.
    height: u32,
    gain: f32,
    threshold: f32,

    fn run(down: *const BloomDownsample, rows: Rows, band_index: u32) void {
        assert(band_index < band_count);
        assert(rows.end <= down.height);
        for (rows.begin..rows.end) |by| {
            const y_begin = by * bloom_scale;
            const y_end = @min(y_begin + bloom_scale, down.image_height);
            for (down.planes, down.bloom) |plane, bloom| {
                for (bloom[by * down.bloom_width ..][0..down.bloom_width], 0..) |*texel, bx| {
                    const x = bx * bloom_scale;
                    const columns = @min(bloom_scale, down.width - x);
                    const count: f32 = @floatFromInt((y_end - y_begin) * columns);
                    var sum = splat(0);
                    for (y_begin..y_end) |y| {
                        const values = load(plane[y * down.width ..][0..down.width], x);
                        // Clipped like the sensor: RAW highlights reach up to 16x white after
                        // gain and would spread a haze over the shadows.
                        const clipped = @min(values * splat(down.gain), splat(1));
                        sum += @max(clipped - splat(down.threshold), splat(0));
                    }
                    texel.* = @reduce(.Add, sum) / count;
                }
            }
        }
    }
};

fn run_bloom(pipeline: *Pipeline, look: *const Look, planes: PlaneSet) void {
    assert(look.gain > 0);
    const bloom = bloom_set(pipeline, look);
    const width = @divCeil(look.geometry.output_width, bloom_scale);
    const height = @divCeil(look.geometry.output_height, bloom_scale);
    const down: BloomDownsample = .{
        .planes = planes,
        .width = look.geometry.output_width,
        .image_height = look.geometry.output_height,
        .bloom = bloom,
        .bloom_width = width,
        .height = height,
        .gain = look.gain,
        .threshold = look.bloom_threshold,
    };
    run_stage(pipeline, &down);
    const scratch = pipeline.bloom_plane(3, width, height);
    if (look.fringe_strength > 0) {
        const fringe = pipeline.bloom_plane(4, width, height);
        blur_plane(pipeline, bloom[1], fringe, scratch, width, height, 0.5, null);
    }
    const sigma = look.bloom_sigma_px / bloom_scale;
    for (bloom) |b| blur_plane(pipeline, b, b, scratch, width, height, sigma, null);
}

fn bloom_set(pipeline: *Pipeline, look: *const Look) PlaneSet {
    const width = @divCeil(look.geometry.output_width, bloom_scale);
    const height = @divCeil(look.geometry.output_height, bloom_scale);
    assert(width > 0);
    assert(height > 0);
    return .{
        pipeline.bloom_plane(0, width, height),
        pipeline.bloom_plane(1, width, height),
        pipeline.bloom_plane(2, width, height),
    };
}

// The pointwise mega-pass: exposure, flare, bloom, vignette, smear, white balance, hue map,
// saturation, tone curve, and conversion to JPEG YCbCr.

const MegaPass = struct {
    source: PlaneSet,
    target: PlaneSet,
    width: u32,
    height: u32,
    look: *const Look,
    bloom: PlaneSet,
    /// The green bloom, almost sharp. Only valid with a fringe.
    fringe: []const f32,
    bloom_width: u32,
    bloom_height: u32,
    column_excess: ?[]const f32,
    tone_lut: *const [tone_lut_size]f32,

    fn run(mega: *const MegaPass, rows: Rows, band_index: u32) void {
        assert(band_index < band_count);
        assert(rows.end <= mega.height);
        for (rows.begin..rows.end) |y| {
            var x: u32 = 0;
            while (x < mega.width) : (x += lanes) {
                const ycc = mega.develop(mega.sensor(x, @intCast(y)));
                for (mega.target, ycc) |target, values| {
                    store(f32, lanes, target[y * mega.width ..][0..mega.width], x, values);
                }
            }
        }
    }

    /// Light on the emulated sensor for one vector of pixels.
    fn sensor(mega: *const MegaPass, x: u32, y: u32) [3]V {
        assert(x < mega.width);
        assert(y < mega.height);
        const look = mega.look;
        const half_w = @as(f32, @floatFromInt(mega.width)) / 2;
        const half_h = @as(f32, @floatFromInt(mega.height)) / 2;
        const dx = splat(@floatFromInt(x)) + filters.pixel_centres - splat(half_w);
        const dy = @as(f32, @floatFromInt(y)) + 0.5 - half_h;
        const r2 = (dx * dx + splat(dy * dy)) / splat(half_w * half_w + half_h * half_h);
        const r4 = r2 * r2;
        const excess = if (mega.column_excess) |columns|
            if (mega.height > mega.width) splat(columns[y]) else load(columns, x)
        else
            splat(0);
        const fringe = mega.fringe_at(x, y);
        var out: [3]V = undefined;
        for (&out, 0..) |*channel, c| {
            const row = mega.source[c][@as(usize, y) * mega.width ..][0..mega.width];
            var v = load(row, x) * splat(look.gain) + splat(look.flare_add[c]);
            v += splat(look.bloom_strength) * mega.bloom_at(mega.bloom[c], x, y);
            if (c != 1) v += fringe;
            v *= splat(1) - splat(look.vignette_r2[c]) * r2 - splat(look.vignette_r4[c]) * r4;
            v += splat(look.smear[c]) * excess;
            channel.* = @max(v, splat(0));
        }
        return out;
    }

    /// The purple light at an edge: overexposure nearby that the pixel does not have itself, so a
    /// bright sky stays clean.
    fn fringe_at(mega: *const MegaPass, x: u32, y: u32) V {
        const look = mega.look;
        assert(look.fringe_strength >= 0);
        if (look.fringe_strength == 0) return splat(0);
        const green = mega.source[1][@as(usize, y) * mega.width ..][0..mega.width];
        const clipped = @min(load(green, x) * splat(look.gain), splat(1));
        const own = @max(clipped - splat(look.bloom_threshold), splat(0));
        const near = mega.bloom_at(mega.fringe, x, y);
        return splat(look.fringe_strength) * @max(near - own, splat(0));
    }

    /// Bilinear upsample of one bloom plane. The vector spans one bloom texel: its left half
    /// blends from the texel before, its right half toward the texel after.
    fn bloom_at(mega: *const MegaPass, plane: []const f32, x: u32, y: u32) V {
        assert(x % bloom_scale == 0);
        assert(mega.bloom_width == @divCeil(mega.width, bloom_scale));
        const centre = (@as(f32, @floatFromInt(y)) + 0.5) / bloom_scale - 0.5;
        const fy = std.math.clamp(centre, 0, @as(f32, @floatFromInt(mega.bloom_height - 1)));
        const y0: u32 = @intFromFloat(fy);
        const column = x / bloom_scale;
        const before = column -| 1;
        const after = @min(column + 1, mega.bloom_width - 1);
        const right = filters.pixel_centres > splat(bloom_scale / 2);
        const tx = filters.pixel_centres / splat(bloom_scale) +
            @select(f32, right, splat(-0.5), splat(0.5));
        var ends: [2]V = undefined;
        for (&ends, [2]u32{ y0, @min(y0 + 1, mega.bloom_height - 1) }) |*end, line| {
            const row = plane[@as(usize, line) * mega.bloom_width ..][0..mega.bloom_width];
            const a = @select(f32, right, splat(row[column]), splat(row[before]));
            const b = @select(f32, right, splat(row[after]), splat(row[column]));
            end.* = a + (b - a) * tx;
        }
        return ends[0] + (ends[1] - ends[0]) * splat(fy - @as(f32, @floatFromInt(y0)));
    }

    /// White balance, sensor clip, hue map, saturation, tone curve, and RGB to JPEG YCbCr.
    fn develop(mega: *const MegaPass, light: [3]V) [3]V {
        const look = mega.look;
        assert(@reduce(.Min, light[0]) >= 0);
        assert(look.saturation > 0);
        // Clipped after the white balance, so overexposed areas are white under any cast.
        var rgb: [3]V = undefined;
        for (&rgb, light, look.white_balance) |*out, v, gain| {
            out.* = @min(v * splat(gain), splat(1));
        }
        rgb = hue_adjust(&look.hue_map, rgb);
        const luma = luminance_of(rgb);
        const s = look.saturation;
        for (&rgb) |*v| {
            const saturated = @max(splat(s) * v.* + splat(1 - s) * luma, splat(0));
            const lut_position = @round(@min(saturated, splat(1)) * splat(tone_lut_size - 1));
            const lut_indices: [lanes]u32 = @as(U, @intFromFloat(lut_position));
            var toned: [lanes]f32 = undefined;
            for (&toned, lut_indices) |*value, index| value.* = mega.tone_lut[index];
            v.* = toned;
        }
        return .{
            splat(0.299) * rgb[0] + splat(0.587) * rgb[1] + splat(0.114) * rgb[2],
            splat(-0.168736) * rgb[0] - splat(0.331264) * rgb[1] + splat(0.5) * rgb[2],
            splat(0.5) * rgb[0] - splat(0.418688) * rgb[1] - splat(0.081312) * rgb[2],
        };
    }
};

fn run_mega(
    pipeline: *Pipeline,
    look: *const Look,
    sets: [2]PlaneSet,
    column_excess: ?[]const f32,
) void {
    assert(look.gain > 0);
    for (&pipeline.tone_lut, 0..) |*entry, index| {
        entry.* = look_module.tone(look, @as(f32, @floatFromInt(index)) / (tone_lut_size - 1));
    }
    const bloom_width = @divCeil(look.geometry.output_width, bloom_scale);
    const bloom_height = @divCeil(look.geometry.output_height, bloom_scale);
    const mega: MegaPass = .{
        .source = sets[0],
        .target = sets[1],
        .width = look.geometry.output_width,
        .height = look.geometry.output_height,
        .look = look,
        .bloom = bloom_set(pipeline, look),
        .fringe = pipeline.bloom_plane(4, bloom_width, bloom_height),
        .bloom_width = bloom_width,
        .bloom_height = bloom_height,
        .column_excess = column_excess,
        .tone_lut = &pipeline.tone_lut,
    };
    run_stage(pipeline, &mega);
}

/// Moves hue, saturation and value by the map, interpolated between its six hues; greys pass
/// through.
fn hue_adjust(map: *const [6][3]f32, rgb: [3]V) [3]V {
    for (rgb) |channel| assert(@reduce(.Min, channel) >= 0);
    const max = @max(rgb[0], rgb[1], rgb[2]);
    const chroma = max - @min(rgb[0], rgb[1], rgb[2]);
    const grey = chroma <= splat(0);
    const divisor = @select(f32, grey, splat(1), chroma);
    // Hexcone hue in sixths of the circle: 0 red, 1 yellow, 2 green, 3 cyan, 4 blue, 5 magenta.
    var hue = splat(4) + (rgb[0] - rgb[1]) / divisor;
    hue = @select(f32, max == rgb[1], splat(2) + (rgb[2] - rgb[0]) / divisor, hue);
    hue = @select(f32, max == rgb[0], (rgb[1] - rgb[2]) / divisor, hue);
    hue = @select(f32, hue < splat(0), hue + splat(6), hue);
    const sectors = @min(@as(U, @intFromFloat(hue)), @as(U, @splat(5)));
    const t = hue - @as(V, @floatFromInt(sectors));
    const saturation_gain = hue_map_at(map, 1, sectors, t);
    const value_gain = hue_map_at(map, 2, sectors, t);
    hue = wrap_hue(hue + hue_map_at(map, 0, sectors, t) / splat(60));
    const saturation_in = chroma / @select(f32, grey, splat(1), max);
    const saturation = @min(saturation_in * saturation_gain, splat(1));
    // Scaled by saturation so value stays continuous where greys pass through unchanged.
    const value = max * (splat(1) + (value_gain - splat(1)) * saturation_in);
    var out: [3]V = undefined;
    for (&out, rgb, [3]f32{ 5, 3, 1 }) |*channel, original, offset| {
        // HSV to RGB: the weight is 0 within one sixth of this channel's primary, 1 beyond two.
        const k = wrap_hue(hue + splat(offset));
        const weight = @min(@max(@min(k, splat(4) - k), splat(0)), splat(1));
        channel.* = @select(f32, grey, original, value * (splat(1) - saturation * weight));
    }
    return out;
}

/// One column of the map, interpolated from each lane's sector toward the next.
fn hue_map_at(map: *const [6][3]f32, column: u32, sectors: U, t: V) V {
    assert(@reduce(.Max, sectors) < map.len);
    const indices: [lanes]u32 = sectors;
    var from: [lanes]f32 = undefined;
    var to: [lanes]f32 = undefined;
    for (&from, &to, indices) |*a, *b, sector| {
        a.* = map[sector][column];
        b.* = map[(sector + 1) % 6][column];
    }
    return @as(V, from) + (@as(V, to) - @as(V, from)) * t;
}

/// Wraps a hue that is less than one turn outside 0..6.
fn wrap_hue(hue: V) V {
    assert(@reduce(.Min, hue) >= -6);
    assert(@reduce(.Max, hue) < 12);
    const raised = @select(f32, hue < splat(0), hue + splat(6), hue);
    return @select(f32, raised >= splat(6), raised - splat(6), raised);
}

// Noise reduction and output.

const SigmaPass = struct {
    source: []const f32,
    target: []f32,
    width: u32,
    height: u32,
    threshold: f32,

    fn run(pass: *const SigmaPass, rows: Rows, band_index: u32) void {
        assert(band_index < band_count);
        assert(rows.end <= pass.height);
        filters.sigma_filter_rows(
            pass.source,
            pass.target,
            pass.width,
            pass.height,
            rows.begin,
            rows.end,
            pass.threshold,
        );
    }
};

const OutputPass = struct {
    luma: []const f32,
    blurred: []const f32,
    cb: []const f32,
    cr: []const f32,
    look: *const Look,
    out: []u8,
    width: u32,
    height: u32,

    fn run(pass: *const OutputPass, rows: Rows, band_index: u32) void {
        assert(band_index < band_count);
        assert(pass.out.len == @as(usize, pass.width) * pass.height * 4);
        for (rows.begin..rows.end) |y| {
            const begin = y * pass.width;
            const end = begin + pass.width;
            var x: u32 = 0;
            while (x < pass.width) : (x += lanes) {
                const luma = load(pass.luma[begin..end], x);
                const blurred = load(pass.blurred[begin..end], x);
                // Unsharp mask without a clamp: the clamp at output makes the overshoot halos.
                const sharp = luma + splat(pass.look.sharpen_amount) * (luma - blurred);
                const grain = filters.grain(pass.look, sharp, x, @intCast(y));
                const l = sharp + grain[0];
                const cb = load(pass.cb[begin..end], x) + grain[1];
                const cr = load(pass.cr[begin..end], x) + grain[2];
                const bytes = pass.out[begin * 4 .. end * 4];
                store(u8, lanes * 4, bytes, @as(usize, x) * 4, std.simd.interlace(.{
                    to_bytes(l + splat(1.402) * cr),
                    to_bytes(l - splat(0.344136) * cb - splat(0.714136) * cr),
                    to_bytes(l + splat(1.772) * cb),
                    @as(@Vector(lanes, u8), @splat(255)),
                }));
            }
        }
    }
};

/// The codec of a movie.
const BlockPass = struct {
    rgba: []u8,
    width: u32,
    /// Rows of squares, which the bands split.
    height: u32,
    look: *const Look,

    fn run(pass: *const BlockPass, rows: Rows, band_index: u32) void {
        assert(band_index < band_count);
        assert(rows.end <= pass.height);
        blocks.compress_rows(pass.rgba, pass.width, pass.look, rows.begin, rows.end);
    }
};

fn to_bytes(values: V) @Vector(lanes, u8) {
    const unit = @min(@max(values, splat(0)), splat(1));
    return @intFromFloat(@round(unit * splat(255)));
}

test "tone: monotonic from the black lift to 1" {
    // Goal: no camera's tone curve ever inverts. Method: build each camera's look and scan it.
    for (std.enums.values(Camera)) |camera| {
        const pixels: [4 * 4]u8 = @splat(128);
        const source: SourceBgra8 = .{ .pixels = &pixels, .width = 2, .height = 2, .row_bytes = 8 };
        const resolved = preview_look(source, &.{
            .camera = camera,
            .zoom = 0,
            .capture = .{
                .metadata_valid = false,
                .exposure_time_s = 0,
                .iso = 0,
                .aperture = 0,
                .flash_fired = false,
            },
            .focal_length_35mm_capture = 26,
            .temperature_k = 0,
            .movie = false,
            .seed = 0,
        }, .{ .width = 48, .height = 64 });
        const lift = profiles.profile_for(camera).tone_black_lift;
        var previous = look_module.tone(&resolved.look, 0);
        try std.testing.expectApproxEqAbs(lift, previous, 1e-6);
        for (1..tone_lut_size) |index| {
            const x = @as(f32, @floatFromInt(index)) / (tone_lut_size - 1);
            const next = look_module.tone(&resolved.look, x);
            try std.testing.expect(next >= previous);
            previous = next;
        }
        try std.testing.expectApproxEqAbs(@as(f32, 1), previous, 1e-5);
    }
}

test "remap: identity settings reproduce the source" {
    // Goal: the resampler adds no shift. Method: remap a gradient with k1 = 0, no aberration,
    // crop 1, at the same size.
    const width = 24;
    const height = 18;
    var pipeline: Pipeline = undefined;
    try pipeline.init(std.testing.allocator, .{
        .kind = .preview,
        .output_width_max = width,
        .output_height_max = height,
        .thread_count = 2,
    });
    defer pipeline.deinit();
    var pixels: [width * height * 4]f16 = undefined;
    for (0..width * height) |index| {
        for (0..4) |c| {
            pixels[index * 4 + c] = @floatCast(@as(f32, @floatFromInt(index * (c + 1))) / 2000);
        }
    }
    const source: SourceF16 = .{ .pixels = &pixels, .width = width, .height = height };
    pipeline.busy = true;
    defer pipeline.busy = false;
    const out = plane_set(&pipeline, 0, width, height);
    const remap: Remap(SourceF16) = .init(&source, out, &.{
        .source_width = width,
        .source_height = height,
        .output_width = width,
        .output_height = height,
        .supersample = 1,
        .crop = 1,
        .distortion_k1 = 0,
        .chromatic_aberration = 0,
    });
    run_stage(&pipeline, &remap);
    for (0..width * height) |index| {
        for (0..3) |c| {
            const expected: f32 = pixels[index * 4 + c];
            try std.testing.expectApproxEqAbs(expected, out[c][index], 1e-5);
        }
    }
}

fn render_test_preview(thread_count: u32, seed: u32, output: []u8) !void {
    const width = 60;
    const height = 45;
    var pipeline: Pipeline = undefined;
    try pipeline.init(std.testing.allocator, .{
        .kind = .preview,
        .output_width_max = width,
        .output_height_max = height,
        .thread_count = thread_count,
    });
    defer pipeline.deinit();
    var pixels: [128 * 96 * 4]u8 = undefined;
    for (&pixels, 0..) |*byte, index| byte.* = @truncate(index *% 7 +% index / 512);
    const frame: Frame = .{
        .camera = .nikon_l11,
        .zoom = 0.3,
        .capture = .{
            .metadata_valid = true,
            .exposure_time_s = 1.0 / 60.0,
            .iso = 400,
            .aperture = 1.6,
            .flash_fired = false,
        },
        .focal_length_35mm_capture = 26,
        .temperature_k = 3200,
        .movie = false,
        .seed = seed,
    };
    const result = pipeline.process_preview(.{
        .pixels = &pixels,
        .width = 128,
        .height = 96,
        .row_bytes = 128 * 4,
    }, &frame);
    try std.testing.expectEqual(@as(u32, width), result.output_width);
    @memcpy(output, result.output_rgba);
}

test "pipeline: deterministic across thread counts, seed-dependent" {
    // Goal: the output depends on the seed only, for any width. Method: render rows that end inside
    // a vector with 1 and 3 threads, then with another seed.
    var one: [60 * 45 * 4]u8 = undefined;
    var three: [60 * 45 * 4]u8 = undefined;
    var other: [60 * 45 * 4]u8 = undefined;
    try render_test_preview(0, 1, &one);
    try render_test_preview(2, 1, &three);
    try render_test_preview(2, 2, &other);
    try std.testing.expectEqualSlices(u8, &one, &three);
    try std.testing.expect(!std.mem.eql(u8, &one, &other));
}
