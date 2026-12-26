//! Camera facts and look parameters. Spatial values are pixels at the native resolution; `look.zig`
//! scales them to the picture's size.
//!
//! The exposure facts come from the EXIF of 170 to 450 photos per camera on Wikimedia Commons, the
//! quantization tables from original files, and colour, tone, noise and sharpness from Imaging
//! Resource's and GSMArena's test shots, fitted with `overshoot-cli stats` as the yardstick. The
//! K800i and the N95 had no test shots: their tone and colour follow 30 photos by 30 people.

const std = @import("std");
const assert = std.debug.assert;
const jpeg = @import("jpeg.zig");

/// The app stores the value: cameras keep theirs, and new ones go to the end.
pub const Camera = enum(u32) {
    canon_a3400 = 0,
    coolpix_washed_out = 1,
    leica_m9 = 2,
    canon_g9 = 3,
    sony_ericsson_k800i = 4,
    nokia_n95 = 5,
    nikon_l11 = 6,
    canon_ixus_70 = 7,
    fujifilm_f30 = 8,
    sony_w80 = 9,
    nikon_d40 = 10,
    iphone_3gs = 11,
    iphone_4 = 12,
    galaxy_s = 13,
    galaxy_s2 = 14,
};

pub const camera_count: u32 = std.enums.values(Camera).len;

/// The sections of the app's menu.
pub const Kind = enum(u32) { compact = 0, phone = 1, large_sensor = 2 };

/// A sensitivity and a shutter time.
pub const Exposure = struct {
    iso: f32,
    shutter_s: f32,

    /// Exposures with the same product are equally bright.
    pub fn iso_s(exposure: Exposure) f32 {
        assert(exposure.iso > 0);
        assert(exposure.shutter_s > 0);
        return exposure.iso * exposure.shutter_s;
    }
};

fn light(iso: f32, shutter_s: f32) Exposure {
    assert(iso > shutter_s);
    return .{ .iso = iso, .shutter_s = shutter_s };
}

pub const Lens = struct {
    /// Zoom positions from wide to tele. A phone has one.
    stops: []const Stop,
    /// The zoom also rests between its positions, with the aperture of the one before.
    continuous: bool = false,
    /// 35 mm equivalents per millimetre of focal length, by the diagonal.
    crop_factor: f32,
    /// How far a phone without a zoom lens enlarges the middle of the picture.
    digital_zoom_max: f32 = 1,

    pub const Stop = struct { focal_length_mm: f32, aperture: f32 };

    pub fn wide(lens: *const Lens) Stop {
        assert(lens.stops.len > 0);
        return lens.stops[0];
    }

    pub fn tele(lens: *const Lens) Stop {
        assert(lens.stops.len > 0);
        return lens.stops[lens.stops.len - 1];
    }

    /// From one end of the zoom to the other.
    pub fn zoom_ratio(lens: *const Lens) f32 {
        const optical = lens.tele().focal_length_mm / lens.wide().focal_length_mm;
        assert(optical >= 1);
        assert(optical == 1 or lens.digital_zoom_max == 1);
        return optical * lens.digital_zoom_max;
    }
};

fn stop(focal_length_mm: f32, aperture: f32) Lens.Stop {
    assert(aperture >= 1);
    return .{ .focal_length_mm = focal_length_mm, .aperture = aperture };
}

/// What the camera does in more light than the open lens needs.
pub const Daylight = union(enum) {
    /// Only the shutter gets faster.
    shutter,
    /// A grey filter or a second aperture swings in at this shutter time and multiplies the
    /// f-number.
    filter: struct { shutter_s: f32, aperture_ratio: f32 },
    /// From this shutter time on the iris closes too, taking this share of the extra light.
    iris: struct { shutter_s: f32, share: f32, aperture_max: f32 },
};

pub const Flash = struct {
    exposure: Exposure,
    /// Auto flash fires in light that needs more than this with the lens wide open.
    threshold: Exposure,
};

/// What the camera writes beside the picture.
pub const Exif = struct {
    software: ?[:0]const u8 = null,
    version: *const [4]u8 = "0220",
    resolution_dpi: u32 = 72,
    /// 2 is an automatic program, 3 aperture priority. Some makers leave the tag out.
    exposure_program: ?u16 = 2,
    /// 2 is centre-weighted, 5 is a pattern. Some makers leave the tag out.
    metering_mode: ?u16 = 5,
    has_focal_length: bool = true,
    has_focal_length_35mm: bool = false,
    /// The flash tag of a camera without a flash: 0x20 says so.
    flash_absent: u16 = 0x20,
};

pub const Jpeg = struct { tables: jpeg.Tables, subsampling: jpeg.Subsampling };

pub const Movie = struct {
    width: u32 = 640,
    height: u32 = 480,
    frames_per_second: u32 = 30,
    sound_rate_hz: u32,
    /// How much softer than a photo of the same size: the sensor joins or skips rows.
    blur_sigma_px: f32 = 0.5,
    /// What the codec does to 8x8 blocks. Null for H.264 and where it is too fine to see.
    blocks: ?Jpeg = null,
};

/// The date the camera prints into its photos.
pub const Stamp = enum(u32) { none = 0, canon = 1, nikon = 2 };

/// Shift in degrees (positive turns red toward yellow), saturation and value at red, yellow, green,
/// cyan, blue and magenta, interpolated around the hue circle. Shifts stay under half the 60 degree
/// spacing so that neighbouring hues never swap order.
pub const HueMap = [6][3]f32;

