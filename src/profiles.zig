//! Camera facts and look parameters. Spatial values are pixels at the native resolution; the
//! pipeline multiplies them by `output_width / native_width`.

const std = @import("std");
const assert = std.debug.assert;
const jpeg = @import("jpeg.zig");

pub const Camera = enum(u32) {
    canon_a3400 = 0,
    nikon_l11 = 1,
    leica_m9 = 2,
    canon_g9 = 3,
    camera_phone = 4,
};

pub const camera_count: u32 = std.enums.values(Camera).len;

fn stop(focal_length_mm: f32, aperture: f32) Lens.Stop {
    assert(aperture >= 1);
    return .{ .focal_length_mm = focal_length_mm, .aperture = aperture };
}

fn light(iso: f32, shutter_s: f32) Exposure {
    assert(iso > shutter_s);
    return .{ .iso = iso, .shutter_s = shutter_s };
}

/// Adjustments at the six primary and secondary hues, interpolated linearly around the hue circle.
pub const HueMap = [6]HueAdjust;

pub const HueAdjust = struct {
    /// Degrees; positive turns red toward yellow. Stays under half the 60 degree spacing so
    /// neighbouring hues never swap order.
    shift_degrees: f32 = 0,
    saturation: f32 = 1,
    value: f32 = 1,
};

pub const hue_red: u32 = 0;
pub const hue_yellow: u32 = 1;
pub const hue_green: u32 = 2;
pub const hue_cyan: u32 = 3;
pub const hue_blue: u32 = 4;
pub const hue_magenta: u32 = 5;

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
    version: *const [4]u8,
    resolution_dpi: u32,
    /// 2 is an automatic program, 3 aperture priority. Some makers leave the tag out.
    exposure_program: ?u16,
    /// 2 is centre-weighted, 5 is a pattern. Some makers leave the tag out.
    metering_mode: ?u16,
    has_focal_length: bool = true,
    has_focal_length_35mm: bool = false,
    /// The flash tag of a camera without a flash: 0x20 says so.
    flash_absent: u16 = 0x20,
};

pub const Jpeg = struct { tables: jpeg.Tables, subsampling: jpeg.Subsampling };

pub const Profile = struct {
    make: [:0]const u8,
    model: [:0]const u8,
    /// The name in the app's menu.
    name: [:0]const u8,
    /// Short label for the app's status bar; the make alone does not tell the two Canons apart.
    badge: [:0]const u8,
    /// The `overshoot-cli render --camera` value.
    cli_name: [:0]const u8,
    native_width: u32,
    native_height: u32,
    lens: Lens,
    daylight: Daylight,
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
    /// Radial distortion; k1 > 0 is barrel.
    distortion_k1_wide: f32,
    distortion_k1_tele: f32,
    chromatic_aberration_wide: f32,
    chromatic_aberration_tele: f32,
    blur_sigma_px_center: f32,
    blur_sigma_px_corner: f32,
    blur_sigma_px_tele_add: f32,
    flare: f32,
    bloom_strength: f32,
    bloom_threshold: f32,
    bloom_sigma_px: f32,
    /// Light falloff per RGB channel at each end of the zoom: gain is `1 - r2 * r^2 - r4 * r^4`,
    /// with r = 1 at the corner. Unequal channels tint the corners, as residual lens colour shading
    /// does.
    vignette_r2_wide: [3]f32,
    vignette_r2_tele: [3]f32,
    vignette_r4_wide: [3]f32,
    vignette_r4_tele: [3]f32,
    /// CCD smear: multiplies each column's mean overexposure. RAW highlights reach up to 16x the
    /// clip level after gain, so even small values draw a visible streak through bright lights.
    smear_strength: f32,
    awb_strength: f32,
    saturation: f32,
    /// Hue-specific colour, applied before `saturation`.
    hue_map: HueMap,
    tone_contrast: f32,
    /// Lifts the mid-tones and leaves black and white in place.
    tone_mid: f32,
    tone_black_lift: f32,
    /// Linear level that maps to black.
    tone_black_clip: f32,
    /// Noise reduction parameters at ISO 100.
    nr_luma_threshold: f32,
    nr_chroma_sigma_px: f32,
    sharpen_amount: f32,
    sharpen_sigma_px: f32,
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
    has_date_stamp: bool,
};

