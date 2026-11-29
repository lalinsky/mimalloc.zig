mimalloc 3.7.1, from https://github.com/microsoft/mimalloc/archive/refs/tags/v3.7.1.tar.gz

- sha256 of the tarball: 8bc9f820eaf3dad3509d7930d80c40512bc51e04989641f892ee64c46b7ab0d8

Only `include`, `src` and `LICENSE` are kept, without the `readme.md` files
and the Windows ETW manifests (`etw.man`, `etw-mimalloc.wprp`); `etw.h`, which
the sources include, stays. CMake files, docs, tests, IDE projects and
binaries are left out. The files are unmodified.

To upgrade, replace `include` and `src` with the new release's, delete the
same files, and check upstream's CMakeLists.txt for new defines or flags that
`build.zig` should mirror.
