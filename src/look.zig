//! The look of one picture as plain numbers, resolved once from the camera, the exposure and the
//! picture's size. The CPU passes in `pipeline.zig` and the viewfinder's GPU passes in
//! `app/Overshoot/Viewfinder.msl` read the same struct, so every field takes four bytes.

const std = @import("std");
const assert = std.debug.assert;
const profiles = @import("profiles.zig");
const exposure = @import("exposure.zig");
const Profile = profiles.Profile;

pub const Size = struct { width: u32, height: u32 };

/// Which source pixels make an output pixel.
pub const Geometry = extern struct {
    source_width: u32,
    source_height: u32,
    output_width: u32,
    output_height: u32,
    /// Samples per axis of an output pixel.
    supersample: u32,
    /// The output's half-diagonal in half-diagonals of the source.
    crop: f32,
    distortion_k1: f32,
    chromatic_aberration: f32,
};

pub const Look = extern struct {
    geometry: Geometry,
    blur_sigma_px_center: f32,
    /// A second blur that fades in toward the corners.
    blur_sigma_px_corner_added: f32,
    gain: f32,
    flare_add: [3]f32,
    bloom_threshold: f32,
    bloom_strength: f32,
    bloom_sigma_px: f32,
    fringe_strength: f32,
    vignette_r2: [3]f32,
    vignette_r4: [3]f32,
    smear: [3]f32,
    white_balance: [3]f32,
    /// Shift in degrees, saturation and value at red, yellow, green, cyan, blue and magenta.
    hue_map: [6][3]f32,
    saturation: f32,
    tone_black_clip: f32,
    tone_contrast: f32,
    tone_mid: f32,
    tone_black_lift: f32,
    nr_luma_threshold: f32,
    nr_chroma_sigma_px: f32,
    sharpen_amount: f32,
    sharpen_sigma_px: f32,
    noise_luma: f32,
    noise_luma_cell_px: f32,
    noise_chroma: f32,
    noise_chroma_cell_px: f32,
    seed: u32,
    /// How far a movie's codec rounds each detail of an 8x8 block, for luma and for colour in
    /// reading order. All 0 without block compression.
    block_steps: [2][64]f32,
    /// How many pixels share a colour sample.
    block_colour_width: u32,
    block_colour_height: u32,
};

comptime {
    assert(@sizeOf(Geometry) == 8 * 4);
    assert(@sizeOf(Look) == 192 * 4);
}

/// What the meter saw through the lens.
pub const Metered = struct {
    means: [3]f32 = @splat(0),
    /// Centre-weighted share of the picture at each luminance, in steps of a sixteenth of a stop.
    weights: [bin_count]f32 = @splat(0),

    const bins_per_stop = 16;
    const stop_min = -14;
    const bin_count = 20 * bins_per_stop;

    pub fn add(metered: *Metered, luminance: f32, weight: f32) void {
        assert(weight >= 0);
        const stops = @log2(@max(luminance, 1e-6)) - stop_min;
        const bin = std.math.clamp(stops * bins_per_stop, 0, bin_count - 1);
        metered.weights[@intFromFloat(bin)] += weight;
    }

    /// The gain that gives the finished picture, clipped at white, this mean.
    pub fn gain_for(metered: *const Metered, target: f32) f32 {
        assert(target > 0);
        assert(target < 1);
        var stops_low: f32 = -6;
        var stops_high: f32 = 14;
        for (0..16) |_| {
            const stops = (stops_low + stops_high) / 2;
            if (metered.mean_at(@exp2(stops)) < target) stops_low = stops else stops_high = stops;
        }
        return @exp2(stops_low);
    }

    /// How much more light the iPhone caught than its finished picture shows. Its exposure keeps
    /// that light near one level, but its finish leaves a dim scene dim. Measured on an iPhone 16.
    pub fn hidden_light(metered: *const Metered) f32 {
        const caught = 0.125;
        const ratio = std.math.clamp(caught / metered.mean_at(1), 1, 3);
        assert(std.math.isFinite(ratio));
        return ratio;
    }

    fn mean_at(metered: *const Metered, gain: f32) f32 {
        assert(gain > 0);
        var sum: f32 = 0;
        var total: f32 = 0;
        for (metered.weights, 0..) |weight, bin| {
            const stops = (@as(f32, @floatFromInt(bin)) + 0.5) / bins_per_stop + stop_min;
            sum += weight * @min(@exp2(stops) * gain, 1);
            total += weight;
        }
        assert(total > 0);
        return sum / total;
    }
};

