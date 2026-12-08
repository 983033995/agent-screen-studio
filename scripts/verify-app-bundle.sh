#!/usr/bin/env bash
# Audit a built AgentStudio.app for portability.
#
#   bash scripts/verify-app-bundle.sh <path/to/AgentScreenStudio.app> [--structure]
#
# Default mode also relocates a copy into a directory whose name contains
# spaces, then starts the bundled stdio MCP server from cwd "/" and asserts
# initialize, tools/list and a read-only check_permissions call succeed.
# --structure skips relocation/handshake and the code signature check (useful
# before signing).
set -euo pipefail

APP_PATH="${1:-}"
if [[ -z "$APP_PATH" ]]; then
  echo "usage: $0 <path/to/AgentScreenStudio.app> [--structure]" >&2
  exit 2
fi
MODE="full"
if [[ "${2:-}" == "--structure" ]]; then
  MODE="structure"
fi


if [[ ! -d "$APP_PATH" ]]; then
  echo "app bundle not found: $APP_PATH" >&2
  exit 1
fi
APP_PATH="$(cd "$(dirname "$APP_PATH")" && pwd)/$(basename "$APP_PATH")"
CONTENTS="$APP_PATH/Contents"
INFO_PLIST="$CONTENTS/Info.plist"
PIPELINE="$CONTENTS/Resources/pipeline"

fail() {
  echo "[verify-app] FAIL: $*" >&2
  exit 1
}

echo "[verify-app] 1/5 Info.plist portability"
/usr/bin/plutil -lint "$INFO_PLIST" >/dev/null || fail "Info.plist is not valid"
for key in ASSDefaultRepoRoot ASSDefaultSessionsDir ASSDefaultNodeBin ASSDefaultFFmpegBin ASSMcpEntryPath; do
  if /usr/libexec/PlistBuddy -c "Print :$key" "$INFO_PLIST" >/dev/null 2>&1; then
    fail "Info.plist still defines $key"
  fi
done
if /usr/bin/plutil -p "$INFO_PLIST" | /usr/bin/grep -Eq '/Volumes/|/Users/|/private/(var|tmp)|/var/folders/'; then
  fail "Info.plist contains an absolute build-machine path"
fi

echo "[verify-app] 2/5 Required bundle contents"
for required in \
  "$CONTENTS/MacOS/AgentScreenStudio" \
  "$CONTENTS/Helpers/agent-capture" \
  "$CONTENTS/Helpers/node" \
  "$CONTENTS/Helpers/ffmpeg" \
  "$CONTENTS/Helpers/ffprobe" \
  "$PIPELINE/export-session.js" \
  "$PIPELINE/mcp/index.js" \
  "$PIPELINE/mcp/package.json" \
  "$PIPELINE/mcp/node_modules/@modelcontextprotocol/sdk/package.json" \
  "$PIPELINE/mcp/node_modules/zod/package.json"; do
  [[ -e "$required" ]] || fail "missing required file: $required"
done

echo "[verify-app] 3/5 Symlink containment"
python3 - "$APP_PATH" <<'PY'
import os
import sys

root = os.path.realpath(sys.argv[1])
offenders = []
count = 0
for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
    for name in list(dirnames) + filenames:
        full = os.path.join(dirpath, name)
        if not os.path.islink(full):
            continue
        count += 1
        target = os.readlink(full)
        if os.path.isabs(target):
            offenders.append(f"{full} -> {target} (absolute)")
            continue
        resolved = os.path.realpath(os.path.join(os.path.dirname(full), target))
        if resolved != root and not resolved.startswith(root + os.sep):
            offenders.append(f"{full} -> {target} (escapes bundle)")

if offenders:
    print("invalid symlinks:\n  " + "\n  ".join(offenders), file=sys.stderr)
    sys.exit(1)
print(f"  {count} symlinks, all relative and contained")
PY

if [[ "$MODE" == "structure" ]]; then
  echo "[verify-app] structure audit passed (signature/relocation skipped)"
  exit 0
fi

echo "[verify-app] 4/5 Code signature"
/usr/bin/codesign --verify --deep --strict "$APP_PATH" || fail "code signature verification failed"

echo "[verify-app] 5/5 Relocation + MCP handshake from outside the repo"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ass-portable.XXXXXX")"
RELOCATED_ROOT="$WORK_DIR/Portable Test Dir"
RELOCATED_APP="$RELOCATED_ROOT/Agent Screen Studio.app"
HANDSHAKE_JS="$WORK_DIR/mcp-handshake.mjs"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$RELOCATED_ROOT"
/usr/bin/ditto "$APP_PATH" "$RELOCATED_APP"

