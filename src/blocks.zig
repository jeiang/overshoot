//! The block compression of old movies: every 8x8 block keeps only what the camera's codec kept.

const std = @import("std");
const assert = std.debug.assert;
const jpeg = @import("jpeg.zig");
const look_module = @import("look.zig");
const Look = look_module.Look;

/// Codecs work through the picture in squares of this many pixels.
pub const square_size: u32 = 16;
const block_size: u32 = 8;
const Plane = [square_size][square_size]f32;

/// Compresses rows of squares in place.
pub fn compress_rows(rgba: []u8, width: u32, look: *const Look, begin: u32, end: u32) void {
    assert(width % square_size == 0);
    assert(look.block_steps[0][0] > 0);
    for (begin..end) |row| {
        const line = row * square_size * width;
        var x: u32 = 0;
        while (x < width) : (x += square_size) {
            compress_square(rgba[(line + x) * 4 ..], width, look);
        }
    }
}

fn compress_square(pixels: []u8, width: u32, look: *const Look) void {
    assert(pixels.len >= ((square_size - 1) * width + square_size) * 4);
    var luma: Plane = undefined;
    var cb: Plane = undefined;
    var cr: Plane = undefined;
    for (&luma, &cb, &cr, 0..) |*luma_row, *cb_row, *cr_row, y| {
        for (luma_row, cb_row, cr_row, 0..) |*l, *u, *v, x| {
            const pixel = pixels[(y * width + x) * 4 ..][0..3];
            const r: f32 = @floatFromInt(pixel[0]);
            const g: f32 = @floatFromInt(pixel[1]);
            const b: f32 = @floatFromInt(pixel[2]);
            l.* = 0.299 * r + 0.587 * g + 0.114 * b - 128;
            u.* = -0.168736 * r - 0.331264 * g + 0.5 * b;
            v.* = 0.5 * r - 0.418688 * g - 0.081312 * b;
        }
    }
    const across = look.block_colour_width;
    const down = look.block_colour_height;
    quantize(&luma, &look.block_steps[0], 1, 1);
    quantize(&cb, &look.block_steps[1], across, down);
    quantize(&cr, &look.block_steps[1], across, down);
    for (luma, cb, cr, 0..) |luma_row, cb_row, cr_row, y| {
        for (luma_row, cb_row, cr_row, 0..) |l, u, v, x| {
            const pixel = pixels[(y * width + x) * 4 ..][0..3];
            pixel[0] = to_byte(l + 128 + 1.402 * v);
            pixel[1] = to_byte(l + 128 - 0.344136 * u - 0.714136 * v);
            pixel[2] = to_byte(l + 128 + 1.772 * u);
        }
    }
}

/// Rounds the plane's blocks. A sample is the mean of `across` by `down` pixels.
fn quantize(plane: *Plane, steps: *const [64]f32, across: u32, down: u32) void {
    assert(across == 1 or across == 2);
    assert(down == 1 or down == 2);
    const weight = 1 / @as(f32, @floatFromInt(across * down));
    var top: u32 = 0;
    while (top < square_size) : (top += block_size * down) {
        var left: u32 = 0;
        while (left < square_size) : (left += block_size * across) {
            var samples: [block_size][block_size]f32 = @splat(@splat(0));
            for (0..block_size * down) |y| {
                for (0..block_size * across) |x| {
                    samples[y / down][x / across] += plane[top + y][left + x] * weight;
                }
            }
            const kept = round_block(&samples, steps);
            for (0..block_size * down) |y| {
                for (0..block_size * across) |x| {
                    plane[top + y][left + x] = kept[y / down][x / across];
                }
            }
        }
    }
}

fn round_block(
    samples: *const [block_size][block_size]f32,
    steps: *const [64]f32,
) [block_size][block_size]f32 {
    var block: jpeg.Block = undefined;
    for (&block, samples) |*row, values| row.* = values;
    for (0..2) |_| block = jpeg.transform_transpose(&block, &jpeg.dct_matrix);
    for (&block, 0..) |*row, line| {
        const step: @Vector(block_size, f32) = steps[line * block_size ..][0..block_size].*;
        assert(@reduce(.Min, step) >= 1);
        row.* = @round(row.* / step) * step;
    }
    for (0..2) |_| block = jpeg.transform_transpose(&block, &jpeg.dct_inverse_matrix);
    var kept: [block_size][block_size]f32 = undefined;
    for (&kept, block) |*values, row| values.* = row;
    return kept;
}

fn to_byte(value: f32) u8 {
    assert(std.math.isFinite(value));
    return @intFromFloat(@round(std.math.clamp(value, 0, 255)));
}
