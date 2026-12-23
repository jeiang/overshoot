//! The emulation pipeline. Every buffer is allocated in `init`; `process_preview` and
//! `process_still` never allocate or fail.
//!
//! Plane layout: one slab holds planes P0-P6 of `output_width_max * output_height_max` floats.
//! Stages alternate between a result set R and a free set F, which are {P0,P1,P2} and
//! {P3,P4,P5} in either order; P6 is scratch. A still pipeline aliases its RGBA `f16` staging
//! buffer onto P3 onward (consumed by the remap into P0-P2), and every pipeline writes its RGBA8
//! output into the bytes of F1 (consumed by noise reduction before the output stage).

const std = @import("std");
const assert = std.debug.assert;
const profiles = @import("profiles.zig");
const exposure = @import("exposure.zig");
const filters = @import("filters.zig");
const workers_module = @import("workers.zig");
const Workers = workers_module.Workers;
const Rows = workers_module.Rows;
const band_count = workers_module.band_count;
const lanes = filters.lanes;
const V = filters.V;
const U = filters.U;
const splat = filters.splat;
const Camera = profiles.Camera;
const Profile = profiles.Profile;
const HueMap = profiles.HueMap;

pub const staging_width_max: u32 = 4032;
pub const staging_height_max: u32 = 3024;
pub const still_width_max: u32 = 4608;
pub const still_height_max: u32 = 3456;
const plane_count: u32 = 7;
const bloom_plane_count: u32 = 4;
const tone_lut_size: u32 = 4096;
/// Bloom planes are this many times smaller than the image, so one vector spans one bloom texel.
const bloom_scale: u32 = 8;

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
    /// Valid until the next `process_*` call.
    output_rgba: []const u8,
};

pub const Pipeline = struct {
    gpa: std.mem.Allocator,
    options: Options,
    slab: []f32,
    plane_capacity: usize,
    bloom: []f32,
    bloom_capacity: usize,
    column_excess: []f32,
    band_sums: [band_count][3]f64,
    tone_lut: [tone_lut_size]f32,
    tone_lut_camera: ?Camera,
    workers: Workers,
    busy: bool,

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
        const column_excess = try gpa.alloc(f32, band_count * options.output_width_max);
        errdefer gpa.free(column_excess);
        pipeline.* = .{
            .gpa = gpa,
            .options = options,
            .slab = slab,
            .plane_capacity = plane_capacity,
            .bloom = bloom,
            .bloom_capacity = bloom_capacity,
            .column_excess = column_excess,
            .band_sums = undefined,
            .tone_lut = undefined,
            .tone_lut_camera = null,
            .workers = undefined,
            .busy = false,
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
        assert(source.width > 0 and source.height > 0);
        assert(source.row_bytes >= source.width * 4);
        begin(pipeline, frame);
        defer pipeline.busy = false;
        const width = pipeline.options.output_width_max;
        const height = pipeline.options.output_height_max;
        const decoder: SourceSrgb8 = .{
            .pixels = source.pixels,
            .width = source.width,
            .height = source.height,
            .row_bytes = source.row_bytes,
        };
        run_remap(SourceSrgb8, pipeline, decoder, frame, width, height);
        return process_common(pipeline, frame, width, height, false);
    }

    pub fn process_still(
        pipeline: *Pipeline,
        source_width: u32,
        source_height: u32,
        frame: *const Frame,
    ) Result {
        assert(pipeline.options.kind == .still);
        begin(pipeline, frame);
        defer pipeline.busy = false;
        const profile = profiles.profile_for(frame.camera);
        const decoder: SourceF16 = .{
            .pixels = pipeline.staging(source_width, source_height),
            .width = source_width,
            .height = source_height,
        };
        const width = profile.native_width;
        const height = profile.native_height;
        run_remap(SourceF16, pipeline, decoder, frame, width, height);
        return process_common(pipeline, frame, width, height, true);
    }
};

