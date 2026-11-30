[mimalloc](https://github.com/microsoft/mimalloc) for Zig, as a `std.mem.Allocator` and, optionally, as `malloc`.

It builds mimalloc 3.7.1 from vendored sources with the Zig build system, so
there is nothing to install and cross-compiling works, on every platform
mimalloc supports: Linux (glibc and musl), macOS, Windows, the BSDs and WASI.

## Installation

Requires Zig 0.17, and 0.17.1 for replacing malloc.

```sh
zig fetch --save "git+https://github.com/lalinsky/mimalloc.zig"
```

```zig
const mimalloc = b.dependency("mimalloc", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("mimalloc", mimalloc.module("mimalloc"));
```

## Usage

```zig
const mimalloc = @import("mimalloc");

const gpa = mimalloc.allocator;
const buf = try gpa.alloc(u8, 4096);
defer gpa.free(buf);
```

`allocator` uses mimalloc's default heap and works from any thread.

- `resize` succeeds in place up to the size mimalloc actually handed out,
  which is the request rounded up to its size class (`usableSize` tells).
- `remap` shrinks with realloc, which keeps a block that is still at least
  half used and otherwise moves it to a smaller one. It grows only in place:
  moving would be malloc, copy and free anyway, and the caller knows how
  much of the old memory is in use and needs copying, where realloc copies
  all of it. `ArrayList` copies only its items.

### Heaps

```zig
var heap = try mimalloc.Heap.init();
defer heap.deinit();
const a = heap.allocator();
```

A `Heap` is a heap of its own, and `deinit` frees it with everything still
in it. It is for allocations that die together, like
`std.heap.ArenaAllocator`, but:

- blocks can be freed and resized one at a time, and the memory is reused;
- it is thread-safe: any thread can allocate from it and free into it;
- its pages are separate from other heaps', so throwing it away does not
  leave long-lived data fragmented.

`deinitKeepingBlocks` frees the heap but moves the blocks still in it to the
default heap instead, to be freed as usual. Blocks from any heap can be freed
with any of this package's allocators, or with `free` in C.

No other thread may use a heap while it is being deinitialized.

### Tuning

```zig
pub fn main() !void {
    mimalloc.configure(.{ .purge_delay = 0, .allow_thp = .off });
    // ...
}
```

`configure` sets mimalloc's runtime options; fields left `null` stay at
their defaults or at what the `MIMALLOC_<NAME>` environment variables say.

By default mimalloc favors speed over a small footprint: it returns freed
memory to the OS only after about 4 seconds (`purge_delay` times
`arena_purge_mult`), and on Linux never in pieces under 2 MiB, to keep
transparent huge pages whole. It does so only while the program allocates
or frees, with no thread of its own, so an idle program keeps what it has
until it calls `collect`. To keep less:

- `.purge_delay = 0` returns memory as soon as it is free;
- `.allow_thp = .off` returns it in OS pages instead of 2 MiB;
- `.page_full_retain = 0` keeps no empty pages in each thread's heap.

Call `configure` first thing in `main`. With `override`, libc allocates
before `main`, and the environment variables (`MIMALLOC_PURGE_DELAY=0`,
`MIMALLOC_SHOW_STATS=1`) apply from the very start.

### Statistics

```zig
const s = mimalloc.stats();
// s.allocated.current: bytes in live blocks
// s.committed.current: bytes mimalloc holds from the OS
// s.malloc_count.total, s.free_count.total, s.purged.total, ...
const info = mimalloc.processInfo();
// info.peak_rss, info.user_ms, ...
```

`stats` is mimalloc's statistics for the whole process, `Heap.stats` for one
heap, as mimalloc's own `mi_stats_t`: gauges with current, peak and total
values, counters with a total, and allocations by size class. The gap between `committed` and `allocated` is memory mimalloc
keeps cached.

Allocations and frees are counted in batches, per page and then per thread,
so those figures lag behind and are for trends; `collect(false)` brings the
calling thread's up to date. What mimalloc gets from and returns to the OS
is counted as it happens.

`processInfo` is what the OS reports: CPU time, peak RSS and page faults, and
current RSS on macOS and Windows only. A field the OS does not report is
`null`.

### The rest

`usableSize`, `goodSize`, `collect` and `version` wrap the mimalloc
functions of the same name. The whole C API is in `mimalloc.c`.

## Replacing malloc

```zig
const mimalloc = b.dependency("mimalloc", .{
    .target = target,
    .optimize = optimize,
    .override = true,
});
exe.root_module.addImport("mimalloc", mimalloc.module("mimalloc"));
```

With `.override = true`, mimalloc also defines `malloc`, `free`, `calloc`,
`realloc`, `posix_memalign`, `aligned_alloc`, `strdup` and the rest, and the
program gets those instead of libc's. That covers C code linked into it,
libc's own allocations, and `std.heap.c_allocator`. Nothing has to call the
Zig API; importing the module is enough.

- Linux and the BSDs: mimalloc's definitions take precedence over libc's,
  whether it is linked statically (musl) or dynamically (glibc).
- macOS: mimalloc becomes the default malloc zone, which libSystem's malloc
  and free go through.
- Zig 0.17.0: not supported, and the build stops with an error. With musl
  and optimizations on, it sends Zig code's malloc and free calls to the
  libc Zig bundles, not to mimalloc.
- Windows: not supported, and the build stops with an error. Zig links the C
  runtime as a DLL, which would keep allocating from its own heap.

## Options

| Option | Default | |
|---|---|---|
| `override` | `false` | Replace malloc, as above. |
| `secure` | `false` | mimalloc's security mitigations: guard pages, randomized allocation, encoded free lists, double-free detection. Usually about 10% slower, per upstream. |
| `debug` | `.off` | mimalloc's own assertions: `.assert`, `.internal` or `.full`. |

mimalloc itself is always built optimized, even in Debug builds: a debug
mimalloc is slow and there is nothing in it to step through when debugging
your own code. To check the allocator, use `debug`. With `secure` or
`debug`, blocks get padding to detect overflows, and `resize` then never
succeeds.

## License

MIT for this wrapper. mimalloc is under the [MIT license](vendor/mimalloc/LICENSE),
copyright Microsoft Corporation and Daan Leijen.