cat > "$HANDSHAKE_JS" <<'NODE'
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const entry = process.argv[2];
const agentCaptureBin = process.argv[3] || "/usr/bin/true";
const sessions = fs.mkdtempSync(path.join(os.tmpdir(), "ass-mcp-sessions-"));
const child = spawn(process.execPath, [entry], {
  cwd: "/",
  env: {
    ...process.env,
    SESSIONS_DIR: sessions,
    AGENT_CAPTURE_BIN: agentCaptureBin,
    FFMPEG_BIN: process.argv[4],
  },
  stdio: ["pipe", "pipe", "pipe"],
});

let buffer = "";
let stderr = "";
const responses = new Map();
child.stdout.on("data", (chunk) => {
  buffer += chunk.toString();
  let index;
  while ((index = buffer.indexOf("\n")) >= 0) {
    const line = buffer.slice(0, index).trim();
    buffer = buffer.slice(index + 1);
    if (!line) continue;
    try {
      const message = JSON.parse(line);
      if (message && [1, 2, 3].includes(message.id)) responses.set(message.id, message);
    } catch {
      /* ignore non-JSON noise */
    }
  }
});
child.stderr.on("data", (chunk) => {
  stderr += chunk.toString();
});

function cleanup(code) {
  try {
    child.kill("SIGKILL");
  } catch {}
  fs.rmSync(sessions, { recursive: true, force: true });
  process.exit(code);
}
function fail(message) {
  console.error(`MCP handshake failed: ${message}`);
  if (stderr.trim()) console.error(`server stderr:\n${stderr}`);
  try {
    child.kill("SIGKILL");
  } catch {}
  cleanup(1);
}

const timeout = setTimeout(() => fail("timeout after 30s"), 30000);
child.on("exit", (code) => {
  if (responses.size < 3) fail(`server exited early (code ${code})`);
});

child.stdin.write(
  JSON.stringify({
    jsonrpc: "2.0",
    id: 1,
    method: "initialize",
    params: {
      protocolVersion: "2024-11-05",
      capabilities: {},
      clientInfo: { name: "ass-bundle-verifier", version: "1.0.0" },
    },
  }) + "\n"
);
child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");
child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/list", params: {} }) + "\n");
child.stdin.write(
  JSON.stringify({
    jsonrpc: "2.0",
    id: 3,
    method: "tools/call",
    params: { name: "check_permissions", arguments: {} },
  }) + "\n"
);

const poll = setInterval(() => {
  if (responses.size < 3) return;
  clearInterval(poll);
  clearTimeout(timeout);
  const init = responses.get(1);
  const tools = responses.get(2);
  if (init?.result?.serverInfo?.name !== "agent-screen-studio") {
    fail(`unexpected serverInfo: ${JSON.stringify(init?.result?.serverInfo)}`);
  }
  const names = (tools?.result?.tools ?? []).map((tool) => tool.name);
  if (names.length < 7) fail(`expected >= 7 tools, got ${names.length}`);
  if (!names.includes("check_permissions")) fail("missing check_permissions tool");
  console.log(`  initialize OK, tools/list OK (${names.length} tools)`);

  // Proves the bundled stdio server can spawn the bundled agent-capture helper
  // (read-only permission probe; no desktop input is sent).
  const permissions = responses.get(3);
  const text = permissions?.result?.content?.[0]?.text;
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    fail(`check_permissions returned non-JSON payload: ${String(text)}`);
  }
  if (typeof parsed?.screenRecording !== "boolean") {
    fail(`check_permissions payload missing screenRecording: ${String(text)}`);
  }
  console.log(
    `  check_permissions OK (screenRecording=${parsed.screenRecording}, accessibility=${parsed.accessibility})`
  );

  child.kill("SIGTERM");
  setTimeout(() => cleanup(0), 1500);
}, 25);
NODE

