//! The virtual camera's exposure program: the single source of the ISO, shutter time and aperture
//! used by gain, noise, shake and EXIF.

const std = @import("std");
const assert = std.debug.assert;
const profiles = @import("profiles.zig");
const Profile = profiles.Profile;
const Exposure = profiles.Exposure;
const Daylight = profiles.Daylight;

/// Exposure of the real (iPhone) capture.
pub const Capture = struct {
    metadata_valid: bool,
    exposure_time_s: f32,
    iso: f32,
    aperture: f32,
    flash_fired: bool,
};

/// Exposure the emulated camera would have chosen.
pub const Virtual = struct {
    exposure_time_s: f32,
    iso: f32,
    aperture: f32,
    focal_length_mm: f32,
    focal_length_35mm: f32,
    /// Enlargement by a phone's digital zoom; 1 is none.
    digital_zoom: f32,
    /// Linear multiplier applied to the capture.
    gain: f32,
    flash_fired: bool,
    /// The camera's auto flash would fire. Only set for metadata-valid captures without flash.
    flash_needed: bool,
};

const shutter_stops_s = [_]f32{
    1.0 / 8000.0, 1.0 / 6400.0, 1.0 / 5000.0, 1.0 / 4000.0, 1.0 / 3200.0, 1.0 / 2500.0,
    1.0 / 2000.0, 1.0 / 1600.0, 1.0 / 1250.0, 1.0 / 1000.0, 1.0 / 800.0,  1.0 / 640.0,
    1.0 / 500.0,  1.0 / 400.0,  1.0 / 320.0,  1.0 / 250.0,  1.0 / 200.0,  1.0 / 160.0,
    1.0 / 125.0,  1.0 / 100.0,  1.0 / 80.0,   1.0 / 60.0,   1.0 / 50.0,   1.0 / 40.0,
    1.0 / 30.0,   1.0 / 25.0,   1.0 / 20.0,   1.0 / 15.0,   1.0 / 13.0,   1.0 / 10.0,
    1.0 / 8.0,    1.0 / 6.0,    1.0 / 5.0,    1.0 / 4.0,    0.3,          0.4,
    0.5,          0.6,          0.8,          1.0,
};

const iso_stops = [_]f32{
    40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600,
};

const aperture_stops = [_]f32{
    2, 2.2, 2.5, 2.8, 3.2, 3.5, 4, 4.5, 5, 5.6, 6.3, 7.1, 8, 9, 10, 11, 13, 14, 16, 18, 20, 22,
};

pub const ZoomPosition = struct {
    focal_length_mm: f32,
    /// The lens wide open.
    aperture: f32,
    digital: f32,
};

/// Where the lens rests for a zoom from 0 (wide) to 1 (tele).
pub fn zoom_position(profile: *const Profile, zoom: f32) ZoomPosition {
    assert(zoom >= 0);
    assert(zoom <= 1);
    const lens = &profile.lens;
    const wide = lens.wide();
    const optical = lens.tele().focal_length_mm / wide.focal_length_mm;
    const wanted_mm = wide.focal_length_mm * std.math.pow(f32, optical, zoom);
    var rest = wide;
    for (lens.stops[1..]) |stop| {
        const reached = if (lens.continuous)
            stop.focal_length_mm <= wanted_mm * 1.001
        else
            wanted_mm * wanted_mm >= stop.focal_length_mm * rest.focal_length_mm;
        if (!reached) break;
        rest = stop;
    }
    if (lens.continuous) rest.focal_length_mm = wanted_mm;
    const digital = std.math.pow(f32, lens.digital_zoom_max, zoom);
    assert(rest.focal_length_mm >= wide.focal_length_mm * 0.999);
    assert(digital >= 1);
    return .{
        .focal_length_mm = rest.focal_length_mm,
        .aperture = rest.aperture,
        .digital = digital,
    };
}

fn snap_log(stops: []const f32, value: f32) f32 {
    assert(stops.len > 0);
    assert(value > 0);
    var best = stops[0];
    var best_distance = @abs(@log2(value / best));
    for (stops[1..]) |stop| {
        const distance = @abs(@log2(value / stop));
        if (distance < best_distance) {
            best = stop;
            best_distance = distance;
        }
    }
    return best;
}

