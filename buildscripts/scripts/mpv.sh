#!/bin/bash -e
set -o pipefail
. ../../include/path.sh
. "$DIR/include/apply-dependency-patch.sh"
build=_build$ndk_suffix
if [[ ${1:-} == clean ]]; then rm -rf "$build"; exit 0; fi
[[ ${1:-} == build ]] || exit 255
unset CC CXX
for file in "$prefix_dir/include/iconv.h" "$prefix_dir/lib/libiconv.a" "$prefix_dir/lib/libcharset.a"; do
    test -s "$file" || { echo "Missing libiconv file: $file" >&2; exit 1; }
done
apply_dependency_patch mpv . "$DIR/patches/mpv-android-vulkan-loader.patch"
# Reapply the cumulative shutdown trace first. main.cpp references these
# symbols, so the cumulative patch must be present before JNI linking.
mpv_base_trace_patch="$DIR/patches/mpv-android-shutdown-trace-v3.patch"
test -f "$mpv_base_trace_patch" || { echo "Missing $mpv_base_trace_patch" >&2; exit 1; }
if ! grep -q 'fongmi_reset_core_shutdown_trace' player/client.c; then
    patch -p1 < "$mpv_base_trace_patch"
fi
mpv_failure_patch="$DIR/patches/mpv-decoder-failure-v11.patch"
if [[ ! -f "$mpv_failure_patch" ]]; then echo "Missing required MPV decoder failure patch: $mpv_failure_patch" >&2; exit 1; fi
# The same pinned mpv source tree is built once per ABI. Do not apply this
# patch again on the second ABI build.
if ! grep -q 'decoder receive failed' filters/f_decoder_wrapper.c; then
    patch --batch --forward -p1 < "$mpv_failure_patch"
fi
mpv_trace_patch="$DIR/patches/mpv-shutdown-trace-v10.patch"
# Cumulative stage counters stay; drop the high-frequency v10 pin logs.
if grep -q 'fongmi_filter pin_read_begin' filters/filter.c; then
    patch --batch --dry-run -R --fuzz=0 -p1 < "$mpv_trace_patch"
    patch --batch -R --fuzz=0 -p1 < "$mpv_trace_patch"
fi
if grep -Eq 'fongmi_filter pin_read|fongmi_decoder (read_frame|graph_run)|fongmi_video vo_pin_read' \
        filters/filter.c filters/f_decoder_wrapper.c player/video.c; then
    echo "Unexpected high-frequency trace in mpv source" >&2; exit 1
fi
# Optional at runtime (debug only); source must be complete on both ABI passes.
video_progress_patch="$DIR/patches/mpv-video-progress-v12.patch"
test -s "$video_progress_patch" || { echo "Missing $video_progress_patch" >&2; exit 1; }
if [[ ! -f common/fongmi_video_progress.h ]]; then
    patch --batch --dry-run --forward --fuzz=0 -p1 < "$video_progress_patch"
    patch --batch --forward --fuzz=0 -p1 < "$video_progress_patch"
fi
patch --batch --dry-run -R --fuzz=0 -p1 < "$video_progress_patch" > /dev/null
# The receive path has the cumulative v3 instrumentation at this point.
apply_dependency_patch mpv . "$DIR/patches/mpv-mediacodec-timeout-fallback-v13.patch"
iconv_dep="iconv = declare_dependency(compile_args: ['-I$prefix_dir/include'], link_args: ['$prefix_dir/lib/libiconv.a', '$prefix_dir/lib/libcharset.a'])"
${SED:-sed} -i.bak \
    -e "/^iconv = dependency('iconv', required: get_option('iconv'))$/c\\$iconv_dep" \
    -e "/^iconv = declare_dependency(compile_args: \\['-I.*\\/include'\\], link_args: \\['.*\\/libiconv\\.a', '.*\\/libcharset\\.a'\\])$/c\\$iconv_dep" \
    meson.build
rm -f meson.build.bak

