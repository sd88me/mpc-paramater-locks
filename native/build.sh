#!/bin/sh
# Build the Step Lock native helper for MPC standalone (aarch64, glibc). Needs Docker with arm64 emulation.
set -e
cd "$(dirname "$0")"
docker run --rm --platform linux/arm64 -v "$PWD":/src -w /src arm64v8/gcc:12-bookworm \
    gcc -O2 -Wall -Wextra -shared -fPIC -fvisibility=hidden -o steplock_native_2.so steplock_native.c -lz
