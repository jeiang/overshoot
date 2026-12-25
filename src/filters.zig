//! Hot loops as standalone functions over planes of `f32`. Every function works on a band of
//! rows so the pipeline can split it across workers.

const std = @import("std");
const assert = std.debug.assert;
const Look = @import("look.zig").Look;

pub const kernel_radius_max: u32 = 32;
pub const Kernel = [2 * kernel_radius_max + 1]f32;

/// Pixels per vector. Hot loops work on whole vectors and fall back to one pixel at a time where
/// a tap would leave the row.
pub const lanes = 8;
pub const V = @Vector(lanes, f32);
pub const U = @Vector(lanes, u32);

/// Pixel centres of the first vector of a row: 0.5, 1.5, ...
pub const pixel_centres: V = std.simd.iota(f32, lanes) + splat(0.5);

pub fn splat(value: f32) V {
    return @splat(value);
}

/// A blur with a smaller sigma is a copy.
pub const sigma_px_min: f32 = 0.3;

/// Fills `kernel` with a normalized Gaussian and returns its radius, `ceil(3 * sigma)` capped at
/// 32. A sigma below `sigma_px_min` gives radius 0 and the kernel `{1}`, which is a copy.
pub fn gaussian_kernel(sigma_px: f32, kernel: *Kernel) u32 {
    assert(std.math.isFinite(sigma_px));
    assert(sigma_px >= 0);
    kernel.* = @splat(0);
    if (sigma_px < sigma_px_min) {
        kernel[0] = 1;
        return 0;
    }
    const radius: u32 = @min(kernel_radius_max, @as(u32, @intFromFloat(@ceil(3 * sigma_px))));
    var sum: f32 = 0;
    for (0..2 * radius + 1) |index| {
        const d: f32 = @as(f32, @floatFromInt(index)) - @as(f32, @floatFromInt(radius));
        kernel[index] = @exp(-d * d / (2 * sigma_px * sigma_px));
        sum += kernel[index];
    }
    for (kernel[0 .. 2 * radius + 1]) |*weight| weight.* /= sum;
    assert(radius >= 1);
    assert(sum > 0);
    return radius;
}

pub fn blur_rows_horizontal(
    source: []const f32,
    target: []f32,
    width: u32,
    row_begin: u32,
    row_end: u32,
    kernel: *const Kernel,
    radius: u32,
) void {
    assert(row_begin <= row_end);
    assert(@as(usize, row_end) * width <= source.len);
    assert(@as(usize, row_end) * width <= target.len);
    assert(radius <= kernel_radius_max);
    const weights = kernel[0 .. 2 * radius + 1];
    for (row_begin..row_end) |y| {
        const row = source[y * width ..][0..width];
        const out = target[y * width ..][0..width];
        var x: u32 = 0;
        while (x < width) {
            if (x >= radius and x + lanes + radius <= width) {
                const window = row[x - radius ..][0 .. lanes + 2 * radius];
                var sum = splat(0);
                for (weights, 0..) |weight, k| {
                    const values: V = window[k..][0..lanes].*;
                    sum += values * splat(weight);
                }
                out[x..][0..lanes].* = sum;
                x += lanes;
            } else {
                out[x] = blur_clamped(row, x, weights);
                x += 1;
            }
        }
    }
}

/// One horizontal blur output whose taps clamp to the ends of the row.
fn blur_clamped(row: []const f32, x: u32, weights: []const f32) f32 {
    assert(x < row.len);
    assert(weights.len % 2 == 1);
    const radius: i64 = @intCast(weights.len / 2);
    const last: i64 = @intCast(row.len - 1);
    var sum: f32 = 0;
    for (weights, 0..) |weight, k| {
        const column = std.math.clamp(@as(i64, x) + @as(i64, @intCast(k)) - radius, 0, last);
        sum += row[@intCast(column)] * weight;
    }
    return sum;
}

/// When set, the vertical pass writes `lerp(original[x], blurred, r^2)`, where `r` is the
/// distance to the image centre divided by the half-diagonal: corners get the full blur.
pub const BlendRadial = struct {
    original: []const f32,
};

