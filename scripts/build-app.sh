#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

BUILD_CONFIG="${BUILD_CONFIG:-release}"
case "$BUILD_CONFIG" in
  release|debug) ;;
  *)
    echo "Unsupported BUILD_CONFIG: $BUILD_CONFIG (expected release or debug)" >&2
    exit 2
    ;;
esac

APP_NAME="AgentScreenStudio"
# Output parent directory. Defaults to <repo>/dist for compatibility; override
# with an absolute path to build a portable copy without touching a live app.
APP_OUTPUT_DIR="${ASS_APP_OUTPUT_DIR:-$ROOT_DIR/dist}"
if [[ "$APP_OUTPUT_DIR" != /* ]]; then
  echo "ASS_APP_OUTPUT_DIR must be an absolute path (got: $APP_OUTPUT_DIR)" >&2
  exit 2
fi
APP_OUTPUT_DIR="${APP_OUTPUT_DIR%/}"
if [[ -z "$APP_OUTPUT_DIR" ]]; then
  echo "ASS_APP_OUTPUT_DIR must not resolve to the filesystem root" >&2
  exit 2
fi
APP_DIR="$APP_OUTPUT_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
HELPERS_DIR="$CONTENTS_DIR/Helpers"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
PIPELINE_DIR="$RESOURCES_DIR/pipeline"

NODE_BIN="${NODE_BIN:-$(command -v node || true)}"
if [[ -z "$NODE_BIN" || ! -x "$NODE_BIN" ]]; then
  echo "Node.js is required to assemble the bundled MCP runtime (set NODE_BIN)." >&2
  exit 1
fi

echo "[build-app] 1/6 Building TypeScript workspace packages..."
pnpm build:ts

echo "[build-app] 2/6 Building native Swift targets ($BUILD_CONFIG)..."
(cd "$ROOT_DIR/native" && swift build -c "$BUILD_CONFIG")
BIN_DIR="$(cd "$ROOT_DIR/native" && swift build -c "$BUILD_CONFIG" --show-bin-path)"
APP_BIN="$BIN_DIR/AgentScreenStudio"
CLI_BIN="$BIN_DIR/agent-capture"

if [[ ! -x "$APP_BIN" ]]; then
  echo "Missing built AgentScreenStudio binary at $APP_BIN" >&2
  exit 1
fi
if [[ ! -x "$CLI_BIN" ]]; then
  echo "Missing built agent-capture binary at $CLI_BIN" >&2
  exit 1
fi

echo "[build-app] 3/6 Assembling $APP_DIR..."
mkdir -p "$APP_OUTPUT_DIR"
STAGING_APP="$APP_OUTPUT_DIR/.${APP_NAME}.staging.$$.app"
ICON_TMP="$(mktemp -d "${TMPDIR:-/tmp}/ass-iconset.XXXXXX")"
cleanup() {
  rm -rf "$STAGING_APP" "$ICON_TMP"
}
trap cleanup EXIT

STAGING_CONTENTS="$STAGING_APP/Contents"
STAGING_MACOS="$STAGING_CONTENTS/MacOS"
STAGING_HELPERS="$STAGING_CONTENTS/Helpers"
STAGING_RESOURCES="$STAGING_CONTENTS/Resources"
STAGING_PIPELINE="$STAGING_RESOURCES/pipeline"
STAGING_MCP="$STAGING_PIPELINE/mcp"

mkdir -p "$STAGING_MACOS" "$STAGING_HELPERS" "$STAGING_RESOURCES" "$STAGING_PIPELINE/node_modules/@agent-screen-studio"

cp "$APP_BIN" "$STAGING_MACOS/AgentScreenStudio"
chmod +x "$STAGING_MACOS/AgentScreenStudio"

cp "$CLI_BIN" "$STAGING_HELPERS/agent-capture"
chmod +x "$STAGING_HELPERS/agent-capture"

# Use the same approved artwork for Finder/Dock and the in-app badge.
cp "$ROOT_DIR/native/Sources/AgentScreenStudioApp/Resources/StudioIcon.png" "$STAGING_RESOURCES/StudioIcon.png"
ICONSET_DIR="$ICON_TMP/AppIcon.iconset"
"$APP_BIN" --generate-iconset "$ICONSET_DIR"
/usr/bin/iconutil -c icns "$ICONSET_DIR" -o "$STAGING_RESOURCES/AppIcon.icns"

echo "[build-app] 4/6 Bundling JS pipelines (export + stdio MCP)..."
# Standalone export pipeline plus its internal workspace packages (zero
# external deps). Keep this path stable: the app resolves it as
# Contents/Resources/pipeline/export-session.js.
cp "$ROOT_DIR/packages/mcp-server/dist/export-session.js" "$STAGING_PIPELINE/export-session.js"
chmod +x "$STAGING_PIPELINE/export-session.js"
cat > "$STAGING_PIPELINE/package.json" <<'EOF'
{
  "name": "agent-screen-studio-bundled-pipeline",
  "private": true,
  "type": "module"
}
EOF

for pkg in protocol planner renderer; do
  PKG_DST="$STAGING_PIPELINE/node_modules/@agent-screen-studio/$pkg"
  mkdir -p "$PKG_DST"
  cp "$ROOT_DIR/packages/$pkg/package.json" "$PKG_DST/package.json"
  cp -R "$ROOT_DIR/packages/$pkg/dist" "$PKG_DST/dist"
done

# Full stdio MCP server with every locked transitive runtime dependency.
# Final entry: Contents/Resources/pipeline/mcp/index.js
"$NODE_BIN" "$ROOT_DIR/scripts/bundle-mcp-runtime.mjs" \
  --workspace-root "$ROOT_DIR" \
  --dest "$STAGING_MCP" \
  --pnpm "${PNPM_BIN:-pnpm}"

bash "$ROOT_DIR/scripts/bundle-media-runtime.sh" "$STAGING_HELPERS" "$STAGING_RESOURCES/ThirdParty" "$ROOT_DIR/dist/runtime-cache"

printf 'APPL????' > "$STAGING_CONTENTS/PkgInfo"

echo "[build-app] 5/6 Writing portable Info.plist (no build-machine paths)..."
python3 - "$STAGING_CONTENTS/Info.plist" <<'PY'
import json
import plistlib
import re
import subprocess
import sys

plist_path = sys.argv[1]
with open("package.json") as f:
    version = json.load(f)["version"]
if not re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", version):
    raise SystemExit("Expected a numeric major.minor.patch application version in package.json")
commit = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
build = subprocess.check_output(["git", "rev-list", "--count", "HEAD"], text=True).strip()

info = {
    "CFBundleDevelopmentRegion": "zh_CN",
    "CFBundleDisplayName": "Agent Screen Studio",
    "CFBundleExecutable": "AgentScreenStudio",
    "CFBundleIconFile": "AppIcon",
    "CFBundleIdentifier": "com.agentscreenstudio.app",
    "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundleName": "Agent Screen Studio",
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": version,
    "CFBundleVersion": build,
    "ASSBuildCommit": commit,
    "LSMinimumSystemVersion": "15.0",
    "NSHighResolutionCapable": True,
    "NSScreenCaptureUsageDescription": "Agent Screen Studio 需要屏幕录制权限以捕获指定应用窗口画面。",
    "NSMicrophoneUsageDescription": "仅在你录制所选麦克风或测试电平时使用麦克风。",
    "NSCameraUsageDescription": "仅在你选择摄像头录制后采集该设备的视频。",
    "NSAudioCaptureUsageDescription": "仅在你开启系统声音后采集录制目标的声音。",
    "NSAccessibilityUsageDescription": "Agent Screen Studio 需要辅助功能权限以在录制过程中定位界面控件边界。",
}

with open(plist_path, "wb") as f:
    plistlib.dump(info, f, fmt=plistlib.FMT_XML, sort_keys=False)
PY

/usr/bin/plutil -lint "$STAGING_CONTENTS/Info.plist" >/dev/null
if /usr/bin/grep -Fq "$ROOT_DIR" "$STAGING_CONTENTS/Info.plist"; then
  echo "Info.plist still contains the build workspace path ($ROOT_DIR)" >&2
  exit 1
fi
if /usr/bin/grep -Eq 'ASSDefaultRepoRoot|ASSDefaultSessionsDir|ASSDefaultNodeBin|ASSDefaultFFmpegBin|ASSMcpEntryPath' "$STAGING_CONTENTS/Info.plist"; then
  echo "Info.plist still contains build-machine runtime path keys" >&2
  exit 1
fi

rm -rf "$APP_DIR"
mv "$STAGING_APP" "$APP_DIR"

echo "[build-app] 6/6 Signing bundle inside-out..."
xattr -cr "$APP_DIR" || true
SIGN_ID="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1 || true)"
fi

sign_app() {
  local identity="$1" helper
  for helper in agent-capture node ffmpeg ffprobe; do
    /usr/bin/codesign --force --sign "$identity" "$HELPERS_DIR/$helper" || return 1
  done
  /usr/bin/codesign --force --sign "$identity" "$APP_DIR"
}
if [[ -z "$SIGN_ID" ]] || ! sign_app "$SIGN_ID"; then
  echo "[build-app] Signing ad-hoc (-)"
  sign_app -
fi

echo "[build-app] Verifying bundle signature..."
/usr/bin/codesign --verify --deep --strict "$APP_DIR"

echo "[build-app] Built & verified: $APP_DIR"
echo "[build-app] MCP entry: $APP_DIR/Contents/Resources/pipeline/mcp/index.js"
echo "[build-app] Portable audit: bash scripts/verify-app-bundle.sh \"$APP_DIR\""