pub const canon_a3400: Profile = .{
    .make = "Canon",
    .model = "Canon PowerShot A3400 IS",
    .name = "Canon PowerShot A3400 IS",
    .badge = "A3400",
    .cli_name = "canon",
    .native_width = 4608,
    .native_height = 3456,
    .lens = .{
        .stops = &.{
            stop(5.0, 2.8),  stop(6.3, 3.2),
            stop(8.0, 3.5),  stop(9.4, 4.0),
            stop(12.5, 4.5), stop(14.0, 5.0),
            stop(16.5, 5.6), stop(20.8, 6.3),
            stop(25.0, 6.9),
        },
        .continuous = true,
        .crop_factor = 5.6,
    },
    .daylight = .{ .filter = .{ .shutter_s = 1.0 / 1250.0, .aperture_ratio = 2.83 } },
    .exposure_steps = &.{
        light(100, 1.0 / 400.0), light(200, 1.0 / 400.0),
        light(200, 1.0 / 30.0),  light(400, 1.0 / 30.0),
        light(400, 1.0 / 20.0),  light(800, 1.0 / 20.0),
    },
    .shutter_nominal = true,
    .flash = .{
        .exposure = light(400, 1.0 / 60.0),
        .threshold = light(200, 1.0 / 30.0),
    },
    .meter_target = 0.20,
    .shake_gain = 0.6,
    .distortion_k1_wide = 0.030,
    .distortion_k1_tele = -0.005,
    .chromatic_aberration_wide = 0.0006,
    .chromatic_aberration_tele = 0.0012,
    .blur_sigma_px_center = 1.0,
    .blur_sigma_px_corner = 2.0,
    .blur_sigma_px_tele_add = 0.8,
    .flare = 0.01,
    .bloom_strength = 0.08,
    .bloom_threshold = 0.8,
    .bloom_sigma_px = 40,
    .vignette_r2_wide = .{ 0.25, 0.25, 0.25 },
    .vignette_r2_tele = .{ 0.18, 0.18, 0.18 },
    .vignette_r4_wide = .{ 0, 0, 0 },
    .vignette_r4_tele = .{ 0, 0, 0 },
    .smear_strength = 0.015,
    .awb_strength = 0.75,
    .saturation = 1.05,
    .hue_map = @splat(.{}),
    .tone_contrast = 0.8,
    .tone_mid = 0,
    .tone_black_lift = 0.01,
    .tone_black_clip = 0.008,
    .nr_luma_threshold = 0.020,
    .nr_chroma_sigma_px = 1.5,
    .sharpen_amount = 1.2,
    .sharpen_sigma_px = 1.2,
    .noise_luma = 1.6,
    .noise_chroma = 0.8,
    .noise_iso_exponent = 0.5,
    .noise_grain_px = 2.2,
    .jpeg = .{ .tables = jpeg.canon_fine, .subsampling = .half_width },
    .exif = .{
        .version = "0230",
        .resolution_dpi = 180,
        .exposure_program = null,
        .metering_mode = 5,
    },
    .file_megabytes_average = 4.5,
    .has_date_stamp = true,
};

const coolpix_l11_lens: Lens = .{
    .stops = &.{
        stop(6.2, 2.8),  stop(7.6, 3.1),
        stop(9.0, 3.4),  stop(10.7, 3.8),
        stop(12.8, 4.2), stop(15.3, 4.7),
        stop(18.6, 5.2),
    },
    .crop_factor = 6.05,
};
const coolpix_l11_daylight: Daylight = .{
    .filter = .{ .shutter_s = 1.0 / 500.0, .aperture_ratio = 2 },
};
const coolpix_l11_exposure_steps: []const Exposure = &.{
    light(64, 1.0 / 30.0), light(200, 1.0 / 30.0),
    light(200, 1.0 / 4.0), light(400, 1.0 / 4.0),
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
    .version = "0220",
    .resolution_dpi = 300,
    .exposure_program = 2,
    .metering_mode = 5,
    .has_focal_length_35mm = true,
};

