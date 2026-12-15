FROM docker.io/library/alpine:3.21
# One-time builder image: the Zig toolchain baked in, so release builds
# need nothing mounted but the source tree.
ADD zig.tar.zst /opt/
ENV PATH=/opt/zig-0.17.1:$PATH
