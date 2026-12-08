import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import type { CameraPlan, SessionManifest, TimelineProjectV1 } from "@agent-screen-studio/protocol";
import { applyCameraOverlayToRecipe, compileCameraOverlayFilters, type FFmpegRecipe, buildFFmpegRecipe } from "./index.js";
import { RendererError } from "./errors.js";
const FFMPEG_BIN = process.env.FFMPEG_BIN ?? "ffmpeg";
const FFPROBE_BIN = process.env.FFPROBE_BIN ?? "ffprobe";

const manifest: SessionManifest = {
  schemaVersion: 1, sessionId: "camera_overlay_test", createdAt: "2026-01-01T00:00:00Z",
  anchorHostTimeNs: 1, durationMs: 2000, fps: 30, sourceWidth: 640, sourceHeight: 360,
  scaleFactor: 1, showsCursor: true, mediaPath: "media/screen.mp4", eventsPath: "events.jsonl",
  window: {
    windowId: 1, pid: 1, appName: "Test", title: "Test",
    bounds: { x: 0, y: 0, w: 640, h: 360 }, isOnScreen: true, layer: 0,
  },
  cameraTrack: { mediaPath: "media/camera.mov", startOffsetMs: 400 },
};

const plan: CameraPlan = {
  schemaVersion: 1, sessionId: manifest.sessionId, durationMs: 2000, fps: 30,
  zoomSegments: [], cursorTrack: [], masks: [],
};

const timeline: TimelineProjectV1 = {
  schemaVersion: 1, sessionId: manifest.sessionId, sourceDurationMs: 2000, outputDurationMs: 1200,
  options: { sourceRanges: [{ startMs: 0, endMs: 800 }, { startMs: 800, endMs: 1600, speed: 2 }] },
  clips: [
    { id: "first", sourceStartMs: 0, sourceEndMs: 800, outputStartMs: 0, outputEndMs: 800, speed: 1, kind: "manual" },
    { id: "second", sourceStartMs: 800, sourceEndMs: 1600, outputStartMs: 800, outputEndMs: 1200, speed: 2, kind: "manual" },
  ],
};

function run(command: string, args: string[], maxBuffer = 16 * 1024 * 1024): Buffer {
  const result = spawnSync(command, args, { encoding: null, maxBuffer });
  assert.equal(result.status, 0, `${command} failed: ${result.stderr?.toString() ?? ""}`);
  return result.stdout as Buffer;
}

function pixelAt(rgb: Buffer, x: number, y: number, width = 640): number[] {
  const index = (y * width + x) * 3;
  return [rgb[index]!, rgb[index + 1]!, rgb[index + 2]!];
}

function isGreen([r, g, b]: number[]): boolean {
  return g > r * 1.5 && g > b * 1.3;
}

function isBlue([r, g, b]: number[]): boolean {
  return b > r * 1.5 && b > g * 1.35;
}

function makeRecipe(screenPath: string, outputPath: string): FFmpegRecipe {
  return buildFFmpegRecipe({
    manifest: { ...manifest, cameraTrack: undefined },
    plan,
    config: { width: 640, height: 360, fps: 30, background: "#111318" },
    inputPath: screenPath,
    outputPath,
    timeline,
  });
}

