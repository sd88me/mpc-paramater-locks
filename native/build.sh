#!/bin/sh
# Build the Step Lock native helper for MPC standalone hardware. Needs Docker with ARM emulation.
#   steplock_native_2_arm64.so  64-bit ARM (e.g. MPC Live III and other aarch64 models)
#   steplock_native_2_armhf.so  32-bit ARM (e.g. Akai Force and older models)
# The script tries both; the one that does not match the device simply fails to load.
# The number is the helper version: MPC keeps a loaded library by path, so a changed helper gets a new name.
set -e
cd "$(dirname "$0")"
FLAGS="-O2 -Wall -Wextra -shared -fPIC -fvisibility=hidden"
docker run --rm --platform linux/arm64 -v "$PWD":/src -w /src arm64v8/gcc:12-bookworm \
    sh -c "gcc $FLAGS -o steplock_native_2_arm64.so steplock_native.c -lz"
docker run --rm --platform linux/arm/v7 -v "$PWD":/src -w /src arm32v7/gcc:11-bullseye \
    sh -c "gcc $FLAGS -o steplock_native_2_armhf.so steplock_native.c -lz"