pub const nikon_l11: Profile = .{
    .make = "NIKON",
    .model = "COOLPIX L11",
    .name = "Nikon Coolpix L11",
    .badge = "L11",
    .cli_name = "nikon",
    .native_width = 2816,
    .native_height = 2112,
    .lens = coolpix_l11_lens,
    .daylight = coolpix_l11_daylight,
    .exposure_steps = coolpix_l11_exposure_steps,
    .shutter_nominal = false,
    .flash = coolpix_l11_flash,
    .meter_target = 0.45,
    .shake_gain = 0.4,
    .distortion_k1_wide = 0.020,
    .distortion_k1_tele = -0.004,
    .chromatic_aberration_wide = 0.0008,
    .chromatic_aberration_tele = 0.0012,
    .blur_sigma_px_center = 0.7,
    .blur_sigma_px_corner = 1.5,
    .blur_sigma_px_tele_add = 0.5,
    .flare = 0.05,
    .bloom_strength = 0.25,
    .bloom_threshold = 0.7,
    .bloom_sigma_px = 30,
    .vignette_r2_wide = .{ 0.30, 0.30, 0.30 },
    .vignette_r2_tele = .{ 0.18, 0.18, 0.18 },
    .vignette_r4_wide = .{ 0.15, 0.15, 0.15 },
    .vignette_r4_tele = .{ 0, 0, 0 },
    .smear_strength = 0.05,
    .awb_strength = 0.8,
    .saturation = 1.30,
    .hue_map = @splat(.{}),
    .tone_contrast = 0.10,
    .tone_mid = 0,
    .tone_black_lift = 0.08,
    .tone_black_clip = 0,
    .nr_luma_threshold = 0.010,
    .nr_chroma_sigma_px = 1.0,
    .sharpen_amount = 0.9,
    .sharpen_sigma_px = 1.0,
    .noise_luma = 1.7,
    .noise_chroma = 0.9,
    .noise_iso_exponent = 0.5,
    .noise_grain_px = 2,
    .jpeg = coolpix_l11_jpeg,
    .exif = coolpix_l11_exif,
    .file_megabytes_average = 1.6,
    .has_date_stamp = false,
};

/// The 18 MP full-frame CCD, rendered as a 4:3 crop of its 3:2 frame. The two ends of the zoom
/// stand for the 35 mm and 50 mm f/2 primes. Dense slide-like tone, near-daylight white balance,
/// no anti-aliasing filter, heavy corner falloff (about 1 stop at 35 mm, 1.5 at 50 mm) with
/// slightly cyan corners at 35 mm (the thick cover glass absorbs oblique red), and the JPEG's
/// hue twists: red toward orange, yellow toward green and cyan toward blue.
pub const leica_m9: Profile = .{
    .make = "Leica Camera AG",
    .model = "M9 Digital Camera",
    .name = "Leica M9",
    .badge = "M9",
    .cli_name = "leica",
    .native_width = 4608,
    .native_height = 3456,
    .lens = .{
        .stops = &.{
            stop(35, 2.0), stop(50, 2.0),
        },
        .crop_factor = 1,
    },
    // The aperture ring belongs to the photographer: stopped down to f/8 in the sun.
    .daylight = .{ .iris = .{ .shutter_s = 1.0 / 250.0, .share = 1, .aperture_max = 8 } },
    .exposure_steps = &.{
        light(160, 1.0 / 60.0), light(800, 1.0 / 60.0),
        light(800, 1.0 / 8.0),
    },
    .shutter_nominal = false,
    .flash = null,
    .meter_target = 0.19,
    .shake_gain = 0.5,
    .distortion_k1_wide = 0.004,
    .distortion_k1_tele = 0.002,
    .chromatic_aberration_wide = 0.0003,
    .chromatic_aberration_tele = 0.0003,
    .blur_sigma_px_center = 0.45,
    .blur_sigma_px_corner = 0.7,
    .blur_sigma_px_tele_add = 0,
    .flare = 0.008,
    .bloom_strength = 0.04,
    .bloom_threshold = 0.85,
    .bloom_sigma_px = 24,
    .vignette_r2_wide = .{ 0.31, 0.30, 0.30 },
    .vignette_r2_tele = .{ 0.40, 0.40, 0.40 },
    .vignette_r4_wide = .{ 0.16, 0.14, 0.14 },
    .vignette_r4_tele = .{ 0.19, 0.19, 0.19 },
    .smear_strength = 0,
    .awb_strength = 0.30,
    .saturation = 1.05,
    .hue_map = hue_map: {
        var map: HueMap = @splat(.{});
        map[hue_red] = .{ .shift_degrees = 5, .saturation = 1.08 };
        map[hue_yellow] = .{ .shift_degrees = 4 };
        map[hue_cyan] = .{ .shift_degrees = 3, .saturation = 1.05 };
        break :hue_map map;
    },
    .tone_contrast = 0.70,
    .tone_mid = 0,
    .tone_black_lift = 0,
    .tone_black_clip = 0.008,
    .nr_luma_threshold = 0.006,
    .nr_chroma_sigma_px = 0.8,
    .sharpen_amount = 0.5,
    .sharpen_sigma_px = 0.8,
    .noise_luma = 0.75,
    .noise_chroma = 0.35,
    .noise_iso_exponent = 0.5,
    .noise_grain_px = 1.6,
    .jpeg = .{ .tables = jpeg.scaled_tables(6, .nearest), .subsampling = .half_width },
    .exif = .{
        .software = "1.176",
        .version = "0220",
        .resolution_dpi = 72,
        .exposure_program = 3,
        .metering_mode = 2,
        .has_focal_length_35mm = true,
        .flash_absent = 0,
    },
    .file_megabytes_average = 5.0,
    .has_date_stamp = false,
};

