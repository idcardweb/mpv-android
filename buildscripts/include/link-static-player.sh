#!/usr/bin/env bash
# Called by ci.sh after both native prefixes have been built.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
. buildscripts/include/depinfo.sh
ndk="$PWD/buildscripts/sdk/android-ndk-${v_ndk}"
[[ -f "$ndk/source.properties" ]]
shopt -s nullglob
bins=("$ndk"/toolchains/llvm/prebuilt/*/bin)
if [[ ${#bins[@]} != 1 ]]; then
    echo 'Expected exactly one installed NDK toolchain' >&2
    exit 1
fi
export PATH="${bins[0]}:$PATH"
out="$PWD/static-output"
rm -rf -- "$out"
mkdir -p "$out"
ANDROID_NDK_ROOT="$ndk" python3 buildscripts/include/static-player.py "${bins[0]}" "$out"
cp "$ndk/source.properties" "$out/ndk-source.properties"
cp buildscripts/include/depinfo.sh "$out/dependency-versions.txt"
{
    printf 'mpv-android=%s\n' "$(git rev-parse HEAD)"
    for dep in mpv ffmpeg uavs3d dav1d libass libplacebo libaribcaption libxml2 libbluray fontconfig freetype2 fribidi harfbuzz unibreak libarchive bzip2 xz zstd libdvdread libdvdnav curl mbedtls libiconv; do
        revision=$(git -C "buildscripts/deps/$dep" rev-parse HEAD)
        printf '%s=%s\n' "$dep" "$revision"
    done
    printf 'meson=%s\n' "$(meson --version)"
    clang --version
} > "$out/source-revisions.txt"
(
    cd "$out"
    sha256sum jniLibs/*/libfongmi_player.so > SHA256SUMS
)