pub fn program(
    profile: *const Profile,
    zoom: f32,
    capture: *const Capture,
    /// Brings the capture to the brightness that the camera's meter aims for.
    gain_wanted: f32,
) Virtual {
    assert(std.math.isFinite(gain_wanted));
    assert(gain_wanted > 0);
    const position = zoom_position(profile, zoom);
    var aperture = position.aperture;
    // Without capture metadata only the meter is known: keep a neutral exposure.
    var exposure: Exposure = .{ .iso = profile.exposure_steps[0].iso, .shutter_s = 1.0 / 60.0 };
    var underexposure: f32 = 1;
    var flash_needed = false;
    if (capture.metadata_valid) {
        assert(capture.exposure_time_s > 0);
        assert(capture.iso > 0);
        assert(capture.aperture > 0);
        const slower = aperture * aperture / (capture.aperture * capture.aperture);
        const needed_iso_s = capture.iso * capture.exposure_time_s * slower * gain_wanted;
        exposure = exposure_from_steps(profile.exposure_steps, needed_iso_s);
        underexposure = @min(1, exposure.iso_s() / needed_iso_s);
        aperture = daylight_aperture(&profile.daylight, aperture, exposure.shutter_s);
        exposure.shutter_s *= aperture * aperture / (position.aperture * position.aperture);
        if (profile.flash) |flash| {
            flash_needed = !capture.flash_fired and needed_iso_s > flash.threshold.iso_s();
            // In brighter light the flash only fills in the shadows.
            if (capture.flash_fired and needed_iso_s > flash.exposure.iso_s()) {
                exposure = flash.exposure;
                underexposure = 1;
            }
        }
    }
    const virtual: Virtual = .{
        .exposure_time_s = if (profile.shutter_nominal)
            snap_log(&shutter_stops_s, exposure.shutter_s)
        else
            exposure.shutter_s,
        .iso = snap_log(&iso_stops, exposure.iso),
        .aperture = aperture,
        .focal_length_mm = position.focal_length_mm,
        .focal_length_35mm = position.focal_length_mm * profile.lens.crop_factor,
        .digital_zoom = position.digital,
        .gain = std.math.clamp(gain_wanted * underexposure, 1.0 / 16.0, 16.0),
        .flash_fired = capture.metadata_valid and capture.flash_fired,
        .flash_needed = flash_needed,
    };
    assert_virtual_valid(&virtual);
    return virtual;
}

/// The exposure of this ISO times seconds: the shutter slows to the first step, then the exposure
/// moves evenly from step to step, and stops at the last.
fn exposure_from_steps(steps: []const Exposure, needed_iso_s: f32) Exposure {
    assert(steps.len > 0);
    assert(needed_iso_s > 0);
    var from = steps[0];
    if (needed_iso_s <= from.iso_s()) {
        return .{ .iso = from.iso, .shutter_s = needed_iso_s / from.iso };
    }
    for (steps[1..]) |to| {
        if (needed_iso_s <= to.iso_s()) {
            const way = @log2(needed_iso_s / from.iso_s()) / @log2(to.iso_s() / from.iso_s());
            return .{
                .iso = from.iso * std.math.pow(f32, to.iso / from.iso, way),
                .shutter_s = from.shutter_s * std.math.pow(f32, to.shutter_s / from.shutter_s, way),
            };
        }
        from = to;
    }
    return from;
}

/// The aperture for a shutter time that the open lens would need.
fn daylight_aperture(daylight: *const Daylight, open: f32, shutter_s: f32) f32 {
    assert(open > 0);
    assert(shutter_s > 0);
    switch (daylight.*) {
        .shutter => return open,
        .filter => |filter| {
            if (shutter_s >= filter.shutter_s) return open;
            return @round(open * filter.aperture_ratio * 10) / 10;
        },
        .iris => |iris| {
            if (shutter_s >= iris.shutter_s or open >= iris.aperture_max) return open;
            // Two stops of light are one doubling of the f-number.
            const closed = open * std.math.pow(f32, iris.shutter_s / shutter_s, iris.share / 2);
            return snap_log(&aperture_stops, @min(closed, iris.aperture_max));
        },
    }
}

fn assert_virtual_valid(virtual: *const Virtual) void {
    inline for (.{
        virtual.exposure_time_s,   virtual.iso,          virtual.aperture, virtual.focal_length_mm,
        virtual.focal_length_35mm, virtual.digital_zoom, virtual.gain,
    }) |value| {
        assert(std.math.isFinite(value));
        assert(value > 0);
    }
}

/// Length in output pixels of the hand-shake streak; below 1 px there is no shake pass. The capture
/// has the shake of its own exposure time, so only the time that it lacks adds more.
pub fn shake_length_px(
    profile: *const Profile,
    virtual: *const Virtual,
    capture: *const Capture,
    output_width: u32,
) f32 {
    assert(output_width > 0);
    assert_virtual_valid(virtual);
    if (virtual.flash_fired) return 0;
    const width: f32 = @floatFromInt(output_width);
    const focal_length_mm = virtual.focal_length_35mm * virtual.digital_zoom;
    const captured_s = if (capture.metadata_valid) capture.exposure_time_s else 0;
    const missing_s = @max(0, virtual.exposure_time_s - captured_s);
    const length = width * missing_s * focal_length_mm / 1500 * profile.shake_gain;
    assert(length >= 0);
    return length;
}

