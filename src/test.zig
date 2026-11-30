const std = @import("std");
const mimalloc = @import("root.zig");

const testing = std.testing;

/// With MI_SECURE or MI_DEBUG, blocks are padded and never resized in place.
const can_resize = !@import("build_options").padding;

test "allocator passes std's allocator tests" {
    try std.heap.testAllocator(mimalloc.allocator);
    try std.heap.testAllocatorAligned(mimalloc.allocator);
    try std.heap.testAllocatorLargeAlignment(mimalloc.allocator);
    try std.heap.testAllocatorAlignedShrink(mimalloc.allocator);
}

test "heap passes std's allocator tests" {
    var heap = try mimalloc.Heap.init();
    defer heap.deinit();
    try std.heap.testAllocator(heap.allocator());
    try std.heap.testAllocatorAligned(heap.allocator());
    try std.heap.testAllocatorLargeAlignment(heap.allocator());
    try std.heap.testAllocatorAlignedShrink(heap.allocator());
}

test "alignment is honored for every size" {
    const gpa = mimalloc.allocator;
    inline for (.{ 1, 8, 16, 64, 4096, 1 << 16 }) |a| {
        for ([_]usize{ 1, 7, 13, 100, 1000, 5000, 100_000, 3 << 20 }) |len| {
            const mem = try gpa.alignedAlloc(u8, .fromByteUnits(a), len);
            defer gpa.free(mem);
            try testing.expect(std.mem.isAligned(@intFromPtr(mem.ptr), a));
            try testing.expect(mimalloc.usableSize(mem.ptr) >= len);
            @memset(mem, 0xaa);
        }
    }
}

test "resize stays within the block" {
    if (!can_resize) return error.SkipZigTest;
    const gpa = mimalloc.allocator;
    const mem = try gpa.alloc(u8, 100);
    const usable = mimalloc.usableSize(mem.ptr);
    try testing.expect(usable >= 100);

    // Growing into the rest of the block and shrinking back keep the address.
    try testing.expect(gpa.resize(mem, usable));
    try testing.expect(gpa.resize(mem.ptr[0..usable], 10));
    // Past the block it has to move, which resize cannot do.
    try testing.expect(!gpa.resize(mem.ptr[0..10], usable + 1));
    gpa.free(mem.ptr[0..10]);
}

test "remap grows in place or leaves the copy to the caller" {
    if (!can_resize) return error.SkipZigTest;
    const gpa = mimalloc.allocator;
    const mem = try gpa.alloc(u8, 100);
    const usable = mimalloc.usableSize(mem.ptr);

    const same = gpa.remap(mem, usable) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(mem.ptr, same.ptr);
    try testing.expect(gpa.remap(same, 1 << 20) == null);
    gpa.free(same);
}

test "remap moves a large block that shrinks a lot" {
    const gpa = mimalloc.allocator;
    const mem = try gpa.alloc(u8, 1 << 20);
    for (mem, 0..) |*b, i| b.* = @truncate(i);

    const small = gpa.remap(mem, 100) orelse return error.TestUnexpectedResult;
    for (small, 0..) |b, i| try testing.expectEqual(@as(u8, @truncate(i)), b);
    try testing.expect(mimalloc.usableSize(small.ptr) < 1 << 19);
    gpa.free(small);
}

test "a block shrunk in place from a large page frees" {
    if (!can_resize) return error.SkipZigTest;
    // The case mi_free_size would get wrong: the length says small, the
    // block is not.
    const gpa = mimalloc.allocator;
    for ([_]usize{ 4096, 1 << 16, 1 << 20 }) |len| {
        const mem = try gpa.alloc(u8, len);
        try testing.expect(gpa.resize(mem, 8));
        gpa.free(mem[0..8]);
    }
}

test "array list grows and shrinks" {
    const gpa = mimalloc.allocator;
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    for (0..100_000) |i| try list.append(gpa, @intCast(i));
    list.shrinkAndFree(gpa, 10);
    for (list.items, 0..) |x, i| try testing.expectEqual(@as(u32, @intCast(i)), x);
}

test "heap owns its blocks and deinit frees them" {
    var heap = try mimalloc.Heap.init();
    const a = heap.allocator();

    var blocks: [1000][]u8 = undefined;
    for (&blocks, 0..) |*b, i| b.* = try a.alloc(u8, 16 + i * 7);
    try testing.expect(heap.contains(blocks[0].ptr));
    try testing.expect(heap.contains(blocks[999].ptr));

    const other = try mimalloc.allocator.alloc(u8, 16);
    defer mimalloc.allocator.free(other);
    try testing.expect(!heap.contains(other.ptr));

    // Some freed one by one, the rest with the heap.
    for (blocks[0..500]) |b| a.free(b);
    heap.deinit();
}

