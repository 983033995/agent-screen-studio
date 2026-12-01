#!/usr/bin/env bash
# Build-time only. App users do not need a package manager or a network connection.
set -euo pipefail
helpers="${1:?helpers directory}" notices="${2:?notices directory}" cache="${3:?build cache}"
mkdir -p "$helpers" "$notices" "$cache"
cache="$(cd "$cache" && pwd)"
script="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
node_version=v22.23.5
case "$(uname -m)" in
  arm64) arch=arm64; node_sha=e7131995759b61a0170b646010d2ad35a5d37b4cb0d471f3e8317eac6f742f3d;;
  x86_64) arch=x64; node_sha=c53383238206b9ae4db23c5d8a63645e2e753bec8ab51a49cc81939aa64e9422;;
  *) echo "Unsupported host architecture" >&2; exit 1;;
esac
fetch() {
  local url="$1" file="$2" digest="$3" temp="$2.$$.part"
  if [[ ! -f "$file" ]] || [[ "$(shasum -a 256 < "$file" | cut -d ' ' -f 1)" != "$digest" ]]; then
    curl -fsSL --connect-timeout 15 --max-time 240 --retry 2 "$url" -o "$temp"
    [[ "$(shasum -a 256 < "$temp" | cut -d ' ' -f 1)" == "$digest" ]] || { echo "Invalid checksum: $url" >&2; return 1; }
    mv "$temp" "$file"
  fi
}
src="$cache/source"
mkdir -p "$src"
node_pkg="node-$node_version-darwin-$arch"
fetch "https://nodejs.org/dist/$node_version/$node_pkg.tar.gz" "$src/$node_pkg.tar.gz" "$node_sha"
tar -xzOf "$src/$node_pkg.tar.gz" "$node_pkg/bin/node" > "$helpers/node"
tar -xzOf "$src/$node_pkg.tar.gz" "$node_pkg/LICENSE" > "$notices/Node-LICENSE.txt"
x264_rev=b35605ace3ddf7c1a5d67a2eb553f034aef41d55
fetch "https://codeload.github.com/mirror/x264/tar.gz/$x264_rev" "$src/x264.tar.gz" cd71a7515b0e9a012e1ac9b1f8415bebcaf6fc97d4db32286642ac4c0fbe24f9
ff=ffmpeg-9.1
fetch "https://ffmpeg.org/releases/$ff.tar.xz" "$src/$ff.tar.xz" 1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433

# Keep builds on the deployment target; never link Homebrew libraries from the build host.
key="$(shasum -a 256 < "$script" | cut -c1-16)"
out="$cache/$ff-$arch-$key"
if [[ ! -x "$out/ffprobe" || ! -x "$out/ffmpeg" ]]; then
  work="$(mktemp -d "$cache/media-build.XXXXXX")"
  trap 'rm -rf "$work"' EXIT
  mkdir -p "$work/x264" "$work/ff"
  tar xf "$src/x264.tar.gz" -C "$work/x264" --strip-components=1
  tar xf "$src/$ff.tar.xz" -C "$work/ff" --strip-components=1
  export MACOSX_DEPLOYMENT_TARGET=15.0
  jobs="$(sysctl -n hw.ncpu)"
  (cd "$work/x264" && ./configure --prefix="$work/local" --enable-static --disable-cli --disable-opencl --disable-asm &&
    make -j"$jobs" && make install)
  (cd "$work/ff" && PKG_CONFIG_LIBDIR="$work/local/lib/pkgconfig" PKG_CONFIG_PATH= ./configure \
    --disable-autodetect --disable-network --disable-doc --disable-debug --disable-ffplay --disable-x86asm \
    --disable-shared --enable-static --enable-gpl --enable-libx264 --enable-videotoolbox \
    --disable-decoders --enable-decoder=h264,hevc,aac,alac,pcm_s16le,pcm_s24le,pcm_f32le,prores,mpeg4,rawvideo,wrapped_avframe,png,mjpeg \
    --disable-encoders --enable-encoder=libx264,h264_videotoolbox,aac,pcm_s16le,rawvideo,wrapped_avframe,png \
    --disable-muxers --enable-muxer=mp4,mov,matroska,null,rawvideo,image2 \
    --disable-demuxers --enable-demuxer=mov,matroska,wav,rawvideo,image2 \
    --disable-devices --enable-indev=lavfi && make -j"$jobs" ffmpeg ffprobe)
  mkdir -p "$out"
  cp "$work/ff/ffmpeg" "$work/ff/ffprobe" "$out/"
fi
cp "$out/ffmpeg" "$out/ffprobe" "$helpers/"
chmod 755 "$helpers/node" "$helpers/ffmpeg" "$helpers/ffprobe"
# Include exact corresponding sources, license texts and build recipe with every binary distribution.
cp "$src/$ff.tar.xz" "$notices/"
cp "$src/x264.tar.gz" "$notices/x264-$x264_rev.tar.gz"
cp "$script" "$notices/"
tar -xOf "$src/$ff.tar.xz" "$ff/COPYING.GPLv2" > "$notices/FFmpeg-GPLv2.txt"