RELOCATED_ENTRY="$RELOCATED_APP/Contents/Resources/pipeline/mcp/index.js"
[[ -f "$RELOCATED_ENTRY" ]] || fail "relocated copy is missing the MCP entry"
BIN="$RELOCATED_APP/Contents/Helpers"
export PATH=/usr/bin:/bin
unset NODE_BIN NODE_PATH FFMPEG_BIN FFPROBE_BIN
for tool in node ffmpeg ffprobe; do
  /usr/bin/otool -L "$BIN/$tool" | tail -n +2 | awk '{print $1}' | while read -r lib; do
    case "$lib" in /usr/lib/*|/System/Library/*) ;; *) fail "$tool requires external library $lib";; esac
  done
done
"$BIN/node" "$HANDSHAKE_JS" "$RELOCATED_ENTRY" "$BIN/agent-capture" "$BIN/ffmpeg" \
  || fail "relocated MCP handshake failed"
fixture="$WORK_DIR/Synthetic Session"
mkdir -p "$fixture/media"
"$BIN/ffmpeg" -v error -f lavfi -i color=c=red:s=320x180:r=24:d=1 -f lavfi -i sine=duration=1 \
  -c:v libx264 -pix_fmt yuv420p -c:a aac "$fixture/media/screen.mov"
"$BIN/ffmpeg" -v error -f lavfi -i color=c=blue:s=80x48:r=24:d=0.6 -c:v libx264 "$fixture/media/camera.mov"
cat > "$fixture/manifest.json" <<'JSON'
{"schemaVersion":1,"sessionId":"portable","createdAt":"2026-01-01T00:00:00Z","anchorHostTimeNs":1,"durationMs":1000,"fps":24,"sourceWidth":320,"sourceHeight":180,"scaleFactor":1,"showsCursor":false,"mediaPath":"media/screen.mov","eventsPath":"events.jsonl","cameraTrack":{"mediaPath":"media/camera.mov","startOffsetMs":250},"window":{"windowId":1,"pid":1,"appName":"Fixture","title":"Fixture","bounds":{"x":0,"y":0,"w":320,"h":180},"isOnScreen":true,"layer":0}}
JSON
: > "$fixture/events.jsonl"
(cd / && FFMPEG_BIN="$BIN/ffmpeg" "$BIN/node" "$RELOCATED_APP/Contents/Resources/pipeline/export-session.js" \
  --session-dir "$fixture" --width 320 --height 180 --fps 24 --encode true --output-name portable.mp4)
streams="$("$BIN/ffprobe" -v error -show_entries stream=codec_name -of csv=p=0 "$fixture/portable.mp4")"
grep -qx h264 <<< "$streams" && grep -qx aac <<< "$streams" || fail "missing video or audio after export: $streams"
"$BIN/node" - "$BIN/ffmpeg" "$fixture/portable.mp4" <<'NODE'
const {execFileSync} = require("node:child_process");
const [ffmpeg, movie] = process.argv.slice(2);
for (const [time, expectBlue] of [["0.08",false],["0.50",true],["0.92",false]]) {
  const rgb = execFileSync(ffmpeg, ["-v","error","-ss",time,"-i",movie,"-vf","crop=2:2:274:150",
    "-frames:v","1","-pix_fmt","rgb24","-f","rawvideo","-"]);
  if (rgb.length !== 12 || (expectBlue ? rgb[2] - rgb[0] : rgb[0] - rgb[2]) < 120)
    throw Error("Incorrect camera overlay in relocated bundle at "+time+" s");
}
console.log("  synthetic camera overlay OK (before start, visible, after EOF)");
NODE
cat > "$fixture/camera-layout.json" <<'JSON'
{"schemaVersion":1,"size":0.25,"cornerRadius":0,"position":"bottomRight","shape":"circle"}
JSON
(cd / && FFMPEG_BIN="$BIN/ffmpeg" "$BIN/node" "$RELOCATED_APP/Contents/Resources/pipeline/export-session.js" \
  --session-dir "$fixture" --width 320 --height 180 --fps 24 --encode true --output-name circle.mp4)
"$BIN/node" - "$BIN/ffmpeg" "$fixture/circle.mp4" <<'NODE'
const {execFileSync} = require("node:child_process");
const [ffmpeg, movie] = process.argv.slice(2);
const pixels = execFileSync(ffmpeg, ["-v","error","-ss","0.50","-i",movie,"-frames:v","1","-pix_fmt","rgb24","-f","rawvideo","-"]);
const blue = (x,y) => { const i=(y*320+x)*3; return pixels[i+2]-pixels[i]>120; };
const diameterX = Array.from({length:320}, (_,x) => blue(x,134)).filter(Boolean).length;
const diameterY = Array.from({length:180}, (_,y) => blue(274,y)).filter(Boolean).length;
if (pixels.length!==320*180*3 || Math.abs(diameterX-80)>3 || Math.abs(diameterY-80)>3 ||
    [[239,99],[309,99],[239,169],[309,169]].some(([x,y])=>blue(x,y)))
  throw Error("Expected an 80px circular camera overlay; measured "+diameterX+"x"+diameterY);
console.log("  synthetic circular camera overlay OK ("+diameterX+"x"+diameterY+", all four corners transparent)");
NODE
echo "[verify-app] PORTABLE: $APP_PATH"
