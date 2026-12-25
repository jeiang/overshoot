//! The EXIF block that the emulated camera writes, as the payload of a JPEG's APP1 segment: no
//! position, no maker notes and no thumbnail.

const std = @import("std");
const assert = std.debug.assert;
const profiles = @import("profiles.zig");
const exposure = @import("exposure.zig");

pub const FlashMode = enum(u32) { auto = 0, on = 1, off = 2 };

pub const Photo = struct {
    /// EXIF orientation: 1 is upright, 6 and 8 are turned.
    orientation: u16,
    /// "yyyy:MM:dd HH:mm:ss".
    timestamp: *const [19]u8,
    flash_mode: FlashMode,
    width: u32,
    height: u32,
};

pub const payload_bytes_max: u32 = 1024;

const signature = "Exif\x00\x00";
const main_entries_max: u32 = 10;
const exif_entries_max: u32 = 21;
const main_offset: u32 = 8;
const exif_offset: u32 = main_offset + directory_bytes(main_entries_max);
const values_offset: u32 = exif_offset + directory_bytes(exif_entries_max);

fn directory_bytes(entry_count: u32) u32 {
    assert(entry_count > 0);
    assert(entry_count < 100);
    return 2 + entry_count * 12 + 4;
}

/// Writes the block into `buffer` and returns the part in use.
pub fn write(
    profile: *const profiles.Profile,
    virtual: *const exposure.Virtual,
    photo: *const Photo,
    buffer: *[payload_bytes_max]u8,
) []const u8 {
    assert(photo.orientation >= 1);
    assert(photo.orientation <= 8);
    buffer.* = @splat(0);
    buffer[0..signature.len].* = signature.*;
    var tiff: Tiff = .{ .bytes = buffer[signature.len..] };
    tiff.bytes[0..8].* = "II\x2a\x00\x08\x00\x00\x00".*;
    write_main(&tiff, profile, photo);
    write_exposure(&tiff, profile, virtual, photo);
    return buffer[0 .. signature.len + tiff.value_end];
}

fn write_main(tiff: *Tiff, profile: *const profiles.Profile, photo: *const Photo) void {
    assert(profile.exif.resolution_dpi > 0);
    tiff.begin(main_offset);
    tiff.text(0x010f, profile.make);
    tiff.text(0x0110, profile.model);
    tiff.short(0x0112, photo.orientation);
    tiff.rational(0x011a, .{ profile.exif.resolution_dpi, 1 });
    tiff.rational(0x011b, .{ profile.exif.resolution_dpi, 1 });
    // Per inch.
    tiff.short(0x0128, 2);
    if (profile.exif.software) |software| tiff.text(0x0131, software);
    tiff.timestamp(0x0132, photo.timestamp);
    // Chroma sits beside the first luma sample.
    tiff.short(0x0213, 2);
    tiff.long(0x8769, exif_offset);
    assert(tiff.entry_count <= main_entries_max);
}

fn write_exposure(
    tiff: *Tiff,
    profile: *const profiles.Profile,
    virtual: *const exposure.Virtual,
    photo: *const Photo,
) void {
    const exif = &profile.exif;
    tiff.begin(exif_offset);
    tiff.rational(0x829a, shutter_fraction(virtual.exposure_time_s));
    tiff.rational(0x829d, hundredths(virtual.aperture));
    if (exif.exposure_program) |program| tiff.short(0x8822, program);
    tiff.short(0x8827, @intFromFloat(@round(virtual.iso)));
    tiff.entry(0x9000, .undefined_bytes, 4, exif.version);
    tiff.timestamp(0x9003, photo.timestamp);
    tiff.timestamp(0x9004, photo.timestamp);
    // Y, Cb, Cr.
    tiff.entry(0x9101, .undefined_bytes, 4, "\x01\x02\x03\x00");
    if (exif.metering_mode) |mode| tiff.short(0x9207, mode);
    tiff.short(0x9209, flash_tag(profile, virtual, photo.flash_mode));
    if (exif.has_focal_length) tiff.rational(0x920a, hundredths(virtual.focal_length_mm));
    tiff.entry(0xa000, .undefined_bytes, 4, "0100");
    // sRGB.
    tiff.short(0xa001, 1);
    tiff.long(0xa002, photo.width);
    tiff.long(0xa003, photo.height);
    // Automatic exposure and white balance.
    tiff.short(0xa402, 0);
    tiff.short(0xa403, 0);
    if (virtual.digital_zoom > 1) tiff.rational(0xa404, hundredths(virtual.digital_zoom));
    if (exif.has_focal_length_35mm) {
        // Rounded down, as the cameras do.
        tiff.short(0xa405, @intFromFloat(virtual.focal_length_35mm + 0.01));
    }
    // A standard scene.
    tiff.short(0xa406, 0);
    assert(tiff.entry_count <= exif_entries_max);
}