pub fn blur_rows_vertical(
    source: []const f32,
    target: []f32,
    width: u32,
    height: u32,
    row_begin: u32,
    row_end: u32,
    kernel: *const Kernel,
    radius: u32,
    blend: ?BlendRadial,
) void {
    assert(row_begin <= row_end);
    assert(row_end <= height);
    assert(@as(usize, height) * width <= source.len);
    assert(@as(usize, height) * width <= target.len);
    assert(radius <= kernel_radius_max);
    const h: i64 = height;
    for (row_begin..row_end) |y| {
        const out = target[y * width ..][0..width];
        var x: usize = 0;
        while (x + lanes <= width) : (x += lanes) {
            var sum: V = @splat(0);
            for (0..2 * radius + 1) |k| {
                const sy = std.math.clamp(@as(i64, @intCast(y + k)) - radius, 0, h - 1);
                const offset = @as(usize, @intCast(sy)) * width + x;
                const values: V = source[offset..][0..lanes].*;
                sum += values * @as(V, @splat(kernel[k]));
            }
            out[x..][0..lanes].* = sum;
        }
        while (x < width) : (x += 1) {
            var sum: f32 = 0;
            for (0..2 * radius + 1) |k| {
                const sy = std.math.clamp(@as(i64, @intCast(y + k)) - radius, 0, h - 1);
                sum += source[@as(usize, @intCast(sy)) * width + x] * kernel[k];
            }
            out[x] = sum;
        }
        if (blend) |b| blend_radial_row(b.original, out, width, height, @intCast(y));
    }
}

fn blend_radial_row(original: []const f32, out: []f32, width: u32, height: u32, y: u32) void {
    assert(out.len == width);
    assert(y < height);
    const half_w: f32 = @as(f32, @floatFromInt(width)) / 2;
    const half_h: f32 = @as(f32, @floatFromInt(height)) / 2;
    const half_diagonal_squared = half_w * half_w + half_h * half_h;
    const dy = @as(f32, @floatFromInt(y)) + 0.5 - half_h;
    const row = original[@as(usize, y) * width ..][0..width];
    var x: u32 = 0;
    while (x + lanes <= width) : (x += lanes) {
        const dx = splat(@floatFromInt(x)) + pixel_centres - splat(half_w);
        const weight = (dx * dx + splat(dy * dy)) / splat(half_diagonal_squared);
        const base: V = row[x..][0..lanes].*;
        const blurred: V = out[x..][0..lanes].*;
        out[x..][0..lanes].* = base + (blurred - base) * weight;
    }
    while (x < width) : (x += 1) {
        const dx = @as(f32, @floatFromInt(x)) + 0.5 - half_w;
        const weight = (dx * dx + dy * dy) / half_diagonal_squared;
        out[x] = row[x] + (out[x] - row[x]) * weight;
    }
}

/// Edge-preserving smoothing: the mean of the 5x5 neighbours whose value is within `threshold`
/// of the centre.
pub fn sigma_filter_rows(
    source: []const f32,
    target: []f32,
    width: u32,
    height: u32,
    row_begin: u32,
    row_end: u32,
    threshold: f32,
) void {
    assert(row_end <= height);
    assert(@as(usize, height) * width <= source.len);
    assert(@as(usize, height) * width <= target.len);
    assert(threshold >= 0);
    for (row_begin..row_end) |y| {
        var rows: [5][]const f32 = undefined;
        for (&rows, 0..) |*row, dy| {
            const line = @min(@max(y + dy, 2) - 2, height - 1);
            row.* = source[line * width ..][0..width];
        }
        const out = target[y * width ..][0..width];
        var x: u32 = 0;
        while (x < width) {
            if (x >= 2 and x + lanes + 2 <= width) {
                out[x..][0..lanes].* = sigma_mean(&rows, x, threshold);
                x += lanes;
            } else {
                out[x] = sigma_mean_clamped(&rows, x, threshold);
                x += 1;
            }
        }
    }
}

fn sigma_mean(rows: *const [5][]const f32, x: u32, threshold: f32) V {
    assert(x >= 2);
    assert(x + lanes + 2 <= rows[2].len);
    const centre: V = rows[2][x..][0..lanes].*;
    var sum = splat(0);
    var count = splat(0);
    for (rows) |row| {
        const window = row[x - 2 ..][0 .. lanes + 4];
        inline for (0..5) |dx| {
            const value: V = window[dx..][0..lanes].*;
            const near = @abs(value - centre) <= splat(threshold);
            sum += @select(f32, near, value, splat(0));
            count += @select(f32, near, splat(1), splat(0));
        }
    }
    return sum / count;
}

