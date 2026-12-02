import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { exportSessionDirectory } from "./export-session.js";

test("edited privacy track covers source frames through zoom, reordered cuts and portrait padding", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "studio-privacy-"));
  const write = (file: string, value: unknown) => fs.writeFileSync(path.join(dir, file), JSON.stringify(value));
  const event = { seq: 7, actionId: "target", phase: "mark", hostTimeNs: 1, ptsUs: 500000, geometryEpoch: 1,
    space: "window_norm", bbox: {x: 0.3, y: 0.3, w: 0.2, h: 0.2} };
  const manifest = { schemaVersion: 1, sessionId: "privacy", durationMs: 2000, sourceWidth: 160,
    sourceHeight: 90, fps: 20, mediaPath: "source.mov", eventsPath: "events.jsonl", scaleFactor: 1 };
  const opts = { sessionDir: dir, renderConfig: { width: 96, height: 160, fps: 30, paddingRatio: 0.05 },
    editOptions: {sourceRanges: [{startMs: 600, endMs: 1100}, {startMs: 0, endMs: 850}]} };
  try {
    const source = spawnSync("ffmpeg", ["-v", "error", "-f", "lavfi", "-i",
      "color=gray:s=160x90:r=20:d=2,drawbox=x=48:y=27:w=32:h=18:c=red:t=fill",
      "-c:v", "libx264", "-pix_fmt", "yuv420p", path.join(dir,"source.mov")]);
    assert.equal(source.status, 0, String(source.stderr));
    write("manifest.json", manifest);
    const captured = { ...event, phase: "mask", seq: 8, bbox: { x: 0, y: 0, w: 0.01, h: 0.01 } };
    fs.writeFileSync(path.join(dir, "events.jsonl"), [event,captured].map(e=>JSON.stringify(e)).join("\n"));
    const mask = {id: "mask_8", startMs: 0, endMs: 2000, bbox: {x: 0.25,y: 0.2,w: 0.35,h: 0.4}};
    const track = {schemaVersion: 1, sessionId: manifest.sessionId, capturedMaskSeqs: [8], masks: [mask]};
    const reds = async (name: string) => {
      const result = await exportSessionDirectory({...opts, outputFileName: name});
      assert.ok(result.encodedVideoPath && result.zoomSegmentCount > 0);
      const {status, stdout, stderr} = spawnSync("ffmpeg", ["-v","error","-i",result.encodedVideoPath,
        "-f","rawvideo","-pix_fmt","rgb24","pipe:1"], {maxBuffer: 8 * 1024 * 1024});
      assert.equal(status, 0, String(stderr));
      const frame = opts.renderConfig.width * opts.renderConfig.height * 3;
      assert.ok(stdout.length > frame && stdout.length % frame === 0);
      const totals: number[] = [];
      for (let offset = 0; offset < stdout.length; offset += frame) {
        let red = 0;
        for (let i = offset; i < offset + frame; i += 3) {
          if (stdout[i] > 140 && stdout[i] - stdout[i+1] > 80 && stdout[i] - stdout[i+2] > 80) red++;
        }
        totals.push(red);
      }
      return totals;
    };
    assert.ok((await reds("control.mp4")).every(n => n > 10), "target must be visible before correction");
    write("privacy-track.json", track);
    assert.ok((await reds("protected.mp4")).every(n => n === 0), "no red target on any output frame");
    write("privacy-track.json", {...track, masks: [{...mask, startMs: 400, endMs: 900}]});
    const partial = await reds("timed.mp4");
    assert.ok(partial.includes(0) && partial.some(n => n > 10), "source time interval must survive edits");
    // 633 ms is a 30 fps presentation between the 600 and 650 ms input samples.
    write("privacy-track.json", {...track, masks: [{...mask, startMs: 625, endMs: 640}]});
    const held = await reds("held.mp4");
    assert.ok(held[0] > 10 && held[1] === 0 && held[2] > 10, "resampled frame must respect a sub-frame mask");
    write("privacy-track.json", {...track, masks: []});
    assert.ok((await reds("deleted.mp4")).every(n => n > 10), "explicit deletion restores original pixels");

    write("privacy-track.json", {...track, capturedMaskSeqs: []});
    await assert.rejects(exportSessionDirectory(opts), /录制遮罩已变化/);
    write("privacy-track.json", {...track, masks: [{...mask, endMs: 2010}]});
    await assert.rejects(exportSessionDirectory(opts), /mask_8.*2010/);
    write("privacy-track.json", track);
    write("manifest.json", {...manifest, sourceWidth: 320});
    await assert.rejects(exportSessionDirectory(opts), /mask_8.*尺寸/);
    const base = {geometryEpoch: 1, startPtsUs: 0, scaleFactor: 1, bounds: {x:0,y:0,w:160,h:90}};
    write("manifest.json", {...manifest, geometryEpochs: [{...base, scaleFactor: 0}]});
    await assert.rejects(exportSessionDirectory(opts), /epoch 1 at 0 ms/);
    write("manifest.json", {...manifest, geometryEpochs: [base, {...base, geometryEpoch: 2, startPtsUs: 550000, scaleFactor: 2}]});
    await assert.rejects(exportSessionDirectory(opts), /epoch 2 at 550 ms/);
    assert.equal(fs.existsSync(path.join(dir, "screen-edited.mp4")), false);
  } finally {
    fs.rmSync(dir, {recursive: true, force: true});
  }
});