/// The 2007 1/1.7-inch 12 MP CCD compact: warm colour with stronger reds and blues, red toward
/// orange, yellow toward green, cyan toward blue and blue toward purple, almost no vignetting,
/// hard highlight clip with bloom and smear, crunchy chroma noise and firm sharpening.
pub const canon_g9: Profile = .{
    .make = "Canon",
    .model = "Canon PowerShot G9",
    .name = "Canon PowerShot G9",
    .badge = "G9",
    .cli_name = "g9",
    .native_width = 4000,
    .native_height = 3000,
    .lens = .{
        .stops = &.{
            stop(7.4, 2.8),  stop(8.2, 2.8),
            stop(9.0, 2.8),  stop(9.9, 3.2),
            stop(10.7, 3.2), stop(12.7, 3.2),
            stop(14.8, 3.2), stop(16.8, 3.5),
            stop(18.9, 3.5), stop(22.0, 3.5),
            stop(25.0, 4.0), stop(29.2, 4.0),
            stop(36.8, 4.5), stop(44.4, 4.8),
        },
        .crop_factor = 4.73,
    },
    .daylight = .{ .iris = .{ .shutter_s = 1.0 / 60.0, .share = 1, .aperture_max = 4 } },
    .exposure_steps = &.{
        light(80, 1.0 / 60.0), light(200, 1.0 / 60.0),
        light(200, 1.0 / 8.0), light(800, 1.0 / 8.0),
    },
    .shutter_nominal = true,
    .flash = .{
        .exposure = light(200, 1.0 / 60.0),
        .threshold = light(200, 1.0 / 60.0),
    },
    .meter_target = 0.22,
    .shake_gain = 0.35,
    .distortion_k1_wide = 0.035,
    .distortion_k1_tele = -0.004,
    .chromatic_aberration_wide = 0.0010,
    .chromatic_aberration_tele = 0.0014,
    .blur_sigma_px_center = 0.8,
    .blur_sigma_px_corner = 1.6,
    .blur_sigma_px_tele_add = 0.6,
    .flare = 0.02,
    .bloom_strength = 0.15,
    .bloom_threshold = 0.75,
    .bloom_sigma_px = 36,
    .vignette_r2_wide = .{ 0.05, 0.05, 0.05 },
    .vignette_r2_tele = .{ 0.03, 0.03, 0.03 },
    .vignette_r4_wide = .{ 0, 0, 0 },
    .vignette_r4_tele = .{ 0, 0, 0 },
    .smear_strength = 0.04,
    .awb_strength = 0.70,
    .saturation = 0.88,
    .hue_map = hue_map: {
        var map: HueMap = @splat(.{});
        map[hue_red] = .{ .shift_degrees = 4, .saturation = 1.05 };
        map[hue_yellow] = .{ .shift_degrees = 4 };
        map[hue_cyan] = .{ .shift_degrees = 3 };
        map[hue_blue] = .{ .shift_degrees = 4, .saturation = 1.05 };
        break :hue_map map;
    },
    .tone_contrast = 0.60,
    .tone_mid = 0,
    .tone_black_lift = 0.005,
    .tone_black_clip = 0.006,
    .nr_luma_threshold = 0.015,
    .nr_chroma_sigma_px = 1.0,
    .sharpen_amount = 1.4,
    .sharpen_sigma_px = 1.1,
    .noise_luma = 1.55,
    .noise_chroma = 0.8,
    .noise_iso_exponent = 0.56,
    .noise_grain_px = 2.2,
    .jpeg = .{ .tables = jpeg.canon_superfine, .subsampling = .half_width },
    .exif = .{
        .version = "0220",
        .resolution_dpi = 180,
        .exposure_program = null,
        .metering_mode = 5,
    },
    .file_megabytes_average = 3.5,
    .has_date_stamp = false,
};

