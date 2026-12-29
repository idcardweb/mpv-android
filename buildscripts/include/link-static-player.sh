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
    revision=$(git -C buildscripts/deps/mpv rev-parse --verify HEAD)
    printf 'mpv=%s\n' "$revision"
    printf 'ffmpeg=%s\nuavs3d=%s\ndav1d=%s\nlibass=%s\nlibplacebo=%s\n' \
        "$FFMPEG_GIT_COMMIT" "$v_ci_uavs3d" "$DAV1D_GIT_COMMIT" "$LIBASS_GIT_COMMIT" "$LIBPLACEBO_GIT_COMMIT"
    printf 'meson=%s\n' "$(meson --version)"
    clang --version
} > "$out/source-revisions.txt"
(
    cd "$out"
    sha256sum jniLibs/armeabi-v7a/libfongmi_player.so jniLibs/arm64-v8a/libfongmi_player.so > SHA256SUMS
)