/// Residual colour cast of a camera whose auto white balance only partly corrects the scene.
/// A temperature of 0 means unknown and gives neutral gains.
pub fn white_balance_gains(profile: *const Profile, temperature_k: f32) [3]f32 {
    assert(std.math.isFinite(temperature_k));
    assert(temperature_k >= 0);
    if (temperature_k == 0) return .{ 1, 1, 1 };
    const kelvin = std.math.clamp(temperature_k, 1500, 15000);
    const residual = (1 - profile.awb_strength) * (1e6 / kelvin - 1e6 / 5500.0);
    const gains: [3]f32 = .{
        @exp2(residual * 0.0035),
        1,
        @exp2(-residual * 0.0035),
    };
    assert(gains[0] > 0);
    assert(gains[2] > 0);
    return gains;
}

test "program: daylight on Canon gives base ISO and the meter gain" {
    // Goal: a bright scene needs no gain-up. Method: a 1/1000 s ISO 50 f/1.6 capture.
    const capture: Capture = .{
        .metadata_valid = true,
        .exposure_time_s = 1.0 / 1000.0,
        .iso = 50,
        .aperture = 1.6,
        .flash_fired = false,
    };
    const virtual = program(&profiles.canon_a3400, 0, &capture, 1.2);
    try std.testing.expectEqual(@as(f32, 100), virtual.iso);
    try std.testing.expect(std.mem.findScalar(f32, &shutter_stops_s, virtual.exposure_time_s) !=
        null);
    try std.testing.expectApproxEqRel(@as(f32, 1.2), virtual.gain, 1e-5);
    try std.testing.expect(!virtual.flash_needed);
}

test "program: every aperture and shutter pair lets in the light the meter asks for" {
    // Goal: filters, irises and exposure steps never change the brightness. Method: sweep 20 stops
    // of light over every camera and compare ISO times seconds over the f-number squared.
    for (&profiles.all.values) |*profile| {
        for (0..200) |step| {
            const iso_s = 0.001 * std.math.pow(f32, 2, @as(f32, @floatFromInt(step)) / 10);
            const open = zoom_position(profile, 0).aperture;
            const exposure = exposure_from_steps(profile.exposure_steps, iso_s);
            const last = profile.exposure_steps[profile.exposure_steps.len - 1];
            try std.testing.expectApproxEqRel(@min(iso_s, last.iso_s()), exposure.iso_s(), 1e-3);
            try std.testing.expect(exposure.iso <= last.iso * 1.001);
            const aperture = daylight_aperture(&profile.daylight, open, exposure.shutter_s);
            try std.testing.expect(aperture >= open);
        }
    }
}

test "program: dim scene on Nikon hits the ISO and shutter limits" {
    // Goal: a dark scene underexposes at the slowest shutter. Method: 1/4 s ISO 1600 capture.
    const capture: Capture = .{
        .metadata_valid = true,
        .exposure_time_s = 1.0 / 4.0,
        .iso = 1600,
        .aperture = 1.6,
        .flash_fired = false,
    };
    const virtual = program(&profiles.nikon_l11, 0, &capture, 1.2);
    try std.testing.expectEqual(@as(f32, 400), virtual.iso);
    try std.testing.expectApproxEqRel(@as(f32, 0.25), virtual.exposure_time_s, 1e-5);
    try std.testing.expect(virtual.gain < 1.2);
    try std.testing.expect(virtual.flash_needed);
}

test "program: flash, invalid metadata and a black frame" {
    // Goal: special cases stay defined. Method: flash, missing metadata, and a huge gain.
    var capture: Capture = .{
        .metadata_valid = true,
        .exposure_time_s = 1.0 / 30.0,
        .iso = 800,
        .aperture = 1.6,
        .flash_fired = true,
    };
    const flash = program(&profiles.canon_a3400, 0.5, &capture, 2);
    const flash_exposure = profiles.canon_a3400.flash.?.exposure;
    try std.testing.expectEqual(flash_exposure.shutter_s, flash.exposure_time_s);
    try std.testing.expect(!flash.flash_needed);
    capture.metadata_valid = false;
    const invalid = program(&profiles.nikon_l11, 0, &capture, 2);
    try std.testing.expectApproxEqRel(@as(f32, 1.0 / 60.0), invalid.exposure_time_s, 1e-5);
    try std.testing.expectEqual(@as(f32, 64), invalid.iso);
    const black = program(&profiles.nikon_l11, 1, &capture, 16_000);
    try std.testing.expectEqual(@as(f32, 16), black.gain);
}

test "white_balance_gains: tungsten stays warm and unknown is neutral" {
    // Goal: partial AWB leaves a warm cast. Method: 2850 K and 0 K on the Sony.
    const warm = white_balance_gains(&profiles.sony_w80, 2850);
    try std.testing.expect(warm[0] > 1.05);
    try std.testing.expect(warm[2] < 0.95);
    const neutral = white_balance_gains(&profiles.sony_w80, 0);
    try std.testing.expectEqual([3]f32{ 1, 1, 1 }, neutral);
}