/// Pairs are the wide and the tele end of the zoom.
pub const Profile = struct {
    make: [:0]const u8,
    model: [:0]const u8,
    /// The name in the app's menu.
    name: [:0]const u8,
    /// Short label for the app's status bar.
    badge: [:0]const u8,
    /// The `overshoot-cli render --camera` value.
    cli_name: [:0]const u8,
    year: u32,
    kind: Kind,
    native_width: u32,
    native_height: u32,
    lens: Lens,
    daylight: Daylight = .shutter,
    /// How the camera meets falling light with the lens wide open: the shutter slows to the first
    /// step at that step's sensitivity, then the exposure moves from step to step. Darker scenes
    /// than the last step come out dark.
    exposure_steps: []const Exposure,
    /// EXIF rounds the shutter time to the nominal third stops, such as 1/125 s.
    shutter_nominal: bool,
    /// Null for a camera without a flash.
    flash: ?Flash,
    /// Linear mean luminance that the meter aims for.
    meter_target: f32,
    shake_gain: f32,
    /// Radial distortion; k1 > 0 is barrel. Reviews' percentages are about 30 times as large.
    distortion_k1: [2]f32,
    chromatic_aberration: [2]f32,
    /// Lens blur on top of what the iPhone's own picture has.
    blur_sigma_px_center: [2]f32 = .{ 0, 0 },
    blur_sigma_px_corner: f32,
    /// Light falloff per RGB channel: gain is `1 - r2 * r^2 - r4 * r^4`, with r = 1 at the corner.
    /// Unequal channels tint the corners, as the lens colour shading of phones does.
    vignette_r2: [2][3]f32,
    vignette_r4: [2][3]f32 = @splat(@splat(0)),
    flare: f32,
    bloom_strength: f32,
    bloom_threshold: f32,
    bloom_sigma_px: f32,
    /// Purple light that a blown highlight throws a few pixels over its edge.
    fringe_strength: f32 = 0,
    /// CCD smear: multiplies each column's mean overexposure in the viewfinder and in movies.
    smear_strength: f32 = 0,
    /// How much of a light's colour the automatic white balance removes.
    awb_strength: f32,
    /// The cast that stays in any light, as RGB gains.
    white_tint: [3]f32 = .{ 1, 1, 1 },
    /// Hue-specific colour, applied before `saturation`.
    hue_map: HueMap = @splat(.{ 0, 1, 1 }),
    saturation: f32,
    /// Linear level that maps to black.
    tone_black_clip: f32 = 0,
    tone_contrast: f32,
    /// Lifts the mid-tones and leaves black and white in place.
    tone_mid: f32,
    tone_black_lift: f32 = 0,
    /// At ISO 100: how different a neighbour may be and still be averaged.
    nr_luma_threshold: f32,
    nr_chroma_sigma_px: f32,
    /// At the lowest ISO. Noise reduction eats the sharpening up to `sharpen_iso_max`.
    sharpen_amount: f32,
    sharpen_sigma_px: f32,
    sharpen_iso_max: f32,
    /// Standard deviation of the noise left in dark mid-tones, in 8-bit levels at ISO 100.
    noise_luma: f32,
    noise_chroma: f32,
    /// The luma noise grows with the ISO to this power.
    noise_iso_exponent: f32,
    /// How wide the luma grain is.
    noise_grain_px: f32,
    jpeg: Jpeg,
    exif: Exif,
    file_megabytes_average: f32,
    stamp: Stamp = .none,
    /// Null for a camera without movies.
    movie: ?Movie,
};

/// Colour, tone and noise are its near-twin's, the A3300 IS with the same 16 MP CCD.
pub const canon_a3400: Profile = .{
    .make = "Canon",
    .model = "Canon PowerShot A3400 IS",
    .name = "Canon PowerShot A3400 IS",
    .badge = "A3400",
    .cli_name = "a3400",
    .year = 2012,
    .kind = .compact,
    .native_width = 4608,
    .native_height = 3456,
    .lens = .{
        .stops = &.{
            stop(5.0, 2.8),  stop(6.3, 3.2),  stop(8.0, 3.5),  stop(9.4, 4.0),
            stop(12.5, 4.5), stop(14.0, 5.0), stop(16.5, 5.6), stop(20.8, 6.3),
            stop(25.0, 6.9),
        },
        .continuous = true,
        .crop_factor = 5.6,
    },
    .daylight = .{ .filter = .{ .shutter_s = 1.0 / 1250.0, .aperture_ratio = 2.83 } },
    .exposure_steps = &.{
        light(100, 1.0 / 400.0), light(200, 1.0 / 400.0), light(200, 1.0 / 30.0),
        light(400, 1.0 / 30.0),  light(400, 1.0 / 20.0),  light(800, 1.0 / 20.0),
    },
    .shutter_nominal = true,
    .flash = .{
        .exposure = light(400, 1.0 / 60.0),
        .threshold = light(200, 1.0 / 30.0),
    },
    .meter_target = 0.24,
    .shake_gain = 0.6,
    .distortion_k1 = .{ 0.015, -0.002 },
    .chromatic_aberration = .{ 0.0008, 0.0010 },
    .blur_sigma_px_center = .{ 0, 0.5 },
    .blur_sigma_px_corner = 1.4,
    .vignette_r2 = .{ @splat(0.25), @splat(0.18) },
    .flare = 0.010,
    .bloom_strength = 0.08,
    .bloom_threshold = 0.80,
    .bloom_sigma_px = 40,
    .fringe_strength = 0.8,
    .smear_strength = 0.015,
    .awb_strength = 0.95,
    .hue_map = .{
        .{ -1, 1.02, 0.91 },
        .{ -2, 0.94, 0.84 },
        .{ 5, 1.01, 1.13 },
        .{ 9, 0.88, 1.20 },
        .{ -4, 0.95, 1.07 },
        .{ 5, 0.87, 0.98 },
    },
    .saturation = 1.04,
    .tone_contrast = 0.59,
    .tone_mid = 0.22,
    .tone_black_lift = 0.012,
    .nr_luma_threshold = 0.020,
    .nr_chroma_sigma_px = 1.9,
    .sharpen_amount = 2.6,
    .sharpen_sigma_px = 0.97,
    .sharpen_iso_max = 500,
    .noise_luma = 2.3,
    .noise_chroma = 0.6,
    .noise_iso_exponent = 0.3,
    .noise_grain_px = 1.9,
    .jpeg = .{ .tables = jpeg.canon_fine, .subsampling = .half_width },
    .exif = .{
        .version = "0230",
        .resolution_dpi = 180,
        .exposure_program = null,
    },
    .file_megabytes_average = 4.0,
    .movie = .{
        .width = 1280,
        .height = 720,
        .frames_per_second = 25,
        .sound_rate_hz = 12_000,
        .blur_sigma_px = 1.5,
    },
    .stamp = .canon,
};

const coolpix_l11_lens: Lens = .{
    .stops = &.{
        stop(6.2, 2.8),  stop(7.6, 3.1),  stop(9.0, 3.4),  stop(10.7, 3.8),
        stop(12.8, 4.2), stop(15.3, 4.7), stop(18.6, 5.2),
    },
    .crop_factor = 6.05,
};
const coolpix_l11_daylight: Daylight = .{
    .filter = .{ .shutter_s = 1.0 / 500.0, .aperture_ratio = 2 },
};
const coolpix_l11_exposure_steps: []const Exposure = &.{
    light(64, 1.0 / 30.0), light(200, 1.0 / 30.0), light(200, 1.0 / 4.0), light(400, 1.0 / 4.0),
};
const coolpix_l11_flash: Flash = .{
    .exposure = light(100, 1.0 / 60.0),
    .threshold = light(200, 1.0 / 30.0),
};
const coolpix_l11_jpeg: Jpeg = .{
    .tables = jpeg.scaled_tables(14, .down),
    .subsampling = .half_width,
};
const coolpix_l11_exif: Exif = .{
    .software = "COOLPIX L11 V1.0",
    .resolution_dpi = 300,
    .has_focal_length_35mm = true,
};

