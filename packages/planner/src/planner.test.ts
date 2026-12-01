import test from "node:test";
import assert from "node:assert/strict";
import type { FocusEvent, SessionManifest, ZoomSegment } from "@agent-screen-studio/protocol";
import { CAMERA_STYLE_PRESETS, compileTimeline, PlannerError, planCamera } from "./index.js";

function markAt(ms: number, x = 0.1): FocusEvent {
  return {
    seq: ms, actionId: `mark_${ms}`, phase: "mark", hostTimeNs: ms * 1e6,
    ptsUs: ms * 1000, geometryEpoch: 1, space: "window_norm",
    bbox: { x, y: x, w: 0.05, h: 0.05 },
  };
}

test("fast edit trims idle edges, protects complete focus segments, and keeps source time", () => {
  const manifest = { ...mockManifest, durationMs: 14000 };
  const events = [markAt(2000), markAt(11000)];
  const plan = planCamera(manifest, events);
  const project = compileTimeline(manifest, plan, events, {
    autoTrimIdle: true, idleSpeedup: 2, trimStartMs: 1000,
  });
  assert.equal(project.clips[0].sourceStartMs, 1000);
  assert.equal(project.clips.at(-1)?.sourceEndMs, plan.zoomSegments[1].endMs + 800);
  const fast = project.clips.filter((c) => c.speed > 1);
  assert.equal(fast.length, 1);
  assert.ok(fast[0].sourceStartMs >= plan.zoomSegments[0].endMs);
  assert.ok(fast[0].sourceEndMs <= plan.zoomSegments[1].startMs);
  assert.equal(project.outputDurationMs,
    project.clips.at(-1)!.sourceEndMs - 1000 - (fast[0].sourceEndMs - fast[0].sourceStartMs) / 2);
});

test("mask-only sessions keep their entire source and reject invalid edit options", () => {
  const events = [{ ...markAt(2000), phase: "mask" as const }];
  const plan = planCamera(mockManifest, events);
  assert.deepEqual(
    compileTimeline(mockManifest, plan, events, { autoTrimIdle: true, idleSpeedup: 2 }).clips
      .map((c) => [c.sourceStartMs, c.sourceEndMs, c.speed]),
    [[0, 8000, 1]]
  );
  assert.throws(() => compileTimeline(mockManifest, plan, events, { idleSpeedup: 1.2 }), PlannerError);
  assert.throws(() => compileTimeline(mockManifest, plan, events, { trimStartMs: 500, trimEndMs: 500 }), PlannerError);
});

test("manual cuts keep ordered source intervals and map them to a continuous output", () => {
  const events = [markAt(1500), markAt(4200), markAt(6500)];
  const plan = planCamera(mockManifest, events);
  const sourceRanges = [{ startMs: 1000, endMs: 2400 }, { startMs: 6000, endMs: 7400 }];
  const project = compileTimeline(mockManifest, plan, events, { sourceRanges, autoTrimIdle: true, idleSpeedup: 2 });
  assert.deepEqual(project.clips.map((c) => [c.sourceStartMs, c.sourceEndMs, c.outputStartMs, c.outputEndMs, c.speed, c.kind]), [
    [1000, 2400, 0, 1400, 1, "manual"], [6000, 7400, 1400, 2800, 1, "manual"],
  ]);
  assert.equal(project.outputDurationMs, 2800);
  assert.throws(() => compileTimeline(mockManifest, plan, events, { sourceRanges: [] }), PlannerError);
  const recut = compileTimeline(mockManifest, plan, events, { sourceRanges: [
    { ...sourceRanges[1], speed: 2, look: "mono" }, sourceRanges[0], sourceRanges[1],
  ] });
  assert.deepEqual(recut.clips.map(c => [c.sourceStartMs, c.outputStartMs]), [[6000, 0], [1000, 700], [6000, 2100]]);
  assert.equal(recut.outputDurationMs, 3500);
  assert.equal(recut.clips[0].look, "mono");
  assert.throws(() => compileTimeline(mockManifest, plan, events, { sourceRanges: [{ ...sourceRanges[0], speed: 0 }] }), PlannerError);
  assert.throws(() => compileTimeline(mockManifest, plan, events, {
    sourceRanges: [{ startMs: 7000, endMs: 8001 }],
  }), PlannerError);
});

