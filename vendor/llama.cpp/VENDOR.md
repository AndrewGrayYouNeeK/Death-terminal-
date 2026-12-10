# llama.cpp / ggml (vendored)

- Upstream: https://github.com/ggml-org/llama.cpp
- Release v1.1.1, commit 731c011799cf4944c5655e333ff055c5b6a29902 (2026-12-04)
- License: MIT (LICENSE in this folder, unchanged)

Only what the CPU backend needs is copied: include/llama.h, ggml/include,
src/ (with src/models), ggml/src top-level sources, and ggml/src/ggml-cpu
(x86 and arm kernels, amx, tiled, llamafile). GPU backends, tools, tests,
Python and docs are left out. ggml/src/ggml-version.h and
src/llama-version.h are the CMake-generated headers, written by hand.
No upstream file is modified. build.zig (llamaLibrary) compiles it.

To update: download the new commit's tarball, copy the same paths, update
the two version headers and this file, and check the source list in
build.zig against src/CMakeLists.txt and ggml/src/ggml-cpu/CMakeLists.txt.
