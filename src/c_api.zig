//! The C ABI declared in `include/overshoot.h`. Arguments from the Swift app are programmer
//! errors and are asserted; allocation failure in `create` is the only operating error.

const std = @import("std");
const assert = std.debug.assert;
const profiles = @import("profiles.zig");
const exposure = @import("exposure.zig");
const look_module = @import("look.zig");
const Look = look_module.Look;
const Size = look_module.Size;
const pipeline_module = @import("pipeline.zig");
const workers_module = @import("workers.zig");
const Pipeline = pipeline_module.Pipeline;

/// The default handler reaches stderr through `std.Io.Threaded`, which references private Darwin
/// symbols (`__ulock_wait2`, `__ulock_wake`) that App Store validation rejects. This handler
/// uses libc only.
pub const panic = std.debug.FullPanic(panic_abort);

fn panic_abort(message: []const u8, first_trace_address: ?usize) noreturn {
    _ = first_trace_address;
    _ = std.c.write(2, message.ptr, message.len);
    _ = std.c.write(2, "\n", 1);
    std.c.abort();
}

const CameraInfo = extern struct {
    make: [*:0]const u8,
    model: [*:0]const u8,
    name: [*:0]const u8,
    badge: [*:0]const u8,
    cli_name: [*:0]const u8,
    kind: u32,
    year: u32,
    native_width: u32,
    native_height: u32,
    zoom_ratio: f32,
    file_megabytes_average: f32,
    has_flash: u32,
    stamp: u32,
    movie_frames_per_second: u32,
    movie_sound_rate_hz: u32,
};

const FrameC = extern struct {
    camera: u32,
    zoom: f32,
    metadata_valid: u32,
    exposure_time_s: f32,
    iso: f32,
    aperture: f32,
    flash_fired: u32,
    focal_length_35mm_capture: f32,
    temperature_k: f32,
    seed: u32,
    movie: u32,
};

const SourceBgra8C = extern struct {
    pixels: [*]const u8,
    width: u32,
    height: u32,
    row_bytes: u32,
};

const ExposureC = extern struct {
    exposure_time_s: f32,
    flash_needed: u32,
};

const ResultC = extern struct {
    exposure: ExposureC,
    output_width: u32,
    output_height: u32,
    output_rgba: [*]u8,
};

const PhotoC = extern struct {
    orientation: u32,
    timestamp: [*:0]const u8,
    flash_mode: u32,
};

const preview_dimension_max: u32 = 4096;

fn camera_from(value: u32) profiles.Camera {
    assert(value < profiles.camera_count);
    const camera: profiles.Camera = @fromBackingInt(value);
    assert(@backingInt(camera) == value);
    return camera;
}

/// Cameras are the values below this count.
export fn overshoot_camera_count() u32 {
    return profiles.camera_count;
}

export fn overshoot_camera_info_get(camera: u32) CameraInfo {
    const profile = profiles.profile_for(camera_from(camera));
    assert(profile.name.len > 0);
    return .{
        .make = profile.make.ptr,
        .model = profile.model.ptr,
        .name = profile.name.ptr,
        .badge = profile.badge.ptr,
        .cli_name = profile.cli_name.ptr,
        .kind = @backingInt(profile.kind),
        .year = profile.year,
        .native_width = profile.native_width,
        .native_height = profile.native_height,
        .zoom_ratio = profile.lens.zoom_ratio(),
        .file_megabytes_average = profile.file_megabytes_average,
        .has_flash = @intFromBool(profile.flash != null),
        .stamp = @backingInt(profile.stamp),
        .movie_frames_per_second = if (profile.movie) |movie| movie.frames_per_second else 0,
        .movie_sound_rate_hz = if (profile.movie) |movie| movie.sound_rate_hz else 0,
    };
}

/// The magnification over the wide end that the camera reaches for a zoom from 0 to 1.
export fn overshoot_camera_zoom_ratio(camera: u32, zoom: f32) f32 {
    const profile = profiles.profile_for(camera_from(camera));
    const position = exposure.zoom_position(profile, zoom);
    const ratio = position.focal_length_mm / profile.lens.wide().focal_length_mm * position.digital;
    assert(ratio > 0.99);
    return ratio;
}

fn create(options: pipeline_module.Options) ?*Pipeline {
    assert(options.thread_count <= workers_module.thread_count_max);
    assert(options.output_width_max > 0);
    const gpa = std.heap.c_allocator;
    const pipeline = gpa.create(Pipeline) catch return null;
    pipeline.init(gpa, options) catch {
        gpa.destroy(pipeline);
        return null;
    };
    return pipeline;
}

export fn overshoot_preview_create(width: u32, height: u32, thread_count: u32) ?*Pipeline {
    assert(width > 0 and width <= preview_dimension_max);
    assert(height > 0 and height <= preview_dimension_max);
    return create(.{
        .kind = .preview,
        .output_width_max = width,
        .output_height_max = height,
        .thread_count = thread_count,
    });
}

export fn overshoot_still_create(thread_count: u32) ?*Pipeline {
    assert(thread_count <= workers_module.thread_count_max);
    assert(pipeline_module.still_width_max >= pipeline_module.still_height_max);
    return create(.{
        .kind = .still,
        .output_width_max = pipeline_module.still_width_max,
        .output_height_max = pipeline_module.still_height_max,
        .thread_count = thread_count,
    });
}