/// Not a real camera's look: a Coolpix that overexposes everything into haze, with bright milky
/// shadows, glowing highlights and strong colour.
pub const coolpix_washed_out: Profile = .{
    .make = "NIKON",
    .model = "COOLPIX L11",
    .name = "Washed-out Coolpix",
    .badge = "WASHED",
    .cli_name = "washed-out",
    .year = 2007,
    .kind = .compact,
    .native_width = 2816,
    .native_height = 2112,
    .lens = coolpix_l11_lens,
    .daylight = coolpix_l11_daylight,
    .exposure_steps = coolpix_l11_exposure_steps,
    .shutter_nominal = false,
    .flash = coolpix_l11_flash,
    .meter_target = 0.45,
    .shake_gain = 0.4,
    .distortion_k1 = .{ 0.020, -0.004 },
    .chromatic_aberration = .{ 0.0008, 0.0012 },
    .blur_sigma_px_center = .{ 0, 0.4 },
    .blur_sigma_px_corner = 1.3,
    .vignette_r2 = .{ @splat(0.30), @splat(0.18) },
    .vignette_r4 = .{ @splat(0.15), @splat(0) },
    .flare = 0.05,
    .bloom_strength = 0.25,
    .bloom_threshold = 0.70,
    .bloom_sigma_px = 30,
    .smear_strength = 0.05,
    .awb_strength = 0.80,
    .saturation = 1.30,
    .tone_contrast = 0.10,
    .tone_mid = 0,
    .tone_black_lift = 0.08,
    .nr_luma_threshold = 0.010,
    .nr_chroma_sigma_px = 1.5,
    .sharpen_amount = 1.2,
    .sharpen_sigma_px = 1.2,
    .sharpen_iso_max = 800,
    .noise_luma = 2.6,
    .noise_chroma = 1.0,
    .noise_iso_exponent = 0.5,
    .noise_grain_px = 1.8,
    .jpeg = coolpix_l11_jpeg,
    .exif = coolpix_l11_exif,
    .file_megabytes_average = 1.5,
    .movie = .{
        .sound_rate_hz = 8000,
        .blur_sigma_px = 0.7,
        .blocks = .{ .tables = jpeg.scaled_tables(182, .down), .subsampling = .half_width },
    },
};

/// The camera as it was: normal exposure, strong colour with muted yellows, and a lens that bends
/// and darkens its wide corners.
pub const nikon_l11: Profile = .{
    .make = "NIKON",
    .model = "COOLPIX L11",
    .name = "Nikon Coolpix L11",
    .badge = "L11",
    .cli_name = "l11",
    .year = 2007,
    .kind = .compact,
    .native_width = 2816,
    .native_height = 2112,
    .lens = coolpix_l11_lens,
    .daylight = coolpix_l11_daylight,
    .exposure_steps = coolpix_l11_exposure_steps,
    .shutter_nominal = false,
    .flash = coolpix_l11_flash,
    .meter_target = 0.245,
    .shake_gain = 0.4,
    .distortion_k1 = .{ 0.040, -0.004 },
    .chromatic_aberration = .{ 0.0008, 0.0012 },
    .blur_sigma_px_center = .{ 0, 0.4 },
    .blur_sigma_px_corner = 1.4,
    .vignette_r2 = .{ @splat(0.30), @splat(0.18) },
    .vignette_r4 = .{ @splat(0.15), @splat(0) },
    .flare = 0.018,
    .bloom_strength = 0.12,
    .bloom_threshold = 0.78,
    .bloom_sigma_px = 28,
    .fringe_strength = 0.7,
    .smear_strength = 0.05,
    .awb_strength = 0.85,
    .hue_map = .{
        .{ 0, 0.94, 1.01 },
        .{ 2, 0.73, 0.85 },
        .{ -1, 0.77, 1.01 },
        .{ 5, 0.86, 1.14 },
        .{ -1, 0.92, 1.24 },
        .{ 2, 0.77, 1.03 },
    },
    .saturation = 1.28,
    .tone_contrast = 0.58,
    .tone_mid = 0.14,
    .tone_black_lift = 0.012,
    .nr_luma_threshold = 0.012,
    .nr_chroma_sigma_px = 1.5,
    .sharpen_amount = 0.83,
    .sharpen_sigma_px = 1.6,
    .sharpen_iso_max = 400,
    .noise_luma = 1.9,
    .noise_chroma = 1.0,
    .noise_iso_exponent = 0.5,
    .noise_grain_px = 1.9,
    .jpeg = coolpix_l11_jpeg,
    .exif = coolpix_l11_exif,
    .file_megabytes_average = 1.5,
    .movie = .{
        .sound_rate_hz = 8000,
        .blur_sigma_px = 0.7,
        .blocks = .{ .tables = jpeg.scaled_tables(182, .down), .subsampling = .half_width },
    },
    .stamp = .nikon,
};

/// The 18 MP full-frame CCD, rendered at 4608 pixels. The two zoom positions are the 35 mm and
/// 50 mm f/2 primes. Dense slide-like tone, no anti-aliasing filter, and heavy corner falloff with
/// slightly cyan corners at 35 mm, where the thick cover glass absorbs oblique red.
pub const leica_m9: Profile = .{
    .make = "Leica Camera AG",
    .model = "M9 Digital Camera",
    .name = "Leica M9",
    .badge = "M9",
    .cli_name = "m9",
    .year = 2009,
    .kind = .large_sensor,
    .native_width = 4608,
    .native_height = 3072,
    .lens = .{
        .stops = &.{
            stop(35, 2.0), stop(50, 2.0),
        },
        .crop_factor = 1,
    },
    .daylight = .{ .iris = .{ .shutter_s = 1.0 / 250.0, .share = 1, .aperture_max = 8 } },
    .exposure_steps = &.{
        light(160, 1.0 / 60.0), light(800, 1.0 / 60.0), light(800, 1.0 / 8.0),
    },
    .shutter_nominal = false,
    .flash = null,
    .meter_target = 0.15,
    .shake_gain = 0.5,
    .distortion_k1 = .{ 0.004, 0.002 },
    .chromatic_aberration = .{ 0.0003, 0.0003 },
    .blur_sigma_px_corner = 0.6,
    .vignette_r2 = .{ .{ 0.31, 0.30, 0.30 }, @splat(0.40) },
    .vignette_r4 = .{ .{ 0.16, 0.14, 0.14 }, @splat(0.19) },
    .flare = 0.008,
    .bloom_strength = 0.04,
    .bloom_threshold = 0.85,
    .bloom_sigma_px = 24,
    .fringe_strength = 0.7,
    .awb_strength = 0.84,
    .hue_map = .{
        .{ 0, 1.02, 1.08 },
        .{ 2, 1.01, 1.02 },
        .{ 0, 0.95, 1.08 },
        .{ 8, 1.00, 1.13 },
        .{ -4, 1.06, 1.08 },
        .{ -4, 1.01, 0.97 },
    },
    .saturation = 1.01,
    .tone_black_clip = 0.003,
    .tone_contrast = 0.65,
    .tone_mid = 0.31,
    .nr_luma_threshold = 0.004,
    .nr_chroma_sigma_px = 1.2,
    .sharpen_amount = 2.6,
    .sharpen_sigma_px = 1.0,
    .sharpen_iso_max = 3200,
    .noise_luma = 0.75,
    .noise_chroma = 0.5,
    .noise_iso_exponent = 0.5,
    .noise_grain_px = 1.4,
    .jpeg = .{ .tables = jpeg.scaled_tables(6, .nearest), .subsampling = .half_width },
    .exif = .{
        .software = "1.176",
        .exposure_program = 3,
        .metering_mode = 2,
        .has_focal_length_35mm = true,
        .flash_absent = 0,
    },
    .file_megabytes_average = 2.9,
    .movie = null,
};