test("camera presets use distinct transitions without repeating a keyframe timestamp", () => {
  const events = [markAt(1000), markAt(2400, 0.9)];
  const cinematic = planCamera(mockManifest, events);
  assert.deepEqual(planCamera(mockManifest, events, { cameraStyle: "cinematic" }), cinematic);
  const snappy = planCamera(mockManifest, events, { cameraStyle: "snappy" });
  assert.equal(snappy.zoomSegments[0].points[1].easing, "easeOutExpo");
  assert.ok(snappy.zoomSegments[0].points[1].tMs < cinematic.zoomSegments[0].points[1].tMs);
  const arc = planCamera(mockManifest, events, { cameraStyle: "arc" });
  assert.ok(arc.zoomSegments[0].points.slice(2, -1).some((p) =>
    p.easing === "smootherstep" && p.scale < 2));
  const cut = planCamera(mockManifest, events, { cameraStyle: "cut" });
  assert.equal(cut.zoomSegments[0].points[1].interpolation, "step");
  const steady = planCamera(mockManifest, events, { cameraStyle: "steady" });
  assert.equal(steady.zoomSegments[0].points[1].easing, "smootherstep");
  assert.ok(steady.zoomSegments[0].points[1].tMs > cinematic.zoomSegments[0].points[1].tMs);
  for (const plan of [snappy, arc, cut, steady]) assertValidTimeline(plan.zoomSegments, plan.durationMs);
});

test("drift and pulse presets produce hold dolly ramps, two-beat steps, and validate cameraStyle", () => {
  assert.deepEqual([...CAMERA_STYLE_PRESETS], ["cinematic", "snappy", "arc", "cut", "steady", "drift", "pulse"]);
  const spacedEvents = [markAt(1000, 0.25), markAt(5200, 0.72)];
  const coalescedEvents = [markAt(1000), markAt(2400, 0.9)];

  const drift = planCamera(mockManifest, spacedEvents, { cameraStyle: "drift" });
  assertValidTimeline(drift.zoomSegments, drift.durationMs);
  assert.equal(drift.zoomSegments.length, 2);
  const driftFirst = drift.zoomSegments[0].points;
  assert.equal(driftFirst[1].easing, "smootherstep");
  assert.equal(driftFirst[2].easing, "linear");
  assert.ok(driftFirst[2].scale > driftFirst[1].scale, "drift should creep closer during hold");
  assert.ok(driftFirst[2].tMs > driftFirst[1].tMs);

  const pulse = planCamera(mockManifest, spacedEvents, { cameraStyle: "pulse" });
  assertValidTimeline(pulse.zoomSegments, pulse.durationMs);
  assert.equal(pulse.zoomSegments.length, 2);
  const pulseFirst = pulse.zoomSegments[0].points;
  assert.equal(pulseFirst[1].easing, "easeOutExpo");
  assert.equal(pulseFirst[2].easing, "linear");
  assert.equal(pulseFirst[2].scale, pulseFirst[1].scale, "pulse should pause briefly on establish framing");
  assert.equal(pulseFirst[3].easing, "easeOutExpo");
  assert.ok(pulseFirst[3].scale > pulseFirst[2].scale, "pulse second beat should punch tighter");

  assertValidTimeline(planCamera(mockManifest, coalescedEvents, { cameraStyle: "drift" }).zoomSegments, mockManifest.durationMs);
  assertValidTimeline(planCamera(mockManifest, coalescedEvents, { cameraStyle: "pulse" }).zoomSegments, mockManifest.durationMs);

  assert.throws(
    () => planCamera(mockManifest, spacedEvents, { cameraStyle: "spiral" as never }),
    (err: unknown) => err instanceof PlannerError && err.code === "INVALID_ARGUMENT"
  );
});

const mockManifest: SessionManifest = {
  schemaVersion: 1,
  sessionId: "test_session_01",
  createdAt: "2026-11-29T08:00:00Z",
  anchorHostTimeNs: 1_000_000_000,
  durationMs: 8000,
  fps: 60,
  sourceWidth: 1920,
  sourceHeight: 1080,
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
    bounds: { x: 100, y: 100, w: 960, h: 540 },
    isOnScreen: true,
    layer: 0,
  },
};

