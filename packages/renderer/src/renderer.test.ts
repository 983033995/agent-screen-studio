import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import type { CameraPlan, ClickEffectStyle, TimelineProjectV1, ZoomEasing } from "@agent-screen-studio/protocol";
import {
  RendererError,
  buildFFmpegRecipe,
  buildHyperFramesScene,
  buildTimelineProject,
  computeMaskSourceRectPx,
  evaluateCameraAtMs,
  resolveClickEffectStyle,
  type ExtendedSessionManifest,
} from "./index.js";

function makeManifest(overrides: Partial<ExtendedSessionManifest> = {}): ExtendedSessionManifest {
  return {
    schemaVersion: 1,
    sessionId: "sess_renderer_01",
    createdAt: "2026-11-29T08:00:00Z",
    anchorHostTimeNs: 1_000_000_000,
    durationMs: 2000,
    fps: 30,
    sourceWidth: 640,
    sourceHeight: 360,
    scaleFactor: 2,
    showsCursor: false,
    mediaPath: "media/screen.mov",
    eventsPath: "events.jsonl",
    window: {
      windowId: 101,
      pid: 999,
      appName: "Notes",
      bundleId: "com.apple.Notes",
      title: "Notes",
      bounds: { x: 100, y: 100, w: 320, h: 180 },
      isOnScreen: true,
      layer: 0,
    },
    ...overrides,
  };
}

function makePlan(overrides: Partial<CameraPlan> = {}): CameraPlan {
  return {
    schemaVersion: 1,
    sessionId: "sess_renderer_01",
    durationMs: 2000,
    fps: 30,
    zoomSegments: [
      {
        id: "zoom_1",
        startMs: 200,
        endMs: 1800,
        triggerActionIds: ["act_1", "act_2"],
        reason: "Button -> Field",
        points: [
          { tMs: 200, x: 0.5, y: 0.5, scale: 1.0, easing: "easeInOutCubic" },
          { tMs: 550, x: 0.8, y: 0.25, scale: 2.0, easing: "easeInOutCubic" },
          { tMs: 900, x: 0.8, y: 0.25, scale: 2.0, easing: "linear" },
          { tMs: 1250, x: 0.25, y: 0.75, scale: 1.75, easing: "spring" },
          { tMs: 1450, x: 0.25, y: 0.75, scale: 1.75, easing: "linear" },
          { tMs: 1800, x: 0.5, y: 0.5, scale: 1.0, easing: "easeInOutCubic" },
        ],
      },
    ],
    cursorTrack: [
      { tMs: 100, x: 0.5, y: 0.5, click: false },
      { tMs: 700, x: 0.8, y: 0.25, click: true },
      { tMs: 1350, x: 0.25, y: 0.75, click: true },
    ],
    masks: [
      {
        id: "mask_1",
        startMs: 0,
        endMs: 2000,
        bbox: { x: 0.1, y: 0.1, w: 0.25, h: 0.1 },
        style: "solid",
        color: "#1c1c1e",
        label: "API Key",
      },
    ],
    ...overrides,
  };
}

test("buildFFmpegRecipe generates drawbox, zoompan, pad and safe args array", () => {
  const manifest = makeManifest();
  const plan = makePlan();
  const recipe = buildFFmpegRecipe({
    manifest,
    plan,
    config: { width: 640, height: 360, fps: 30, background: "#111318" },
    outputPath: "screen-edited.mp4",
  });

  assert.equal(recipe.schemaVersion, 1);
  assert.equal(recipe.expectedFrameCount, 60);
  assert.equal(recipe.outputPath, "screen-edited.mp4");
  assert.match(recipe.filterGraph, /setpts=PTS-STARTPTS,drawbox=.*?,fps=30,zoompan=/);
  assert.ok(recipe.filterGraph.includes("drawbox=x=64:y=36:w=160:h=36:color=#1c1c1e:t=fill:enable='between(t,0.000,2.000)'"));
  assert.ok(recipe.filterGraph.includes("zoompan=z='"));
  assert.ok(recipe.filterGraph.includes(":d=1:s=640x360:fps=30"));
  assert.ok(recipe.filterGraph.includes("pad=640:360:(ow-iw)/2:(oh-ih)/2:color=#111318"));
  assert.ok(recipe.args.includes("-movflags"));
  assert.ok(recipe.args.includes("+faststart"));
  assert.equal(recipe.args[recipe.args.length - 1], "screen-edited.mp4");
});

test("audio exports select the fast AAC encoder to avoid long stalls on sparse input", () => {
  const recipe = buildFFmpegRecipe({
    manifest: makeManifest({ audioTracks: [{ source: "microphone", index: 0 }] }),
    plan: makePlan(),
    config: { width: 640, height: 360, fps: 30 },
    audioTrackIndices: [0],
  });

  const coderFlag = recipe.args.indexOf("-aac_coder");
  assert.ok(coderFlag >= 0, "audio export must select an explicit AAC coder");
  assert.equal(recipe.args[coderFlag + 1], "fast");
  assert.ok(recipe.args.includes("[aout]"), "audio export must retain the timeline-mapped stream");
});

test("computeMaskSourceRectPx rounds outward to fully cover fractional edge pixels", () => {
  // Exact fractional boundaries: left=10.7 -> floor=10, right=10.7+15.6=26.3 -> ceil=27 (w=17)
  const rect = computeMaskSourceRectPx({ x: 0.107, y: 0.209, w: 0.156, h: 0.105 }, 100, 100);
  assert.deepEqual(rect, { x: 10, y: 20, w: 17, h: 12 });
  assert.ok(rect.x <= 0.107 * 100);
  assert.ok(rect.x + rect.w >= (0.107 + 0.156) * 100);
  assert.ok(rect.y <= 0.209 * 100);
  assert.ok(rect.y + rect.h >= (0.209 + 0.105) * 100);

  // Clamped safely at bottom-right boundary
  const edgeRect = computeMaskSourceRectPx({ x: 0.9, y: 0.9, w: 0.1, h: 0.1 }, 640, 360);
  assert.ok(edgeRect.x + edgeRect.w <= 640);
  assert.ok(edgeRect.y + edgeRect.h <= 360);
});