/// The enthusiasts' compact: SuperFine files, crisp sharpening and little falloff.
pub const canon_g9: Profile = .{
    .make = "Canon",
    .model = "Canon PowerShot G9",
    .name = "Canon PowerShot G9",
    .badge = "G9",
    .cli_name = "g9",
    .year = 2007,
    .kind = .compact,
    .native_width = 4000,
    .native_height = 3000,
    .lens = .{
        .stops = &.{
            stop(7.4, 2.8),  stop(8.2, 2.8),  stop(9.0, 2.8),  stop(9.9, 3.2),
            stop(10.7, 3.2), stop(12.7, 3.2), stop(14.8, 3.2), stop(16.8, 3.5),
            stop(18.9, 3.5), stop(22.0, 3.5), stop(25.0, 4.0), stop(29.2, 4.0),
            stop(36.8, 4.5), stop(44.4, 4.8),
        },
        .crop_factor = 4.73,
    },
    .daylight = .{ .iris = .{ .shutter_s = 1.0 / 60.0, .share = 1, .aperture_max = 4 } },
    .exposure_steps = &.{
        light(80, 1.0 / 60.0), light(200, 1.0 / 60.0), light(200, 1.0 / 8.0),
        light(800, 1.0 / 8.0),
    },
    .shutter_nominal = true,
    .flash = .{
        .exposure = light(200, 1.0 / 60.0),
        .threshold = light(200, 1.0 / 60.0),
    },
    .meter_target = 0.215,
    .shake_gain = 0.35,
    .distortion_k1 = .{ 0.035, -0.004 },
    .chromatic_aberration = .{ 0.0010, 0.0014 },
    .blur_sigma_px_center = .{ 0, 0.4 },
    .blur_sigma_px_corner = 1.2,
    .vignette_r2 = .{ @splat(0.05), @splat(0.03) },
    .flare = 0.012,
    .bloom_strength = 0.12,
    .bloom_threshold = 0.78,
    .bloom_sigma_px = 32,
    .smear_strength = 0.04,
    .awb_strength = 0.93,
    .hue_map = .{
        .{ -1, 1.02, 0.91 },
        .{ 4, 0.93, 0.84 },
        .{ 5, 0.98, 1.03 },
        .{ 18, 0.82, 1.16 },
        .{ -4, 0.98, 1.16 },
        .{ 4, 0.86, 1.01 },
    },
    .saturation = 1.07,
    .tone_black_clip = 0.0015,
    .tone_contrast = 0.63,
    .tone_mid = 0.30,
    .nr_luma_threshold = 0.012,
    .nr_chroma_sigma_px = 1.5,
    .sharpen_amount = 3.2,
    .sharpen_sigma_px = 0.85,
    .sharpen_iso_max = 500,
    .noise_luma = 1.55,
    .noise_chroma = 0.8,
    .noise_iso_exponent = 0.56,
    .noise_grain_px = 2.0,
    .jpeg = .{ .tables = jpeg.canon_superfine, .subsampling = .half_width },
    .exif = .{
        .resolution_dpi = 180,
        .exposure_program = null,
    },
    .file_megabytes_average = 4.9,
    .movie = .{ .sound_rate_hz = 44_100 },
};

/// The phone with a xenon flash: hazy shadows, cyan skies, coarse colour noise and the hardest
/// sharpening of all.
pub const sony_ericsson_k800i: Profile = .{
    .make = "Sony Ericsson",
    .model = "K800i",
    .name = "Sony Ericsson K800i",
    .badge = "K800i",
    .cli_name = "k800i",
    .year = 2006,
    .kind = .phone,
    .native_width = 2048,
    .native_height = 1536,
    .lens = .{
        .stops = &.{stop(4.75, 2.8)},
        .crop_factor = 7.37,
        .digital_zoom_max = 2,
    },
    .exposure_steps = &.{
        light(80, 1.0 / 30.0), light(200, 1.0 / 30.0), light(200, 1.0 / 8.0),
        light(640, 1.0 / 8.0),
    },
    .shutter_nominal = true,
    .flash = .{
        .exposure = light(400, 1.0 / 250.0),
        .threshold = light(200, 1.0 / 20.0),
    },
    .meter_target = 0.215,
    .shake_gain = 0.9,
    .distortion_k1 = .{ 0.006, 0.006 },
    .chromatic_aberration = .{ 0.0012, 0.0012 },
    .blur_sigma_px_center = .{ 0.5, 0.5 },
    .blur_sigma_px_corner = 1.3,
    .vignette_r2 = .{ @splat(0.30), @splat(0.30) },
    .flare = 0.035,
    .bloom_strength = 0.15,
    .bloom_threshold = 0.75,
    .bloom_sigma_px = 24,
    .fringe_strength = 0.7,
    .awb_strength = 0.75,
    .hue_map = .{
        .{ 3, 1.05, 1 },
        .{ 0, 0.95, 1 },
        .{ 8, 0.95, 0.95 },
        .{ -10, 1, 1.05 },
        .{ -8, 0.95, 1.05 },
        .{ 0, 1, 1 },
    },
    .saturation = 1.12,
    .tone_contrast = 0.50,
    .tone_mid = 0.35,
    .tone_black_lift = 0.010,
    .nr_luma_threshold = 0.020,
    .nr_chroma_sigma_px = 1.4,
    .sharpen_amount = 1.23,
    .sharpen_sigma_px = 2.0,
    .sharpen_iso_max = 500,
    .noise_luma = 1.6,
    .noise_chroma = 1.4,
    .noise_iso_exponent = 0.45,
    .noise_grain_px = 2.6,
    .jpeg = .{ .tables = jpeg.scaled_tables(24, .nearest), .subsampling = .quarter },
    .exif = .{
        .software = "R8BF003     prgCXC1250210_GENERIC_W 0.0",
        .exposure_program = null,
        .metering_mode = 2,
        .has_focal_length = false,
    },
    .file_megabytes_average = 0.7,
    .movie = .{
        .width = 176,
        .height = 144,
        .frames_per_second = 10,
        .sound_rate_hz = 8000,
        .blur_sigma_px = 0,
        .blocks = .{ .tables = jpeg.flat_tables(22), .subsampling = .quarter },
    },
};