/// A generic 2010 5 MP phone camera: fixed lens with 4x digital zoom, overexposed with clipped,
/// blooming highlights, milky shadows, a pinkish centre and greener corners from residual lens
/// shading, smeary noise reduction and coarse oversharpening.
pub const camera_phone: Profile = .{
    .make = "Generic",
    .model = "Camera Phone",
    .name = "Early camera phone",
    .badge = "PHONE",
    .cli_name = "phone",
    .native_width = 2592,
    .native_height = 1944,
    .lens = .{
        .stops = &.{stop(3.85, 2.8)},
        .crop_factor = 7.8,
        .digital_zoom_max = 4,
    },
    .daylight = .shutter,
    .exposure_steps = &.{
        light(64, 1.0 / 15.0), light(800, 1.0 / 15.0),
    },
    .shutter_nominal = false,
    .flash = .{
        .exposure = light(400, 1.0 / 15.0),
        .threshold = light(250, 1.0 / 15.0),
    },
    .meter_target = 0.30,
    .shake_gain = 0.9,
    .distortion_k1_wide = 0.015,
    .distortion_k1_tele = 0.001,
    .chromatic_aberration_wide = 0.0020,
    .chromatic_aberration_tele = 0.0008,
    .blur_sigma_px_center = 1.2,
    .blur_sigma_px_corner = 2.6,
    .blur_sigma_px_tele_add = 1.5,
    .flare = 0.06,
    .bloom_strength = 0.35,
    .bloom_threshold = 0.60,
    .bloom_sigma_px = 60,
    .vignette_r2_wide = .{ 0.32, 0.30, 0.32 },
    .vignette_r2_tele = .{ 0.020, 0.019, 0.020 },
    .vignette_r4_wide = .{ 0.01, 0, 0.01 },
    .vignette_r4_tele = .{ 0, 0, 0 },
    .smear_strength = 0,
    .awb_strength = 0.55,
    .saturation = 1.22,
    .hue_map = @splat(.{}),
    .tone_contrast = 0.30,
    .tone_mid = 0,
    .tone_black_lift = 0.06,
    .tone_black_clip = 0,
    .nr_luma_threshold = 0.035,
    .nr_chroma_sigma_px = 2.0,
    .sharpen_amount = 1.8,
    .sharpen_sigma_px = 2.0,
    .noise_luma = 2,
    .noise_chroma = 0.8,
    .noise_iso_exponent = 0.5,
    .noise_grain_px = 2.2,
    .jpeg = .{ .tables = jpeg.scaled_tables(24, .nearest), .subsampling = .quarter },
    .exif = .{
        .version = "0220",
        .resolution_dpi = 72,
        .exposure_program = 2,
        .metering_mode = 2,
    },
    .file_megabytes_average = 1.2,
    .has_date_stamp = false,
};

/// Every profile, by camera.
pub const all: std.EnumArray(Camera, Profile) = .init(.{
    .canon_a3400 = canon_a3400,
    .nikon_l11 = nikon_l11,
    .leica_m9 = leica_m9,
    .canon_g9 = canon_g9,
    .camera_phone = camera_phone,
});

comptime {
    for (all.values) |profile| {
        // The tone curve stays monotonic only while the contrast term is below 1.
        assert(@abs(profile.tone_contrast) < 1);
        assert(@abs(profile.tone_mid) < 1);
        assert(profile.awb_strength >= 0);
        assert(profile.awb_strength <= 1);
        assert(profile.native_width > profile.native_height);
        assert_program_valid(&profile);
        // Bloom runs at 1/8 scale, where the blur radius is capped at 32 taps.
        assert(profile.bloom_sigma_px * 3 / 8 <= 32);
        assert(profile.blur_sigma_px_corner > profile.blur_sigma_px_center);
        assert(profile.tone_black_clip >= 0);
        assert(profile.tone_black_clip < 0.1);
        for (
            profile.vignette_r2_wide,
            profile.vignette_r2_tele,
            profile.vignette_r4_wide,
            profile.vignette_r4_tele,
        ) |r2_wide, r2_tele, r4_wide, r4_tele| {
            assert(r2_wide >= 0);
            assert(r2_tele >= 0);
            // The corner keeps a positive gain across the zoom.
            assert(r2_wide + r4_wide < 1);
            assert(r2_tele + r4_tele < 1);
        }
        for (profile.hue_map) |adjust| {
            assert(@abs(adjust.shift_degrees) < 30);
            assert(adjust.saturation > 0);
            assert(adjust.value > 0);
        }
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