function assertValidTimeline(segments: ZoomSegment[], durationMs: number): void {
  for (let s = 0; s < segments.length; s++) {
    const seg = segments[s];
    assert.ok(seg.points.length >= 3, `segment ${seg.id} must have at least 3 points`);
    assert.equal(seg.startMs, seg.points[0].tMs);
    assert.equal(seg.endMs, seg.points[seg.points.length - 1].tMs);
    assert.ok(seg.endMs <= durationMs, `segment ${seg.id} endMs ${seg.endMs} exceeds ${durationMs}`);
    for (let i = 1; i < seg.points.length; i++) {
      assert.ok(
        seg.points[i].tMs > seg.points[i - 1].tMs,
        `segment ${seg.id} points must strictly increase: ${seg.points[i - 1].tMs} -> ${seg.points[i].tMs}`
      );
    }
    if (s > 0) {
      assert.ok(
        seg.startMs >= segments[s - 1].endMs,
        `segments must not overlap: prev end ${segments[s - 1].endMs}, next start ${seg.startMs}`
      );
    }
  }
}

test("plans pre-focus lead-in before action_commit and transitions to post_settled only afterwards", () => {
  const events: FocusEvent[] = [
    {
      seq: 1,
      actionId: "act_new_note",
      phase: "pre_focus",
      hostTimeNs: 2_000_000_000,
      ptsUs: 1_000_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.78, y: 0.08, w: 0.12, h: 0.08 },
      semanticLabel: "新建笔记按钮",
    },
    {
      seq: 2,
      actionId: "act_new_note",
      phase: "action_commit",
      hostTimeNs: 2_260_000_000,
      ptsUs: 1_260_000,
      geometryEpoch: 1,
      space: "window_norm",
      cursor: { x: 0.84, y: 0.12 },
      click: true,
    },
    {
      seq: 3,
      actionId: "act_new_note",
      phase: "post_settled",
      hostTimeNs: 2_800_000_000,
      ptsUs: 1_800_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.3, y: 0.2, w: 0.4, h: 0.3 },
      semanticLabel: "编辑区就绪",
    },
  ];

  const plan = planCamera(mockManifest, events);
  assert.equal(plan.zoomSegments.length, 1);
  const seg = plan.zoomSegments[0];
  assert.equal(seg.startMs, 1000);
  assert.ok(seg.endMs >= 2450);
  assert.deepEqual(seg.triggerActionIds, ["act_new_note"]);
  assertValidTimeline(plan.zoomSegments, mockManifest.durationMs);

  // Camera must arrive on pre_focus target (right side) at or before action_commit (1260ms),
  // NOT jump prematurely to post_settled (center x=0.5)
  const commitPoint = seg.points.find((p) => p.tMs <= 1260 && p.scale > 1.0);
  assert.ok(commitPoint, "must arrive at zoomed pre-focus target by action_commit");
  assert.ok(commitPoint.x > 0.7, `expected pre_focus x > 0.7, got ${commitPoint.x}`);

  // Must hold pre_focus until post_settled (1800ms), then pan to settled target (x=0.5)
  const holdAtPre = seg.points.find((p) => p.tMs === 1800);
  assert.ok(holdAtPre, "must hold pre_focus until post_settled at 1800ms");
  assert.equal(holdAtPre.x, commitPoint.x);

  const settledArrive = seg.points.find((p) => p.tMs > 1800 && p.scale > 1.0);
  assert.ok(settledArrive, "must pan to post_settled framing after 1800ms");
  assert.equal(settledArrive.x, 0.5);

  assert.equal(plan.cursorTrack.length, 1);
  assert.equal(plan.cursorTrack[0].click, true);
});

test("coalesces nearby actions into smooth pan without zooming out", () => {
  const events: FocusEvent[] = [
    {
      seq: 1,
      actionId: "step_1",
      phase: "pre_focus",
      hostTimeNs: 2_000_000_000,
      ptsUs: 1_000_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.1, y: 0.1, w: 0.15, h: 0.1 },
      semanticLabel: "侧边栏",
    },
    {
      seq: 2,
      actionId: "step_2",
      phase: "pre_focus",
      hostTimeNs: 3_900_000_000,
      ptsUs: 2_900_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.75, y: 0.7, w: 0.15, h: 0.12 },
      semanticLabel: "保存按钮",
    },
  ];

  const plan = planCamera(mockManifest, events);
  assert.equal(plan.zoomSegments.length, 1);
  assert.deepEqual(plan.zoomSegments[0].triggerActionIds, ["step_1", "step_2"]);
  const scales = plan.zoomSegments[0].points.map((p) => p.scale);
  assert.equal(scales[0], 1.0);
  assert.equal(scales[scales.length - 1], 1.0);
  assert.ok(scales.slice(1, -1).every((s) => s >= 1.35));
  assertValidTimeline(plan.zoomSegments, mockManifest.durationMs);
});