test "heap blocks outlive deinitKeepingBlocks" {
    var heap = try mimalloc.Heap.init();
    const mem = try heap.allocator().alloc(u8, 64);
    @memset(mem, 1);
    heap.deinitKeepingBlocks();
    try testing.expectEqual(@as(u8, 1), mem[63]);
    mimalloc.allocator.free(mem);
}

test "heap is shared between threads" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var heap = try mimalloc.Heap.init();
    defer heap.deinit();

    const Worker = struct {
        fn run(a: std.mem.Allocator, out: *[]u64) !void {
            var list: std.ArrayList(u64) = .empty;
            for (0..10_000) |i| try list.append(a, i);
            out.* = try list.toOwnedSlice(a);
        }
    };

    var results: [4][]u64 = undefined;
    var threads: [4]std.Thread = undefined;
    for (&threads, &results) |*t, *r| t.* = try std.Thread.spawn(.{}, Worker.run, .{ heap.allocator(), r });
    for (threads) |t| t.join();

    // Freed on this thread, allocated on others.
    for (results) |r| {
        try testing.expectEqual(@as(u64, 9999), r[9999]);
        heap.allocator().free(r);
    }
}

test "goodSize and version" {
    try testing.expect(mimalloc.goodSize(100) >= 100);
    try testing.expect(mimalloc.version() >= 30000);
    mimalloc.collect(true);
}

test "malloc is mimalloc's with -Doverride" {
    if (!mimalloc.override) return error.SkipZigTest;
    const p = std.c.malloc(100) orelse return error.OutOfMemory;
    defer std.c.free(p);
    try testing.expect(mimalloc.c.mi_any_heap_contains(p));

    // And the other way around: what mimalloc hands out, libc can free.
    const q = mimalloc.c.mi_malloc(100);
    std.c.free(q);
}

test "configure" {
    const c = mimalloc.c;
    const before = c.mi_option_get(c.mi_option_page_full_retain);
    const old_delay = c.mi_option_get(c.mi_option_purge_delay);
    const old_thp = c.mi_option_get(c.mi_option_allow_thp);
    const old_min = c.mi_option_get(c.mi_option_arena_purge_min_size);
    const old_stats = c.mi_option_get(c.mi_option_show_stats);
    defer {
        c.mi_option_set(c.mi_option_purge_delay, old_delay);
        c.mi_option_set(c.mi_option_allow_thp, old_thp);
        c.mi_option_set(c.mi_option_arena_purge_min_size, old_min);
        c.mi_option_set(c.mi_option_show_stats, old_stats);
    }

    mimalloc.configure(.{
        .purge_delay = 0,
        .allow_thp = .off,
        .arena_purge_min_size = 2 * 1024 * 1024 + 1,
        .show_stats = false,
    });
    try testing.expectEqual(0, c.mi_option_get(c.mi_option_purge_delay));
    try testing.expectEqual(0, c.mi_option_get(c.mi_option_allow_thp));
    // Sizes are set in KiB, rounded up.
    try testing.expectEqual(2 * 1024 * 1024 + 1024, c.mi_option_get_size(c.mi_option_arena_purge_min_size));
    try testing.expect(!c.mi_option_is_enabled(c.mi_option_show_stats));
    // Left alone.
    try testing.expectEqual(before, c.mi_option_get(c.mi_option_page_full_retain));

    const p = try mimalloc.allocator.alloc(u8, 1 << 20);
    mimalloc.allocator.free(p);
    mimalloc.collect(false);
}

test "stats" {
    const before = mimalloc.stats();
    const buf = try mimalloc.allocator.alloc(u8, 100_000);
    defer mimalloc.allocator.free(buf);
    // Counted per page, until collected.
    mimalloc.collect(false);
    const after = mimalloc.stats();
    try testing.expect(after.malloc_count.total > before.malloc_count.total);
    try testing.expect(after.allocated.current >= before.allocated.current + 100_000);
    try testing.expect(after.committed.current >= after.allocated.current);
    try testing.expect(after.reserved.current >= after.committed.current);
    try testing.expect(after.threads.current >= 1);

    var in_bins: i64 = 0;
    for (after.malloc_bins) |b| in_bins += b.current;
    try testing.expect(in_bins > 0);
    try testing.expect(mimalloc.binSize(1) > 0);
    try testing.expect(mimalloc.binSize(10) > mimalloc.binSize(1));
}

test "Heap.stats" {
    var heap = try mimalloc.Heap.init();
    defer heap.deinit();
    try testing.expectEqual(0, heap.stats().allocated.current);
    const a = heap.allocator();
    const buf = try a.alloc(u8, 1000);
    defer a.free(buf);
    heap.collect(false);
    const s = heap.stats();
    try testing.expect(s.allocated.current >= 1000);
    try testing.expectEqual(1, s.malloc_count.total);
}

test "processInfo" {
    const info = mimalloc.processInfo();
    if (info.peak_rss) |peak| try testing.expect(peak > 0);
    if (info.current_rss) |rss| try testing.expect(rss > 0);
}