test("buildFFmpegRecipe supports empty zoomSegments (overview fallback)", () => {
  const recipe = buildFFmpegRecipe({
    manifest: makeManifest(),
    plan: makePlan({ zoomSegments: [], masks: [] }),
    config: { width: 640, height: 360, fps: 30 },
  });

  assert.ok(recipe.filterGraph.includes("zoompan=z='1':"));
  assert.equal(recipe.outputPath, "screen-edited.mp4");
});

test("buildFFmpegRecipe rejects unsupported features with UNSUPPORTED_RENDER_FEATURE", () => {
  const manifest = makeManifest();

  assert.throws(
    () =>
      buildFFmpegRecipe({
        manifest,
        plan: makePlan({
          masks: [
            {
              id: "mask_pix",
              startMs: 0,
              endMs: 2000,
              bbox: { x: 0.1, y: 0.1, w: 0.2, h: 0.1 },
              style: "pixelate",
              color: "#000000",
            },
          ],
        }),
      }),
    (err: unknown) =>
      err instanceof RendererError &&
      err.code === "UNSUPPORTED_RENDER_FEATURE" &&
      err.field === "plan.masks[0].style"
  );

  assert.throws(
    () =>
      buildFFmpegRecipe({
        manifest,
        plan: makePlan(),
        config: { showFakeCursor: true },
      }),
    (err: unknown) =>
      err instanceof RendererError &&
      err.code === "UNSUPPORTED_RENDER_FEATURE" &&
      err.field === "config.showFakeCursor"
  );

  assert.throws(
    () =>
      buildFFmpegRecipe({
        manifest,
        plan: makePlan(),
        config: { motionBlurStrength: 0.3 },
      }),
    (err: unknown) =>
      err instanceof RendererError &&
      err.code === "UNSUPPORTED_RENDER_FEATURE" &&
      err.field === "config.motionBlurStrength"
  );
});

test("default recipe filter and argv match the V1 golden even with an identity timeline", () => {
  const manifest = makeManifest();
  const plan = makePlan({ zoomSegments: [], masks: [] });
  const input = { manifest, plan, config: { width: 640, height: 360 } };
  const filterGraph = "setpts=PTS-STARTPTS,fps=30,zoompan=z='1':x='clip((0.5)*iw-iw/zoom/2,0,iw-iw/zoom)':y='clip((0.5)*ih-ih/zoom/2,0,ih-ih/zoom)':d=1:s=640x360:fps=30,setsar=1,pad=640:360:(ow-iw)/2:(oh-ih)/2:color=#111318,format=yuv420p";
  const args = [
    "-hide_banner", "-loglevel", "error", "-y", "-i", manifest.mediaPath, "-vf", filterGraph,
    "-an", "-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-pix_fmt", "yuv420p",
    "-movflags", "+faststart", "-r", "30", "screen-edited.mp4",
  ];
  for (const timeline of [undefined, buildTimelineProject(input)]) {
    const recipe = buildFFmpegRecipe({ ...input, timeline });
    assert.equal(recipe.filterGraph, filterGraph);
    assert.deepEqual(recipe.args, args);
  }
});

test("a fully covered wallpaper causes no extra compositing, unless corners expose it", () => {
  const manifest = makeManifest();
  const plan = makePlan({ zoomSegments: [], masks: [] });
  const config = { width: 640, height: 360, paddingRatio: 0 };
  const plain = buildFFmpegRecipe({ manifest, plan, config });
  const wallpaper = buildFFmpegRecipe({ manifest, plan, config: { ...config, wallpaper: "ocean" } });
  assert.equal(wallpaper.filterGraph, plain.filterGraph);
  const padded = buildFFmpegRecipe({ manifest, plan, config: { ...config, wallpaper: "ocean", paddingRatio: 0.04 } });
  assert.match(padded.filterGraph, /overlay=/);
  const rounded = buildFFmpegRecipe({ manifest, plan, config: { ...config, wallpaper: "ocean", cornerRadiusPx: 16 } });
  assert.match(rounded.filterGraph, /alphamerge/);
});

test("renderer validates sessionId, dimensions, coordinates, and monotonic keyframes", () => {
  const manifest = makeManifest();

  assert.throws(
    () =>
      buildFFmpegRecipe({
        manifest,
        plan: makePlan({ sessionId: "other_session" }),
      }),
    (err: unknown) => err instanceof RendererError && err.code === "SESSION_MISMATCH"
  );

  assert.throws(
    () =>
      buildFFmpegRecipe({
        manifest: makeManifest({ fps: 0 }),
        plan: makePlan(),
      }),
    (err: unknown) =>
      err instanceof RendererError &&
      err.code === "INVALID_RENDER_INPUT" &&
      err.field === "manifest.fps"
  );

  assert.throws(
    () =>
      buildFFmpegRecipe({
        manifest,
        plan: makePlan({
          zoomSegments: [
            {
              id: "bad_order",
              startMs: 100,
              endMs: 900,
              triggerActionIds: ["a"],
              reason: "bad",
              points: [
                { tMs: 500, x: 0.5, y: 0.5, scale: 1.5, easing: "linear" },
                { tMs: 400, x: 0.5, y: 0.5, scale: 1.0, easing: "linear" },
              ],
            },
          ],
        }),
      }),
    (err: unknown) =>
      err instanceof RendererError &&
      err.code === "INVALID_RENDER_INPUT" &&
      err.field === "plan.zoomSegments[0].points[1].tMs"
  );

  assert.throws(
    () =>
      buildHyperFramesScene({
        manifest,
        plan: makePlan({
          cursorTrack: [{ tMs: 100, x: 1.2, y: 0.5, click: false }],
        }),
      }),
    (err: unknown) =>
      err instanceof RendererError &&
      err.code === "INVALID_RENDER_INPUT" &&
      err.field === "plan.cursorTrack[0].x"
  );
});