export fn overshoot_pipeline_destroy(pipeline: ?*Pipeline) void {
    const valid = pipeline.?;
    const gpa = valid.gpa;
    valid.deinit();
    gpa.destroy(valid);
}

fn frame_from(frame: *const FrameC) pipeline_module.Frame {
    assert(frame.metadata_valid <= 1);
    assert(frame.flash_fired <= 1);
    assert(frame.movie <= 1);
    return .{
        .camera = camera_from(frame.camera),
        .zoom = frame.zoom,
        .capture = .{
            .metadata_valid = frame.metadata_valid == 1,
            .exposure_time_s = frame.exposure_time_s,
            .iso = frame.iso,
            .aperture = frame.aperture,
            .flash_fired = frame.flash_fired == 1,
        },
        .focal_length_35mm_capture = frame.focal_length_35mm_capture,
        .temperature_k = frame.temperature_k,
        .seed = frame.seed,
        .movie = frame.movie == 1,
    };
}

fn exposure_to(virtual: *const exposure.Virtual) ExposureC {
    assert(virtual.exposure_time_s > 0);
    assert(!virtual.flash_needed or !virtual.flash_fired);
    return .{
        .exposure_time_s = virtual.exposure_time_s,
        .flash_needed = @intFromBool(virtual.flash_needed),
    };
}

fn result_to(result: *const pipeline_module.Result, out: *ResultC) void {
    assert(result.output_rgba.len > 0);
    assert(result.output_width > 0);
    out.* = .{
        .exposure = exposure_to(&result.virtual),
        .output_width = result.output_width,
        .output_height = result.output_height,
        .output_rgba = result.output_rgba.ptr,
    };
}

fn source_from(source: *const SourceBgra8C) pipeline_module.SourceBgra8 {
    assert(source.width > 0 and source.width <= preview_dimension_max);
    assert(source.height > 0 and source.height <= preview_dimension_max);
    return .{
        .pixels = source.pixels,
        .width = source.width,
        .height = source.height,
        .row_bytes = source.row_bytes,
    };
}

/// Meters a frame and returns the look that the GPU viewfinder renders in a box of this size.
export fn overshoot_preview_look(
    source: ?*const SourceBgra8C,
    frame: ?*const FrameC,
    width_max: u32,
    height_max: u32,
    look: ?*Look,
) ExposureC {
    assert(width_max > 0 and width_max <= preview_dimension_max);
    assert(height_max > 0 and height_max <= preview_dimension_max);
    const valid_frame = frame_from(frame.?);
    const box: Size = .{ .width = width_max, .height = height_max };
    const resolved = pipeline_module.preview_look(source_from(source.?), &valid_frame, box);
    look.?.* = resolved.look;
    return exposure_to(&resolved.virtual);
}

export fn overshoot_preview_process(
    pipeline: ?*Pipeline,
    source: ?*const SourceBgra8C,
    frame: ?*const FrameC,
    result: ?*ResultC,
) void {
    const valid_frame = frame_from(frame.?);
    const processed = pipeline.?.process_preview(source_from(source.?), &valid_frame);
    result_to(&processed, result.?);
}

export fn overshoot_still_staging(pipeline: ?*Pipeline, width: u32, height: u32) ?*anyopaque {
    const staging = pipeline.?.staging(width, height);
    assert(staging.len == @as(usize, width) * height * 4);
    return staging.ptr;
}

export fn overshoot_still_process(
    pipeline: ?*Pipeline,
    width: u32,
    height: u32,
    frame: ?*const FrameC,
    result: ?*ResultC,
) void {
    assert(width > 0);
    assert(height > 0);
    const valid_frame = frame_from(frame.?);
    const processed = pipeline.?.process_still(width, height, &valid_frame);
    result_to(&processed, result.?);
}

/// Encodes the last photo with what was drawn on it. Returns the file's size in bytes, or 0 when it
/// does not fit. The bytes are valid until the next `overshoot_still_process`.
export fn overshoot_still_encode(
    pipeline: ?*Pipeline,
    photo: ?*const PhotoC,
    bytes: ?*[*]const u8,
) u32 {
    const info = photo.?;
    assert(info.orientation >= 1 and info.orientation <= 8);
    assert(info.flash_mode <= 2);
    const file = pipeline.?.encode_jpeg(&.{
        .orientation = @intCast(info.orientation),
        .timestamp = std.mem.span(info.timestamp)[0..19],
        .flash_mode = @fromBackingInt(info.flash_mode),
    }) catch return 0;
    bytes.?.* = file.ptr;
    return @intCast(file.len);
}

test "c_api: camera info matches the profiles" {
    // Goal: Swift reads camera facts only through this call. Method: compare two cameras.
    const canon = overshoot_camera_info_get(0);
    try std.testing.expectEqualStrings("A3400", std.mem.span(canon.badge));
    try std.testing.expectEqual(@as(u32, 1), canon.has_flash);
    try std.testing.expectApproxEqRel(@as(f32, 5), overshoot_camera_zoom_ratio(0, 1), 1e-3);
    const leica = overshoot_camera_info_get(2);
    try std.testing.expectEqual(@as(u32, 0), leica.has_flash);
}