/// One sigma filter output whose columns clamp to the ends of the rows.
fn sigma_mean_clamped(rows: *const [5][]const f32, x: u32, threshold: f32) f32 {
    const last = rows[2].len - 1;
    assert(x <= last);
    const centre = rows[2][x];
    var sum: f32 = 0;
    var count: f32 = 0;
    for (rows) |row| {
        for (0..5) |dx| {
            const value = row[@min(@max(x + dx, 2) - 2, last)];
            if (@abs(value - centre) <= threshold) {
                sum += value;
                count += 1;
            }
        }
    }
    assert(count >= 1);
    return sum / count;
}

/// Adds `weight` times row `y` of the plane, sampled bilinearly at a constant offset and clamped
/// to the edges, to `out`.
pub fn add_shifted_row(
    plane: []const f32,
    out: []f32,
    height: u32,
    y: u32,
    shift: [2]f32,
    weight: f32,
) void {
    const width: i32 = @intCast(out.len);
    assert(plane.len == out.len * height);
    assert(y < height);
    assert(@abs(shift[0]) < @as(f32, @floatFromInt(width)));
    assert(@abs(shift[1]) < @as(f32, @floatFromInt(height)));
    const column: i32 = @intFromFloat(@floor(shift[0]));
    const line = @as(i32, @intCast(y)) + @as(i32, @intFromFloat(@floor(shift[1])));
    const tx = shift[0] - @floor(shift[0]);
    const ty = shift[1] - @floor(shift[1]);
    const line_last: i32 = @intCast(height - 1);
    const line_0: usize = @intCast(std.math.clamp(line, 0, line_last));
    const line_1: usize = @intCast(std.math.clamp(line + 1, 0, line_last));
    const rows = [2][]const f32{
        plane[line_0 * out.len ..][0..out.len],
        plane[line_1 * out.len ..][0..out.len],
    };
    const taps = [2][2]f32{
        .{ weight * (1 - ty) * (1 - tx), weight * (1 - ty) * tx },
        .{ weight * ty * (1 - tx), weight * ty * tx },
    };
    var x: i32 = 0;
    while (x < width) {
        // Whole vectors while both taps of every lane stay inside the row.
        if (x + column >= 0 and x + @max(column + 1, 0) + lanes <= width) {
            const from: usize = @intCast(x + column);
            var sum: V = out[@intCast(x)..][0..lanes].*;
            for (rows, taps) |row, tap| {
                sum += @as(V, row[from..][0..lanes].*) * splat(tap[0]);
                sum += @as(V, row[from + 1 ..][0..lanes].*) * splat(tap[1]);
            }
            out[@intCast(x)..][0..lanes].* = sum;
            x += lanes;
        } else {
            const from: usize = @intCast(std.math.clamp(x + column, 0, width - 1));
            const next: usize = @intCast(std.math.clamp(x + column + 1, 0, width - 1));
            for (rows, taps) |row, tap| {
                out[@intCast(x)] += row[from] * tap[0] + row[next] * tap[1];
            }
            x += 1;
        }
    }
}

fn mix32(value: U) U {
    var h = value;
    h ^= h >> @splat(16);
    h *%= @splat(0x7feb352d);
    h ^= h >> @splat(15);
    h *%= @splat(0x846ca68b);
    h ^= h >> @splat(16);
    return h;
}

/// Deterministic per-pixel hash, so band layout and thread count cannot change the output.
/// `noise_channel` derives one independent stream per channel from it.
pub fn noise_position(seed: u32, x: U, y: u32) U {
    const column = mix32(mix32(@splat(seed +% 0x9e3779b9)) ^ (x *% @as(U, @splat(0x85ebca6b))));
    return mix32(column ^ @as(U, @splat(y *% 0xc2b2ae35)));
}

pub fn noise_channel(position: U, channel: u32) U {
    return mix32(position ^ @as(U, @splat(channel *% 0x27d4eb2f)));
}

/// Approximately standard normal: Irwin-Hall sum of the four hash bytes as uniforms.
pub fn normal_approx(h: U) V {
    const byte: U = @splat(0xff);
    const sum = (h & byte) + ((h >> @splat(8)) & byte) + ((h >> @splat(16)) & byte) +
        (h >> @splat(24));
    // Each byte stands for `(byte + 0.5) / 256`; the sum of four is exact in f32.
    const uniforms = (@as(V, @floatFromInt(sum)) + splat(2)) / splat(256);
    const result = (uniforms - splat(2)) * splat(std.math.sqrt(3.0));
    assert(@reduce(.Min, result) >= -3.47);
    assert(@reduce(.Max, result) <= 3.47);
    return result;
}