fn flash_tag(
    profile: *const profiles.Profile,
    virtual: *const exposure.Virtual,
    mode: FlashMode,
) u16 {
    if (profile.flash == null) return profile.exif.flash_absent;
    const fired = virtual.flash_fired;
    return switch (mode) {
        .auto => if (fired) 0x19 else 0x18,
        .on => if (fired) 0x09 else 0x10,
        .off => 0x10,
    };
}

fn shutter_fraction(shutter_s: f32) [2]u32 {
    assert(shutter_s > 0);
    assert(shutter_s < 1000);
    if (shutter_s >= 0.29) return .{ @intFromFloat(@round(shutter_s * 10)), 10 };
    return .{ 1, @intFromFloat(@round(1 / shutter_s)) };
}

fn hundredths(value: f32) [2]u32 {
    assert(value > 0);
    assert(value < 10_000);
    return .{ @intFromFloat(@round(value * 100)), 100 };
}

const Kind = enum(u16) { ascii = 2, short = 3, long = 4, rational = 5, undefined_bytes = 7 };

/// A little-endian TIFF block. Values longer than four bytes follow the directories.
const Tiff = struct {
    bytes: []u8,
    value_end: u32 = values_offset,
    directory: u32 = main_offset,
    entry_count: u16 = 0,
    tag_last: u16 = 0,

    fn begin(tiff: *Tiff, directory: u32) void {
        assert(directory >= main_offset);
        assert(directory < values_offset);
        tiff.directory = directory;
        tiff.entry_count = 0;
        tiff.tag_last = 0;
    }

    fn entry(tiff: *Tiff, tag: u16, kind: Kind, count: u32, value: []const u8) void {
        // Readers search the directory: tags must ascend.
        assert(tag > tiff.tag_last);
        assert(value.len > 0);
        const target = tiff.bytes[tiff.directory + 2 + @as(u32, tiff.entry_count) * 12 ..][0..12];
        std.mem.writeInt(u16, target[0..2], tag, .little);
        std.mem.writeInt(u16, target[2..4], @backingInt(kind), .little);
        std.mem.writeInt(u32, target[4..8], count, .little);
        if (value.len <= 4) {
            @memcpy(target[8..][0..value.len], value);
        } else {
            std.mem.writeInt(u32, target[8..12], tiff.value_end, .little);
            @memcpy(tiff.bytes[tiff.value_end..][0..value.len], value);
            // Values start at even offsets.
            tiff.value_end += @intCast(std.mem.alignForward(usize, value.len, 2));
        }
        tiff.tag_last = tag;
        tiff.entry_count += 1;
        std.mem.writeInt(u16, tiff.bytes[tiff.directory..][0..2], tiff.entry_count, .little);
    }

    fn text(tiff: *Tiff, tag: u16, value: [:0]const u8) void {
        assert(value.len < 64);
        const terminated = value[0 .. value.len + 1];
        tiff.entry(tag, .ascii, @intCast(terminated.len), terminated);
    }

    fn timestamp(tiff: *Tiff, tag: u16, value: *const [19]u8) void {
        assert(value[4] == ':');
        assert(value[13] == ':');
        tiff.entry(tag, .ascii, 20, value ++ "\x00");
    }

    fn short(tiff: *Tiff, tag: u16, value: u16) void {
        var bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &bytes, value, .little);
        tiff.entry(tag, .short, 1, &bytes);
    }

    fn long(tiff: *Tiff, tag: u16, value: u32) void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        tiff.entry(tag, .long, 1, &bytes);
    }

    fn rational(tiff: *Tiff, tag: u16, value: [2]u32) void {
        assert(value[1] > 0);
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], value[0], .little);
        std.mem.writeInt(u32, bytes[4..8], value[1], .little);
        tiff.entry(tag, .rational, 1, &bytes);
    }
};
