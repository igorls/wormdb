#!/usr/bin/env bash
# Packs one release target into an archive.
#
#   scripts/package-release.sh <name> <zig install prefix> <output folder>
#
# <name> is the target as it appears in the archive, such as linux-x86_64. A
# missing file stops the script, so a release cannot ship without a promised part.
set -euo pipefail

name=${1:?target name}
prefix=${2:?zig install prefix}
out=${3:?output folder}
root=$(cd "$(dirname "$0")/.." && pwd)
pkg="wormdb-$name"

mkdir -p "$out"
out=$(cd "$out" && pwd)
stage=$(mktemp -d)
trap 'rm -rf "${stage:?}"' EXIT
dir="$stage/$pkg"
mkdir -p "$dir/licenses"

case "$name" in
  windows-*)
    cp "$prefix/bin/wormdb.exe" "$prefix/bin/wormdb-sst.exe" "$dir/"
    cp "$prefix/bin/wormdb_ffi.dll" "$prefix/lib/wormdb_ffi.lib" "$dir/"
    ;;
  macos-*)
    cp "$prefix/bin/wormdb" "$prefix/bin/wormdb-sst" "$prefix/lib/libwormdb_ffi.dylib" "$dir/"
    ;;
  linux-*)
    cp "$prefix/bin/wormdb" "$prefix/bin/wormdb-sst" "$prefix/lib/libwormdb_ffi.so" "$dir/"
    ;;
  *)
    echo "unknown target: $name" >&2
    exit 1
    ;;
esac

cp "$root/ffi/wormdb.h" "$root/examples/local.json" "$root/LICENSE" "$root/THIRD_PARTY_NOTICES.md" "$dir/"

# The binaries contain MeshGuard and parts of Zig's standard library, and on
# Windows also the MinGW-w64 runtime that Zig bundles.
zig_lib=$(zig env | sed -n 's/^ *\.lib_dir = "\(.*\)",$/\1/p' | sed 's#\\\\#/#g')
cp "$root/deps/meshguard/LICENSE" "$dir/licenses/meshguard.txt"
cp "$zig_lib/../LICENSE" "$dir/licenses/zig.txt"
case "$name" in
  windows-*) cp "$zig_lib/libc/mingw/COPYING" "$dir/licenses/mingw-w64.txt" ;;
esac

cd "$stage"
case "$name" in
  windows-*)
    archive="$out/$pkg.zip"
    rm -f "$archive"
    # The tar that ships with Windows is bsdtar, which writes zip files.
    "$(cygpath -u "$SYSTEMROOT")/System32/tar.exe" -a -cf "$(cygpath -m "$archive")" "$pkg"
    ;;
  *)
    archive="$out/$pkg.tar.gz"
    if tar --version | grep -q GNU; then
      tar --owner=0 --group=0 --numeric-owner -czf "$archive" "$pkg"
    else
      COPYFILE_DISABLE=1 tar --uid 0 --gid 0 -czf "$archive" "$pkg"
    fi
    ;;
esac
echo "$archive"