/// Charge leaking down the columns takes the colour that manuals describe: purplish red.
const smear_tint = [3]f32{ 1, 0.35, 0.7 };

/// The viewfinder and movies start from the iPhone's finished pictures, which have more colour than
/// the light that photos start from. Measured against RAW files of seven iPhones.
const finished_colour: f32 = 0.9;

/// The share of a photo's sharpening that movies get. With each movie's own softness it gives the
/// detail of real movies from six of the cameras.
const movie_sharpening: f32 = 0.25;

/// The size of the colour noise blotches that every measured camera has.
const noise_chroma_cell_px: f32 = 4;

/// The largest picture of the camera's shape in a box, turned as the box is.
pub fn fitted_size(profile: *const Profile, width_max: u32, height_max: u32) Size {
    assert(width_max > 0);
    assert(height_max > 0);
    const turned = height_max > width_max;
    const long = @max(width_max, height_max);
    const short_max = @min(width_max, height_max);
    const short = @min(short_max, (long * profile.native_height + profile.native_width / 2) /
        profile.native_width);
    assert(short > 0);
    return if (turned) .{ .width = short, .height = long } else .{ .width = long, .height = short };
}

pub fn geometry(
    profile: *const Profile,
    zoom: f32,
    focal_length_35mm_capture: f32,
    source: Size,
    output: Size,
) Geometry {
    assert(focal_length_35mm_capture > 0);
    assert(zoom >= 0 and zoom <= 1);
    const position = exposure.zoom_position(profile, zoom);
    // A digital zoom shows the middle of the lens, where its faults are small.
    const k1 = lerp(profile.distortion_k1, zoom) / (position.digital * position.digital);
    const aberration = lerp(profile.chromatic_aberration, zoom);
    const source_diagonal = diagonal(source);
    const output_diagonal = diagonal(output);
    const focal_length_35mm = position.focal_length_mm * profile.lens.crop_factor;
    const crop_wanted = sensor_share(profile, output) * focal_length_35mm_capture /
        (focal_length_35mm * position.digital);
    // Keep the distorted edges inside the source.
    const reach = (1 + @max(k1, 0)) * (1 + aberration) * source_diagonal / output_diagonal;
    const crop = @min(
        crop_wanted,
        @as(f32, @floatFromInt(source.width)) / @as(f32, @floatFromInt(output.width)) / reach,
        @as(f32, @floatFromInt(source.height)) / @as(f32, @floatFromInt(output.height)) / reach,
    );
    assert(crop > 0);
    assert(crop <= 1);
    return .{
        .source_width = source.width,
        .source_height = source.height,
        .output_width = output.width,
        .output_height = output.height,
        .supersample = 1,
        .crop = crop,
        .distortion_k1 = k1,
        .chromatic_aberration = aberration,
    };
}

/// The diagonal of a picture of this shape cut from the sensor, in sensor diagonals: below 1 for a
/// movie of another shape than the photo's.
fn sensor_share(profile: *const Profile, output: Size) f32 {
    const sensor: Size = .{ .width = profile.native_width, .height = profile.native_height };
    const long: f32 = @floatFromInt(@max(output.width, output.height));
    const short: f32 = @floatFromInt(@min(output.width, output.height));
    const scale = @min(
        @as(f32, @floatFromInt(sensor.width)) / long,
        @as(f32, @floatFromInt(sensor.height)) / short,
    );
    const share = scale * diagonal(output) / diagonal(sensor);
    assert(share > 0.5);
    assert(share < 1.01);
    return share;
}