/// Contrasty and oversharpened, with a pinkish cast and an LED that lights a metre.
pub const nokia_n95: Profile = .{
    .make = "Nokia",
    .model = "N95",
    .name = "Nokia N95",
    .badge = "N95",
    .cli_name = "n95",
    .year = 2007,
    .kind = .phone,
    .native_width = 2592,
    .native_height = 1944,
    .lens = .{
        .stops = &.{stop(5.6, 2.8)},
        .crop_factor = 6.02,
        .digital_zoom_max = 2.5,
    },
    .exposure_steps = &.{
        light(100, 1.0 / 34.0), light(160, 1.0 / 34.0), light(160, 1.0 / 17.0),
        light(800, 1.0 / 17.0),
    },
    .shutter_nominal = false,
    .flash = .{
        .exposure = light(800, 1.0 / 17.0),
        .threshold = light(200, 1.0 / 34.0),
    },
    .meter_target = 0.205,
    .shake_gain = 0.9,
    .distortion_k1 = .{ 0.008, 0.008 },
    .chromatic_aberration = .{ 0.0010, 0.0010 },
    .blur_sigma_px_corner = 1.3,
    .vignette_r2 = .{ @splat(0.28), @splat(0.28) },
    .flare = 0.020,
    .bloom_strength = 0.12,
    .bloom_threshold = 0.78,
    .bloom_sigma_px = 28,
    .awb_strength = 0.80,
    .white_tint = .{ 1.045, 0.980, 0.996 },
    .hue_map = .{
        .{ 0, 1, 1 },
        .{ 0, 1, 1 },
        .{ 4, 0.90, 0.95 },
        .{ 0, 1, 1 },
        .{ 4, 1.05, 1 },
        .{ 0, 1, 1 },
    },
    .saturation = 1.08,
    .tone_black_clip = 0.001,
    .tone_contrast = 0.62,
    .tone_mid = 0.28,
    .nr_luma_threshold = 0.018,
    .nr_chroma_sigma_px = 1.5,
    .sharpen_amount = 1.05,
    .sharpen_sigma_px = 1.7,
    .sharpen_iso_max = 800,
    .noise_luma = 1.9,
    .noise_chroma = 1.5,
    .noise_iso_exponent = 0.4,
    .noise_grain_px = 2.1,
    .jpeg = .{ .tables = jpeg.scaled_tables(30, .nearest), .subsampling = .half_width },
    .exif = .{
        .resolution_dpi = 300,
        .exposure_program = null,
        .metering_mode = null,
    },
    .file_megabytes_average = 0.85,
    .movie = .{
        .sound_rate_hz = 48_000,
        .blocks = .{ .tables = jpeg.flat_tables(10), .subsampling = .quarter },
    },
};

/// The PowerShot SD1000 in America: slightly warm, contrasty and saturated.
pub const canon_ixus_70: Profile = .{
    .make = "Canon",
    .model = "Canon DIGITAL IXUS 70",
    .name = "Canon Digital IXUS 70",
    .badge = "IXUS 70",
    .cli_name = "ixus70",
    .year = 2007,
    .kind = .compact,
    .native_width = 3072,
    .native_height = 2304,
    .lens = .{
        .stops = &.{
            stop(5.8, 2.8),  stop(7.1, 3.2),  stop(8.5, 3.5),  stop(10.1, 3.5),
            stop(12.1, 4.0), stop(14.4, 4.5), stop(17.4, 4.9),
        },
        .crop_factor = 6.03,
    },
    .daylight = .{ .filter = .{ .shutter_s = 1.0 / 500.0, .aperture_ratio = 2.857 } },
    .exposure_steps = &.{
        light(80, 1.0 / 60.0),  light(200, 1.0 / 60.0), light(200, 1.0 / 15.0),
        light(800, 1.0 / 15.0),
    },
    .shutter_nominal = true,
    .flash = .{
        .exposure = light(250, 1.0 / 60.0),
        .threshold = light(200, 1.0 / 60.0),
    },
    .meter_target = 0.212,
    .shake_gain = 0.5,
    .distortion_k1 = .{ 0.016, -0.002 },
    .chromatic_aberration = .{ 0.0008, 0.0004 },
    .blur_sigma_px_center = .{ 0, 0.3 },
    .blur_sigma_px_corner = 1.2,
    .vignette_r2 = .{ @splat(0.12), @splat(0.10) },
    .flare = 0.012,
    .bloom_strength = 0.12,
    .bloom_threshold = 0.78,
    .bloom_sigma_px = 28,
    .fringe_strength = 0.8,
    .smear_strength = 0.04,
    .awb_strength = 0.90,
    .hue_map = .{
        .{ 1, 0.97, 1.06 },
        .{ 0, 0.92, 0.91 },
        .{ 3, 0.93, 0.99 },
        .{ 16, 0.87, 1.13 },
        .{ -6, 1.00, 1.12 },
        .{ 4, 0.79, 1.05 },
    },
    .saturation = 1.09,
    .tone_black_clip = 0.001,
    .tone_contrast = 0.60,
    .tone_mid = 0.32,
    .nr_luma_threshold = 0.012,
    .nr_chroma_sigma_px = 1.5,
    .sharpen_amount = 2.15,
    .sharpen_sigma_px = 0.73,
    .sharpen_iso_max = 300,
    .noise_luma = 1.6,
    .noise_chroma = 0.8,
    .noise_iso_exponent = 0.6,
    .noise_grain_px = 2.1,
    .jpeg = .{ .tables = jpeg.canon_fine, .subsampling = .half_width },
    .exif = .{
        .resolution_dpi = 180,
        .exposure_program = null,
    },
    .file_megabytes_average = 2.7,
    .movie = .{ .sound_rate_hz = 44_100 },
};

/// The standard tables with coarser steps for the average of each block.
const fujifilm_f30_tables: jpeg.Tables = tables: {
    var tables = jpeg.scaled_tables(18.04, .down);
    tables.luma[0] = 4;
    tables.chroma[0] = 4;
    break :tables tables;
};

/// The low-light legend: its ISO climbs before its shutter slows, and stays clean at 1600.
pub const fujifilm_f30: Profile = .{
    .make = "FUJIFILM",
    .model = "FinePix F30    ",
    .name = "Fujifilm FinePix F30",
    .badge = "F30",
    .cli_name = "f30",
    .year = 2006,
    .kind = .compact,
    .native_width = 2848,
    .native_height = 2136,
    .lens = .{
        .stops = &.{
            stop(8.0, 2.8),  stop(8.9, 2.9),  stop(10.4, 3.2), stop(12.2, 3.4),
            stop(14.1, 3.7), stop(16.1, 4.0), stop(18.1, 4.3), stop(20.1, 4.7),
            stop(22.1, 4.9), stop(24.0, 5.0),
        },
        .crop_factor = 4.5,
    },
    .daylight = .{ .iris = .{ .shutter_s = 1.0 / 250.0, .share = 0.6, .aperture_max = 8 } },
    .exposure_steps = &.{
        light(100, 1.0 / 250.0), light(200, 1.0 / 160.0), light(200, 1.0 / 100.0),
        light(400, 1.0 / 80.0),  light(1600, 1.0 / 80.0), light(1600, 1.0 / 8.0),
    },
    .shutter_nominal = false,
    .flash = .{
        .exposure = light(400, 1.0 / 80.0),
        .threshold = light(200, 1.0 / 80.0),
    },
    .meter_target = 0.24,
    .shake_gain = 0.5,
    .distortion_k1 = .{ 0.010, 0 },
    .chromatic_aberration = .{ 0.0009, 0.0006 },
    .blur_sigma_px_corner = 1.6,
    .vignette_r2 = .{ @splat(0.12), @splat(0.10) },
    .flare = 0.010,
    .bloom_strength = 0.10,
    .bloom_threshold = 0.80,
    .bloom_sigma_px = 28,
    .fringe_strength = 0.7,
    .smear_strength = 0.03,
    .awb_strength = 0.83,
    .hue_map = .{
        .{ 1, 0.98, 1.17 },
        .{ -3, 0.85, 0.88 },
        .{ 4, 0.87, 0.98 },
        .{ 7, 0.84, 1.14 },
        .{ 0, 0.87, 1.11 },
        .{ 10, 0.83, 1.08 },
    },
    .saturation = 1.06,
    .tone_black_clip = 0.003,
    .tone_contrast = 0.68,
    .tone_mid = 0.25,
    .nr_luma_threshold = 0.014,
    .nr_chroma_sigma_px = 1.5,
    .sharpen_amount = 2.4,
    .sharpen_sigma_px = 0.70,
    .sharpen_iso_max = 12800,
    .noise_luma = 1.0,
    .noise_chroma = 0.4,
    .noise_iso_exponent = 0.29,
    .noise_grain_px = 2.6,
    .jpeg = .{ .tables = fujifilm_f30_tables, .subsampling = .half_width },
    .exif = .{
        .software = "Digital Camera FinePix F30     Ver1.02",
    },
    .file_megabytes_average = 1.6,
    .movie = .{
        .sound_rate_hz = 16_000,
        .blocks = .{ .tables = jpeg.scaled_tables(70, .down), .subsampling = .half_width },
    },
};