test("camera overlay follows trimmed and speed changed source time and rounds camera corners", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "renderer-camera-overlay-"));
  const mediaDir = path.join(dir, "media");
  fs.mkdirSync(mediaDir, { recursive: true });
  const screenPath = path.join(mediaDir, "screen.mp4");
  const cameraPath = path.join(mediaDir, "camera.mov");
  const outputPath = path.join(dir, "output.mp4");
  try {
    run(FFMPEG_BIN, [
      "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=red:s=640x360:r=30:d=2",
      "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", screenPath,
    ]);
    run(FFMPEG_BIN, [
      "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=green:s=320x240:r=30:d=1",
      "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", cameraPath,
    ]);
    const recipe = await applyCameraOverlayToRecipe(
      makeRecipe(screenPath, outputPath),
      timeline,
      dir,
      manifest,
      FFPROBE_BIN,
    );
    assert.ok(recipe.args.includes("-filter_complex"));
    assert.equal(recipe.args[recipe.args.indexOf("-i") + 3], fs.realpathSync(cameraPath));
    assert.ok(recipe.args.includes("[camera-composite-1]"));
    run(FFMPEG_BIN, recipe.args);

    const frame = (time: number) => run(FFMPEG_BIN, [
      "-hide_banner", "-loglevel", "error", "-ss", String(time), "-i", outputPath,
      "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "-",
    ]);
    assert.ok(!isGreen(pixelAt(frame(0.2), 550, 295)), "camera should be absent before its first frame");
    assert.ok(isGreen(pixelAt(frame(0.5), 550, 295)), "camera should appear at its bottom-right position");
    assert.ok(isGreen(pixelAt(frame(0.9), 550, 295)), "camera should follow the later 2x-speed clip mapping");
    assert.ok(!isGreen(pixelAt(frame(1.15), 550, 295)), "camera should disappear after camera media reaches EOF");
    const roundedFrame = frame(0.5);
    assert.ok(!isGreen(pixelAt(roundedFrame, 470, 230)), `rounded top-left corner should remain transparent; got ${pixelAt(roundedFrame, 470, 230)}`);

    const audioRecipe = buildFFmpegRecipe({
      manifest: { ...manifest, audioTracks: [{ source: "system", index: 0 }] },
      plan, config: { width: 640, height: 360, fps: 30 }, inputPath: screenPath,
      outputPath, timeline, audioTrackIndices: [0],
    });
    const withAudio = await applyCameraOverlayToRecipe(audioRecipe, timeline, dir, manifest, FFPROBE_BIN);
    assert.ok(withAudio.args.includes("[camera-composite-1]"), "camera composite must replace the base video mapping");
    assert.ok(withAudio.args.includes("[aout]"), "camera overlay must preserve edited audio mappings");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("camera overlay validates layout ranges and does not create a camera input for legacy sessions", async () => {
  const compiled = compileCameraOverlayFilters({
    timeline,
    track: { startOffsetMs: 400 },
    layout: { schemaVersion: 1, size: 0.25, cornerRadius: 0.15, position: "bottomRight" },
    canvasWidth: 640, canvasHeight: 360, fps: 30, cameraInputIndex: 1, cameraAspectRatio: 4 / 3, cameraDurationMs: 1000,
  });
  assert.equal(compiled.filters.length, 7);
  assert.match(compiled.filters.join(";"), /setpts=\(PTS-STARTPTS\)\/2\+0\.8\/TB/);
  assert.match(compiled.filters.join(";"), /eof_action=pass:repeatlast=0:shortest=0/);
  assert.match(compiled.filters.join(";"), /geq=lum='if\(/);
  assert.match(compiled.filters.join(";"), /alphamerge/);
  assert.throws(() => compileCameraOverlayFilters({
    timeline, track: { startOffsetMs: 400 },
    layout: { schemaVersion: 1, size: 0.7, cornerRadius: 0.15, position: "bottomRight" },
    canvasWidth: 640, canvasHeight: 360, fps: 30, cameraInputIndex: 1, cameraAspectRatio: 4 / 3, cameraDurationMs: 1000,
  }), RendererError);

  const recipe = makeRecipe("media/screen.mp4", "edited.mp4");
  const noCamera = await applyCameraOverlayToRecipe(recipe, timeline, os.tmpdir(), { ...manifest, cameraTrack: undefined }, FFPROBE_BIN);
  assert.equal(noCamera, recipe);
  await assert.rejects(() => applyCameraOverlayToRecipe(
    recipe, timeline, os.tmpdir(), { ...manifest, cameraTrack: { mediaPath: "../../private.mov", startOffsetMs: 0 } }, FFPROBE_BIN,
  ), RendererError);
});

test("a delayed webcam outside a legacy static screen recording leaves the original edit exportable", async () => {
  const recipe = makeRecipe("media/screen.mp4", "edited.mp4");
  for (const startOffsetMs of [17, 250]) {
    const cameraTrack = { mediaPath: "media/camera.mov", startOffsetMs };
    assert.equal(await applyCameraOverlayToRecipe(recipe, timeline, os.tmpdir(),
      { ...manifest, durationMs: 17, cameraTrack }, FFPROBE_BIN), recipe);
    const graph = compileCameraOverlayFilters({
      timeline: { ...timeline, sourceDurationMs: 17, outputDurationMs: 17, clips: [
        { ...timeline.clips[0]!, sourceStartMs: 0, sourceEndMs: 17, outputStartMs: 0, outputEndMs: 17 },
      ] }, track: cameraTrack,
      layout: { schemaVersion: 1, size: 0.25, cornerRadius: 0, position: "topLeft" },
      canvasWidth: 640, canvasHeight: 360, fps: 60, cameraInputIndex: 1, cameraAspectRatio: 16/9, cameraDurationMs: 1000,
    });
    assert.deepEqual(graph.filters, []);
  }
});

test("circle overlay center-crops a non-square camera frame without distorting its content", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "renderer-camera-circle-"));
  const mediaDir = path.join(dir, "media");
  fs.mkdirSync(mediaDir, { recursive: true });
  const screenPath = path.join(mediaDir, "screen.mp4");
  const cameraPath = path.join(mediaDir, "camera.mov");
  const outputPath = path.join(dir, "output.mp4");
  try {
    run(FFMPEG_BIN, [
      "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=red:s=640x360:r=30:d=2",
      "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", screenPath,
    ]);
    // A 100x100 blue square sits inside a 4:3 green frame. Center-cropping the
    // 4:3 source to 1:1 should leave this square visibly square in the final circle.
    run(FFMPEG_BIN, [
      "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
      "color=c=green:s=320x240:r=30:d=1,drawbox=x=110:y=70:w=100:h=100:color=blue:t=fill",
      "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", cameraPath,
    ]);
    fs.writeFileSync(path.join(dir, "camera-layout.json"), JSON.stringify({
      schemaVersion: 1, size: 0.25, cornerRadius: 0.15, position: "bottomRight", shape: "circle",
    }));
    const recipe = await applyCameraOverlayToRecipe(
      makeRecipe(screenPath, outputPath), timeline, dir, manifest, FFPROBE_BIN,
    );
    assert.ok(recipe.filterGraph?.includes("force_original_aspect_ratio=increase,crop=160:160"));
    assert.ok(recipe.filterGraph?.includes("min(W,H)*0.5"));
    run(FFMPEG_BIN, recipe.args);

    const rgb = run(FFMPEG_BIN, [
      "-hide_banner", "-loglevel", "error", "-ss", "0.5", "-i", outputPath,
      "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "-",
    ]);
    const left = 471, top = 191;
    assert.ok(!isGreen(pixelAt(rgb, left + 2, top + 2)), "circle corner should reveal the screen below");
    assert.ok(isGreen(pixelAt(rgb, left + 80, top + 2)), "top center of the circle should remain visible");
    assert.ok(isBlue(pixelAt(rgb, left + 80, top + 80)), "center of the camera frame should be visible");

    let minX = 640, minY = 360, maxX = -1, maxY = -1;
    for (let y = top; y < top + 160; y++) {
      for (let x = left; x < left + 160; x++) {
        if (!isBlue(pixelAt(rgb, x, y))) continue;
        minX = Math.min(minX, x); minY = Math.min(minY, y);
        maxX = Math.max(maxX, x); maxY = Math.max(maxY, y);
      }
    }
    const squareWidth = maxX - minX + 1;
    const squareHeight = maxY - minY + 1;
    assert.ok(Math.abs(squareWidth - squareHeight) <= 3,
      `source square must stay square after 4:3 center crop, got ${squareWidth}x${squareHeight}`);
    assert.ok(squareWidth >= 60 && squareWidth <= 74,
      `center-cropped square should retain expected scale, got ${squareWidth} pixels`);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