pub fn diagonal(size: Size) f32 {
    assert(size.width > 0);
    assert(size.height > 0);
    return std.math.hypot(
        @as(f32, @floatFromInt(size.width)),
        @as(f32, @floatFromInt(size.height)),
    );
}

pub const Options = struct {
    zoom: f32,
    temperature_k: f32,
    seed: u32,
    picture: Picture,
};

pub const Picture = enum { photo, viewfinder, movie };

pub fn resolve(
    profile: *const Profile,
    virtual: *const exposure.Virtual,
    metered: *const Metered,
    shape: *const Geometry,
    options: *const Options,
) Look {
    assert(virtual.gain > 0);
    assert(virtual.iso > 0);
    const zoom = options.zoom;
    const digital = virtual.digital_zoom;
    const long: f32 = @floatFromInt(@max(shape.output_width, shape.output_height));
    const scale = long / @as(f32, @floatFromInt(profile.native_width));
    const iso_ratio = virtual.iso / 100;
    const is_photo = options.picture == .photo;
    const movie = if (options.picture == .movie) &profile.movie.? else null;
    // The viewfinder is a photo made small. A movie is small from the start: the camera cleans and
    // sharpens the movie's own pixels.
    const detail_scale = if (movie == null) scale else 1;
    const blur = lerp(profile.blur_sigma_px_center, zoom) * digital * scale;
    const flare = profile.flare * virtual.gain;
    // Smear forms while the sensor is read out without a shutter, so photos have none.
    const smear: f32 = if (is_photo) 0 else profile.smear_strength;
    const turned = shape.output_height > shape.output_width;
    const blocks: Blocks = if (movie) |m| movie_blocks(m, turned) else .{};
    const cell_scale = digital * detail_scale;
    const luma_noise = noise_at(profile.noise_luma, profile.noise_grain_px * cell_scale);
    const chroma_noise = noise_at(profile.noise_chroma, noise_chroma_cell_px * cell_scale);
    const r2 = lerp3(profile.vignette_r2, zoom);
    const r4 = lerp3(profile.vignette_r4, zoom);
    var white_balance = exposure.white_balance_gains(profile, options.temperature_k);
    for (&white_balance, profile.white_tint) |*gain, tint| gain.* *= tint;
    return .{
        .geometry = shape.*,
        .blur_sigma_px_center = if (movie) |m| std.math.hypot(blur, m.blur_sigma_px) else blur,
        .blur_sigma_px_corner_added = profile.blur_sigma_px_corner * scale,
        .gain = virtual.gain,
        .flare_add = scale3(metered.means, flare),
        .bloom_threshold = profile.bloom_threshold,
        .bloom_strength = profile.bloom_strength,
        .bloom_sigma_px = profile.bloom_sigma_px * scale,
        // Thinner than the pixels of the viewfinder and of movies.
        .fringe_strength = if (is_photo) profile.fringe_strength else 0,
        .vignette_r2 = scale3(r2, 1 / (digital * digital)),
        .vignette_r4 = scale3(r4, 1 / (digital * digital * digital * digital)),
        .smear = scale3(smear_tint, smear),
        .white_balance = white_balance,
        .hue_map = profile.hue_map,
        .saturation = profile.saturation * if (is_photo) 1 else finished_colour,
        .tone_black_clip = profile.tone_black_clip,
        .tone_contrast = profile.tone_contrast,
        .tone_mid = profile.tone_mid,
        .tone_black_lift = profile.tone_black_lift,
        .nr_luma_threshold = profile.nr_luma_threshold * @sqrt(iso_ratio),
        .nr_chroma_sigma_px = profile.nr_chroma_sigma_px * detail_scale,
        .sharpen_amount = profile.sharpen_amount * sharpening_left(profile, virtual.iso) *
            if (movie == null) 1 else movie_sharpening,
        .sharpen_sigma_px = profile.sharpen_sigma_px * detail_scale,
        .noise_luma = luma_noise.amount * std.math.pow(f32, iso_ratio, profile.noise_iso_exponent),
        .noise_luma_cell_px = luma_noise.cell_px,
        .noise_chroma = chroma_noise.amount *
            std.math.pow(f32, iso_ratio, profile.noise_iso_exponent / 2),
        .noise_chroma_cell_px = chroma_noise.cell_px,
        .seed = options.seed,
        .block_steps = blocks.steps,
        .block_colour_width = blocks.colour_width,
        .block_colour_height = blocks.colour_height,
    };
}