/// Luma, blue and red difference noise for pixels of this luma. Measured on eight cameras, it peaks
/// in dark mid-tones, fades in the highlights and comes in cells wider than a pixel.
pub fn grain(look: *const Look, luma: V, x: u32, y: u32) [3]V {
    const y_unit = @min(@max(luma, splat(0)), splat(1));
    const shadows = @min(splat(0.6) + splat(2.2) * y_unit, splat(1));
    const t = @min(@max((y_unit - splat(0.3)) / splat(0.6), splat(0)), splat(1));
    const strength = shadows * (splat(1) - splat(0.65) * t * t * (splat(3) - splat(2) * t));
    const fine: Cells = .init(look.seed, look.noise_luma_cell_px, x, y);
    const blotches: Cells = .init(look.seed +% 1, look.noise_chroma_cell_px, x, y);
    return .{
        splat(look.noise_luma) * strength * fine.normal(0),
        splat(look.noise_chroma) * strength * blotches.normal(0),
        splat(look.noise_chroma) * strength * blotches.normal(1),
    };
}

/// The four noise cells around each pixel. Cells one pixel wide make white noise.
const Cells = struct {
    positions: [4]U,
    weights: [4]V,

    fn init(seed: u32, cell_px: f32, x: u32, y: u32) Cells {
        assert(cell_px >= 1);
        // Half a cell is added to both axes so that no cell index is negative.
        const u = (splat(@floatFromInt(x)) + pixel_centres) / splat(cell_px) + splat(0.5);
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / cell_px + 0.5;
        const column: U = @intFromFloat(u);
        const line: u32 = @intFromFloat(v);
        const tx = u - @floor(u);
        const ty = v - @floor(v);
        // Interpolation averages noise away where a pixel sits between cells: scale it back.
        const columns = tx * tx + (splat(1) - tx) * (splat(1) - tx);
        const lines = ty * ty + (1 - ty) * (1 - ty);
        const scale = splat(1) / @sqrt(columns * splat(lines));
        const next = column + @as(U, @splat(1));
        return .{
            .positions = .{
                noise_position(seed, column, line),
                noise_position(seed, next, line),
                noise_position(seed, column, line + 1),
                noise_position(seed, next, line + 1),
            },
            .weights = .{
                scale * (splat(1) - tx) * splat(1 - ty),
                scale * tx * splat(1 - ty),
                scale * (splat(1) - tx) * splat(ty),
                scale * tx * splat(ty),
            },
        };
    }

    fn normal(cells: *const Cells, channel: u32) V {
        assert(channel < 2);
        var sum = splat(0);
        for (cells.positions, cells.weights) |position, weight| {
            sum += normal_approx(noise_channel(position, channel)) * weight;
        }
        return sum;
    }
};

test "gaussian_kernel: normalized, capped, and a copy below sigma 0.3" {
    // Goal: kernel invariants. Method: check sums and radii at small, normal and huge sigma.
    var kernel: Kernel = undefined;
    try std.testing.expectEqual(@as(u32, 0), gaussian_kernel(0.1, &kernel));
    try std.testing.expectEqual(@as(f32, 1), kernel[0]);
    const radius = gaussian_kernel(2, &kernel);
    try std.testing.expectEqual(@as(u32, 6), radius);
    var sum: f32 = 0;
    for (kernel[0 .. 2 * radius + 1]) |weight| sum += weight;
    try std.testing.expectApproxEqAbs(@as(f32, 1), sum, 1e-5);
    try std.testing.expectEqual(kernel_radius_max, gaussian_kernel(100, &kernel));
}

test "blur: a constant plane stays constant" {
    // Goal: edge clamping keeps the mean. Method: blur a constant 37x11 plane both ways.
    const width = 37;
    const height = 11;
    var source: [width * height]f32 = @splat(0.42);
    var scratch: [width * height]f32 = undefined;
    var target: [width * height]f32 = undefined;
    var kernel: Kernel = undefined;
    const radius = gaussian_kernel(3, &kernel);
    blur_rows_horizontal(&source, &scratch, width, 0, height, &kernel, radius);
    blur_rows_vertical(&scratch, &target, width, height, 0, height, &kernel, radius, .{
        .original = &source,
    });
    for (target) |value| try std.testing.expectApproxEqAbs(@as(f32, 0.42), value, 1e-5);
}