/// Bright, saturated and warm under light bulbs.
pub const sony_w80: Profile = .{
    .make = "SONY",
    .model = "DSC-W80",
    .name = "Sony Cyber-shot W80",
    .badge = "W80",
    .cli_name = "w80",
    .year = 2007,
    .kind = .compact,
    .native_width = 3072,
    .native_height = 2304,
    .lens = .{
        .stops = &.{
            stop(5.8, 2.8),  stop(6.6, 3.2),  stop(7.5, 3.2),  stop(8.7, 3.5),
            stop(10.0, 3.5), stop(11.4, 4.0), stop(13.2, 4.5), stop(15.1, 5.0),
            stop(17.4, 5.2),
        },
        .crop_factor = 6.03,
    },
    .daylight = .{ .filter = .{ .shutter_s = 1.0 / 800.0, .aperture_ratio = 2.857 } },
    .exposure_steps = &.{
        light(125, 1.0 / 40.0), light(400, 1.0 / 40.0), light(400, 1.0 / 8.0),
        light(800, 1.0 / 8.0),
    },
    .shutter_nominal = true,
    .flash = .{
        .exposure = light(400, 1.0 / 40.0),
        .threshold = light(400, 1.0 / 40.0),
    },
    .meter_target = 0.22,
    .shake_gain = 0.35,
    .distortion_k1 = .{ 0.028, -0.006 },
    .chromatic_aberration = .{ 0.0009, 0.0005 },
    .blur_sigma_px_center = .{ 0, 0.3 },
    .blur_sigma_px_corner = 1.1,
    .vignette_r2 = .{ @splat(0.15), @splat(0.10) },
    .flare = 0.012,
    .bloom_strength = 0.12,
    .bloom_threshold = 0.78,
    .bloom_sigma_px = 28,
    .smear_strength = 0.035,
    .awb_strength = 0.60,
    .hue_map = .{
        .{ 2, 0.98, 1.12 },
        .{ -6, 0.86, 0.92 },
        .{ 4, 0.81, 0.96 },
        .{ 15, 0.86, 1.17 },
        .{ -4, 0.94, 1.20 },
        .{ 10, 0.83, 1.03 },
    },
    .saturation = 1.20,
    .tone_black_clip = 0.003,
    .tone_contrast = 0.52,
    .tone_mid = 0.40,
    .nr_luma_threshold = 0.012,
    .nr_chroma_sigma_px = 1.4,
    .sharpen_amount = 1.54,
    .sharpen_sigma_px = 0.89,
    .sharpen_iso_max = 900,
    .noise_luma = 1.5,
    .noise_chroma = 0.9,
    .noise_iso_exponent = 0.23,
    .noise_grain_px = 2.0,
    .jpeg = .{ .tables = jpeg.scaled_tables(12, .nearest), .subsampling = .half_width },
    .exif = .{
        .version = "0221",
    },
    .file_megabytes_average = 2.4,
    .movie = .{
        .sound_rate_hz = 32_000,
        .blocks = .{ .tables = jpeg.flat_tables(12), .subsampling = .quarter },
    },
};

/// The 6 MP reflex with its 18-55 mm kit lens. It keeps the full yellow of light bulbs.
pub const nikon_d40: Profile = .{
    .make = "NIKON CORPORATION",
    .model = "NIKON D40",
    .name = "Nikon D40",
    .badge = "D40",
    .cli_name = "d40",
    .year = 2006,
    .kind = .large_sensor,
    .native_width = 3008,
    .native_height = 2000,
    .lens = .{
        .stops = &.{
            stop(18, 3.5), stop(20, 3.8), stop(24, 4.0), stop(28, 4.2),
            stop(31, 4.5), stop(35, 4.8), stop(40, 5.0), stop(42, 5.3),
            stop(45, 5.6), stop(55, 5.6),
        },
        .continuous = true,
        .crop_factor = 1.5,
    },
    .daylight = .{ .iris = .{ .shutter_s = 1.0 / 60.0, .share = 0.5, .aperture_max = 22 } },
    .exposure_steps = &.{
        light(200, 1.0 / 60.0), light(400, 1.0 / 60.0), light(400, 1.0 / 30.0),
        light(800, 1.0 / 30.0), light(800, 1.0 / 8.0),  light(1600, 1.0 / 8.0),
    },
    .shutter_nominal = true,
    .flash = .{
        .exposure = light(400, 1.0 / 60.0),
        .threshold = light(400, 1.0 / 80.0),
    },
    .meter_target = 0.16,
    .shake_gain = 0.5,
    .distortion_k1 = .{ 0.026, 0.001 },
    .chromatic_aberration = .{ 0.0005, 0.0003 },
    .blur_sigma_px_center = .{ 0, 0.3 },
    .blur_sigma_px_corner = 0.9,
    .vignette_r2 = .{ @splat(0.22), @splat(0.18) },
    .vignette_r4 = .{ @splat(0.15), @splat(0.10) },
    .flare = 0.006,
    .bloom_strength = 0.05,
    .bloom_threshold = 0.85,
    .bloom_sigma_px = 24,
    .fringe_strength = 0.8,
    .awb_strength = 0.15,
    .hue_map = .{
        .{ 0, 1.03, 1.16 },
        .{ -9, 0.81, 0.99 },
        .{ 6, 0.91, 1.07 },
        .{ 5, 1.01, 1.11 },
        .{ -4, 1.02, 1.25 },
        .{ 0, 0.89, 1 },
    },
    .saturation = 1.08,
    .tone_black_clip = 0.003,
    .tone_contrast = 0.49,
    .tone_mid = 0.47,
    .nr_luma_threshold = 0.006,
    .nr_chroma_sigma_px = 0.8,
    .sharpen_amount = 0.96,
    .sharpen_sigma_px = 1.07,
    .sharpen_iso_max = 12800,
    .noise_luma = 1.55,
    .noise_chroma = 0.5,
    .noise_iso_exponent = 0.2,
    .noise_grain_px = 2.1,
    .jpeg = .{ .tables = jpeg.scaled_tables(2.85, .nearest), .subsampling = .half_width },
    .exif = .{
        .software = "Ver.1.10 ",
        .version = "0221",
        .resolution_dpi = 300,
        .exposure_program = 0,
        .has_focal_length_35mm = true,
    },
    .file_megabytes_average = 2.3,
    .movie = null,
};

