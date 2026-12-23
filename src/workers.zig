//! A fixed pool of threads that share the row bands of one job at a time. `std.Io.Group.async`
//! allocates a task per call, which breaks static allocation, so the pool synchronizes with
//! pthread primitives directly.

const std = @import("std");
const assert = std.debug.assert;
const c = std.c;

/// Worker threads besides the caller, which runs bands too.
pub const thread_count_max: u32 = 7;

/// Bands per job, many more than threads: a thread on an efficiency core takes fewer bands
/// instead of holding up the job, and the split is the same for every thread count.
pub const band_count: u32 = 64;

pub const Job = struct {
    function: *const fn (context: *const anyopaque, band_index: u32) void,
    context: *const anyopaque,
};

pub const Workers = struct {
    mutex: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    wake: c.pthread_cond_t = c.PTHREAD_COND_INITIALIZER,
    done: c.pthread_cond_t = c.PTHREAD_COND_INITIALIZER,
    threads: [thread_count_max]std.Thread = undefined,
    thread_count: u32 = 0,
    job: ?Job = null,
    /// The next band to hand out; `band_count` when there is none.
    band_next: u32 = band_count,
    bands_pending: u32 = 0,
    shutdown: bool = false,

    pub fn init(workers: *Workers, thread_count: u32) !void {
        assert(thread_count <= thread_count_max);
        workers.* = .{};
        errdefer workers.deinit();
        for (0..thread_count) |index| {
            workers.threads[index] = try std.Thread.spawn(
                .{ .stack_size = 256 * 1024, .allocator = null },
                worker_loop,
                .{workers},
            );
            workers.thread_count += 1;
        }
        assert(workers.thread_count == thread_count);
    }

    pub fn deinit(workers: *Workers) void {
        assert(workers.thread_count <= thread_count_max);
        assert(workers.bands_pending == 0);
        _ = c.pthread_mutex_lock(&workers.mutex);
        workers.shutdown = true;
        _ = c.pthread_cond_broadcast(&workers.wake);
        _ = c.pthread_mutex_unlock(&workers.mutex);
        for (workers.threads[0..workers.thread_count]) |thread| thread.join();
        workers.thread_count = 0;
    }

    /// Runs every band of `job` and returns when the last one is done.
    pub fn run(workers: *Workers, job: Job) void {
        _ = c.pthread_mutex_lock(&workers.mutex);
        assert(workers.job == null);
        assert(!workers.shutdown);
        workers.job = job;
        workers.band_next = 0;
        workers.bands_pending = band_count;
        _ = c.pthread_cond_broadcast(&workers.wake);
        while (workers.band_next < band_count) workers.run_band();
        while (workers.bands_pending > 0) _ = c.pthread_cond_wait(&workers.done, &workers.mutex);
        workers.job = null;
        _ = c.pthread_mutex_unlock(&workers.mutex);
    }

    /// Takes the next band and runs it. The caller holds the mutex, which is released only while
    /// the band runs.
    fn run_band(workers: *Workers) void {
        assert(workers.band_next < band_count);
        const job = workers.job.?;
        const band_index = workers.band_next;
        workers.band_next += 1;
        _ = c.pthread_mutex_unlock(&workers.mutex);
        job.function(job.context, band_index);
        _ = c.pthread_mutex_lock(&workers.mutex);
        assert(workers.bands_pending > 0);
        workers.bands_pending -= 1;
        if (workers.bands_pending == 0) _ = c.pthread_cond_signal(&workers.done);
    }
};

fn worker_loop(workers: *Workers) void {
    _ = c.pthread_mutex_lock(&workers.mutex);
    // An event loop: it runs until shutdown, waiting for bands to hand out.
    while (!workers.shutdown) {
        if (workers.band_next < band_count) {
            workers.run_band();
        } else {
            _ = c.pthread_cond_wait(&workers.wake, &workers.mutex);
        }
    }
    assert(workers.bands_pending == 0);
    _ = c.pthread_mutex_unlock(&workers.mutex);
}

pub const Rows = struct { begin: u32, end: u32 };

pub fn band_rows(band_index: u32, height: u32) Rows {
    assert(band_index < band_count);
    const begin: u32 = @intCast(@divFloor(@as(u64, height) * band_index, band_count));
    const end: u32 = @intCast(@divFloor(@as(u64, height) * (band_index + 1), band_count));
    assert(begin <= end);
    assert(end <= height);
    return .{ .begin = begin, .end = end };
}

const VisitTest = struct {
    counts: []std.atomic.Value(u32),

    fn visit(context: *const anyopaque, band_index: u32) void {
        const visit_test: *const VisitTest = @ptrCast(@alignCast(context));
        const height: u32 = @intCast(visit_test.counts.len);
        const rows = band_rows(band_index, height);
        for (rows.begin..rows.end) |row| _ = visit_test.counts[row].fetchAdd(1, .monotonic);
    }
};

test "workers: every row is visited exactly once" {
    // Goal: bands cover the rows without gaps or overlap. Method: count visits with 0, 2 and 6
    // worker threads besides the caller.
    var counts: [1000]std.atomic.Value(u32) = undefined;
    for ([_]u32{ 0, 2, 6 }) |thread_count| {
        for (&counts) |*count| count.* = .init(0);
        var workers: Workers = undefined;
        try workers.init(thread_count);
        defer workers.deinit();
        const visit_test: VisitTest = .{ .counts = &counts };
        workers.run(.{ .function = VisitTest.visit, .context = &visit_test });
        workers.run(.{ .function = VisitTest.visit, .context = &visit_test });
        for (&counts) |*count| try std.testing.expectEqual(@as(u32, 2), count.load(.monotonic));
    }
}