test("buildHyperFramesScene exports v1 schema with projected cursor and geometryBreaksUs", () => {
  const manifest = makeManifest({
    sourceWidth: 1200,
    sourceHeight: 900,
    durationUs: 2_000_000,
    geometryEpochs: [
      { geometryEpoch: 1, startPtsUs: 0, bounds: { x: 0, y: 0, w: 600, h: 450 }, scaleFactor: 2 },
      { geometryEpoch: 2, startPtsUs: 1_100_000, bounds: { x: 20, y: 20, w: 600, h: 450 }, scaleFactor: 2 },
    ],
  });
  const plan = makePlan();
  const scene = buildHyperFramesScene({
    manifest,
    plan,
    config: { width: 1920, height: 1080, fps: 30, paddingRatio: 0.05, showFakeCursor: true },
  });

  assert.equal(scene.schemaVersion, 1);
  assert.equal(scene.canvas.width, 1920);
  assert.equal(scene.canvas.height, 1080);
  assert.equal(scene.source.width, 1200);
  assert.equal(scene.source.height, 900);
  assert.deepEqual(scene.geometryBreaksUs, [0, 1_100_000]);
  assert.equal(scene.zoomSegments.length, 1);
  assert.equal(scene.masks.length, 1);
  assert.equal(scene.cursorTrack.length, 3);

  // At t=700ms, camera is zoomed to 2.0 centered around (0.8, 0.25) -> clamped cropX = 0.5, cropY = 0
  const cam700 = evaluateCameraAtMs(plan.zoomSegments, 700);
  assert.equal(Math.round(cam700.scale * 100) / 100, 2);
  const sample700 = scene.cursorTrack[1];
  assert.equal(sample700.tMs, 700);
  assert.equal(sample700.zoomScale, 2);
  assert.ok(Math.abs(sample700.viewportX - 0.6) < 0.01);
  assert.ok(Math.abs(sample700.viewportY - 0.5) < 0.01);
});

test("real FFmpeg execution produces valid MP4 matching recipe dimensions and frames", () => {
  const ffmpegCheck = spawnSync("ffmpeg", ["-version"], { encoding: "utf8" });
  const ffprobeCheck = spawnSync("ffprobe", ["-version"], { encoding: "utf8" });
  assert.equal(ffmpegCheck.status, 0, "ffmpeg binary must be available");
  assert.equal(ffprobeCheck.status, 0, "ffprobe binary must be available");

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "renderer-ffmpeg-test-"));
  try {
    const inputMp4 = path.join(tmpDir, "in.mp4");
    const outputMp4 = path.join(tmpDir, "out.mp4");

    const gen = spawnSync(
      "ffmpeg",
      [
        "-hide_banner",
        "-loglevel",
        "error",
        "-f",
        "lavfi",
        "-i",
        "testsrc2=size=640x360:rate=30",
        "-t",
        "2",
        "-pix_fmt",
        "yuv420p",
        "-y",
        inputMp4,
      ],
      { encoding: "utf8" }
    );
    assert.equal(gen.status, 0, `Synthetic source generation failed: ${gen.stderr}`);

    const manifest = makeManifest({ mediaPath: inputMp4 });
    const plan = makePlan();
    const recipe = buildFFmpegRecipe({
      manifest,
      plan,
      config: { width: 640, height: 360, fps: 30, paddingRatio: 0.04, background: "#101820" },
      inputPath: inputMp4,
      outputPath: outputMp4,
    });

    const render = spawnSync("ffmpeg", recipe.args, { encoding: "utf8" });
    assert.equal(render.status, 0, `FFmpeg render failed: ${render.stderr}`);
    assert.ok(fs.existsSync(outputMp4), "output MP4 must exist");

    const probe = spawnSync(
      "ffprobe",
      [
        "-v",
        "error",
        "-select_streams",
        "v:0",
        "-count_frames",
        "-show_entries",
        "stream=codec_name,width,height,nb_read_frames",
        "-of",
        "json",
        outputMp4,
      ],
      { encoding: "utf8" }
    );
    assert.equal(probe.status, 0, `ffprobe failed: ${probe.stderr}`);

    const parsed = JSON.parse(probe.stdout) as {
      streams: Array<{ codec_name: string; width: number; height: number; nb_read_frames: string }>;
    };
    assert.equal(parsed.streams.length, 1);
    const stream = parsed.streams[0];
    assert.equal(stream.codec_name, "h264");
    assert.equal(stream.width, 640);
    assert.equal(stream.height, 360);
    assert.ok(Number(stream.nb_read_frames) >= 55, `Expected >= 55 frames, got ${stream.nb_read_frames}`);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("FFmpeg scalar expressions agree with TS on 101 samples for each new easing and step", () => {
  const variants: Array<[ZoomEasing, ("step" | undefined)?]> = [
    ["easeOutExpo"], ["easeOutBack"], ["smootherstep"], ["linear", "step"],
  ];
  for (const [easing, interpolation] of variants) {
    const plan = makePlan({ masks: [], zoomSegments: [{
      id: "curves", startMs: 0, endMs: 1500, reason: "", triggerActionIds: [],
      points: [
        { tMs: 0, x: 0.2, y: 0.8, scale: 1, easing: "linear" },
        { tMs: 1000, x: 0.95, y: 0.05, scale: 2.4, easing, interpolation },
      ],
    }] });
    const { filterGraph } = buildFFmpegRecipe({ manifest: makeManifest(), plan });
    const [, scale, x, y] = /zoompan=z='([^']+)':x='clip\(\((.+)\)\*iw-iw\/zoom\/2,0,iw-iw\/zoom\)':y='clip\(\((.+)\)\*ih-ih\/zoom\/2,0,ih-ih\/zoom\)'/.exec(filterGraph)!;
    const channels = [scale, x, y].map((expr) => expr.replaceAll("it", "t")).join("|");
    const samples = spawnSync("ffmpeg", [
      "-v", "error", "-f", "lavfi", "-i", `aevalsrc=exprs='${channels}':s=100`,
      "-af", "atrim=end_sample=101", "-f", "f64le", "pipe:1",
    ]);
    assert.equal(samples.status, 0, samples.stderr.toString());
    assert.equal(samples.stdout.length, 101 * 3 * 8);
    for (let i = 0; i <= 100; i++) {
      const expected = evaluateCameraAtMs(plan.zoomSegments, i * 10);
      for (const [j, value] of [expected.scale, expected.x, expected.y].entries()) {
        const actual = samples.stdout.readDoubleLE((i * 3 + j) * 8);
        assert.ok(Math.abs(actual - value) < 1e-6, `${easing} ${interpolation} at ${i * 10}ms channel ${j}: ${actual} vs ${value}`);
      }
    }
  }
});

