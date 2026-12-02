import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import type { CameraPlan, SessionManifest, TimelineProjectV1 } from "@agent-screen-studio/protocol";
import { buildFFmpegRecipe } from "./index.js";

const manifest: SessionManifest = {
  schemaVersion: 1, sessionId: "audio_test", createdAt: "2026-01-01T00:00:00Z",
  anchorHostTimeNs: 1, durationMs: 4000, fps: 30, sourceWidth: 640, sourceHeight: 360,
  scaleFactor: 1, showsCursor: true, mediaPath: "source.mp4", eventsPath: "events.jsonl",
  window: { windowId: 1, pid: 1, appName: "Test", title: "Test", bounds: { x: 0, y: 0, w: 640, h: 360 }, isOnScreen: true, layer: 0 },
};

const plan: CameraPlan = {
  schemaVersion: 1, sessionId: "audio_test", durationMs: 4000, fps: 30,
  zoomSegments: [], cursorTrack: [], masks: [],
};

function run(command: string, args: string[], maxBuffer = 16 * 1024 * 1024) {
  const result = spawnSync(command, args, { encoding: "utf8", maxBuffer });
  assert.equal(result.status, 0, `${command} failed: ${result.stderr}`);
  return result;
}

function rms(data: Buffer, startSeconds: number, endSeconds: number): number {
  const start = Math.max(0, Math.floor(startSeconds * 48_000));
  const end = Math.min(data.length / 2, Math.floor(endSeconds * 48_000));
  let energy = 0;
  for (let i = start; i < end; i++) {
    const sample = data.readInt16LE(i * 2) / 32768;
    energy += sample * sample;
  }
  return Math.sqrt(energy / Math.max(1, end - start));
}

