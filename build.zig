const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const t = target.result;

    const override = b.option(bool, "override", "Replace malloc, free and the rest of the C allocation functions with mimalloc's (default: false)") orelse false;
    const secure = b.option(bool, "secure", "Build with mimalloc's security mitigations: guard pages, randomized allocation, encoded free lists, double-free detection (MI_SECURE=4, default: false)") orelse false;
    const debug = b.option(Debug, "debug", "mimalloc's own assertions: off, assert, internal or full (default: off)") orelse .off;

    if (override and t.os.tag == .windows) {
        // On Windows mimalloc replaces malloc either in a DLL, together with
        // the mimalloc-redirect DLL, or statically against MSVC's static CRT.
        // Zig links the CRT as a DLL, whose own allocations would still come
        // from its heap and then be freed by mimalloc.
        std.debug.panic("-Doverride is not supported on Windows", .{});
    }
    if (override and @import("builtin").zig_version.order(.{ .major = 0, .minor = 17, .patch = 1 }) == .lt) {
        // Zig 0.17.0 sends Zig code's calls to malloc and free to the libc
        // implementation Zig bundles (for musl, when optimizing), while C code
        // gets mimalloc's, so memory can be freed by the wrong allocator.
        std.debug.panic("-Doverride needs Zig 0.17.1 or newer", .{});
    }

    // mimalloc is built optimized even in Debug builds: a debug mimalloc is
    // slow and there is nothing in it to step through when debugging your
    // own code. `-Ddebug` turns its assertions on, at any optimization level.
    const c_mod = b.createModule(.{
        .target = target,
        .optimize = if (optimize == .debug) .fast else optimize,
        .link_libc = true,
        // As upstream's own builds. UBSan's checks would sit on every
        // allocation's fast path.
        .sanitize_c = .off,
    });
    c_mod.addIncludePath(b.path("vendor/mimalloc/include"));

    var flags: std.ArrayList([]const u8) = .empty;
    flags.appendSlice(b.allocator, &.{
        "-std=gnu11",
        "-fvisibility=hidden",
        "-Wno-unknown-pragmas",
        "-Wno-date-time",
    }) catch @panic("OOM");

    switch (debug) {
        .off => {
            c_mod.addCMacro("NDEBUG", "1");
            c_mod.addCMacro("MI_BUILD_RELEASE", "1");
        },
        else => c_mod.addCMacro("MI_DEBUG", b.fmt("{d}", .{@backingInt(debug)})),
    }
    if (secure) c_mod.addCMacro("MI_SECURE", "4");

    if (t.abi.isMusl()) {
        c_mod.addCMacro("MI_LIBC_MUSL", "1");
        // What upstream's CMake build uses for its static library on musl.
        flags.append(b.allocator, "-ftls-model=local-dynamic") catch @panic("OOM");
    } else if (t.os.tag != .windows and !t.cpu.arch.isWasm()) {
        // The thread-local heap pointer is on every malloc's fast path.
        flags.append(b.allocator, "-ftls-model=initial-exec") catch @panic("OOM");
    }

    if (override) {
        c_mod.addCMacro("MI_MALLOC_OVERRIDE", "1");
        // As upstream: mimalloc defines malloc itself, so the compiler must
        // not assume it knows what malloc does.
        flags.append(b.allocator, "-fno-builtin-malloc") catch @panic("OOM");
        if (t.os.tag.isDarwin()) {
            // As upstream's CMake build. Interposing only works from a dylib;
            // linked statically, mimalloc registers itself as the default
            // malloc zone, which libSystem's malloc and free go through.
            c_mod.addCMacro("MI_OSX_ZONE", "1");
            c_mod.addCMacro("MI_OSX_INTERPOSE", "1");
        }
    }

    // static.c is upstream's single-file build: it includes every other
    // source, and the platform's own primitives, so there is nothing to list.
    c_mod.addCSourceFile(.{
        .file = b.path("vendor/mimalloc/src/static.c"),
        .flags = flags.items,
    });

    if (t.os.tag == .windows) {
        for ([_][]const u8{ "advapi32", "bcrypt", "psapi" }) |lib| {
            c_mod.linkSystemLibrary(lib, .{});
        }
    }

    // An object rather than a static library: the linker takes all of it,
    // so with `-Doverride` its malloc is the one the program gets, wherever
    // the library comes in the link order and whether or not anything calls
    // mimalloc directly.
    const obj = b.addObject(.{
        .name = "mimalloc",
        .root_module = c_mod,
    });

    // The statistics header includes mimalloc.h, so this is the whole API.
    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("vendor/mimalloc/include/mimalloc-stats.h"),
        .target = target,
        .optimize = optimize,
    });

    const options = b.addOptions();
    options.addOption(bool, "override", override);
    // Padded blocks cannot be resized in place; the tests need to know.
    options.addOption(bool, "padding", secure or debug != .off);

    const mod = b.addModule("mimalloc", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = translate_c.createModule() }},
    });
    mod.addObject(obj);
    mod.addOptions("build_options", options);

    const emit_test_bin = b.option(bool, "emit-test-bin", "Build the test binary into zig-out/bin without running it, for running elsewhere") orelse false;
    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run unit tests");
    if (emit_test_bin) {
        test_step.dependOn(&b.addInstallArtifact(tests, .{}).step);
    } else {
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}

/// MI_DEBUG levels.
const Debug = enum(u8) {
    off = 0,
    /// mi_assert: checks on arguments and states, cheap.
    assert = 1,
    /// mi_assert_internal: also the allocator's own invariants.
    internal = 2,
    /// mi_assert_expensive: also walks heaps and pages, slow.
    full = 3,
};