/// Yellow-green, contrasty, barely sharpened, and grainy in any light.
pub const iphone_3gs: Profile = .{
    .make = "Apple",
    .model = "iPhone 3GS",
    .name = "iPhone 3GS",
    .badge = "3GS",
    .cli_name = "iphone3gs",
    .year = 2009,
    .kind = .phone,
    .native_width = 2048,
    .native_height = 1536,
    .lens = .{
        .stops = &.{stop(3.85, 2.8)},
        .crop_factor = 9.6,
        .digital_zoom_max = 5,
    },
    .exposure_steps = &.{
        light(64, 1.0 / 15.0), light(640, 1.0 / 15.0), light(1000, 1.0 / 10.0),
    },
    .shutter_nominal = false,
    .flash = null,
    .meter_target = 0.22,
    .shake_gain = 0.7,
    .distortion_k1 = .{ 0.006, 0.006 },
    .chromatic_aberration = .{ 0.0010, 0.0010 },
    .blur_sigma_px_corner = 1.2,
    .vignette_r2 = .{ .{ 0.30, 0.30, 0.32 }, .{ 0.30, 0.30, 0.32 } },
    .flare = 0.020,
    .bloom_strength = 0.10,
    .bloom_threshold = 0.80,
    .bloom_sigma_px = 24,
    .fringe_strength = 0.5,
    .awb_strength = 0.80,
    .white_tint = .{ 0.985, 1.022, 0.971 },
    .hue_map = .{
        .{ -1, 1.03, 0.92 },
        .{ -6, 1.08, 1.07 },
        .{ -12, 1.05, 0.95 },
        .{ -10, 1.08, 1.06 },
        .{ -5, 0.91, 0.86 },
        .{ -12, 0.97, 0.97 },
    },
    .saturation = 1.04,
    .tone_contrast = 0.70,
    .tone_mid = -0.30,
    .tone_black_lift = 0.005,
    .nr_luma_threshold = 0.004,
    .nr_chroma_sigma_px = 1.2,
    .sharpen_amount = 1.08,
    .sharpen_sigma_px = 0.56,
    .sharpen_iso_max = 800,
    .noise_luma = 4.2,
    .noise_chroma = 0.8,
    .noise_iso_exponent = 0.22,
    .noise_grain_px = 1.1,
    .jpeg = .{ .tables = jpeg.scaled_tables(10, .down), .subsampling = .quarter },
    .exif = .{
        .software = "4.1",
        .version = "0221",
        .metering_mode = 1,
    },
    .file_megabytes_average = 1.2,
    .movie = .{ .sound_rate_hz = 44_100 },
};

/// Bright, saturated and contrasty, with fine grain that noise reduction leaves alone.
pub const iphone_4: Profile = .{
    .make = "Apple",
    .model = "iPhone 4",
    .name = "iPhone 4",
    .badge = "iPhone 4",
    .cli_name = "iphone4",
    .year = 2010,
    .kind = .phone,
    .native_width = 2592,
    .native_height = 1936,
    .lens = .{
        .stops = &.{stop(3.85, 2.8)},
        .crop_factor = 7.64,
        .digital_zoom_max = 5,
    },
    .exposure_steps = &.{
        light(80, 1.0 / 15.0), light(1000, 1.0 / 15.0),
    },
    .shutter_nominal = false,
    .flash = .{
        .exposure = light(200, 1.0 / 15.0),
        .threshold = light(400, 1.0 / 15.0),
    },
    .meter_target = 0.275,
    .shake_gain = 0.7,
    .distortion_k1 = .{ -0.008, -0.008 },
    .chromatic_aberration = .{ 0.0003, 0.0003 },
    .blur_sigma_px_corner = 1.4,
    .vignette_r2 = .{ .{ 0.26, 0.28, 0.32 }, .{ 0.26, 0.28, 0.32 } },
    .flare = 0.015,
    .bloom_strength = 0.10,
    .bloom_threshold = 0.80,
    .bloom_sigma_px = 28,
    .awb_strength = 0.97,
    .hue_map = .{
        .{ -2, 1.02, 1 },
        .{ 0, 1.04, 1.10 },
        .{ -15, 0.98, 1.07 },
        .{ -4, 0.92, 1.08 },
        .{ 3, 0.96, 0.95 },
        .{ -10, 1.02, 0.95 },
    },
    .saturation = 1.10,
    .tone_contrast = 0.60,
    .tone_mid = -0.30,
    .nr_luma_threshold = 0.003,
    .nr_chroma_sigma_px = 1.2,
    .sharpen_amount = 1.31,
    .sharpen_sigma_px = 0.80,
    .sharpen_iso_max = 2000,
    .noise_luma = 3.5,
    .noise_chroma = 0.5,
    .noise_iso_exponent = 0.23,
    .noise_grain_px = 1.3,
    .jpeg = .{ .tables = jpeg.scaled_tables(10, .down), .subsampling = .quarter },
    .exif = .{
        .software = "4.3.3",
        .version = "0221",
    },
    .file_megabytes_average = 1.9,
    .movie = .{ .width = 1280, .height = 720, .sound_rate_hz = 44_100 },
};

/// Cool colour, and noise reduction that smears fine detail.
pub const galaxy_s: Profile = .{
    .make = "SAMSUNG            ",
    .model = "GT-I9000",
    .name = "Samsung Galaxy S",
    .badge = "Galaxy S",
    .cli_name = "galaxys",
    .year = 2010,
    .kind = .phone,
    .native_width = 2560,
    .native_height = 1920,
    .lens = .{
        .stops = &.{stop(3.79, 2.64)},
        .crop_factor = 9.66,
        .digital_zoom_max = 4,
    },
    .exposure_steps = &.{
        light(50, 1.0 / 32.0), light(100, 1.0 / 32.0), light(100, 1.0 / 16.0),
        light(400, 1.0 / 8.0),
    },
    .shutter_nominal = false,
    .flash = null,
    .meter_target = 0.225,
    .shake_gain = 0.7,
    .distortion_k1 = .{ 0.006, 0.006 },
    .chromatic_aberration = .{ 0.0008, 0.0008 },
    .blur_sigma_px_corner = 1.3,
    .vignette_r2 = .{ .{ 0.30, 0.28, 0.30 }, .{ 0.30, 0.28, 0.30 } },
    .flare = 0.020,
    .bloom_strength = 0.10,
    .bloom_threshold = 0.80,
    .bloom_sigma_px = 28,
    .awb_strength = 0.80,
    .white_tint = .{ 0.974, 0.996, 1.036 },
    .hue_map = .{
        .{ 0, 1, 1.02 },
        .{ -6, 0.96, 1.02 },
        .{ -10, 1.09, 1.02 },
        .{ -8, 0.86, 1 },
        .{ -4, 1.14, 1.05 },
        .{ -9, 0.92, 1.02 },
    },
    .saturation = 1.02,
    .tone_contrast = 0.60,
    .tone_mid = 0.08,
    .tone_black_lift = 0.005,
    .nr_luma_threshold = 0.020,
    .nr_chroma_sigma_px = 1.6,
    .sharpen_amount = 2.4,
    .sharpen_sigma_px = 0.82,
    .sharpen_iso_max = 250,
    .noise_luma = 1.7,
    .noise_chroma = 0.8,
    .noise_iso_exponent = 0.25,
    .noise_grain_px = 2.6,
    .jpeg = .{ .tables = jpeg.scaled_tables(12, .down), .subsampling = .half_width },
    .exif = .{
        .software = "fw 49.11 prm 09.09 ",
        .metering_mode = 2,
        .flash_absent = 0x10,
    },
    .file_megabytes_average = 1.5,
    .movie = .{ .width = 1280, .height = 720, .sound_rate_hz = 8000 },
};