const Blocks = struct {
    steps: [2][64]f32 = @splat(@splat(0)),
    colour_width: u32 = 1,
    colour_height: u32 = 1,
};

/// The rounding of the movie's codec, turned with the picture.
fn movie_blocks(movie: *const profiles.Movie, turned: bool) Blocks {
    const codec = movie.blocks orelse return .{};
    var blocks: Blocks = .{
        .colour_width = 2,
        .colour_height = if (codec.subsampling == .quarter) 2 else 1,
    };
    if (turned) std.mem.swap(u32, &blocks.colour_width, &blocks.colour_height);
    const tables = [2]*const [64]u8{ &codec.tables.luma, &codec.tables.chroma };
    for (&blocks.steps, tables) |*steps, table| {
        for (table, 0..) |step, index| {
            assert(step > 0);
            steps[if (turned) index % 8 * 8 + index / 8 else index] = @floatFromInt(step);
        }
    }
    return blocks;
}

const Noise = struct { amount: f32, cell_px: f32 };

/// Noise of a strength in 8-bit levels whose cells are `cell_px` wide in the output: cells smaller
/// than a pixel average out.
fn noise_at(levels: f32, cell_px: f32) Noise {
    assert(levels >= 0);
    assert(cell_px > 0);
    return .{ .amount = levels / 255 * @min(1, cell_px), .cell_px = @max(1, cell_px) };
}

/// 1 at the camera's lowest ISO, falling with every stop to 0 at `sharpen_iso_max`.
fn sharpening_left(profile: *const Profile, iso: f32) f32 {
    const iso_min = profile.exposure_steps[0].iso;
    assert(iso > 0);
    assert(profile.sharpen_iso_max > iso_min);
    const eaten = @log2(iso / iso_min) / @log2(profile.sharpen_iso_max / iso_min);
    return std.math.clamp(1 - eaten, 0, 1);
}

fn lerp(ends: [2]f32, way: f32) f32 {
    assert(way >= 0);
    assert(way <= 1);
    return ends[0] + (ends[1] - ends[0]) * way;
}

fn lerp3(ends: [2][3]f32, way: f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (&out, ends[0], ends[1]) |*value, a, b| value.* = lerp(.{ a, b }, way);
    return out;
}

fn scale3(values: [3]f32, factor: f32) [3]f32 {
    assert(std.math.isFinite(factor));
    var out: [3]f32 = undefined;
    for (&out, values) |*value, v| value.* = v * factor;
    return out;
}

fn srgb_oetf(x: f32) f32 {
    assert(x >= 0);
    assert(x <= 1);
    return if (x <= 0.0031308) 12.92 * x else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
}

/// Linear light to display value: a black clip, sRGB encoding, an S-curve, a mid-tone lift, and a
/// black lift.
pub fn tone(look: *const Look, x: f32) f32 {
    assert(@abs(look.tone_contrast) < 1);
    assert(@abs(look.tone_mid) < 1);
    const clip = look.tone_black_clip;
    var v = srgb_oetf(@min(@max(x - clip, 0) / (1 - clip), 1));
    v += look.tone_contrast * v * (1 - v) * (2 * v - 1);
    v += look.tone_mid * v * (1 - v);
    return look.tone_black_lift + (1 - look.tone_black_lift) * v;
}
