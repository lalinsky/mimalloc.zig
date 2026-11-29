//! [mimalloc](https://github.com/microsoft/mimalloc) as a `std.mem.Allocator`.
//!
//! `allocator` allocates from mimalloc's default heap, from any thread.
//! `Heap` is a separate heap that can be thrown away at once, like an arena,
//! but whose blocks can also be freed and resized one by one.
//!
//! ```zig
//! const gpa = mimalloc.allocator;
//!
//! var heap = try mimalloc.Heap.init();
//! defer heap.deinit();
//! const scratch = heap.allocator();
//! ```
//!
//! With `-Doverride=true`, `malloc` and the rest of the C allocation
//! functions are mimalloc's too, so `std.heap.c_allocator` and any C code
//! linked in use it as well.

const std = @import("std");
const build_options = @import("build_options");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// mimalloc's C API, translated from `mimalloc.h`.
pub const c = @import("c");

/// Whether this build replaces `malloc` and the other C allocation functions
/// (`-Doverride`).
pub const override = build_options.override;

/// Allocates from mimalloc's default heap.
pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    },
};

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    return @ptrCast(c.mi_malloc_aligned(len, alignment.toByteUnits()));
}

fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) ?[*]u8 {
    if (new_len < memory.len) {
        // realloc keeps the block if it is still at least half used, and
        // otherwise moves it to a smaller one, copying only `new_len` bytes.
        return @ptrCast(c.mi_realloc_aligned(memory.ptr, new_len, alignment.toByteUnits()));
    }
    return growInPlace(memory, new_len);
}

/// The vtable functions of `Heap.allocator`.
const heap_vtable: Allocator.VTable = .{
    .alloc = heapAlloc,
    .resize = resize,
    .remap = heapRemap,
    .free = free,
};

fn heapAlloc(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    const heap: *c.mi_heap_t = @ptrCast(ctx);
    return @ptrCast(c.mi_heap_malloc_aligned(heap, len, alignment.toByteUnits()));
}

fn heapRemap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) ?[*]u8 {
    if (new_len < memory.len) {
        const heap: *c.mi_heap_t = @ptrCast(ctx);
        return @ptrCast(c.mi_heap_realloc_aligned(heap, memory.ptr, new_len, alignment.toByteUnits()));
    }
    return growInPlace(memory, new_len);
}

// Growing past the block's size is left to the caller, as `remap` asks: it
// would be malloc, copy and free here too, and the caller knows how much of
// the memory is in use and has to be copied, where realloc copies all of it.
fn growInPlace(memory: []u8, new_len: usize) ?[*]u8 {
    return if (resize(undefined, memory, .@"1", new_len, 0)) memory.ptr else null;
}

fn resize(_: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
    // mi_expand succeeds when `new_len` fits in the block that was handed
    // out, which is the requested size rounded up to mimalloc's size class.
    // With padding (MI_SECURE or MI_DEBUG) it always fails.
    return c.mi_expand(memory.ptr, new_len) == @as(?*anyopaque, memory.ptr);
}

fn free(_: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
    // Not mi_free_size: after an in-place shrink, `memory.len` can claim a
    // small block for one that is not, and mimalloc's small free would then
    // look for its page in the wrong place.
    c.mi_free(memory.ptr);
}

/// A heap of its own, which `deinit` frees with everything in it.
///
/// Like `std.heap.ArenaAllocator`, it is for allocations that die together,
/// but its blocks can also be freed and resized one at a time, the memory
/// they free is reused, and it is thread-safe: any thread can allocate from
/// it and free into it. Blocks from it can be freed through any of this
/// package's allocators, or with `free` in C.
///
/// Its pages are separate from the default heap's and other heaps', so
/// throwing it away does not leave holes in long-lived data.
pub const Heap = struct {
    ptr: *c.mi_heap_t,

    pub fn init() error{OutOfMemory}!Heap {
        return .{ .ptr = c.mi_heap_new() orelse return error.OutOfMemory };
    }

    /// Frees the heap and every block still allocated from it.
    ///
    /// No other thread may be using the heap at the same time, and nothing
    /// may hold on to its blocks after.
    pub fn deinit(self: Heap) void {
        c.mi_heap_destroy(self.ptr);
    }

    /// Frees the heap but not the blocks still allocated from it: they move
    /// to the default heap, and have to be freed one by one as usual.
    pub fn deinitKeepingBlocks(self: Heap) void {
        c.mi_heap_delete(self.ptr);
    }

    pub fn allocator(self: Heap) Allocator {
        return .{ .ptr = self.ptr, .vtable = &heap_vtable };
    }

    /// Whether `ptr` points into a block allocated from this heap.
    pub fn contains(self: Heap, ptr: *const anyopaque) bool {
        return c.mi_heap_contains(self.ptr, ptr);
    }

    /// Returns the heap's free memory to the OS where it can. `force` also
    /// goes through memory that mimalloc keeps around for reuse.
    pub fn collect(self: Heap, force: bool) void {
        c.mi_heap_collect(self.ptr, force);
    }
};

/// The size of the block `ptr` points into, from `ptr` to its end: at least
/// what was asked for, and what `resize` can grow it to.
pub fn usableSize(ptr: *const anyopaque) usize {
    return c.mi_usable_size(ptr);
}

/// The size mimalloc would actually hand out for a request of `size`.
/// Asking for this much instead wastes nothing.
pub fn goodSize(size: usize) usize {
    return c.mi_good_size(size);
}

/// Returns free memory to the OS where it can. `force` also goes through
/// memory that mimalloc keeps around for reuse, and is slower.
pub fn collect(force: bool) void {
    c.mi_collect(force);
}

/// The version of the mimalloc built in, as `major * 10000 + minor * 100 + patch`.
pub fn version() u32 {
    return @intCast(c.mi_version());
}

test {
    _ = @import("test.zig");
}