test("skips full-window bbox and records privacy masks", () => {
  const events: FocusEvent[] = [
    {
      seq: 1,
      actionId: "full_area",
      phase: "mark",
      hostTimeNs: 2_000_000_000,
      ptsUs: 1_000_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.01, y: 0.01, w: 0.96, h: 0.96 },
    },
    {
      seq: 2,
      actionId: "secret_token",
      phase: "mask",
      hostTimeNs: 2_100_000_000,
      ptsUs: 1_100_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.2, y: 0.4, w: 0.3, h: 0.05 },
      semanticLabel: "API Token",
    },
  ];

  const plan = planCamera(mockManifest, events);
  assert.equal(plan.zoomSegments.length, 0);
  assert.equal(plan.masks.length, 1);
  assert.equal(plan.masks[0].style, "solid");
  assert.equal(plan.masks[0].label, "API Token");
  assert.equal(plan.masks[0].endMs, mockManifest.durationMs);
});

test("enforces strict monotonic keyframes and caps timeline at manifest.durationMs", () => {
  const shortManifest: SessionManifest = {
    ...mockManifest,
    durationMs: 2200,
    durationUs: 2_200_000,
  };
  const events: FocusEvent[] = [
    {
      seq: 1,
      actionId: "near_end",
      phase: "pre_focus",
      hostTimeNs: 2_600_000_000,
      ptsUs: 1_600_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.2, y: 0.2, w: 0.15, h: 0.15 },
      semanticLabel: "底部按钮",
    },
    {
      seq: 2,
      actionId: "after_end",
      phase: "mark",
      hostTimeNs: 3_500_000_000,
      ptsUs: 2_500_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.6, y: 0.6, w: 0.1, h: 0.1 },
      cursor: { x: 0.65, y: 0.65 },
      click: true,
    },
  ];

  const plan = planCamera(shortManifest, events);
  assert.equal(plan.durationMs, 2200);
  assert.equal(plan.zoomSegments.length, 1);
  assertValidTimeline(plan.zoomSegments, 2200);
  assert.ok(plan.cursorTrack.every((c) => c.tMs <= 2200));
});

test("breaks clustering on explicit overview and across geometryEpoch boundaries", () => {
  const epochManifest: SessionManifest = {
    ...mockManifest,
    durationMs: 10_000,
    geometryEpochs: [
      {
        geometryEpoch: 1,
        startPtsUs: 0,
        bounds: { x: 100, y: 100, w: 960, h: 540 },
        scaleFactor: 2,
      },
      {
        geometryEpoch: 2,
        startPtsUs: 4_800_000,
        bounds: { x: 300, y: 150, w: 960, h: 540 },
        scaleFactor: 2,
      },
    ],
  };

  const events: FocusEvent[] = [
    {
      seq: 1,
      actionId: "a1",
      phase: "pre_focus",
      hostTimeNs: 2_000_000_000,
      ptsUs: 1_000_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.1, y: 0.1, w: 0.12, h: 0.1 },
      semanticLabel: "按钮A",
    },
    {
      seq: 2,
      actionId: "ov1",
      phase: "overview",
      hostTimeNs: 3_600_000_000,
      ptsUs: 2_600_000,
      geometryEpoch: 1,
      space: "window_norm",
    },
    {
      seq: 3,
      actionId: "a2",
      phase: "pre_focus",
      hostTimeNs: 3_800_000_000,
      ptsUs: 2_800_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.7, y: 0.2, w: 0.12, h: 0.1 },
      semanticLabel: "按钮B",
    },
    {
      seq: 4,
      actionId: "a3",
      phase: "pre_focus",
      hostTimeNs: 6_000_000_000,
      ptsUs: 5_000_000,
      geometryEpoch: 2,
      space: "window_norm",
      bbox: { x: 0.4, y: 0.7, w: 0.15, h: 0.1 },
      semanticLabel: "窗口移动后按钮C",
    },
  ];

  const plan = planCamera(epochManifest, events);
  assert.equal(plan.zoomSegments.length, 3);
  assert.deepEqual(plan.zoomSegments[0].triggerActionIds, ["a1"]);
  assert.ok(plan.zoomSegments[0].endMs <= 2600, "overview cut at 2600ms must finish segment 1");
  assert.deepEqual(plan.zoomSegments[1].triggerActionIds, ["a2"]);
  assert.ok(plan.zoomSegments[1].endMs <= 4800, "epoch 2 break at 4800ms must finish segment 2");
  assert.deepEqual(plan.zoomSegments[2].triggerActionIds, ["a3"]);
  assertValidTimeline(plan.zoomSegments, epochManifest.durationMs);
});