fn begin(pipeline: *Pipeline, frame: *const Frame) void {
    assert(!pipeline.busy);
    assert(@backingInt(frame.camera) < profiles.camera_count);
    assert(std.math.isFinite(frame.zoom));
    assert(frame.zoom >= 0 and frame.zoom <= 1);
    assert(std.math.isFinite(frame.focal_length_35mm_capture));
    assert(frame.focal_length_35mm_capture > 0);
    assert(std.math.isFinite(frame.temperature_k));
    assert(frame.temperature_k >= 0);
    assert(std.math.isFinite(frame.capture.exposure_time_s));
    assert(std.math.isFinite(frame.capture.iso));
    assert(std.math.isFinite(frame.capture.aperture));
    pipeline.busy = true;
    if (pipeline.tone_lut_camera == null or pipeline.tone_lut_camera.? != frame.camera) {
        build_tone_lut(profiles.profile_for(frame.camera), &pipeline.tone_lut);
        pipeline.tone_lut_camera = frame.camera;
    }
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

fn process_common(
    pipeline: *Pipeline,
    frame: *const Frame,
    width: u32,
    height: u32,
    still: bool,
) Result {
    assert(pipeline.busy);
    assert(width > 0 and height > 0);
    const profile = profiles.profile_for(frame.camera);
    const scale = @as(f32, @floatFromInt(@max(width, height))) /
        @as(f32, @floatFromInt(profile.native_width));
    const p0 = plane_set(pipeline, 0, width, height);
    const p3 = plane_set(pipeline, 3, width, height);
    const scratch = pipeline.plane(6, width, height);

    const mean_luminance = meter(p0, width, height);
    const virtual = exposure.program(profile, frame.zoom, &frame.capture, mean_luminance);
    const shake = exposure.shake_length_px(profile, &virtual, width);
    var r = p0;
    var f = p3;
    if (still and shake >= 1) {
        run_shake(pipeline, p0, p3, width, height, shake, frame.seed);
        r = p3;
        f = p0;
    }
    const sigma_a = (profile.blur_sigma_px_center + profile.blur_sigma_px_tele_add * frame.zoom) *
        scale;
    const corner = profile.blur_sigma_px_corner;
    const center = profile.blur_sigma_px_center;
    const sigma_b = @sqrt(corner * corner - center * center) * scale;
    // Below the smallest sigma both blurs only copy, which is usual at the viewfinder's scale.
    if (@max(sigma_a, sigma_b) >= filters.sigma_px_min) {
        for (r, f) |r_c, f_c| {
            blur_plane(pipeline, r_c, f_c, scratch, width, height, sigma_a, null);
            blur_plane(pipeline, f_c, r_c, scratch, width, height, sigma_b, .{ .original = f_c });
        }
    }
    const means = run_stats(pipeline, r, width, height, virtual.gain);
    run_bloom(pipeline, r, width, height, virtual.gain, profile, scale);
    run_mega(pipeline, .{ r, f }, width, height, .{
        .frame = frame,
        .virtual = &virtual,
        .means = means,
        .scale = scale,
    });
    finish(pipeline, .{ r, f }, scratch, width, height, profile, &virtual, scale);
    const output = std.mem.sliceAsBytes(f[1]);
    assert(output.len == @as(usize, width) * height * 4);
    return .{
        .virtual = virtual,
        .output_width = width,
        .output_height = height,
        .output_rgba = output,
    };
}

/// Noise reduction, sharpening and RGBA8 output: YCbCr in F becomes RGBA8 in the bytes of F1.
fn finish(
    pipeline: *Pipeline,
    sets: [2]PlaneSet,
    scratch: []f32,
    width: u32,
    height: u32,
    profile: *const Profile,
    virtual: *const exposure.Virtual,
    scale: f32,
) void {
    const r = sets[0];
    const f = sets[1];
    assert(scratch.len == r[0].len);
    assert(virtual.iso > 0);
    const iso_factor = @sqrt(virtual.iso / 100);
    const chroma_sigma = @min(profile.nr_chroma_sigma_px * scale * iso_factor, 10);
    blur_plane(pipeline, f[1], r[1], scratch, width, height, chroma_sigma, null);
    blur_plane(pipeline, f[2], r[2], scratch, width, height, chroma_sigma, null);
    const sigma_pass: SigmaPass = .{
        .source = f[0],
        .target = r[0],
        .width = width,
        .height = height,
        .threshold = profile.nr_luma_threshold * iso_factor,
    };
    run_stage(pipeline, &sigma_pass);
    // Sharpening: F0 holds the blurred luma; the output stage applies the unsharp mask.
    const sharpen_sigma = profile.sharpen_sigma_px * scale;
    const sharpen = sharpen_sigma >= filters.sigma_px_min;
    if (sharpen) blur_plane(pipeline, r[0], f[0], scratch, width, height, sharpen_sigma, null);
    const output_pass: OutputPass = .{
        .luma = r[0],
        .blurred = if (sharpen) f[0] else r[0],
        .cb = r[1],
        .cr = r[2],
        .amount = profile.sharpen_amount,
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

pub const RemapParams = struct {
    k1: f32,
    chromatic_aberration: f32,
    crop: f32,
};

fn remap_params(frame: *const Frame) RemapParams {
    const profile = profiles.profile_for(frame.camera);
    const zoom = frame.zoom;
    const k1 = profile.distortion_k1_wide + (profile.distortion_k1_tele -
        profile.distortion_k1_wide) * zoom;
    const ca = profile.chromatic_aberration_wide + (profile.chromatic_aberration_tele -
        profile.chromatic_aberration_wide) * zoom;
    var crop = frame.focal_length_35mm_capture / exposure.focal_length_35mm_at(profile, zoom);
    // Keep the distorted corners inside the source.
    crop = @min(crop, 1 / ((1 + @max(k1, 0)) * (1 + ca)));
    assert(crop > 0);
    assert(crop <= 1);
    return .{ .k1 = k1, .chromatic_aberration = ca, .crop = crop };
}

fn Remap(comptime Source: type) type {
    return struct {
        source: Source,
        out: PlaneSet,
        width: u32,
        height: u32,
        params: RemapParams,
        supersample: u32,

        const Self = @This();

        fn run(remap: *const Self, rows: Rows, band_index: u32) void {
            assert(band_index < band_count);
            assert(rows.end <= remap.height);
            const w: f32 = @floatFromInt(remap.width);
            const h: f32 = @floatFromInt(remap.height);
            const sw: f32 = @floatFromInt(remap.source.width);
            const sh: f32 = @floatFromInt(remap.source.height);
            const half_d = @sqrt(w * w + h * h) / 2;
            const source_scale = @sqrt(sw * sw + sh * sh) / 2 * remap.params.crop;
            const ss = remap.supersample;
            const ss_f: f32 = @floatFromInt(ss);
            const weight = 1 / (ss_f * ss_f);
            const ca = remap.params.chromatic_aberration;
            const channel_factor = [3]f32{ 1 + ca, 1, 1 - ca };
            for (rows.begin..rows.end) |y| {
                var x: u32 = 0;
                while (x < remap.width) : (x += lanes) {
                    const columns = splat(@floatFromInt(x)) + std.simd.iota(f32, lanes);
                    var sum: [3]V = @splat(splat(0));
                    for (0..ss * ss) |sample| {
                        const sample_x: f32 = @floatFromInt(sample % ss);
                        const sample_y: f32 = @floatFromInt(sample / ss);
                        const px = columns + splat((sample_x + 0.5) / ss_f);
                        const py = @as(f32, @floatFromInt(y)) + (sample_y + 0.5) / ss_f;
                        const u = (px - splat(w / 2)) / splat(half_d);
                        const v = (py - h / 2) / half_d;
                        const radial = splat(1) + splat(remap.params.k1) * (u * u + splat(v * v));
                        for (&sum, channel_factor, 0..) |*total, channel, c| {
                            const factor = radial * splat(channel) * splat(source_scale);
                            const sx = splat(sw / 2) + u * factor;
                            const sy = splat(sh / 2) + splat(v) * factor;
                            total.* += sample_source(Source, &remap.source, sx, sy, @intCast(c));
                        }
                    }
                    for (remap.out, sum) |out, total| {
                        const row = out[y * remap.width ..][0..remap.width];
                        store(f32, lanes, row, x, total * splat(weight));
                    }
                }
            }
        }
    };
}

fn run_remap(
    comptime Source: type,
    pipeline: *Pipeline,
    source: Source,
    frame: *const Frame,
    width: u32,
    height: u32,
) void {
    const aspect_source = @as(f32, @floatFromInt(source.width)) /
        @as(f32, @floatFromInt(source.height));
    const aspect_output = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    assert(@abs(aspect_source / aspect_output - 1) < 0.01);
    const params = remap_params(frame);
    const out = plane_set(pipeline, 0, width, height);
    remap_into(Source, pipeline, source, params, out, width, height);
}

fn remap_into(
    comptime Source: type,
    pipeline: *Pipeline,
    source: Source,
    params: RemapParams,
    out: PlaneSet,
    out_w: u32,
    out_h: u32,
) void {
    assert(out[0].len == @as(usize, out_w) * out_h);
    assert(params.crop > 0);
    const sw: f32 = @floatFromInt(source.width);
    const sh: f32 = @floatFromInt(source.height);
    const ow: f32 = @floatFromInt(out_w);
    const oh: f32 = @floatFromInt(out_h);
    const ratio = @sqrt(sw * sw + sh * sh) * params.crop / @sqrt(ow * ow + oh * oh);
    const samples = std.math.clamp(@ceil(ratio - Source.spacing_slack), 1, 4);
    const supersample: u32 = @intFromFloat(samples);
    const remap: Remap(Source) = .{
        .source = source,
        .out = out,
        .width = out_w,
        .height = out_h,
        .params = params,
        .supersample = supersample,
    };
    run_stage(pipeline, &remap);
}

// Meter, shake, blur.

fn meter(planes: PlaneSet, width: u32, height: u32) f32 {
    assert(planes[0].len == @as(usize, width) * height);
    assert(width > 0 and height > 0);
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const half_d = @sqrt(w * w + h * h) / 2;
    var sum: f64 = 0;
    var weight_sum: f64 = 0;
    var y: u32 = 0;
    while (y < height) : (y += 8) {
        var x: u32 = 0;
        while (x < width) : (x += 8) {
            const index = @as(usize, y) * width + x;
            // Clipped at white like a sensor's meter: RAW input carries lamps at up to 9x white,
            // which would otherwise pull the exposure down by several stops.
            const luma = @min(0.2126 * planes[0][index] + 0.7152 * planes[1][index] +
                0.0722 * planes[2][index], 1);
            const u = (@as(f32, @floatFromInt(x)) + 0.5 - w / 2) / half_d;
            const v = (@as(f32, @floatFromInt(y)) + 0.5 - h / 2) / half_d;
            const weight = 1 + 2 * @exp(-(u * u + v * v) / (2 * 0.3 * 0.3));
            sum += luma * weight;
            weight_sum += weight;
        }
    }
    assert(weight_sum > 0);
    return @floatCast(sum / weight_sum);
}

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

// Stats and bloom.

const StatsPass = struct {
    planes: PlaneSet,
    width: u32,
    height: u32,
    gain: f32,
    column_excess: []f32,
    band_sums: *[band_count][3]f64,

    fn run(stats: *const StatsPass, rows: Rows, band_index: u32) void {
        assert(band_index < band_count);
        assert(rows.end <= stats.height);
        const excess = stats.column_excess[band_index * stats.width ..][0..stats.width];
        @memset(excess, 0);
        var sums: [3]f64 = .{ 0, 0, 0 };
        for (rows.begin..rows.end) |y| {
            const offset = y * stats.width;
            for (0..3) |c| {
                const row = stats.planes[c][offset..][0..stats.width];
                var row_sum = splat(0);
                var x: u32 = 0;
                while (x < stats.width) : (x += lanes) row_sum += load(row, x);
                sums[c] += @reduce(.Add, row_sum);
            }
            for (excess, stats.planes[1][offset..][0..stats.width]) |*e, g| {
                e.* += @max(g * stats.gain - 1, 0);
            }
        }
        stats.band_sums[band_index] = sums;
    }
};

/// Returns the per-channel means and leaves the smear profile in row 0 of `column_excess`.
fn run_stats(pipeline: *Pipeline, planes: PlaneSet, width: u32, height: u32, gain: f32) [3]f32 {
    assert(width <= pipeline.options.output_width_max);
    assert(gain > 0);
    const stats: StatsPass = .{
        .planes = planes,
        .width = width,
        .height = height,
        .gain = gain,
        .column_excess = pipeline.column_excess,
        .band_sums = &pipeline.band_sums,
    };
    run_stage(pipeline, &stats);
    var totals: [3]f64 = .{ 0, 0, 0 };
    for (pipeline.band_sums) |sums| {
        for (&totals, sums) |*total, sum| total.* += sum;
    }
    const excess = pipeline.column_excess[0..width];
    for (1..band_count) |band| {
        for (excess, pipeline.column_excess[band * width ..][0..width]) |*sum, e| sum.* += e;
    }
    const h: f32 = @floatFromInt(height);
    for (excess) |*sum| sum.* /= h;
    const pixels: f64 = @floatFromInt(@as(u64, width) * height);
    return .{
        @floatCast(totals[0] / pixels),
        @floatCast(totals[1] / pixels),
        @floatCast(totals[2] / pixels),
    };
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

fn run_bloom(
    pipeline: *Pipeline,
    planes: PlaneSet,
    width: u32,
    height: u32,
    gain: f32,
    profile: *const Profile,
    scale: f32,
) void {
    assert(gain > 0);
    assert(scale > 0);
    const bloom_width = @divCeil(width, bloom_scale);
    const bloom_height = @divCeil(height, bloom_scale);
    const bloom: PlaneSet = .{
        pipeline.bloom_plane(0, bloom_width, bloom_height),
        pipeline.bloom_plane(1, bloom_width, bloom_height),
        pipeline.bloom_plane(2, bloom_width, bloom_height),
    };
    const down: BloomDownsample = .{
        .planes = planes,
        .width = width,
        .image_height = height,
        .bloom = bloom,
        .bloom_width = bloom_width,
        .height = bloom_height,
        .gain = gain,
        .threshold = profile.bloom_threshold,
    };
    run_stage(pipeline, &down);
    const scratch = pipeline.bloom_plane(3, bloom_width, bloom_height);
    const sigma = profile.bloom_sigma_px * scale / bloom_scale;
    for (bloom) |b| blur_plane(pipeline, b, b, scratch, bloom_width, bloom_height, sigma, null);
}

// The pointwise mega-pass: exposure, flare, bloom, vignette, smear, noise, white balance, hue map,
// saturation, tone curve, and conversion to JPEG YCbCr.

const MegaPass = struct {
    source: PlaneSet,
    target: PlaneSet,
    width: u32,
    height: u32,
    gain: f32,
    flare_add: [3]f32,
    bloom: PlaneSet,
    bloom_width: u32,
    bloom_height: u32,
    bloom_strength: f32,
    vignette_r2: [3]f32,
    vignette_r4: [3]f32,
    smear_strength: f32,
    column_excess: []const f32,
    noise_shot: f32,
    noise_read: f32,
    noise_scale: f32,
    seed: u32,
    /// Chroma noise blocks are `1 << block_shift` pixels wide.
    block_shift: u5,
    white_balance: [3]f32,
    hue_map: ?*const HueMap,
    saturation: f32,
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

    /// Light on the emulated sensor, after the sensor clip, for one vector of pixels.
    fn sensor(mega: *const MegaPass, x: u32, y: u32) [3]V {
        assert(x < mega.width);
        assert(y < mega.height);
        const half_w = @as(f32, @floatFromInt(mega.width)) / 2;
        const half_h = @as(f32, @floatFromInt(mega.height)) / 2;
        const dx = splat(@floatFromInt(x)) + filters.pixel_centres - splat(half_w);
        const dy = @as(f32, @floatFromInt(y)) + 0.5 - half_h;
        const r2 = (dx * dx + splat(dy * dy)) / splat(half_w * half_w + half_h * half_h);
        const r4 = r2 * r2;
        const columns = @as(U, @splat(x)) + std.simd.iota(u32, lanes);
        const position = filters.noise_position(mega.seed, columns, y);
        const n_luma = filters.normal_approx(filters.noise_channel(position, 3));
        const shift = mega.block_shift;
        const block = filters.noise_position(mega.seed, columns >> @splat(shift), y >> shift);
        const excess = load(mega.column_excess, x);
        var out: [3]V = undefined;
        for (&out, 0..) |*channel, c| {
            const row = mega.source[c][@as(usize, y) * mega.width ..][0..mega.width];
            var v = load(row, x) * splat(mega.gain) + splat(mega.flare_add[c]);
            v += splat(mega.bloom_strength) * mega.bloom_at(c, x, y);
            v *= splat(1) - splat(mega.vignette_r2[c]) * r2 - splat(mega.vignette_r4[c]) * r4;
            v += splat(mega.smear_strength) * excess;
            const variance = @max(v, splat(0)) * splat(mega.noise_shot) +
                splat(mega.noise_read * mega.noise_read);
            const sigma = @sqrt(variance) * splat(mega.noise_scale);
            const n_chroma = filters.normal_approx(filters.noise_channel(block, @intCast(c)));
            v += sigma * (splat(0.6) * n_luma + splat(0.8) * n_chroma);
            channel.* = @min(@max(v, splat(0)), splat(1));
        }
        return out;
    }

    /// Bilinear upsample of one bloom channel. The vector spans one bloom texel: its left half
    /// blends from the texel before, its right half toward the texel after.
    fn bloom_at(mega: *const MegaPass, c: usize, x: u32, y: u32) V {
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
            const row = mega.bloom[c][@as(usize, line) * mega.bloom_width ..][0..mega.bloom_width];
            const a = @select(f32, right, splat(row[column]), splat(row[before]));
            const b = @select(f32, right, splat(row[after]), splat(row[column]));
            end.* = a + (b - a) * tx;
        }
        return ends[0] + (ends[1] - ends[0]) * splat(fy - @as(f32, @floatFromInt(y0)));
    }

    /// White balance, hue map, saturation, tone curve, and RGB to JPEG YCbCr.
    fn develop(mega: *const MegaPass, linear: [3]V) [3]V {
        assert(@reduce(.Min, linear[0]) >= 0);
        assert(mega.saturation > 0);
        var rgb: [3]V = undefined;
        for (&rgb, linear, mega.white_balance) |*out, v, gain| out.* = v * splat(gain);
        if (mega.hue_map) |map| rgb = hue_adjust(map, rgb);
        const luma = splat(0.2126) * rgb[0] + splat(0.7152) * rgb[1] + splat(0.0722) * rgb[2];
        const s = mega.saturation;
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

const MegaInputs = struct {
    frame: *const Frame,
    virtual: *const exposure.Virtual,
    means: [3]f32,
    scale: f32,
};

fn run_mega(pipeline: *Pipeline, sets: [2]PlaneSet, width: u32, height: u32, in: MegaInputs) void {
    assert(in.scale > 0);
    assert(in.virtual.gain > 0);
    const profile = profiles.profile_for(in.frame.camera);
    const gain = in.virtual.gain;
    const iso_factor = in.virtual.iso / 100;
    const bloom_width = @divCeil(width, bloom_scale);
    const bloom_height = @divCeil(height, bloom_scale);
    const mega: MegaPass = .{
        .source = sets[0],
        .target = sets[1],
        .width = width,
        .height = height,
        .gain = gain,
        .flare_add = .{
            profile.flare * in.means[0] * gain,
            profile.flare * in.means[1] * gain,
            profile.flare * in.means[2] * gain,
        },
        .bloom = .{
            pipeline.bloom_plane(0, bloom_width, bloom_height),
            pipeline.bloom_plane(1, bloom_width, bloom_height),
            pipeline.bloom_plane(2, bloom_width, bloom_height),
        },
        .bloom_width = bloom_width,
        .bloom_height = bloom_height,
        .bloom_strength = profile.bloom_strength,
        .vignette_r2 = lerp3(profile.vignette_r2_wide, profile.vignette_r2_tele, in.frame.zoom),
        .vignette_r4 = lerp3(profile.vignette_r4_wide, profile.vignette_r4_tele, in.frame.zoom),
        .smear_strength = profile.smear_strength,
        .column_excess = pipeline.column_excess[0..width],
        .noise_shot = profile.noise_shot * iso_factor,
        .noise_read = profile.noise_read * iso_factor,
        .noise_scale = in.scale,
        .seed = in.frame.seed,
        .block_shift = if (in.scale < 0.75) 0 else 1,
        .white_balance = exposure.white_balance_gains(profile, in.frame.temperature_k),
        .hue_map = if (profile.hue_map) |*map| map else null,
        .saturation = profile.saturation,
        .tone_lut = &pipeline.tone_lut,
    };
    run_stage(pipeline, &mega);
}

/// Moves hue, saturation and value by the map, interpolated between its six hues; greys pass
/// through.
fn hue_adjust(map: *const HueMap, rgb: [3]V) [3]V {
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
    const saturation_gain = hue_map_at(map, "saturation", sectors, t);
    const value_gain = hue_map_at(map, "value", sectors, t);
    hue = wrap_hue(hue + hue_map_at(map, "shift_degrees", sectors, t) / splat(60));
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

/// One field of the map, interpolated from each lane's sector toward the next.
fn hue_map_at(map: *const HueMap, comptime field: []const u8, sectors: U, t: V) V {
    assert(@reduce(.Max, sectors) < map.len);
    const indices: [lanes]u32 = sectors;
    var from: [lanes]f32 = undefined;
    var to: [lanes]f32 = undefined;
    for (&from, &to, indices) |*a, *b, sector| {
        a.* = @field(map[sector], field);
        b.* = @field(map[(sector + 1) % 6], field);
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

fn lerp3(wide: [3]f32, tele: [3]f32, zoom: f32) [3]f32 {
    assert(zoom >= 0 and zoom <= 1);
    var out: [3]f32 = undefined;
    for (&out, wide, tele) |*value, a, b| value.* = a + (b - a) * zoom;
    return out;
}

fn srgb_oetf(x: f32) f32 {
    assert(x >= 0);
    assert(x <= 1);
    return if (x <= 0.0031308) 12.92 * x else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
}

/// Linear light to display value: a black clip, sRGB encoding, an S-curve, and a black lift.
fn build_tone_lut(profile: *const Profile, lut: *[tone_lut_size]f32) void {
    assert(@abs(profile.tone_contrast) < 1);
    assert(profile.tone_black_lift >= 0);
    assert(profile.tone_black_clip >= 0);
    assert(profile.tone_black_clip < 1);
    const k = profile.tone_contrast;
    const lift = profile.tone_black_lift;
    const clip = profile.tone_black_clip;
    for (lut, 0..) |*entry, index| {
        const x = @as(f32, @floatFromInt(index)) / (tone_lut_size - 1);
        var v = srgb_oetf(@max(x - clip, 0) / (1 - clip));
        v += k * v * (1 - v) * (2 * v - 1);
        entry.* = lift + (1 - lift) * v;
    }
    lut[0] = lift;
    lut[tone_lut_size - 1] = 1;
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
    amount: f32,
    out: []u8,
    width: u32,
    height: u32,

    fn run(pass: *const OutputPass, rows: Rows, band_index: u32) void {
        assert(band_index < band_count);
        assert(pass.out.len == @as(usize, pass.width) * pass.height * 4);
        const end = @as(usize, rows.end) * pass.width;
        var index = @as(usize, rows.begin) * pass.width;
        while (index < end) : (index += lanes) {
            const luma = load(pass.luma[0..end], index);
            const blurred = load(pass.blurred[0..end], index);
            const cb = load(pass.cb[0..end], index);
            const cr = load(pass.cr[0..end], index);
            // Unsharp mask without a clamp: the clamp at output makes the overshoot halos.
            const y = luma + splat(pass.amount) * (luma - blurred);
            store(u8, lanes * 4, pass.out[0 .. end * 4], index * 4, std.simd.interlace(.{
                to_bytes(y + splat(1.402) * cr),
                to_bytes(y - splat(0.344136) * cb - splat(0.714136) * cr),
                to_bytes(y + splat(1.772) * cb),
                @as(@Vector(lanes, u8), @splat(255)),
            }));
        }
    }
};

fn to_bytes(values: V) @Vector(lanes, u8) {
    const unit = @min(@max(values, splat(0)), splat(1));
    return @intFromFloat(@round(unit * splat(255)));
}

test "tone lut: monotonic from the black lift to 1" {
    // Goal: the tone curve never inverts. Method: build each profile's LUT and scan it.
    for (&profiles.all.values) |*profile| {
        var lut: [tone_lut_size]f32 = undefined;
        build_tone_lut(profile, &lut);
        try std.testing.expectEqual(profile.tone_black_lift, lut[0]);
        try std.testing.expectEqual(@as(f32, 1), lut[tone_lut_size - 1]);
        for (lut[1..], lut[0 .. tone_lut_size - 1]) |next, previous| {
            try std.testing.expect(next >= previous);
        }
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
    const identity: RemapParams = .{ .k1 = 0, .chromatic_aberration = 0, .crop = 1 };
    remap_into(SourceF16, &pipeline, source, identity, out, width, height);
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
