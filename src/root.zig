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

    /// Statistics for this heap alone. The counts lag behind as described
    /// at `Stats`; `collect(false)` first brings this thread's up to date.
    pub fn stats(self: Heap) Stats {
        var s = statsHeader();
        std.debug.assert(c.mi_heap_stats_get(self.ptr, &s));
        return s;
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

/// mimalloc's runtime options, for `configure`. Each field is the option of
/// the same name, and `null` leaves it as it is: at its default, or as set
/// by the `MIMALLOC_<NAME>` environment variable.
///
/// For a smaller footprint, at some cost in speed:
///
/// ```zig
/// mimalloc.configure(.{ .purge_delay = 0, .allow_thp = .off, .page_full_retain = 0 });
/// ```
pub const Options = struct {
    /// Milliseconds to wait before returning freed memory to the OS: 0 does
    /// it immediately, -1 never. Default 1000.
    purge_delay: ?i32 = null,
    /// `purge_delay` is multiplied by this for memory in arenas, which is
    /// most of it. Default 4.
    arena_purge_mult: ?u32 = null,
    /// Returning memory to the OS decommits it, so the process's resident
    /// size goes down. With false it is only reset (`MADV_FREE`), which the
    /// OS reclaims when it needs to. Default true.
    purge_decommits: ?bool = null,
    /// The smallest free range returned to the OS, in bytes. Default the OS
    /// page size, or 2 MiB with `allow_thp = .on_no_split`.
    arena_purge_min_size: ?usize = null,
    /// Free ranges larger than this, in bytes, are returned to the OS
    /// immediately, ignoring `purge_delay`. Default 32 MiB on 64-bit.
    arena_purge_immediate_size: ?usize = null,
    /// Empty pages each thread keeps per size class instead of giving them
    /// back to the arenas; -1 keeps them all. Default 2.
    page_full_retain: ?i32 = null,
    /// Transparent huge pages, on Linux. Default `.on_no_split`, which never
    /// returns less than 2 MiB to the OS to keep them whole.
    allow_thp: ?Thp = null,
    /// Use large (2 or 4 MiB) OS pages. Default false.
    allow_large_os_pages: ?bool = null,
    /// Commit arena memory when it is reserved rather than when it is used.
    /// Default `.if_overcommit`.
    arena_eager_commit: ?Commit = null,
    /// Commit page memory only as it is used. Default false.
    page_commit_on_demand: ?bool = null,
    /// How much address space each new arena reserves, in bytes. Default
    /// 1 GiB on 64-bit.
    arena_reserve: ?usize = null,
    /// Use at most this many NUMA nodes; 0 uses all. Default 0.
    use_numa_nodes: ?u32 = null,
    /// Also collect a thread's heap after this many allocations that miss
    /// the fast path. Default 10000.
    generic_collect: ?u32 = null,
    /// Print statistics when the process exits. Default false.
    show_stats: ?bool = null,
    /// Print error messages. Default false (true with `debug`).
    show_errors: ?bool = null,
    /// Print verbose messages. Default false.
    verbose: ?bool = null,
    /// Print at most this many errors. Default 32.
    max_errors: ?u32 = null,
    /// Print at most this many warnings. Default 32.
    max_warnings: ?u32 = null,
    /// Each thread counts its own statistics and adds them to the totals
    /// `stats` reads once this many bytes have been allocated or freed, and
    /// when it collects or exits; 0 only then. Default 4 MiB.
    stats_merge_threshold: ?usize = null,

    pub const Thp = enum(u2) {
        off = 0,
        on = 1,
        /// As `on`, and avoid splitting huge pages when returning memory.
        on_no_split = 2,
    };

    pub const Commit = enum(u2) {
        off = 0,
        on = 1,
        /// On OSes that overcommit, like Linux.
        if_overcommit = 2,
    };
};

/// Sets mimalloc's runtime options, those that are not `null` in `options`.
///
/// Call it first thing in `main`. Most options are read as they are used,
/// but `page_full_retain` is read when a thread's heap is created, and
/// `allow_thp = .off` stops huge pages only for memory allocated after.
/// With `-Doverride`, libc allocates before `main`; the environment
/// variables (`MIMALLOC_PURGE_DELAY=0` and so on) apply from the start.
pub fn configure(options: Options) void {
    const info = @typeInfo(Options).@"struct";
    inline for (info.field_names) |name| {
        if (@field(options, name)) |value| {
            const option = @field(c, "mi_option_" ++ name);
            const T = @TypeOf(value);
            const long: c_long = switch (@typeInfo(T)) {
                .bool => @intFromBool(value),
                .@"enum" => @backingInt(value),
                else => if (T == usize) size: {
                    // mimalloc keeps most sizes in KiB, to fit in a long.
                    const in_kib = comptime !std.mem.eql(u8, name, "stats_merge_threshold");
                    const n = if (in_kib) std.math.divCeil(usize, value, 1024) catch unreachable else value;
                    break :size @intCast(@min(n, std.math.maxInt(c_long)));
                } else @intCast(value),
            };
            c.mi_option_set(option, long);
        }
    }
}

/// mimalloc's statistics, as `mimalloc-stats.h` defines them.
///
/// Gauges (`allocated`, `committed`, `reserved`, `pages`, `threads`, ...)
/// have `current`, `peak` and `total` since the process started; counters
/// (`malloc_count`, `free_count`, `freed`, `purged`, `mmap_calls`, ...) have
/// only `total`. `malloc_bins` and `page_bins` are by size class, which
/// `binSize` gives the block size of. Some fields are mimalloc's internals,
/// and the `segments` ones are always zero in mimalloc 3.
///
/// Allocations and frees (`allocated`, `malloc_count`, `free_count`,
/// `freed`, the bins) are counted in batches, which keeps them cheap:
///
/// - each page counts its own, and adds them to its thread's counts when it
///   fills up, gets emptied or is collected;
/// - each thread adds its counts to the shared ones every 4 MiB allocated
///   or freed (`stats_merge_threshold` in `Options`), and when it collects
///   or exits. The thread reading the statistics adds its own first.
///
/// So these lag behind, by more for small and recent activity, and are for
/// trends. `collect(false)` first brings the calling thread's up to date.
/// Memory mimalloc gets from and returns to the OS (`reserved`,
/// `committed`, `purged`, the calls) is counted as it happens.
pub const Stats = c.mi_stats_t;

fn statsHeader() Stats {
    return .{ .size = @sizeOf(Stats), .version = c.MI_STAT_VERSION };
}

/// mimalloc's statistics for the whole process: all heaps together.
pub fn stats() Stats {
    var s = statsHeader();
    std.debug.assert(c.mi_stats_get(&s));
    return s;
}

/// The largest block size in size class `bin` of `Stats.malloc_bins` and
/// `Stats.page_bins`.
pub fn binSize(bin: usize) usize {
    return c.mi_stats_get_bin_size(bin);
}

/// What the OS reports about the process. A field is `null` where the OS
/// does not tell.
pub const ProcessInfo = struct {
    /// Milliseconds since the process started.
    elapsed_ms: u64,
    /// Milliseconds of CPU time spent in the process and in the kernel.
    user_ms: ?u64,
    system_ms: ?u64,
    /// Resident memory now, in bytes. Only on macOS and Windows: elsewhere
    /// `stats().committed.current` is the closest.
    current_rss: ?usize,
    /// The most resident memory at any time, in bytes.
    peak_rss: ?usize,
    /// Page faults: on Windows all, elsewhere only those that read from disk.
    page_faults: ?u64,
};

pub fn processInfo() ProcessInfo {
    const builtin = @import("builtin");
    const os = builtin.os.tag;
    const has_rusage = !(builtin.cpu.arch.isWasm() or os == .emscripten);
    const has_rss = os.isDarwin() or os == .windows;

    var elapsed: usize = 0;
    var user: usize = 0;
    var system: usize = 0;
    var current_rss: usize = 0;
    var peak_rss: usize = 0;
    var faults: usize = 0;
    c.mi_process_info(&elapsed, &user, &system, &current_rss, &peak_rss, null, null, &faults);
    return .{
        .elapsed_ms = elapsed,
        .user_ms = if (has_rusage) user else null,
        .system_ms = if (has_rusage) system else null,
        .current_rss = if (has_rss) current_rss else null,
        .peak_rss = if (has_rusage) peak_rss else null,
        .page_faults = if (has_rusage) faults else null,
    };
}

/// The version of the mimalloc built in, as `major * 10000 + minor * 100 + patch`.
pub fn version() u32 {
    return @intCast(c.mi_version());
}

test {
    _ = @import("test.zig");
}
