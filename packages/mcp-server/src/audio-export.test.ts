import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { exportSessionDirectory } from "./export-session.js";

function run(command: string, args: string[]) {
  const result = spawnSync(command, args, { encoding: "utf8", maxBuffer: 16 * 1024 * 1024 });
  assert.equal(result.status, 0, `${command} failed: ${result.stderr}`);
  return result;
}

function makeSession(root: string, sessionId: string, withAudio: boolean | "both"): string {
  const sessionDir = path.join(root, sessionId);
  const mediaDir = path.join(sessionDir, "media");
  fs.mkdirSync(mediaDir, { recursive: true });
  const args = [
    "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=4",
  ];
  if (withAudio) {
    args.push("-itsoffset", "0.5", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1.8");
    if (withAudio === "both") args.push("-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=4");
    args.push("-map", "0:v:0", "-map", "1:a:0");
    if (withAudio === "both") args.push("-map", "2:a:0");
  } else {
    args.push("-map", "0:v:0", "-an");
  }
  args.push("-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p");
  if (withAudio) args.push("-c:a", "aac");
  args.push("-t", "4", "-y", path.join(mediaDir, "screen.mov"));
  run("ffmpeg", args);

  fs.writeFileSync(path.join(sessionDir, "events.jsonl"), "");
  fs.writeFileSync(path.join(sessionDir, "manifest.json"), JSON.stringify({
    schemaVersion: 1, sessionId, createdAt: "2026-01-01T00:00:00Z", anchorHostTimeNs: 1,
    durationMs: 4000, fps: 30, sourceWidth: 640, sourceHeight: 360, scaleFactor: 1, showsCursor: true,
    mediaPath: "media/screen.mov", eventsPath: "events.jsonl",
    ...(withAudio === "both" ? { audioTracks: [{ source: "system", index: 0 }, { source: "microphone", index: 1 }] } : {}),
    window: { windowId: 1, pid: 1, appName: "Test", title: "Test", bounds: { x: 0, y: 0, w: 640, h: 360 }, isOnScreen: true, layer: 0 },
  }));
  return sessionDir;
}

test("session export probes and keeps delayed short audio, and cleanly omits audio when absent", async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-audio-export-test-"));
  try {
    const editedRanges = [{ startMs: 0, endMs: 1500 }, { startMs: 2500, endMs: 4000 }];
    const renderConfig = { width: 640, height: 360, fps: 30 };

    const audioSession = makeSession(root, "with_audio", true);
    const audioResult = await exportSessionDirectory({
      sessionDir: audioSession, editOptions: { sourceRanges: editedRanges }, renderConfig,
    });
    assert.ok(audioResult.encodedVideoPath);
    const audioStreams = JSON.parse(run("ffprobe", ["-v", "error", "-show_entries", "stream=codec_type,duration", "-of", "json", audioResult.encodedVideoPath]).stdout)
      .streams as Array<{ codec_type: string; duration?: string }>;
    assert.equal(audioStreams.filter((stream) => stream.codec_type === "audio").length, 1);
    const audioDuration = Number(audioStreams.find((stream) => stream.codec_type === "audio")?.duration);
    assert.ok(Math.abs(audioDuration - 3) < 0.05, `edited audio should match the retained video ranges (3s), got ${audioDuration}`);
    const recipe = JSON.parse(fs.readFileSync(audioResult.ffmpegRecipePath, "utf8")) as { args: string[]; filterGraph: string };
    assert.ok(recipe.args.includes("[aout]"));
    assert.match(recipe.filterGraph, /aresample=async=1:first_pts=0/);

    const silentSession = makeSession(root, "without_audio", false);
    const silentResult = await exportSessionDirectory({
      sessionDir: silentSession, editOptions: { sourceRanges: editedRanges }, renderConfig,
    });
    assert.ok(silentResult.encodedVideoPath);
    const silentStreams = JSON.parse(run("ffprobe", ["-v", "error", "-show_entries", "stream=codec_type", "-of", "json", silentResult.encodedVideoPath]).stdout)
      .streams as Array<{ codec_type: string }>;
    assert.equal(silentStreams.some((stream) => stream.codec_type === "audio"), false);
    const silentRecipe = JSON.parse(fs.readFileSync(silentResult.ffmpegRecipePath, "utf8")) as { args: string[] };
    assert.ok(silentRecipe.args.includes("-an"));
    assert.ok(!silentRecipe.args.includes("[aout]"));
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test("named audio follows CLI mute flags and rejects a mismatched manifest", async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "named-audio-export-"));
  try {
    const sessionDir = makeSession(root, "named_audio", "both");
    const script = new URL("./export-session.js", import.meta.url);
    const retained = run(process.execPath, [fileURLToPath(script), "--session-dir", sessionDir, "--mute-audio", "system"]);
    const { encodedVideoPath } = JSON.parse(retained.stdout) as { encodedVideoPath: string };
    const audioCount = (file: string) => JSON.parse(run("ffprobe", ["-v", "error", "-select_streams", "a",
      "-show_entries", "stream=index", "-of", "json", file]).stdout).streams.length;
    assert.equal(audioCount(encodedVideoPath), 1);
    const decoded = spawnSync("ffmpeg", ["-v", "error", "-ss", "1", "-i", encodedVideoPath,
      "-t", "0.25", "-ac", "1", "-ar", "48000", "-f", "s16le", "-"]);
    assert.equal(decoded.status, 0, String(decoded.stderr));
    let crossings = 0;
    for (let i = 2; i < decoded.stdout.length; i += 2) {
      if (decoded.stdout.readInt16LE(i - 2) <= 0 && decoded.stdout.readInt16LE(i) > 0) crossings++;
    }
    assert.ok(Math.abs(crossings * 4 - 880) < 12, "muting system must retain the microphone rather than the first track");

    const silentResult = await exportSessionDirectory({ sessionDir, mutedAudioSources: ["system", "microphone"] });
    assert.ok(silentResult.encodedVideoPath);
    assert.equal(audioCount(silentResult.encodedVideoPath), 0);

    const manifestPath = path.join(sessionDir, "manifest.json");
    const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
    manifest.audioTracks.pop();
    fs.writeFileSync(manifestPath, JSON.stringify(manifest));
    await assert.rejects(exportSessionDirectory({ sessionDir }), { code: "INVALID_MANIFEST" });
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test("session export retains editor-owned camera moves across repeated planning", async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-camera-override-test-"));
  try {
    const sessionDir = makeSession(root, "edited_camera", false);
    const editedSegments = [{
      id: "manual-left", startMs: 500, endMs: 1500, reason: "手动运镜", triggerActionIds: [],
      points: [
        { tMs: 500, x: 0.2, y: 0.5, scale: 1, easing: "linear" },
        { tMs: 1500, x: 0.2, y: 0.5, scale: 1.8, easing: "easeInOutCubic" },
      ],
    }];
    fs.writeFileSync(path.join(sessionDir, "camera_plan.json"), JSON.stringify({
      schemaVersion: 1, sessionId: "edited_camera", durationMs: 4000, fps: 30,
      zoomSegments: editedSegments, editorCameraPlanOverride: true,
    }));

    const first = await exportSessionDirectory({ sessionDir, encode: false, renderConfig: { width: 640, height: 360, fps: 30 } });
    const planAfterFirstExport = JSON.parse(fs.readFileSync(first.cameraPlanPath, "utf8")) as {
      editorCameraPlanOverride?: boolean; zoomSegments: Array<{ id: string; points: Array<{ x: number }> }>;
    };
    assert.equal(planAfterFirstExport.editorCameraPlanOverride, true);
    assert.equal(planAfterFirstExport.zoomSegments[0].id, "manual-left");
    assert.equal(planAfterFirstExport.zoomSegments[0].points[0].x, 0.2);

    await exportSessionDirectory({ sessionDir, encode: false, renderConfig: { width: 640, height: 360, fps: 30 } });
    const planAfterSecondExport = JSON.parse(fs.readFileSync(first.cameraPlanPath, "utf8")) as typeof planAfterFirstExport;
    assert.equal(planAfterSecondExport.zoomSegments[0].id, "manual-left");
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});