test("audio edit follows source cuts and per-clip speed, preserving delayed and short tracks with silence", () => {
  run("ffmpeg", ["-version"]);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "renderer-audio-test-"));
  try {
    const input = path.join(dir, "source.mp4");
    const output = path.join(dir, "edited.mp4");
    run("ffmpeg", [
      "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=4",
      "-itsoffset", "0.5", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1.8",
      "-map", "0:v:0", "-map", "1:a:0", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
      "-c:a", "aac", "-t", "4", "-y", input,
    ]);

    const timeline: TimelineProjectV1 = {
      schemaVersion: 1, sessionId: "audio_test", sourceDurationMs: 4000, outputDurationMs: 1750, options: {},
      clips: [
        { id: "clip_1", sourceStartMs: 0, sourceEndMs: 1500, outputStartMs: 0, outputEndMs: 1000, speed: 1.5, kind: "manual" },
        { id: "clip_2", sourceStartMs: 2500, sourceEndMs: 4000, outputStartMs: 1000, outputEndMs: 1750, speed: 2, kind: "manual" },
      ],
    };
    const recipe = buildFFmpegRecipe({
      manifest, plan, timeline, includeAudio: true,
      config: { width: 640, height: 360, fps: 30 }, inputPath: input, outputPath: output,
    });
    run("ffmpeg", recipe.args);

    const probe = JSON.parse(run("ffprobe", [
      "-v", "error", "-count_frames", "-show_entries", "stream=codec_type,sample_rate,duration,nb_read_frames",
      "-of", "json", output,
    ]).stdout) as { streams: Array<{ codec_type: string; duration?: string; nb_read_frames?: string }> };
    const video = probe.streams.find((stream) => stream.codec_type === "video");
    const audio = probe.streams.find((stream) => stream.codec_type === "audio");
    assert.ok(video, "edited output must contain video");
    assert.ok(audio, "edited output must preserve its source audio");
    assert.equal(video.nb_read_frames, "53", "video edit should retain its frame-quantized duration");
    assert.ok(Math.abs(Number(audio.duration) - 53 / 30) < 0.04, "audio must have the same edited duration as video");

    const decoded = spawnSync("ffmpeg", ["-v", "error", "-i", output, "-map", "0:a:0", "-ac", "1", "-ar", "48000", "-f", "s16le", "-"], { maxBuffer: 16 * 1024 * 1024 });
    assert.equal(decoded.status, 0, String(decoded.stderr));
    assert.ok(decoded.stdout instanceof Buffer);
    assert.ok(rms(decoded.stdout, 0.05, 0.2) < 0.02, "delayed source audio must retain leading silence");
    assert.ok(rms(decoded.stdout, 0.45, 0.8) > 0.03, "audio from the retained first range must remain audible after speed change");
    assert.ok(rms(decoded.stdout, 1.2, 1.65) < 0.02, "the retained range beyond the short source track must be padded with silence");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("audio remains opt-in for callers that have not probed the input", () => {
  const recipe = buildFFmpegRecipe({ manifest, plan, config: { width: 640, height: 360, fps: 30 } });
  assert.ok(recipe.args.includes("-an"));
  assert.ok(!recipe.args.includes("[aout]"));
});

test("60-second export keeps two sources aligned and can exclude either source", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "renderer-two-audio-"));
  try {
    const input = path.join(dir, "source.mov");
    const signal = (hz: number) =>
      `aevalsrc=0.15*sin(2*PI*${hz}*t)*(between(t\\,0.1\\,0.4)+between(t\\,59.65\\,59.95)):s=48000:d=60`;
    run("ffmpeg", [
      "-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=10:duration=60",
      "-f", "lavfi", "-i", signal(440), "-f", "lavfi", "-i", signal(880),
      "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "libx264", "-c:a", "aac", input,
    ]);
    let maxTrackSkew = 0;
    let maxSignalSkew = 0;
    for (const indices of [[0, 1], [0], [1]]) {
      const output = path.join(dir, `output-${indices.join("")}.mp4`);
      const recipe = buildFFmpegRecipe({
        manifest: { ...manifest, durationMs: 60_000, sourceWidth: 64, sourceHeight: 64, fps: 10 },
        plan: { ...plan, durationMs: 60_000, fps: 10 },
        audioTrackIndices: indices, config: { width: 64, height: 64, fps: 10 },
        inputPath: input, outputPath: output,
      });
      run("ffmpeg", recipe.args);
      const { streams } = JSON.parse(run("ffprobe", [
        "-v", "error", "-show_entries", "stream=codec_type,start_time,duration", "-of", "json", output,
      ]).stdout) as { streams: { codec_type: string; start_time: string; duration: string }[] };
      const video = streams.find((stream) => stream.codec_type === "video")!;
      const tracks = streams.filter((stream) => stream.codec_type === "audio");
      assert.equal(tracks.length, indices.length);
      for (const [ordinal, track] of tracks.entries()) {
        const videoStart = Number(video.start_time);
        const trackStart = Number(track.start_time);
        const trackSkew = Math.max(Math.abs(trackStart - videoStart),
          Math.abs(trackStart + Number(track.duration) - videoStart - Number(video.duration)));
        maxTrackSkew = Math.max(maxTrackSkew, trackSkew);
        assert.ok(trackSkew < 0.025, "start and end track skew must be below 25 ms");
        for (const [offset, expectedOnset] of [[0, 0.1], [59.5, 0.15]]) {
          const decoded = spawnSync("ffmpeg", [
            "-v", "error", "-ss", String(offset), "-i", output, "-map", `0:a:${ordinal}`,
            "-t", "0.5", "-ac", "1", "-ar", "48000", "-f", "s16le", "-",
          ]);
          assert.equal(decoded.status, 0, String(decoded.stderr));
          const data = decoded.stdout;
          let onset = 0;
          while (onset < data.length / 2 && Math.abs(data.readInt16LE(onset * 2)) < 650) onset++;
          const signalSkew = Math.abs(onset / 48_000 - expectedOnset);
          maxSignalSkew = Math.max(maxSignalSkew, signalSkew);
          assert.ok(signalSkew < 0.025, "decoded tone onset must be within 25 ms of its source time");
          let crossings = 0;
          const start = Math.round((expectedOnset + 0.04) * 96_000);
          for (let i = start; i < start + 19_200; i += 2) {
            if (data.readInt16LE(i - 2) <= 0 && data.readInt16LE(i) > 0) crossings++;
          }
          assert.ok(Math.abs(crossings * 5 - (indices[ordinal] === 0 ? 440 : 880)) < 10,
            "each retained track must contain only its own tone at both ends");
        }
      }
    }
    t.diagnostic(`maximum A/V track skew ${(maxTrackSkew * 1000).toFixed(3)} ms; decoded tone onset skew ${(maxSignalSkew * 1000).toFixed(3)} ms`);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