mpv_kind=shared
mpv_file=libmpv.so
link_options=()
if [[ ${MPV_ANDROID_STATIC_PLAYER:-0} == 1 ]]; then
    mpv_kind=static
    mpv_file=libmpv.a
    link_options=(-Db_staticpic=true -Dprefer_static=true -Dlibdir=lib -Dcplugins=disabled)
fi
motion_receipt="$prefix_dir/share/mpv-motion/provenance.properties"
rm -f "$motion_receipt"
meson setup "$build" --cross-file "$prefix_dir/crossfile.txt" \
    --default-library "$mpv_kind" "${link_options[@]}" \
    -D{iconv,uchardet}=enabled -D{libarchive,dvdnav}=enabled \
    -D{lua,libcurl,rubberband}=enabled -Dlibmpv=true -Dcplayer=false \
    -Dlibbluray=enabled -Dvulkan=enabled -Dmanpage-build=disabled
ninja -C "$build" -j"$cores"
test -s "$build/$mpv_file" || { echo "Meson did not produce $build/$mpv_file" >&2; exit 1; }
DESTDIR="$prefix_dir" ninja -C "$build" install
if [[ ${MPV_ANDROID_STATIC_PLAYER:-0} == 1 ]]; then
    test -s "$prefix_dir/lib/libmpv.a"
    test -s "$prefix_dir/lib/pkgconfig/mpv.pc"
    test -s "$prefix_dir/include/mpv/client.h"
fi
libplacebo_headers_sha() {
    (cd "$prefix_dir/include" && find libplacebo -type f -print0 | LC_ALL=C sort -z |
        xargs -0 sha256sum --binary | sed 's/ \*/  /') | sha256sum | cut -d ' ' -f 1
}
libplacebo_archive_sha=$(sha256sum "$prefix_dir/lib/libplacebo.a" | cut -d ' ' -f 1)
libplacebo_header_sha=$(libplacebo_headers_sha)
motion_core=video/out/gpu_next/motion.c
motion_header=video/out/gpu_next/motion.h
motion_commit=$(git rev-parse HEAD)
motion_source_sha=$(sha256sum "$motion_core" | cut -d ' ' -f 1)
motion_header_sha=$(sha256sum "$motion_header" | cut -d ' ' -f 1)
git diff --quiet HEAD -- "$motion_core" "$motion_header" LICENSE.LGPL || { echo 'Motion SDK source is dirty' >&2; exit 1; }
[ "$motion_source_sha" = "$(sha256sum "$motion_core" | cut -d ' ' -f 1)" ] &&
[ "$motion_header_sha" = "$(sha256sum "$motion_header" | cut -d ' ' -f 1)" ] &&
git diff --quiet HEAD -- "$motion_core" "$motion_header" LICENSE.LGPL &&
cmp -s "$motion_header" "$prefix_dir/include/mpv-motion/motion.h" || { echo 'Motion SDK source or installed header changed' >&2; exit 1; }
[ "$libplacebo_archive_sha" = "$(sha256sum "$prefix_dir/lib/libplacebo.a" | cut -d ' ' -f 1)" ] &&
[ "$libplacebo_header_sha" = "$(libplacebo_headers_sha)" ] || { echo 'Motion SDK libplacebo input changed' >&2; exit 1; }
archive_sha=$(sha256sum "$prefix_dir/lib/libmpv-motion.a" | cut -d ' ' -f 1)
mkdir -p "$(dirname "$motion_receipt")"
cat >"$motion_receipt.tmp" <<EOF
schema.version=1
mpv-motion.arch=$prefix_name
mpv-motion.commit=$motion_commit
mpv-motion.source.sha256=$motion_source_sha
mpv-motion.header.sha256=$motion_header_sha
mpv-motion.archive.sha256=$archive_sha
libplacebo.archive.sha256=$libplacebo_archive_sha
libplacebo.headers.sha256=$libplacebo_header_sha
EOF
mv "$motion_receipt.tmp" "$motion_receipt"