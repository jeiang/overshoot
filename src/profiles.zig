//! Camera facts and look parameters. Spatial values are pixels at the native resolution; the
//! pipeline multiplies them by `output_width / native_width`.

const std = @import("std");
const assert = std.debug.assert;

pub const Camera = enum(u32) {
    canon_a3400 = 0,
    nikon_l11 = 1,
    leica_m9 = 2,
    canon_g9 = 3,
    camera_phone = 4,
};

pub const camera_count: u32 = std.enums.values(Camera).len;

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
    focal_length_mm_wide: f32,
    focal_length_mm_tele: f32,
    focal_length_35mm_wide: f32,
    focal_length_35mm_tele: f32,
    aperture_wide: f32,
    aperture_tele: f32,
    iso_min: f32,
    iso_auto_max: f32,
    shutter_s_handheld: f32,
    shutter_s_slowest: f32,
    flash_shutter_s: f32,
    flash_iso: f32,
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
    /// Noise model coefficients at ISO 100.
    noise_shot: f32,
    noise_read: f32,
    awb_strength: f32,
    saturation: f32,
    /// Hue-specific colour, applied before `saturation`; null leaves every hue unchanged.
    hue_map: ?HueMap,
    tone_contrast: f32,
    tone_black_lift: f32,
    /// Linear level that maps to black: crushes the rectified sensor-noise floor, which the steep
    /// sRGB curve would otherwise lift to a grey haze in the shadows.
    tone_black_clip: f32,
    /// Noise reduction parameters at ISO 100.
    nr_luma_threshold: f32,
    nr_chroma_sigma_px: f32,
    sharpen_amount: f32,
    sharpen_sigma_px: f32,
    jpeg_quality: f32,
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
    .focal_length_mm_wide = 5.0,
    .focal_length_mm_tele = 25.0,
    .focal_length_35mm_wide = 28,
    .focal_length_35mm_tele = 140,
    .aperture_wide = 2.8,
    .aperture_tele = 6.9,
    .iso_min = 100,
    .iso_auto_max = 800,
    .shutter_s_handheld = 1.0 / 60.0,
    .shutter_s_slowest = 1.0 / 8.0,
    .flash_shutter_s = 1.0 / 30.0,
    .flash_iso = 400,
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
    .noise_shot = 0.0008,
    .noise_read = 0.0020,
    .awb_strength = 0.75,
    .saturation = 1.05,
    .hue_map = null,
    .tone_contrast = 0.8,
    .tone_black_lift = 0.01,
    .tone_black_clip = 0.008,
    .nr_luma_threshold = 0.020,
    .nr_chroma_sigma_px = 1.5,
    .sharpen_amount = 1.2,
    .sharpen_sigma_px = 1.2,
    .jpeg_quality = 0.90,
    .file_megabytes_average = 4.5,
    .has_date_stamp = true,
};