test("real FFmpeg renders a trimmed and sped-up project with wallpaper, round corners, and blur", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "renderer-v2-"));
  try {
    const run = (bin: string, args: string[]) => {
      const result = spawnSync(bin, args);
      assert.equal(result.status, 0, result.stderr.toString());
      return result.stdout;
    };
    const inputPath = path.join(dir, "in.mp4");
    const outputPath = path.join(dir, "out.mp4");
    // Remove some timestamps without closing gaps to exercise CFR conversion from VFR.
    run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "color=white:s=160x90:r=10:d=8",
      "-vf", "select='not(eq(mod(n,7),4))'", "-fps_mode", "vfr", inputPath]);
    const manifest = makeManifest({ durationMs: 8000, fps: 10, sourceWidth: 160, sourceHeight: 90 });
    const plan = makePlan({ durationMs: 8000, fps: 10, zoomSegments: [], masks: [] });
    const timeline: TimelineProjectV1 = {
      schemaVersion: 1, sessionId: manifest.sessionId, sourceDurationMs: 8000, outputDurationMs: 4600,
      options: { autoTrimIdle: true, idleSpeedup: 2 },
      clips: [
        { id: "a", sourceStartMs: 1000, sourceEndMs: 2100, outputStartMs: 0, outputEndMs: 1100, speed: 1, kind: "active" },
        { id: "b", sourceStartMs: 2100, sourceEndMs: 5100, outputStartMs: 1100, outputEndMs: 2600, speed: 2, kind: "idle_speedup" },
        { id: "c", sourceStartMs: 5100, sourceEndMs: 7100, outputStartMs: 2600, outputEndMs: 4600, speed: 1, kind: "active" },
      ],
    };
    const recipe = buildFFmpegRecipe({ manifest, plan, timeline, inputPath, outputPath, config: {
      width: 160, height: 90, fps: 10, wallpaper: "aurora", cornerRadiusPx: 20, motionBlurStrength: 0.4,
    } });
    assert.equal(recipe.expectedFrameCount, 46);
    assert.equal(recipe.durationMs, 4600);
    assert.match(recipe.filterGraph, /zoompan=.*tmix=.*trim=start_frame=10/);
    run("ffmpeg", recipe.args);
    const probe = JSON.parse(run("ffprobe", ["-v", "error", "-count_frames", "-select_streams", "v:0",
      "-show_entries", "stream=width,height,nb_read_frames,duration,avg_frame_rate", "-of", "json", outputPath]).toString());
    assert.deepEqual(probe.streams, [{
      width: 160, height: 90, avg_frame_rate: "10/1", duration: "4.600000", nb_read_frames: "46",
    }]);
    const rgb = run("ffmpeg", ["-v", "error", "-i", outputPath, "-frames:v", "1",
      "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]);
    const pixel = (x: number, y: number) => [...rgb.subarray((y * 160 + x) * 3, (y * 160 + x) * 3 + 3)];
    assert.ok(pixel(80, 45).every((c) => c > 220), "foreground remains white inside the rounded window");
    assert.ok(pixel(0, 0).every((c) => c < 200), "wallpaper shows through the rounded corner at zero padding");
    assert.notDeepEqual(pixel(0, 0), pixel(159, 89), "wallpaper colors vary across the canvas");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("click highlights follow kept frames and never indicate a masked interaction", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "renderer-click-"));
  try {
    const ffmpeg = (args: string[]) => {
      const result = spawnSync("ffmpeg", ["-v", "error", ...args]);
      assert.equal(result.status, 0, result.stderr.toString());
      return result.stdout;
    };
    const inputPath = path.join(dir, "in.mp4");
    const outputPath = path.join(dir, "out.mp4");
    ffmpeg(["-f", "lavfi", "-i", "color=black:s=160x90:r=10:d=2", inputPath]);
    const manifest = makeManifest({ fps: 10, sourceWidth: 160, sourceHeight: 90 });
    const plan = makePlan({ fps: 10, zoomSegments: [], cursorTrack: [200, 500, 900, 1100, 1300].map((tMs) =>
      ({ tMs, x: tMs === 1100 ? 0.25 : 0.5, y: 0.5, click: true })), masks: [{
      id: "mask", startMs: 800, endMs: 1100, bbox: { x: 0.48, y: 0.48, w: 0.04, h: 0.04 },
      style: "solid", color: "#000000",
    }] });
    const timeline: TimelineProjectV1 = { schemaVersion: 1, sessionId: manifest.sessionId, sourceDurationMs: 2000,
      outputDurationMs: 1700, options: {}, clips: [
        { id: "a", sourceStartMs: 0, sourceEndMs: 400, outputStartMs: 0, outputEndMs: 400, speed: 1, kind: "manual" },
        { id: "b", sourceStartMs: 700, sourceEndMs: 2000, outputStartMs: 400, outputEndMs: 1700, speed: 1, kind: "manual" },
      ] };
    const recipe = buildFFmpegRecipe({ manifest, plan, timeline, inputPath, outputPath, config: {
      width: 160, height: 90, fps: 10, paddingRatio: 0, showClickEffects: true,
    } });
    ffmpeg(recipe.args);
    const rgb = ffmpeg(["-i", outputPath, "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]);
    const frameBytes = 160 * 90 * 3;
    const highlighted = (frame: number) => {
      const center = (frame * 160 * 90 + 45 * 160 + 80) * 3;
      assert.ok(rgb[center + 1] < 35, "the center of the ring stays transparent");
      return rgb.subarray(frame * frameBytes, (frame + 1) * frameBytes).some((value, i) => i % 3 === 1 && value > 100);
    };
    assert.equal(rgb.length, 17 * frameBytes);
    assert.deepEqual(Array.from({ length: 17 }, (_, i) => i).filter(highlighted), [2, 3, 8, 9, 10, 11, 12]);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("click effect style resolution enforces switch precedence and validation", () => {
  assert.equal(resolveClickEffectStyle({}), undefined);
  assert.equal(resolveClickEffectStyle({ showClickEffects: true }), "ring");
  assert.equal(resolveClickEffectStyle({ showClickEffects: false, clickEffectStyle: "ripple" }), undefined);
  assert.equal(resolveClickEffectStyle({ clickEffectStyle: "spotlight" }), "spotlight");
  assert.equal(resolveClickEffectStyle({ showClickEffects: true, clickEffectStyle: "crosshair" }), "crosshair");

  const manifest = makeManifest();
  const plan = makePlan({ zoomSegments: [], masks: [] });

  const disabledRecipe = buildFFmpegRecipe({
    manifest,
    plan,
    config: { width: 640, height: 360, showClickEffects: false, clickEffectStyle: "ripple" },
  });
  assert.doesNotMatch(disabledRecipe.filterGraph, /click-(ring|ripple|spotlight|crosshair)/);

  const implicitStyleRecipe = buildFFmpegRecipe({
    manifest,
    plan,
    config: { width: 640, height: 360, clickEffectStyle: "spotlight" },
  });
  assert.match(implicitStyleRecipe.filterGraph, /\[click-spotlight\]/);

  assert.throws(
    () =>
      buildFFmpegRecipe({
        manifest,
        plan,
        config: { showClickEffects: false, clickEffectStyle: "laser" as ClickEffectStyle },
      }),
    (err: unknown) =>
      err instanceof RendererError &&
      err.code === "INVALID_RENDER_INPUT" &&
      err.field === "config.clickEffectStyle"
  );
});

test("all four click effect styles render distinct lightweight geometry, respect masks, source zoom, and slice bounds", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "renderer-click-styles-"));
  try {
    const ffmpeg = (args: string[]) => {
      const result = spawnSync("ffmpeg", ["-v", "error", ...args], { maxBuffer: 32 * 1024 * 1024 });
      assert.equal(result.status, 0, result.stderr.toString());
      return result.stdout;
    };
    const inputPath = path.join(dir, "in.mp4");
    ffmpeg(["-f", "lavfi", "-i", "color=black:s=160x90:r=10:d=1", inputPath]);

    const manifest = makeManifest({ durationMs: 1000, fps: 10, sourceWidth: 160, sourceHeight: 90 });
    const plan = makePlan({
      durationMs: 1000,
      fps: 10,
      zoomSegments: [],
      masks: [
        {
          id: "m1",
          startMs: 400,
          endMs: 700,
          bbox: { x: 0.48, y: 0.48, w: 0.04, h: 0.04 },
          style: "solid",
          color: "#000000",
        },
      ],
      cursorTrack: [
        // Frame 2..3 (200..400ms), clipped cleanly at slice 1 endMs=400
        { tMs: 200, x: 0.5, y: 0.5, click: true },
        // Near mask at (0.43, 0.5) -> x=68: larger spotlight/ripple overlaps mask [76,84] during 400..700ms;
        // placed in deleted gap [400,600) so never shown anyway, plus masked click inside [600,1000) at 600ms:
        { tMs: 600, x: 0.45, y: 0.5, click: true },
      ],
    });
    const timeline: TimelineProjectV1 = {
      schemaVersion: 1,
      sessionId: manifest.sessionId,
      sourceDurationMs: 1000,
      outputDurationMs: 800,
      options: {},
      clips: [
        { id: "c1", sourceStartMs: 0, sourceEndMs: 400, outputStartMs: 0, outputEndMs: 400, speed: 1, kind: "manual" },
        { id: "c2", sourceStartMs: 600, sourceEndMs: 1000, outputStartMs: 400, outputEndMs: 800, speed: 1, kind: "manual" },
      ],
    };

    const sampleGreen = (rgb: Buffer, frame: number, x: number, y: number) => {
      return rgb[(frame * 160 * 90 + y * 160 + x) * 3 + 1];
    };

    for (const style of ["ring", "ripple", "spotlight", "crosshair"] as const) {
      const outputPath = path.join(dir, `${style}.mp4`);
      const recipe = buildFFmpegRecipe({
        manifest,
        plan,
        timeline,
        inputPath,
        outputPath,
        config: { width: 160, height: 90, fps: 10, paddingRatio: 0, clickEffectStyle: style },
      });

      // Must build only a single small sprite once (trim=end_frame=1), never full-frame or per-pulse geq.
      assert.equal((recipe.filterGraph.match(/geq=/g) ?? []).length, 1);
      assert.match(recipe.filterGraph, /nullsrc=s=\d+x\d+:r=10,trim=end_frame=1,format=rgba,geq=/);
      assert.doesNotMatch(recipe.filterGraph, /nullsrc=s=160x90/);
      assert.match(recipe.filterGraph, new RegExp(`\\[click-${style}\\]`));

      ffmpeg(recipe.args);
      const rgb = ffmpeg(["-i", outputPath, "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]);
      assert.equal(rgb.length, 8 * 160 * 90 * 3);

      // Slice 1 pulse (200..400ms) lights frames 2, 3 and NEVER bleeds into slice 2 (frame 4, source 600ms)
      // Also masked near-click at 600ms (x=0.45) is suppressed for all styles so frames 4..7 have no highlight.
      for (const quietFrame of [0, 1, 4, 5, 6, 7]) {
        const frameSlice = rgb.subarray(quietFrame * 160 * 90 * 3, (quietFrame + 1) * 160 * 90 * 3);
        assert.ok(
          !frameSlice.some((v, i) => i % 3 === 1 && v > 30),
          `${style}: expected quiet frame ${quietFrame} to have no click effect`
        );
      }

      // Inspect frame 2 at click center (80, 45)
      const centerG = sampleGreen(rgb, 2, 80, 45);
      if (style === "ring") {
        assert.ok(centerG < 30, "ring center must stay hollow");
        assert.ok(sampleGreen(rgb, 2, 86, 45) > 150, "ring radius=6 must be bright");
        assert.ok(sampleGreen(rgb, 2, 92, 45) < 30, "ring outer r=12 must be transparent");
      } else if (style === "ripple") {
        assert.ok(centerG < 30, "ripple center must stay hollow");
        assert.ok(sampleGreen(rgb, 2, 85, 45) > 140, "ripple inner wave r=5 must be bright");
        assert.ok(sampleGreen(rgb, 2, 88, 45) < 30, "ripple trough r=8 must stay transparent");
        assert.ok(sampleGreen(rgb, 2, 92, 45) > 110, "ripple outer wave r=12 must be bright");
      } else if (style === "spotlight") {
        assert.ok(centerG > 140, `spotlight center must be filled/bright, got ${centerG}`);
        assert.ok(sampleGreen(rgb, 2, 86, 45) > 50, "spotlight mid-radius must glow");
        assert.ok(sampleGreen(rgb, 2, 86, 51) > 25, "spotlight diagonal must glow");
        assert.ok(sampleGreen(rgb, 2, 95, 45) < 15, "spotlight edge must fade to zero");
      } else if (style === "crosshair") {
        assert.ok(centerG < 30, "crosshair center must stay hollow");
        assert.ok(sampleGreen(rgb, 2, 87, 45) > 100, "crosshair +X arm must be bright");
        assert.ok(sampleGreen(rgb, 2, 73, 45) > 100, "crosshair -X arm must be bright");
        assert.ok(sampleGreen(rgb, 2, 80, 52) > 150, "crosshair +Y arm must be bright");
        assert.ok(sampleGreen(rgb, 2, 80, 38) > 150, "crosshair -Y arm must be bright");
        assert.ok(sampleGreen(rgb, 2, 86, 51) < 20, "crosshair diagonal must stay transparent");
      }
    }

    // Verify source-coordinate anchoring under camera zoom: a click at (0.25, 0.25) zoomed 2x centered at (0.25, 0.25)
    // must project to the center of the output canvas (80, 45) in spotlight mode.
    const zoomPlan = makePlan({
      durationMs: 1000,
      fps: 10,
      masks: [],
      zoomSegments: [
        {
          id: "z1",
          startMs: 0,
          endMs: 1000,
          triggerActionIds: ["a1"],
          reason: "zoom corner",
          points: [{ tMs: 0, x: 0.25, y: 0.25, scale: 2, easing: "linear" }],
        },
      ],
      cursorTrack: [{ tMs: 200, x: 0.25, y: 0.25, click: true }],
    });
    const zoomOut = path.join(dir, "zoom-spot.mp4");
    const zoomRecipe = buildFFmpegRecipe({
      manifest,
      plan: zoomPlan,
      inputPath,
      outputPath: zoomOut,
      config: { width: 160, height: 90, fps: 10, paddingRatio: 0, clickEffectStyle: "spotlight" },
    });
    ffmpeg(zoomRecipe.args);
    const zoomRgb = ffmpeg(["-i", zoomOut, "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]);
    assert.ok(sampleGreen(zoomRgb, 2, 80, 45) > 140, "Zoomed spotlight must track source coordinates into canvas center");
    assert.ok(sampleGreen(zoomRgb, 2, 40, 22) < 25, "Unzoomed original source position must not carry spotlight");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("studio click presets render and decay; refraction shifts real pixels and focus preserves the center", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "renderer-studio-pulse-"));
  try {
    const ffmpeg = (args: string[]) => {
      const result = spawnSync("ffmpeg", ["-v", "error", ...args], { maxBuffer: 12 * 1024 * 1024 });
      assert.equal(result.status, 0, result.stderr.toString());
      return result.stdout;
    };
    const inputPath = path.join(dir, "input.mp4");
    ffmpeg(["-f", "lavfi", "-i", "color=c=0x808080:s=160x90:r=30:d=0.6,drawbox=x=84:y=0:w=2:h=90:c=black:t=fill", inputPath]);
    const manifest = makeManifest({ sourceWidth: 160, sourceHeight: 90, fps: 30, durationMs: 600 });
    const plan = makePlan({ durationMs: 600, fps: 30, zoomSegments: [], masks: [],
      cursorTrack: [{ tMs: 100, x: 80 / 159, y: 44 / 89, click: true }],
    });
    for (const style of ["press", "refract", "focus"] as const) {
      const outputPath = path.join(dir, `${style}.mp4`);
      const recipe = buildFFmpegRecipe({ manifest, plan, inputPath, outputPath,
        config: { width: 160, height: 90, fps: 30, paddingRatio: 0, clickEffectStyle: style },
      });
      ffmpeg(recipe.args);
      const pixels = ffmpeg(["-i", outputPath, "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]);
      const at = (f: number, x: number, y = 44) => pixels[((f * 90 + y) * 160 + x) * 3];
      for (const x of [80, 83, 84, 94, 101]) {
        assert.ok(Math.abs(at(15, x) - at(0, x)) < 8, `${style} must be gone after 240ms`);
      }
      if (style === "press") assert.ok(at(5, 80, 41) > at(0, 80, 41) + 25, "a fine light contour appears");
      if (style === "focus") {
        assert.ok(Math.abs(at(5, 80) - at(0, 80)) < 8, "focus must leave the center alone");
        assert.ok(at(5, 94) < at(0, 94) - 12, "focus must gently dim the neighborhood");
      }
      if (style === "refract") {
        assert.ok(at(5, 84) > at(0, 84) + 12, "refraction must displace the scene edge behind the glass, beyond drawing a ring");
      }
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("shutter and spark presets render distinct geometry, contract or flare outward, decay cleanly, and respect masks and slices", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "renderer-shutter-spark-"));
  try {
    const ffmpeg = (args: string[]) => {
      const result = spawnSync("ffmpeg", ["-v", "error", ...args], { maxBuffer: 24 * 1024 * 1024 });
      assert.equal(result.status, 0, result.stderr.toString());
      return result.stdout;
    };

    const inputPath = path.join(dir, "input-30fps.mp4");
    ffmpeg(["-f", "lavfi", "-i", "color=c=0x808080:s=160x90:r=30:d=0.6", inputPath]);
    const manifest = makeManifest({ sourceWidth: 160, sourceHeight: 90, fps: 30, durationMs: 600 });
    const plan = makePlan({
      durationMs: 600,
      fps: 30,
      zoomSegments: [],
      masks: [],
      cursorTrack: [{ tMs: 100, x: 80 / 159, y: 44 / 89, click: true }],
    });

    for (const style of ["shutter", "spark"] as const) {
      const outputPath = path.join(dir, `${style}.mp4`);
      const recipe = buildFFmpegRecipe({
        manifest,
        plan,
        inputPath,
        outputPath,
        config: { width: 160, height: 90, fps: 30, paddingRatio: 0, clickEffectStyle: style },
      });

      assert.equal((recipe.filterGraph.match(/geq=/g) ?? []).length, 4);
      assert.match(recipe.filterGraph, /nullsrc=s=24x24:r=30,trim=end_frame=1,format=rgba,geq=/);
      assert.doesNotMatch(recipe.filterGraph, /nullsrc=s=160x90/);
      assert.match(recipe.filterGraph, new RegExp(`\\[click-${style}-0\\]`));

      ffmpeg(recipe.args);
      const pixels = ffmpeg(["-i", outputPath, "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]);
      const redAt = (f: number, x: number, y: number) => pixels[((f * 90 + y) * 160 + x) * 3];

      // Cleanly gone after 240ms window (click at 100ms, frame 15 is 500ms)
      for (const [x, y] of [[80, 44], [87, 51], [74, 38], [91, 55]] as const) {
        assert.ok(Math.abs(redAt(15, x, y) - redAt(0, x, y)) < 8, `${style} must decay after 240ms at (${x},${y})`);
      }

      if (style === "shutter") {
        // Stage 0 (100ms = frame 3): outer corners visible while inner corner is dark
        assert.ok(redAt(3, 91, 55) > redAt(0, 91, 55) + 25, "shutter stage 0 outer corner must glow");
        // Stage 1 (166.67ms = frame 5): brackets contract inward to inner corner (87, 51)
        assert.ok(redAt(5, 87, 51) > redAt(0, 87, 51) + 45, "shutter stage 1 inner corner must shine");
        assert.ok(redAt(5, 91, 55) < redAt(0, 91, 55) + 12, "shutter outer corner fades once contracted");
        // Hollow center and hollow mid-axis gaps distinguish shutter from box/ring
        assert.ok(Math.abs(redAt(5, 80, 44) - redAt(0, 80, 44)) < 8, "shutter center must stay hollow");
        assert.ok(Math.abs(redAt(5, 80, 37) - redAt(0, 80, 37)) < 8, "shutter mid-top gap must stay hollow");
      } else {
        // Stage 0 (100ms = frame 3): warm core flash at center
        assert.ok(redAt(3, 80, 44) > redAt(0, 80, 44) + 45, "spark stage 0 must flash at center");
        // Stage 2 (233.33ms = frame 7): center clears, 45-deg diagonal ray flares outward, orthogonal axis stays clean
        assert.ok(Math.abs(redAt(7, 80, 44) - redAt(0, 80, 44)) < 8, "spark core clears by stage 2");
        assert.ok(redAt(7, 74, 38) > redAt(0, 74, 38) + 35, "spark 45-degree diagonal ray must light up");
        assert.ok(Math.abs(redAt(7, 74, 44) - redAt(0, 74, 44)) < 8, "spark must leave orthogonal axis clean");
      }
    }

    // Mask suppression and timeline slice boundary clipping at 10fps
    const clipIn = path.join(dir, "input-10fps.mp4");
    ffmpeg(["-f", "lavfi", "-i", "color=black:s=160x90:r=10:d=1", clipIn]);
    const clipManifest = makeManifest({ sourceWidth: 160, sourceHeight: 90, fps: 10, durationMs: 1000 });
    const clipPlan = makePlan({
      durationMs: 1000,
      fps: 10,
      zoomSegments: [],
      masks: [{ id: "m1", startMs: 400, endMs: 700, bbox: { x: 0.45, y: 0.45, w: 0.1, h: 0.1 }, style: "solid", color: "#000000" }],
      cursorTrack: [
        { tMs: 200, x: 0.5, y: 0.5, click: true },
        { tMs: 600, x: 0.5, y: 0.5, click: true },
      ],
    });
    const timeline: TimelineProjectV1 = {
      schemaVersion: 1,
      sessionId: clipManifest.sessionId,
      sourceDurationMs: 1000,
      outputDurationMs: 800,
      options: {},
      clips: [
        { id: "c1", sourceStartMs: 0, sourceEndMs: 400, outputStartMs: 0, outputEndMs: 400, speed: 1, kind: "manual" },
        { id: "c2", sourceStartMs: 600, sourceEndMs: 1000, outputStartMs: 400, outputEndMs: 800, speed: 1, kind: "manual" },
      ],
    };

    for (const style of ["shutter", "spark"] as const) {
      const clipOut = path.join(dir, `${style}-clipped.mp4`);
      const recipe = buildFFmpegRecipe({
        manifest: clipManifest,
        plan: clipPlan,
        timeline,
        inputPath: clipIn,
        outputPath: clipOut,
        config: { width: 160, height: 90, fps: 10, paddingRatio: 0, clickEffectStyle: style },
      });
      ffmpeg(recipe.args);
      const pixels = ffmpeg(["-i", clipOut, "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]);
      assert.equal(pixels.length, 8 * 160 * 90 * 3);
      for (const frame of [4, 5, 6, 7]) {
        const frameSlice = pixels.subarray(frame * 160 * 90 * 3, (frame + 1) * 160 * 90 * 3);
        let maxR = 0;
        for (let i = 0; i < frameSlice.length; i += 3) {
          if (frameSlice[i] > maxR) maxR = frameSlice[i];
        }
        assert.ok(maxR < 20, `${style} frame ${frame} after masked/clipped boundary should stay unlit, got maxR=${maxR}`);
      }
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("multi-keyframe drift ramp and two-beat pulse zoom curves evaluate monotonically and render distinct zoomed frames", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "renderer-drift-pulse-"));
  try {
    const ffmpeg = (args: string[]) => {
      const result = spawnSync("ffmpeg", ["-v", "error", ...args], { maxBuffer: 12 * 1024 * 1024 });
      assert.equal(result.status, 0, result.stderr.toString());
      return result.stdout;
    };

    const inputPath = path.join(dir, "in.mp4");
    ffmpeg([
      "-f", "lavfi",
      "-i", "color=c=0x111111:s=160x90:r=10:d=1.2,drawbox=x=110:y=40:w=20:h=20:c=0x00ff00:t=fill",
      inputPath,
    ]);
    const manifest = makeManifest({ sourceWidth: 160, sourceHeight: 90, fps: 10, durationMs: 1200 });

    const driftPlan = makePlan({
      durationMs: 1200,
      fps: 10,
      masks: [],
      cursorTrack: [],
      zoomSegments: [
        {
          id: "drift_1",
          startMs: 100,
          endMs: 1100,
          triggerActionIds: ["a1"],
          reason: "Drift hold push",
          points: [
            { tMs: 100, x: 0.5, y: 0.5, scale: 1.0, easing: "smootherstep" },
            { tMs: 400, x: 0.75, y: 0.55, scale: 1.6, easing: "smootherstep" },
            { tMs: 800, x: 0.75, y: 0.55, scale: 2.1, easing: "linear" },
            { tMs: 1100, x: 0.5, y: 0.5, scale: 1.0, easing: "smootherstep" },
          ],
        },
      ],
    });
    assert.ok(Math.abs(evaluateCameraAtMs(driftPlan.zoomSegments, 400).scale - 1.6) < 0.01);
    assert.ok(Math.abs(evaluateCameraAtMs(driftPlan.zoomSegments, 600).scale - 1.85) < 0.01);
    assert.ok(Math.abs(evaluateCameraAtMs(driftPlan.zoomSegments, 800).scale - 2.1) < 0.01);

    const pulsePlan = makePlan({
      durationMs: 1200,
      fps: 10,
      masks: [],
      cursorTrack: [],
      zoomSegments: [
        {
          id: "pulse_1",
          startMs: 100,
          endMs: 1100,
          triggerActionIds: ["a1"],
          reason: "Two-beat pulse",
          points: [
            { tMs: 100, x: 0.5, y: 0.5, scale: 1.0, easing: "easeOutExpo" },
            { tMs: 250, x: 0.75, y: 0.55, scale: 1.4, easing: "easeOutExpo" },
            { tMs: 400, x: 0.75, y: 0.55, scale: 1.4, easing: "linear" },
            { tMs: 600, x: 0.75, y: 0.55, scale: 2.1, easing: "easeOutExpo" },
            { tMs: 850, x: 0.75, y: 0.55, scale: 2.1, easing: "linear" },
            { tMs: 1100, x: 0.5, y: 0.5, scale: 1.0, easing: "easeOutExpo" },
          ],
        },
      ],
    });
    assert.ok(Math.abs(evaluateCameraAtMs(pulsePlan.zoomSegments, 300).scale - 1.4) < 0.01);
    assert.ok(Math.abs(evaluateCameraAtMs(pulsePlan.zoomSegments, 700).scale - 2.1) < 0.01);

    for (const [name, p] of [["drift", driftPlan], ["pulse", pulsePlan]] as const) {
      const outputPath = path.join(dir, `${name}.mp4`);
      const recipe = buildFFmpegRecipe({
        manifest,
        plan: p,
        inputPath,
        outputPath,
        config: { width: 160, height: 90, fps: 10, paddingRatio: 0, showClickEffects: false },
      });
      ffmpeg(recipe.args);
      const pixels = ffmpeg(["-i", outputPath, "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"]);
      assert.equal(pixels.length, 12 * 160 * 90 * 3);
      // Sample green pixels near canvas center at rest (frame 0) vs zoomed peak (frame 7)
      const countGreenCenter = (frame: number) => {
        let count = 0;
        for (let y = 30; y < 60; y++) {
          for (let x = 60; x < 100; x++) {
            const idx = (frame * 160 * 90 + y * 160 + x) * 3;
            if (pixels[idx + 1] > 180 && pixels[idx] < 60) count++;
          }
        }
        return count;
      };
      assert.equal(countGreenCenter(0), 0, `${name} frame 0 should not center the off-center green target`);
      assert.ok(countGreenCenter(7) > 80, `${name} zoomed peak must draw the magnified green target into center`);
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("manual edits reorder and repeat source pixels, retime and grade each occurrence", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "studio-manual-look-"));
  function run(args: string[]) {
    const result = spawnSync("ffmpeg", ["-v", "error", ...args]);
    assert.equal(result.status, 0, result.stderr.toString());
    return result.stdout;
  }
  try {
    const input = path.join(dir, "source.mp4"), output = path.join(dir, "edit.mp4");
    run(["-f", "lavfi", "-i", "color=red:s=160x90:r=10:d=1", "-f", "lavfi", "-i", "color=blue:s=160x90:r=10:d=1",
      "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0", "-pix_fmt", "yuv420p", input]);
    const manifest = makeManifest({sourceWidth:160, sourceHeight:90, fps:10});
    const plan = makePlan({zoomSegments:[], masks:[], cursorTrack:[]});
    const timeline: TimelineProjectV1 = {schemaVersion:1,sessionId:plan.sessionId,sourceDurationMs:2000,outputDurationMs:3500,options:{},clips:[
      {id:"blue",kind:"manual",sourceStartMs:1000,sourceEndMs:2000,outputStartMs:0,outputEndMs:500,speed:2},
      {id:"red",kind:"manual",sourceStartMs:0,sourceEndMs:1000,outputStartMs:500,outputEndMs:2500,speed:0.5},
      {id:"gray",kind:"manual",sourceStartMs:1000,sourceEndMs:2000,outputStartMs:2500,outputEndMs:3500,speed:1,look:"mono"}]};
    const recipe = buildFFmpegRecipe({manifest,plan,timeline,inputPath:input,outputPath:output,
      config:{width:160,height:90,fps:10,paddingRatio:0}});
    run(recipe.args);
    const rgb = run(["-i",output,"-vf","scale=1:1","-f","rawvideo","-pix_fmt","rgb24","pipe:1"]);
    assert.equal(rgb.length, 35*3);
    const pixel=(n:number)=>[...rgb.subarray(n*3,n*3+3)];
    for (const i of [0,4]) assert.ok(pixel(i)[2] > pixel(i)[0]+100);
    for (const i of [5,24]) assert.ok(pixel(i)[0] > pixel(i)[2]+100);
    for (const i of [25,34]) assert.ok(Math.max(...pixel(i))-Math.min(...pixel(i))<8);
  } finally { fs.rmSync(dir, {recursive:true,force:true}); }
});