/// Contrasty and clean, with a magenta middle, green corners and brown light bulbs.
pub const galaxy_s2: Profile = .{
    .make = "SAMSUNG",
    .model = "GT-I9100",
    .name = "Samsung Galaxy S II",
    .badge = "S II",
    .cli_name = "galaxys2",
    .year = 2011,
    .kind = .phone,
    .native_width = 3264,
    .native_height = 2448,
    .lens = .{
        .stops = &.{stop(4.03, 2.65)},
        .crop_factor = 7.57,
        .digital_zoom_max = 4,
    },
    .exposure_steps = &.{
        light(40, 1.0 / 50.0),  light(64, 1.0 / 40.0),  light(160, 1.0 / 33.0),
        light(800, 1.0 / 33.0), light(800, 1.0 / 17.0),
    },
    .shutter_nominal = false,
    .flash = .{
        .exposure = light(200, 1.0 / 20.0),
        .threshold = light(160, 1.0 / 33.0),
    },
    .meter_target = 0.235,
    .shake_gain = 0.7,
    .distortion_k1 = .{ 0.006, 0.006 },
    .chromatic_aberration = .{ 0.0002, 0.0002 },
    .blur_sigma_px_corner = 1.0,
    .vignette_r2 = .{ .{ 0.32, 0.27, 0.32 }, .{ 0.32, 0.27, 0.32 } },
    .flare = 0.015,
    .bloom_strength = 0.08,
    .bloom_threshold = 0.82,
    .bloom_sigma_px = 28,
    .awb_strength = 0.88,
    .white_tint = .{ 1.034, 0.997, 0.973 },
    .hue_map = .{
        .{ 1, 0.97, 1.01 },
        .{ 2, 1.00, 0.92 },
        .{ -9, 0.97, 0.97 },
        .{ 4, 0.94, 1.13 },
        .{ 0, 0.93, 1.08 },
        .{ -11, 0.85, 0.98 },
    },
    .saturation = 0.97,
    .tone_contrast = 0.77,
    .tone_mid = 0.15,
    .tone_black_lift = 0.009,
    .nr_luma_threshold = 0.012,
    .nr_chroma_sigma_px = 1.5,
    .sharpen_amount = 2.56,
    .sharpen_sigma_px = 0.79,
    .sharpen_iso_max = 450,
    .noise_luma = 1.7,
    .noise_chroma = 0.4,
    .noise_iso_exponent = 0.28,
    .noise_grain_px = 2.2,
    .jpeg = .{ .tables = jpeg.scaled_tables(6, .nearest), .subsampling = .half_width },
    .exif = .{
        .software = "I9100XWLSD",
        .exposure_program = 3,
        .metering_mode = 2,
    },
    .file_megabytes_average = 3.3,
    .movie = .{ .width = 1280, .height = 720, .sound_rate_hz = 44_100 },
};

/// Every profile, by camera.
pub const all: std.EnumArray(Camera, Profile) = .init(.{
    .canon_a3400 = canon_a3400,
    .coolpix_washed_out = coolpix_washed_out,
    .leica_m9 = leica_m9,
    .canon_g9 = canon_g9,
    .sony_ericsson_k800i = sony_ericsson_k800i,
    .nokia_n95 = nokia_n95,
    .nikon_l11 = nikon_l11,
    .canon_ixus_70 = canon_ixus_70,
    .fujifilm_f30 = fujifilm_f30,
    .sony_w80 = sony_w80,
    .nikon_d40 = nikon_d40,
    .iphone_3gs = iphone_3gs,
    .iphone_4 = iphone_4,
    .galaxy_s = galaxy_s,
    .galaxy_s2 = galaxy_s2,
});

comptime {
    @setEvalBranchQuota(10_000);
    for (all.values) |profile| {
        // The tone curve stays monotonic only while both terms are below 1.
        assert(@abs(profile.tone_contrast) < 1);
        assert(@abs(profile.tone_mid) < 1);
        assert(profile.tone_black_clip >= 0);
        assert(profile.tone_black_clip < 0.1);
        assert(profile.awb_strength >= 0);
        assert(profile.awb_strength <= 1);
        assert(profile.native_width > profile.native_height);
        // Bloom runs at 1/8 scale, where the blur radius is capped at 32 taps.
        assert(profile.bloom_sigma_px * 3 / 8 <= 32);
        assert(profile.sharpen_iso_max > profile.exposure_steps[0].iso);
        if (profile.movie) |movie| {
            // Codecs work in squares of 16 pixels.
            assert(movie.width % 16 == 0);
            assert(movie.height % 16 == 0);
        }
        for (profile.vignette_r2, profile.vignette_r4) |r2, r4| {
            for (r2, r4) |r2_c, r4_c| {
                assert(r2_c >= 0);
                // The corner keeps a positive gain.
                assert(r2_c + r4_c < 1);
            }
        }
        for (profile.hue_map) |row| {
            assert(@abs(row[0]) < 30);
            assert(row[1] > 0);
            assert(row[2] > 0);
        }
        assert_program_valid(&profile);
    }
}

fn assert_program_valid(profile: *const Profile) void {
    const lens = profile.lens;
    assert(lens.zoom_ratio() > 1);
    assert(lens.crop_factor >= 1);
    for (lens.stops[1..], lens.stops[0 .. lens.stops.len - 1]) |next, previous| {
        assert(next.focal_length_mm > previous.focal_length_mm);
        assert(next.aperture >= previous.aperture);
    }
    const steps = profile.exposure_steps;
    for (steps[1..], steps[0 .. steps.len - 1]) |step, previous| {
        assert(step.iso_s() > previous.iso_s());
    }
    switch (profile.daylight) {
        .shutter => {},
        .filter => |filter| {
            assert(filter.aperture_ratio > 1);
            assert(filter.shutter_s < steps[0].shutter_s);
        },
        .iris => |iris| {
            assert(iris.share > 0);
            assert(iris.share <= 1);
            assert(iris.shutter_s <= steps[0].shutter_s);
        },
    }
}

pub fn profile_for(camera: Camera) *const Profile {
    assert(@backingInt(camera) < camera_count);
    const profile = all.getPtrConst(camera);
    assert(profile.native_width > 0);
    return profile;
}
