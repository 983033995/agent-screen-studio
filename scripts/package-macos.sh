#!/usr/bin/env bash
# Build, archive and validate exactly what a user downloads.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
version="$(node -p "require('./package.json').version")"
arch="$(uname -m)"
case "$arch" in arm64|x86_64) ;; *) echo "Unsupported macOS architecture: $arch" >&2; exit 1;; esac
out="$root/dist/release"
name="AgentScreenStudio-v${version}-macOS-${arch}.zip"
mkdir -p "$out"
work="$(mktemp -d "$out/.build.XXXXXX")"
trap 'rm -rf "$work"' EXIT
BUILD_CONFIG=release CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}" ASS_APP_OUTPUT_DIR="$work" bash scripts/build-app.sh
/usr/bin/ditto -c -k --keepParent --norsrc "$work/AgentScreenStudio.app" "$work/$name"
unpacked="$work/Unpacked App"
/usr/bin/ditto -x -k "$work/$name" "$unpacked"
app="$unpacked/AgentScreenStudio.app/Contents"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Info.plist")" = "$version"
test "$(/usr/libexec/PlistBuddy -c 'Print :ASSBuildCommit' "$app/Info.plist")" = "$(git rev-parse HEAD)"
for binary in "$app/MacOS/AgentScreenStudio" "$app"/Helpers/{agent-capture,node,ffmpeg,ffprobe}; do
  /usr/bin/lipo -verify_arch "$arch" "$binary"
done
bash scripts/verify-app-bundle.sh "$unpacked/AgentScreenStudio.app" </dev/null
(cd "$work" && shasum -a 256 "$name" > "$name.sha256")
mv "$work/$name" "$work/$name.sha256" "$out/"
echo "Verified archive: $out/$name"
