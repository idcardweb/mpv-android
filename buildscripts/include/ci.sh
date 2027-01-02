#!/bin/bash -e
set -Eeuo pipefail
# Execute relative to this script, not the caller's working directory.
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. ./include/depinfo.sh

msg() { printf '==> %s\n' "$1"; }
ffmpeg_repository=${FFMPEG_GIT_URL:-https://github.com/FongMi/FFmpeg.git}
dav1d_repository=${DAV1D_GIT_URL:-https://github.com/videolan/dav1d}
libass_repository=${LIBASS_GIT_URL:-https://github.com/libass/libass}
libplacebo_repository=${LIBPLACEBO_GIT_URL:-https://github.com/FongMi/libplacebo.git}
resolve_ci_commit() {
    local commit=$1 repository=$2 branch=$3 name=$4 result
    if [[ -z "$commit" ]]; then
        result=$(git ls-remote --exit-code "$repository" "refs/heads/$branch")
        [[ $(printf '%s\n' "$result" | grep -c .) == 1 ]]
        commit=${result%%[[:space:]]*}
    fi
    [[ "$commit" =~ ^[0-9a-fA-F]{40}$ ]] || { echo "Invalid $name commit: $commit" >&2; return 1; }
    printf '%s\n' "$commit" | tr '[:upper:]' '[:lower:]'
}
validate_base_prefix() {
    local arch lib
    for arch in $MPV_ANDROID_ARCHES; do
        if [[ ${MPV_ANDROID_STATIC_PLAYER:-0} == 1 ]]; then
            for lib in avdevice avfilter avformat avcodec swresample swscale avutil; do
                [[ -s "prefix/$arch/lib/lib$lib.a" && -s "prefix/$arch/lib/pkgconfig/lib$lib.pc" ]] || return 1
            done
        else
            [[ -s "prefix/$arch/lib/libffmpeg.so" ]] || return 1
        fi
        [[ -s "prefix/$arch/lib/libshaderc.a" && -s "prefix/$arch/lib/liblcms2.a" &&
           -s "prefix/$arch/lib/pkgconfig/lcms2.pc" &&
           -s "prefix/$arch/share/licenses/lcms2/LICENSE" ]] || return 1
    done
}
validate_libplacebo() {
    local root=$1 arch installed
    for arch in $MPV_ANDROID_ARCHES; do
        installed="$root/$arch/usr/local"
        [[ -s "$installed/lib/libplacebo.a" && -s "$installed/lib/pkgconfig/libplacebo.pc" &&
           -s "$installed/include/libplacebo/config.h" &&
           -s "$installed/share/licenses/libplacebo/LICENSE" ]] || return 1
        grep -Eq '^#define PL_HAVE_LCMS 1([[:space:]]|$)' "$installed/include/libplacebo/config.h" || return 1
    done
}
fetch_prefix() {
    [[ ${CACHE_MODE:-} == folder && -n ${CACHE_FOLDER:-} && -d "${CACHE_FOLDER:-/nonexistent}" && -f "$CACHE_FOLDER/id.txt" &&
       $(cat "$CACHE_FOLDER/id.txt") == "$ci_cache_id" ]] || return 1
    if tar -xzf - -C prefix <"$CACHE_FOLDER/data.tgz" && validate_base_prefix; then
        msg "Restored base prefix ($ci_cache_id)"
        return 0
    fi
    rm -rf prefix
    mkdir -p prefix
    return 1
}
build_prefix() {
    msg "Building the dependency prefix"
    IN_CI=1 ./include/download-deps.sh base
    for arch in $MPV_ANDROID_ARCHES; do ./buildall.sh --arch "$arch" --only-deps mpv-base; done
    validate_base_prefix
    if [[ ${CACHE_MODE:-} == folder && -n ${CACHE_FOLDER:-} && -d "$CACHE_FOLDER" && -w "$CACHE_FOLDER" ]]; then
        tar -czf - -C prefix . >"$CACHE_FOLDER/data.tgz"
        printf '%s\n' "$ci_cache_id" >"$CACHE_FOLDER/id.txt"
    fi
}
install_libplacebo() (
    local stage arch cache=${LIBPLACEBO_CACHE_FOLDER:-}
    stage=$(mktemp -d)
    trap 'rm -rf "$stage"' EXIT
    if [[ ${CACHE_MODE:-} == folder && -n "$cache" && -d "$cache" && -f "$cache/id.txt" &&
          $(cat "$cache/id.txt") == "$libplacebo_cache_id" ]] &&
       tar -xzf - -C "$stage" <"$cache/data.tgz" && validate_libplacebo "$stage"; then
        msg 'Restored static libplacebo'
    else
        rm -rf "$stage"
        mkdir -p "$stage"
        IN_CI=1 ./include/download-deps.sh libplacebo
        for arch in $MPV_ANDROID_ARCHES; do LIBPLACEBO_DESTDIR="$stage/$arch" ./buildall.sh --arch "$arch" -n libplacebo; done
        validate_libplacebo "$stage"
        if [[ ${CACHE_MODE:-} == folder && -n "$cache" && -d "$cache" && -w "$cache" ]]; then
            tar -czf - -C "$stage" . >"$cache/data.tgz"
            printf '%s\n' "$libplacebo_cache_id" >"$cache/id.txt"
        fi
    fi
    for arch in $MPV_ANDROID_ARCHES; do cp -a "$stage/$arch/usr/local/." "prefix/$arch/"; done
)
export WGET="wget --progress=bar:force"
: "${MPV_GIT_URL:=https://github.com/FongMi/mpv.git}"
: "${MPV_ANDROID_ARCHES:=armv7l arm64}"
[[ ${MPV_ANDROID_STATIC_PLAYER:-0} == 1 ]] || { echo 'This replacement ci.sh is for the static workflow only' >&2; exit 1; }
case ${1:-} in install|export|build) ;; *) echo 'Usage: ci.sh install|build' >&2; exit 1 ;; esac
FFMPEG_GIT_COMMIT=$(resolve_ci_commit "${FFMPEG_GIT_COMMIT:-}" "$ffmpeg_repository" "$v_ci_ffmpeg" FFmpeg)
DAV1D_GIT_COMMIT=$(resolve_ci_commit "${DAV1D_GIT_COMMIT:-}" "$dav1d_repository" "$v_ci_dav1d" dav1d)
LIBASS_GIT_COMMIT=$(resolve_ci_commit "${LIBASS_GIT_COMMIT:-}" "$libass_repository" "$v_ci_libass" libass)
LIBPLACEBO_GIT_COMMIT=$(resolve_ci_commit "${LIBPLACEBO_GIT_COMMIT:-}" "$libplacebo_repository" "$v_ci_libplacebo" libplacebo)
export FFMPEG_GIT_COMMIT DAV1D_GIT_COMMIT LIBASS_GIT_COMMIT LIBPLACEBO_GIT_COMMIT
prefix_recipe_manifest=$(for recipe in buildall.sh include/*.sh include/*.py patches/*.patch scripts/*.sh; do
    [[ -f "$recipe" ]] || continue
    case "$recipe" in
        include/ci.sh|include/static-player.py|include/link-static-player.sh|scripts/libplacebo.sh|scripts/mpv.sh|scripts/mpv-android.sh|patches/mpv-android-vulkan-loader.patch|patches/mpv-android-shutdown-trace-v3.patch) continue ;;
    esac
    sha256sum "$recipe" || exit 1
done)
prefix_recipe_id=$(printf '%s\n' "$prefix_recipe_manifest" | sha256sum)
prefix_recipe_id=${prefix_recipe_id%%[[:space:]]*}
native_source_id=$(printf '%s\n' "$FFMPEG_GIT_COMMIT" "$DAV1D_GIT_COMMIT" "$LIBASS_GIT_COMMIT" "$LIBPLACEBO_GIT_COMMIT" "$v_ci_uavs3d" | sha256sum)
native_source_id=${native_source_id%%[[:space:]]*}
ci_cache_id=$(printf '%s\n' "ndk=$v_ndk_n" "source=$native_source_id" "recipes=$prefix_recipe_id" "arch=$MPV_ANDROID_ARCHES" 'static-player=1' | sha256sum)
ci_cache_id="prefix-static-${ci_cache_id%%[[:space:]]*}-${MPV_ANDROID_ARCHES// /_}"
libplacebo_recipe=$(sha256sum scripts/libplacebo.sh)
libplacebo_cache_id=$(printf '%s\n' "$ci_cache_id" "$LIBPLACEBO_GIT_COMMIT" "$libplacebo_recipe" | sha256sum)
libplacebo_cache_id="prefix-libplacebo-${libplacebo_cache_id%%[[:space:]]*}-${MPV_ANDROID_ARCHES// /_}"
if [[ ${1:-} == export ]]; then
    printf 'FFMPEG_GIT_COMMIT=%s\nDAV1D_GIT_COMMIT=%s\nLIBASS_GIT_COMMIT=%s\nLIBPLACEBO_GIT_COMMIT=%s\nCACHE_IDENTIFIER=%s\nLIBPLACEBO_CACHE_IDENTIFIER=%s\n' \
        "$FFMPEG_GIT_COMMIT" "$DAV1D_GIT_COMMIT" "$LIBASS_GIT_COMMIT" "$LIBPLACEBO_GIT_COMMIT" "$ci_cache_id" "$libplacebo_cache_id"
    exit 0
fi
if [[ ${1:-} == install ]]; then
    if [[ -n ${ANDROID_HOME:-} && -d $ANDROID_HOME ]]; then mkdir -p sdk; ln -sfn "$ANDROID_HOME" sdk/android-sdk-linux; fi
    IN_CI=1 ./include/download-sdk.sh
    mkdir -p deps
    if [[ ! -d deps/mpv/.git ]]; then
        rm -rf deps/mpv
        if [[ -n ${MPV_GIT_REF:-} ]]; then git clone --depth 1 --branch "$MPV_GIT_REF" "$MPV_GIT_URL" deps/mpv
        else git clone --no-checkout "$MPV_GIT_URL" deps/mpv; git -C deps/mpv fetch --depth=1 origin 9bdb196515f473296b37b382b292e007ea9e8013; git -C deps/mpv checkout --detach FETCH_HEAD
        fi
    fi
    [[ $(git -C deps/mpv rev-parse HEAD) == 9bdb196515f473296b37b382b292e007ea9e8013 ]] || { echo 'Unexpected pinned mpv source revision' >&2; exit 1; }
    rm -rf prefix
    mkdir -p prefix
    if ! fetch_prefix; then build_prefix; fi
    install_libplacebo
    exit 0
fi
for arch in $MPV_ANDROID_ARCHES; do
    msg "Building mpv ($arch)"
    ./buildall.sh --arch "$arch" -n mpv
done
msg 'Linking static player JNI'
bash ./include/link-static-player.sh