pub const nikon_l11: Profile = .{
    .make = "NIKON",
    .model = "COOLPIX L11",
    .name = "Nikon Coolpix L11",
    .badge = "L11",
    .cli_name = "nikon",
    .native_width = 2816,
    .native_height = 2112,
    .focal_length_mm_wide = 6.2,
    .focal_length_mm_tele = 18.6,
    .focal_length_35mm_wide = 37.5,
    .focal_length_35mm_tele = 112.5,
    .aperture_wide = 2.8,
    .aperture_tele = 5.2,
    .iso_min = 64,
    .iso_auto_max = 400,
    .shutter_s_handheld = 1.0 / 30.0,
    .shutter_s_slowest = 1.0 / 4.0,
    .flash_shutter_s = 1.0 / 30.0,
    .flash_iso = 200,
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
    .noise_shot = 0.0006,
    .noise_read = 0.0015,
    .awb_strength = 0.8,
    .saturation = 1.30,
    .hue_map = null,
    .tone_contrast = 0.10,
    .tone_black_lift = 0.08,
    .tone_black_clip = 0,
    .nr_luma_threshold = 0.010,
    .nr_chroma_sigma_px = 1.0,
    .sharpen_amount = 0.9,
    .sharpen_sigma_px = 1.0,
    .jpeg_quality = 0.82,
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
    .focal_length_mm_wide = 35,
    .focal_length_mm_tele = 50,
    .focal_length_35mm_wide = 35,
    .focal_length_35mm_tele = 50,
    .aperture_wide = 2.0,
    .aperture_tele = 2.0,
    .iso_min = 160,
    .iso_auto_max = 800,
    .shutter_s_handheld = 1.0 / 50.0,
    .shutter_s_slowest = 1.0 / 4.0,
    .flash_shutter_s = 1.0 / 50.0,
    .flash_iso = 160,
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
    .noise_shot = 0.0004,
    .noise_read = 0.0010,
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
    .tone_black_lift = 0,
    .tone_black_clip = 0.008,
    .nr_luma_threshold = 0.006,
    .nr_chroma_sigma_px = 0.8,
    .sharpen_amount = 0.5,
    .sharpen_sigma_px = 0.8,
    .jpeg_quality = 0.93,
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
    .focal_length_mm_wide = 7.4,
    .focal_length_mm_tele = 44.4,
    .focal_length_35mm_wide = 35,
    .focal_length_35mm_tele = 210,
    .aperture_wide = 2.8,
    .aperture_tele = 4.8,
    .iso_min = 80,
    .iso_auto_max = 400,
    .shutter_s_handheld = 1.0 / 30.0,
    .shutter_s_slowest = 1.0 / 8.0,
    .flash_shutter_s = 1.0 / 60.0,
    .flash_iso = 200,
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
    .noise_shot = 0.0010,
    .noise_read = 0.0025,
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
    .tone_black_lift = 0.005,
    .tone_black_clip = 0.006,
    .nr_luma_threshold = 0.015,
    .nr_chroma_sigma_px = 1.0,
    .sharpen_amount = 1.4,
    .sharpen_sigma_px = 1.1,
    .jpeg_quality = 0.92,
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
    .focal_length_mm_wide = 3.85,
    .focal_length_mm_tele = 15.4,
    .focal_length_35mm_wide = 30,
    .focal_length_35mm_tele = 120,
    .aperture_wide = 2.8,
    .aperture_tele = 2.8,
    .iso_min = 64,
    .iso_auto_max = 800,
    .shutter_s_handheld = 1.0 / 15.0,
    .shutter_s_slowest = 1.0 / 8.0,
    .flash_shutter_s = 1.0 / 15.0,
    .flash_iso = 400,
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
    .noise_shot = 0.0014,
    .noise_read = 0.0035,
    .awb_strength = 0.55,
    .saturation = 1.22,
    .hue_map = null,
    .tone_contrast = 0.30,
    .tone_black_lift = 0.06,
    .tone_black_clip = 0,
    .nr_luma_threshold = 0.035,
    .nr_chroma_sigma_px = 2.0,
    .sharpen_amount = 1.8,
    .sharpen_sigma_px = 2.0,
    .jpeg_quality = 0.75,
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
        assert(profile.awb_strength >= 0);
        assert(profile.awb_strength <= 1);
        assert(profile.native_width * 3 == profile.native_height * 4);
        // Bloom runs at 1/8 scale, where the blur radius is capped at 32 taps.
        assert(profile.bloom_sigma_px * 3 / 8 <= 32);
        assert(profile.blur_sigma_px_corner > profile.blur_sigma_px_center);
        assert(profile.tone_black_clip >= 0);
        assert(profile.tone_black_clip < 0.1);
        assert(profile.focal_length_35mm_tele > profile.focal_length_35mm_wide);
        assert(profile.focal_length_mm_tele > profile.focal_length_mm_wide);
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
        if (profile.hue_map) |map| {
            for (map) |adjust| {
                assert(@abs(adjust.shift_degrees) < 30);
                assert(adjust.saturation > 0);
                assert(adjust.value > 0);
            }
        }
    }
}

pub fn profile_for(camera: Camera) *const Profile {
    assert(@backingInt(camera) < camera_count);
    const profile = all.getPtrConst(camera);
    assert(profile.native_width > 0);
    return profile;
}
