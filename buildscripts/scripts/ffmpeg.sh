#!/bin/bash -e

. ../../include/path.sh
. ../../include/depinfo.sh
. ../../include/cmake-android.sh

if [ "$1" == "build" ]; then
	true
elif [ "$1" == "clean" ]; then
	rm -rf _build$ndk_suffix _build_arcdav3a$ndk_suffix
	exit 0
else
	exit 255
fi

mkdir -p _build$ndk_suffix
# Keep v11 recovery semantics, without the v5 per-call trace.
patch_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/patches"
ffmpeg_recovery_patch="$patch_dir/mediacodec-recovery-v12-quiet.patch"
test -f "$ffmpeg_recovery_patch" || { echo "Missing $ffmpeg_recovery_patch" >&2; exit 1; }
if grep -q 'fongmi_mc output_call' libavcodec/mediacodec_wrapper.c; then
    # Reject unknown traced states instead of trying partially to patch them.
    old_patch="$patch_dir/mediacodec-recovery-v11.patch"
    patch --batch --dry-run -R --fuzz=0 -p1 < "$old_patch"
    patch --batch -R --fuzz=0 -p1 < "$old_patch"
fi
if ! grep -q 'fongmi_check_no_progress' libavcodec/mediacodecdec.c; then
    patch --batch --forward --fuzz=0 -p1 < "$ffmpeg_recovery_patch"
fi
patch --batch --dry-run -R --fuzz=0 -p1 < "$ffmpeg_recovery_patch" > /dev/null
if grep -q 'fongmi_mc ' libavcodec/{mediacodecdec,mediacodecdec_common,mediacodec_wrapper}.c; then
    echo "Unexpected MediaCodec trace in FFmpeg source" >&2; exit 1
fi
cd _build$ndk_suffix

cpu=armv7-a
[[ "$ndk_triple" == "aarch64"* ]] && cpu=armv8-a
[[ "$ndk_triple" == "x86_64"* ]] && cpu=generic
[[ "$ndk_triple" == "i686"* ]] && cpu="i686 --disable-asm"

cpuflags=
[[ "$ndk_triple" == "arm"* ]] && cpuflags="$cpuflags -mfpu=neon -mcpu=cortex-a8"

if ! grep -q -- "--enable-libarcdav3a" ../configure; then
	echo "FFmpeg source does not contain libarcdav3a support. Update the pinned FFmpeg branch." >&2
	exit 1
fi
if ! grep -q -- "--enable-libuavs3d" ../configure; then
	echo "FFmpeg source does not contain libuavs3d support." >&2
	exit 1
fi

av3a_source="../dependency/avs3a"
av3a_build="../_build_arcdav3a$ndk_suffix"
if [ ! -f "$av3a_source/CMakeLists.txt" ]; then
	echo "FFmpeg source does not contain dependency/avs3a. Update the pinned FFmpeg branch." >&2
	exit 1
fi
android_cmake_setup "$av3a_source" "$av3a_build" -DBUILD_SHARED_LIBS=OFF
android_cmake_build "$av3a_build"
android_cmake_install "$av3a_build"

link_args=(--enable-static --enable-shared)
if [[ ${MPV_ANDROID_STATIC_PLAYER:-0} == 1 ]]; then
    # The Android packager needs these seven static archives. Keep FFmpeg's own
    # shared aggregates disabled and retain its original --libs.private metadata.
    link_args=(--enable-static --disable-shared)
fi
args=(
	--target-os=android --enable-cross-compile
	--cross-prefix=$ndk_triple- --cc=$CC --pkg-config=pkg-config --nm=llvm-nm
	--ar=$AR --ranlib=$RANLIB
	--arch=${ndk_triple%%-*} --cpu=$cpu
	--extra-cflags="-I$prefix_dir/include $cpuflags" --extra-ldflags="-L$prefix_dir/lib"

	--enable-{jni,mediacodec,mbedtls,libdav1d,libxml2,libaribcaption,libarcdav3a,libuavs3d} --disable-vulkan
	"${link_args[@]}" --enable-{pic,gpl,version3}

	# disable unneeded parts
	--disable-{stripping,doc,programs}
	# to keep the build lean we disable some feature quite aggressively:
	# - muxers, encoders: mpv-android does not have any way to use these
	# - devices: no practical use on Android
	--disable-{muxers,encoders,devices}
	# useful to taking screenshots
	--enable-encoder=mjpeg,png
	# useful for the `dump-cache` command and mpv audio passthrough
	--enable-muxer=mov,matroska,mpegts,spdif
)
../configure "${args[@]}"

make -j$cores
make DESTDIR="$prefix_dir" install
if [[ ${MPV_ANDROID_STATIC_PLAYER:-0} == 1 ]]; then
    for lib in avdevice avfilter avformat avcodec swresample swscale avutil; do
        test -s "$prefix_dir/lib/lib$lib.a"
        test -s "$prefix_dir/lib/pkgconfig/lib$lib.pc"
    done
    exit 0
fi

# Keep the individual shared builds as the exact public symbol/version reference.
# Only the aggregate library is installed for mpv and the Media3 consumers.
pkg-config --libs --static libavdevice libavfilter libavformat libavcodec \
	libswresample libswscale libavutil > ffmpeg-shared.libs
python3 ../../../include/ffmpeg-shared.py link --build-dir "$PWD" \
	--prefix "$prefix_dir" --cxx "$CXX" --ldflags="$LDFLAGS" \
	--libs-file ffmpeg-shared.libs