test("supports extended manifest with large-integer anchorHostTimeNsStr and post_settled-only focus", () => {
  const bigAnchorStr = "18014398509481984123";
  const extendedManifest: SessionManifest = {
    ...mockManifest,
    anchorHostTimeNs: Number(bigAnchorStr),
    anchorHostTimeNsStr: bigAnchorStr,
    durationMs: 5000,
    durationUs: 5_000_000,
    geometryEpochs: [
      {
        geometryEpoch: 1,
        startPtsUs: 0,
        bounds: { x: 0, y: 0, w: 960, h: 540 },
        scaleFactor: 2,
      },
    ],
  };

  const events: FocusEvent[] = [
    {
      seq: 1,
      actionId: "settled_only",
      phase: "post_settled",
      hostTimeNs: 18014398510981984000,
      hostTimeNsStr: "18014398510981984123",
      ptsUs: 1_500_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.25, y: 0.25, w: 0.2, h: 0.15 },
      semanticLabel: "异步结果面板",
    },
  ];

  const plan = planCamera(extendedManifest, events);
  assert.equal(plan.zoomSegments.length, 1);
  // post_settled-only must NOT start before settled timestamp (1500ms)
  assert.equal(plan.zoomSegments[0].startMs, 1500);
  assertValidTimeline(plan.zoomSegments, 5000);
});

test("handles overlapping focus actions and zero-duration fallback without duplicate timestamps", () => {
  const zeroManifest: SessionManifest = {
    ...mockManifest,
    durationMs: 0,
    durationUs: undefined,
  };
  const events: FocusEvent[] = [
    {
      seq: 1,
      actionId: "overlap_1",
      phase: "pre_focus",
      hostTimeNs: 2_000_000_000,
      ptsUs: 1_000_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.1, y: 0.1, w: 0.15, h: 0.12 },
      semanticLabel: "第一个目标",
    },
    {
      seq: 2,
      actionId: "overlap_2",
      phase: "pre_focus",
      hostTimeNs: 2_300_000_000,
      ptsUs: 1_300_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.7, y: 0.7, w: 0.15, h: 0.12 },
      semanticLabel: "紧接着第二个目标",
    },
    {
      seq: 3,
      actionId: "overlap_2",
      phase: "post_settled",
      hostTimeNs: 3_500_000_000,
      ptsUs: 2_500_000,
      geometryEpoch: 1,
      space: "window_norm",
    },
  ];

  const plan = planCamera(zeroManifest, events);
  assert.equal(plan.durationMs, 2500);
  assert.equal(plan.zoomSegments.length, 1);
  assertValidTimeline(plan.zoomSegments, plan.durationMs);
});

