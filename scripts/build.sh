#!/usr/bin/env bash
# Build a JETLS.jl sysimage and stage it as build/<asset>.zip.
# Runs untrusted upstream code (Pkg.instantiate, package precompile,
# create_sysimage) — must NOT have GH_TOKEN in the environment.

set -euo pipefail

VERSION=${VERSION:-""}
PLATFORM_TAG=${PLATFORM_TAG:-linux-x64}

if [[ -z "$VERSION" && -f UPSTREAM_VERSION ]]; then
    VERSION=$(tr -d '[:space:]' < UPSTREAM_VERSION)
fi

if [[ ! "$VERSION" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    echo "build.sh: invalid VERSION '$VERSION' (expected YYYY-MM-DD)" >&2
    exit 1
fi

ASSET_NAME="jetls-sysimage-${VERSION}-${PLATFORM_TAG}.zip"

# Use a relative path so bash and Julia (which on Windows is a native
# binary that does not share Git Bash's /tmp mapping) resolve to the
# same physical location.
WORK="build"
rm -rf "$WORK"
mkdir -p "$WORK"

SRC_DIR="$WORK/jetls-src"
case "$PLATFORM_TAG" in
    win-*)
        SYSIMG_NAME="jetls.dll"
        SHIM_NAME="jetls.cmd"
        ;;
    *)
        SYSIMG_NAME="jetls.so"
        SHIM_NAME="jetls"
        ;;
esac
SYSIMG_PATH="$WORK/$SYSIMG_NAME"

git clone --depth 1 --branch "$VERSION" https://github.com/aviatesk/JETLS.jl "$SRC_DIR"

# Resolve JETLS's own deps (its [sources] in Project.toml are honored
# because we activate the cloned source as the project).
julia --startup-file=no --project="$SRC_DIR" -e 'using Pkg; Pkg.instantiate()'

# Snapshot Project/Manifest before the sysimage build, so the shipped pair
# is as Pkg.instantiate() left it whatever the build does to the project
# afterwards.
SNAP_DIR="$WORK/snap"
mkdir -p "$SNAP_DIR"
cp "$SRC_DIR/Project.toml" "$SRC_DIR/Manifest.toml" "$SNAP_DIR/"

# PackageCompiler lives in its own environment and is pointed at the JETLS
# project. Adding it to that project instead would make the build depend on
# Pkg re-resolving upstream's environment.
PC_ENV="$WORK/pc-env"

# Compile the sysimage with a single image-compilation thread. Julia defaults
# JULIA_IMAGE_THREADS to half the logical cores, i.e. 2 on the 4-core
# ubuntu-latest and windows-latest runners, and peak memory grows with it:
# for JETLS.jl 2026-12-03 the linux build passed 12G within minutes on 2
# threads and peaked near 10G on 1. The 16G linux runner has only a fixed 3G
# swap, and release builds on 2 threads ended with the runner losing contact
# and the job log lost. macOS (3 cores) already compiles on 1 thread; Windows
# got through 2 threads by growing its page file. One thread trades a longer
# compile for headroom on every platform.
export JULIA_IMAGE_THREADS=1

julia --startup-file=no --project="$PC_ENV" -e "
using Pkg
Pkg.add(\"PackageCompiler\")
using PackageCompiler
# cpu_target=\"generic\" makes the sysimage portable across CPUs of the
# same arch. The richer default_app_cpu_target() emits a multi-target
# image with clone_all that doubles or triples LLVM IR memory and
# OOM-kills the 16GB ubuntu-latest runner mid-compile.
create_sysimage([:JETLS]; project=abspath(\"$SRC_DIR\"), sysimage_path=\"$SYSIMG_PATH\", cpu_target=\"generic\")
"

STAGE="$WORK/stage"
mkdir -p "$STAGE/bin" "$STAGE/lib" "$STAGE/share/jetls"

cp "bin/$SHIM_NAME" "$STAGE/bin/$SHIM_NAME"
chmod +x "$STAGE/bin/$SHIM_NAME"
cp "$SYSIMG_PATH" "$STAGE/lib/$SYSIMG_NAME"
cp "$SNAP_DIR/Project.toml" "$SNAP_DIR/Manifest.toml" "$STAGE/share/jetls/"

# Record the Julia that built this sysimage, so a consumer can pick a matching
# one: a sysimage links against libjulia.<major>.<minor> and will not load on
# anything else. The manifest shipped next to this cannot stand in for it —
# Pkg.instantiate() leaves julia_version at whatever resolved the manifest and
# only warns on a mismatch, so it would report upstream's resolver version if
# JETLS.jl ever starts committing a Manifest.toml.
julia --startup-file=no -e 'print(VERSION)' > "$STAGE/share/jetls/JULIA_VERSION"

ZIP_ABS="$PWD/$WORK/$ASSET_NAME"
(cd "$STAGE" && zip -r "$ZIP_ABS" .)

echo "build.sh: produced $WORK/$ASSET_NAME"