test("rejects static privacy masks with UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE when window size or scale changes across epochs", () => {
  const resizedManifest: SessionManifest = {
    ...mockManifest,
    durationMs: 6000,
    geometryEpochs: [
      {
        geometryEpoch: 1,
        startPtsUs: 0,
        bounds: { x: 100, y: 100, w: 960, h: 540 },
        scaleFactor: 2,
      },
      {
        geometryEpoch: 2,
        startPtsUs: 2_500_000,
        bounds: { x: 100, y: 100, w: 1200, h: 720 },
        scaleFactor: 2,
      },
    ],
  };
  const maskEvents: FocusEvent[] = [
    {
      seq: 1,
      actionId: "secret_token",
      phase: "mask",
      hostTimeNs: 1_500_000_000,
      ptsUs: 500_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.2, y: 0.4, w: 0.3, h: 0.05 },
      semanticLabel: "API Token",
    },
  ];

  assert.throws(
    () => planCamera(resizedManifest, maskEvents),
    (err: unknown) =>
      err instanceof PlannerError && err.code === "UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE"
  );

  // Events spanning multiple epochs without manifest.geometryEpochs confirmation must also reject
  const unconfirmedEvents: FocusEvent[] = [
    ...maskEvents,
    {
      seq: 2,
      actionId: "later_step",
      phase: "mark",
      hostTimeNs: 3_500_000_000,
      ptsUs: 2_500_000,
      geometryEpoch: 2,
      space: "window_norm",
      bbox: { x: 0.5, y: 0.5, w: 0.1, h: 0.1 },
    },
  ];
  assert.throws(
    () => planCamera(mockManifest, unconfirmedEvents),
    (err: unknown) =>
      err instanceof PlannerError && err.code === "UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE"
  );

  // Pure translation across epochs (same width, height, and scaleFactor) remains valid
  const translatedManifest: SessionManifest = {
    ...mockManifest,
    durationMs: 6000,
    geometryEpochs: [
      {
        geometryEpoch: 1,
        startPtsUs: 0,
        bounds: { x: 100, y: 100, w: 960, h: 540 },
        scaleFactor: 2,
      },
      {
        geometryEpoch: 2,
        startPtsUs: 2_500_000,
        bounds: { x: 350, y: 180, w: 960, h: 540 },
        scaleFactor: 2,
      },
    ],
  };
  const translatedPlan = planCamera(translatedManifest, unconfirmedEvents);
  assert.equal(translatedPlan.masks.length, 1);
  assert.equal(translatedPlan.zoomSegments.length, 1);
  assertValidTimeline(translatedPlan.zoomSegments, 6000);
});

test("rejects mask events with missing, zero-area, non-finite, or out-of-window bbox and clips partial overlaps accurately", () => {
  const invalidMasks: Array<{ label: string; bbox?: FocusEvent["bbox"] }> = [
    { label: "missing", bbox: undefined },
    { label: "zero-width", bbox: { x: 0.2, y: 0.2, w: 0, h: 0.1 } },
    { label: "zero-height", bbox: { x: 0.2, y: 0.2, w: 0.1, h: 0 } },
    { label: "negative-width", bbox: { x: 0.2, y: 0.2, w: -0.1, h: 0.1 } },
    { label: "non-finite", bbox: { x: Number.NaN, y: 0.2, w: 0.1, h: 0.1 } },
    { label: "outside-right", bbox: { x: 1, y: 0.4, w: 0.1, h: 0.1 } },
    { label: "outside-left", bbox: { x: -0.2, y: 0.4, w: 0.1, h: 0.1 } },
    { label: "outside-bottom", bbox: { x: 0.4, y: 1, w: 0.1, h: 0.1 } },
    { label: "outside-top", bbox: { x: 0.4, y: -0.2, w: 0.1, h: 0.1 } },
  ];

  for (const scenario of invalidMasks) {
    const events: FocusEvent[] = [
      {
        seq: 1,
        actionId: `mask-${scenario.label}`,
        phase: "mask",
        hostTimeNs: 1_000_100_000,
        ptsUs: 100_000,
        geometryEpoch: 1,
        space: "window_norm",
        bbox: scenario.bbox,
        semanticLabel: `Mask ${scenario.label}`,
      },
    ];
    assert.throws(
      () => planCamera(mockManifest, events),
      (err: unknown) => err instanceof PlannerError && err.code === "INVALID_MASK_BBOX",
      `Expected INVALID_MASK_BBOX for ${scenario.label}`
    );
  }

  // Partially overlapping mask [-0.1, 0.2] x [0.2, 0.35] clips strictly to [0, 0.2] x [0.2, 0.35]
  const partialEvents: FocusEvent[] = [
    {
      seq: 1,
      actionId: "mask-partial",
      phase: "mask",
      hostTimeNs: 1_000_100_000,
      ptsUs: 100_000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: -0.1, y: 0.2, w: 0.3, h: 0.15 },
      semanticLabel: "Partial Token",
    },
  ];
  const plan = planCamera(mockManifest, partialEvents);
  assert.equal(plan.masks.length, 1);
  assert.equal(plan.masks[0].bbox.x, 0);
  assert.ok(Math.abs(plan.masks[0].bbox.w - 0.2) < 1e-9);
  assert.equal(plan.masks[0].bbox.y, 0.2);
  assert.ok(Math.abs(plan.masks[0].bbox.h - 0.15) < 1e-9);
});
