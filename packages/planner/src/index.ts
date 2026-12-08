import type {
  CameraPlan,
  CameraStylePreset,
  CursorSample,
  FocusEvent,
  MaskRegion,
  RectBox,
  SessionManifest,
  ZoomPoint,
  ZoomSegment,
} from "@agent-screen-studio/protocol";

export { parsePrivacyTrack } from "./privacy-track.js";
export { compileTimeline } from "./timeline.js";
export { PlannerError } from "./errors.js";
import { PlannerError } from "./errors.js";

export interface PlannerOptions {
  /** 动作前预瞄提前量 (ms) */
  leadInMs?: number;
  /** 过渡动画时长 (ms) */
  transitionMs?: number;
  /** 默认焦点停留时长 (ms) */
  defaultHoldMs?: number;
  /** post_settled 后停留时长 (ms) */
  holdAfterSettledMs?: number;
  /** 相邻焦点合并阈值 (ms)：间隔小于此值时平移而不拉回全景 */
  mergeGapMs?: number;
  minZoom?: number;
  maxZoom?: number;
  cameraStyle?: CameraStylePreset;
}

export const CAMERA_STYLE_PRESETS = [
  "cinematic",
  "snappy",
  "arc",
  "cut",
  "steady",
  "drift",
  "pulse",
] as const satisfies readonly CameraStylePreset[];

const DEFAULT_OPTIONS: Required<PlannerOptions> = {
  leadInMs: 250,
  transitionMs: 360,
  defaultHoldMs: 1400,
  holdAfterSettledMs: 650,
  mergeGapMs: 900,
  minZoom: 1.35,
  maxZoom: 2.4,
  cameraStyle: "cinematic",
};

function clamp(v: number, min: number, max: number): number {
  return Math.max(min, Math.min(max, v));
}

function clampFramingToScale(
  x: number,
  y: number,
  scale: number
): { x: number; y: number; scale: number } {
  const safeScale = Math.max(1, scale);
  const halfSpan = 0.5 / safeScale;
  return {
    x: Number(clamp(x, halfSpan, 1 - halfSpan).toFixed(4)),
    y: Number(clamp(y, halfSpan, 1 - halfSpan).toFixed(4)),
    scale: Number(safeScale.toFixed(3)),
  };
}

function uniqueSorted(values: number[]): number[] {
  return Array.from(new Set(values)).sort((a, b) => a - b);
}

function computeCenterAndScale(
  bbox: RectBox,
  minZoom: number,
  maxZoom: number
): { x: number; y: number; scale: number } | null {
  if (
    !Number.isFinite(bbox.x) ||
    !Number.isFinite(bbox.y) ||
    !Number.isFinite(bbox.w) ||
    !Number.isFinite(bbox.h) ||
    bbox.w <= 0 ||
    bbox.h <= 0 ||
    bbox.w >= 0.92 ||
    bbox.h >= 0.92
  ) {
    // 覆盖几乎整个窗口时不放大，保持全景可读性
    return null;
  }

  const rawCx = clamp(bbox.x + bbox.w / 2, 0, 1);
  const rawCy = clamp(bbox.y + bbox.h / 2, 0, 1);

  // 目标框占视口约 45% 宽或高
  const targetByW = 0.45 / Math.max(bbox.w, 0.12);
  const targetByH = 0.45 / Math.max(bbox.h, 0.12);
  const scale = clamp(Math.min(targetByW, targetByH), minZoom, maxZoom);

  // 边界钳制，确保裁剪视口不越界 [0, 1]
  const halfSpan = 0.5 / scale;
  const cx = clamp(rawCx, halfSpan, 1 - halfSpan);
  const cy = clamp(rawCy, halfSpan, 1 - halfSpan);

  return {
    x: Number(cx.toFixed(4)),
    y: Number(cy.toFixed(4)),
    scale: Number(scale.toFixed(3)),
  };
}

function isFramingDistinct(
  a: { x: number; y: number; scale: number },
  b: { x: number; y: number; scale: number }
): boolean {
  return (
    Math.abs(a.x - b.x) > 0.01 ||
    Math.abs(a.y - b.y) > 0.01 ||
    Math.abs(a.scale - b.scale) > 0.02
  );
}

function clipNormalizedRect(bbox: RectBox): RectBox | null {
  if (
    !Number.isFinite(bbox.x) ||
    !Number.isFinite(bbox.y) ||
    !Number.isFinite(bbox.w) ||
    !Number.isFinite(bbox.h) ||
    bbox.w <= 0 ||
    bbox.h <= 0
  ) {
    return null;
  }
  const x0 = Math.max(0, bbox.x);
  const y0 = Math.max(0, bbox.y);
  const x1 = Math.min(1, bbox.x + bbox.w);
  const y1 = Math.min(1, bbox.y + bbox.h);
  const w = x1 - x0;
  const h = y1 - y0;
  if (w <= 0 || h <= 0) {
    return null;
  }
  return { x: x0, y: y0, w, h };
}

function validateMaskGeometryMapping(
  manifest: SessionManifest,
  sortedEvents: FocusEvent[]
): void {
  const seenEpochs = Array.from(new Set(sortedEvents.map((ev) => ev.geometryEpoch)));
  const manifestEpochs = [...(manifest.geometryEpochs ?? [])].sort(
    (a, b) => a.startPtsUs - b.startPtsUs || a.geometryEpoch - b.geometryEpoch
  );

  if (seenEpochs.length > 1 && manifestEpochs.length === 0) {
    throw new PlannerError(
      "UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE",
      "Events span multiple geometry epochs without manifest.geometryEpochs to confirm static mask mapping"
    );
  }

  if (manifestEpochs.length > 0) {
    const knownEpochIds = new Set(manifestEpochs.map((ep) => ep.geometryEpoch));
    for (const epochId of seenEpochs) {
      if (!knownEpochIds.has(epochId)) {
        throw new PlannerError(
          "UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE",
          `Event geometryEpoch ${epochId} is missing from manifest.geometryEpochs; cannot confirm static mask mapping`
        );
      }
    }
  }

  if (manifestEpochs.length > 0) {
    for (const ep of manifestEpochs) {
      if (![ep.bounds?.w, ep.bounds?.h, ep.scaleFactor].every(n => Number.isFinite(n) && n > 0)) {
        throw new PlannerError("UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE",
          `Geometry epoch ${ep.geometryEpoch} at ${Math.floor(ep.startPtsUs / 1000)} ms has invalid dimensions or scaleFactor`);
      }
    }
    const base = manifestEpochs[0];
    for (let i = 1; i < manifestEpochs.length; i++) {
      const ep = manifestEpochs[i];
      if (
        Math.abs(ep.bounds.w - base.bounds.w) > 1 ||
        Math.abs(ep.bounds.h - base.bounds.h) > 1 ||
        Math.abs(ep.scaleFactor - base.scaleFactor) > 0.01
      ) {
        throw new PlannerError(
          "UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE",
          `Geometry epoch ${ep.geometryEpoch} at ${Math.floor(ep.startPtsUs / 1000)} ms altered window size or scaleFactor; static privacy mask mapping cannot be verified`
        );
      }
    }
  }
}

interface RawFocusWindow {
  actionId: string;
  geometryEpoch: number;
  startMs: number;
  arriveByMs?: number;
  endMs: number;
  x: number;
  y: number;
  scale: number;
  reason: string;
}

export function planCamera(
  manifest: SessionManifest,
  events: FocusEvent[],
  options: PlannerOptions = {},
  editedMasks?: MaskRegion[]
): CameraPlan {
  const opts = { ...DEFAULT_OPTIONS, ...options };
  const style = options.cameraStyle ?? DEFAULT_OPTIONS.cameraStyle;
  if (!(CAMERA_STYLE_PRESETS as readonly string[]).includes(style)) {
    throw new PlannerError("INVALID_ARGUMENT", `cameraStyle must be one of ${CAMERA_STYLE_PRESETS.join(", ")}`);
  }
  if (options.transitionMs === undefined && style === "snappy") opts.transitionMs = 220;
  if (options.transitionMs === undefined && style === "steady") opts.transitionMs = 540;
  if (options.transitionMs === undefined && style === "drift") opts.transitionMs = 420;
  if (options.transitionMs === undefined && style === "pulse") opts.transitionMs = 400;
  if (style === "cut") opts.transitionMs = Math.min(80, opts.transitionMs);
  const sorted = [...events].sort((a, b) => a.ptsUs - b.ptsUs || a.seq - b.seq);
  const fallbackMs =
    sorted.length > 0
      ? Math.max(0, Math.ceil(sorted[sorted.length - 1].ptsUs / 1000))
      : 0;
  const manifestDurationMs =
    manifest.durationMs > 0
      ? manifest.durationMs
      : manifest.durationUs && manifest.durationUs > 0
        ? Math.ceil(manifest.durationUs / 1000)
        : 0;
  const totalDurationMs = manifestDurationMs > 0 ? manifestDurationMs : fallbackMs;

  // 1. 提取掩码轨、伪光标轨、overview 切断点及 geometryEpoch 边界
  const masks: MaskRegion[] = editedMasks ? [...editedMasks] : [];
  const cursorTrack: CursorSample[] = [];
  const overviewCutsRaw: number[] = [];
  const epochBreaksRaw: number[] = [];

  if (manifest.geometryEpochs && manifest.geometryEpochs.length > 1) {
    const sortedEpochs = [...manifest.geometryEpochs].sort(
      (a, b) => a.startPtsUs - b.startPtsUs || a.geometryEpoch - b.geometryEpoch
    );
    for (let i = 1; i < sortedEpochs.length; i++) {
      epochBreaksRaw.push(
        clamp(Math.round(sortedEpochs[i].startPtsUs / 1000), 0, totalDurationMs)
      );
    }
  }

  let prevEventEpoch: number | undefined;
  const actionGroups = new Map<string, FocusEvent[]>();

  for (const ev of sorted) {
    const tMs = clamp(Math.round(ev.ptsUs / 1000), 0, totalDurationMs);

    if (prevEventEpoch !== undefined && ev.geometryEpoch !== prevEventEpoch) {
      epochBreaksRaw.push(tMs);
    }
    prevEventEpoch = ev.geometryEpoch;

    if (ev.cursor) {
      cursorTrack.push({
        tMs,
        x: clamp(ev.cursor.x, 0, 1),
        y: clamp(ev.cursor.y, 0, 1),
        click: Boolean(ev.click),
      });
    }

    if (ev.phase === "mask") {
      if (editedMasks && !editedMasks.some(mask => mask.id === `mask_${ev.seq}`)) continue;
      if (ev.space !== (manifest.captureMode === "display" ? "display_norm" : "window_norm")) {
        throw new PlannerError("UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE", `Privacy mask mask_${ev.seq} at ${tMs} ms: space does not match the recording mode`);
      }
      if (editedMasks) continue;
      if (!ev.bbox) {
        throw new PlannerError(
          "INVALID_MASK_BBOX",
          `Privacy mask event ${ev.actionId} (seq ${ev.seq}) is missing bbox`
        );
      }
      const clipped = clipNormalizedRect(ev.bbox);
      if (!clipped) {
        throw new PlannerError(
          "INVALID_MASK_BBOX",
          `Privacy mask event ${ev.actionId} (seq ${ev.seq}) has non-finite, non-positive, or out-of-window bbox`
        );
      }
      masks.push({
        id: `mask_${ev.seq}`,
        startMs: 0,
        endMs: totalDurationMs,
        bbox: clipped,
        style: "solid",
        color: "#1c1c1e",
        label: ev.semanticLabel ?? undefined,
      });
      continue;
    }

    if (ev.phase === "overview") {
      overviewCutsRaw.push(tMs);
      continue;
    }

    if (ev.origin === "auto_app_switch") overviewCutsRaw.push(tMs);

    const list = actionGroups.get(ev.actionId) ?? [];
    list.push(ev);
    actionGroups.set(ev.actionId, list);
  }

  const overviewCutsMs = uniqueSorted(overviewCutsRaw);
  const epochBreaksMs = uniqueSorted(epochBreaksRaw);

  if (masks.length > 0) {
    validateMaskGeometryMapping(manifest, sorted);
  }

  const clampEndToCuts = (startMs: number, candidateEndMs: number, sameEpoch: boolean): number => {
    let clamped = Math.min(totalDurationMs, candidateEndMs);
    const nextOverview = overviewCutsMs.find((ov) => ov > startMs && ov < clamped);
    if (nextOverview !== undefined) {
      clamped = Math.max(startMs + 2, nextOverview);
    }
    if (sameEpoch) {
      const nextEpoch = epochBreaksMs.find((eb) => eb > startMs && eb < clamped);
      if (nextEpoch !== undefined) {
        clamped = Math.max(startMs + 2, nextEpoch);
      }
    }
    return Math.min(totalDurationMs, clamped);
  };

  // 2. 构建独立焦点窗口（严禁 post_settled.bbox 覆盖 pre_focus.bbox）
  const rawWindows: RawFocusWindow[] = [];

  for (const [actionId, group] of actionGroups.entries()) {
    const pre = group.find((e) => e.phase === "pre_focus");
    const commit = group.find((e) => e.phase === "action_commit");
    const settled = group.find((e) => e.phase === "post_settled");
    const mark = group.find((e) => e.phase === "mark");

    const preFocusEv = pre?.bbox ? pre : mark?.bbox ? mark : commit?.bbox ? commit : undefined;
    const preFraming = preFocusEv?.bbox
      ? computeCenterAndScale(preFocusEv.bbox, opts.minZoom, opts.maxZoom)
      : null;

    const settledMs = settled
      ? clamp(Math.round(settled.ptsUs / 1000), 0, totalDurationMs)
      : undefined;
    const settledFraming = settled?.bbox
      ? computeCenterAndScale(settled.bbox, opts.minZoom, opts.maxZoom)
      : null;

    const hasDistinctSettled =
      preFraming !== null &&
      settledFraming !== null &&
      settled !== undefined &&
      settledMs !== undefined &&
      isFramingDistinct(preFraming, settledFraming);

    let win1EndMs = -1;

    if (preFocusEv && preFraming) {
      const anchorEvent = pre ?? mark ?? commit ?? preFocusEv;
      const anchorMs = clamp(Math.round(anchorEvent.ptsUs / 1000), 0, totalDurationMs);
      const passiveDisplayMark = mark?.space === "display_norm" || mark?.origin === "auto_app_switch";
      const startMs = pre || passiveDisplayMark ? anchorMs : Math.max(0, anchorMs - opts.leadInMs);
      const commitMs = commit
        ? clamp(Math.round(commit.ptsUs / 1000), 0, totalDurationMs)
        : undefined;
      const arriveByMs =
        commitMs !== undefined && commitMs > startMs ? commitMs : undefined;

      if (startMs < totalDurationMs - 1) {
        let endBaseMs: number;
        if (hasDistinctSettled && settledMs !== undefined && settledMs > startMs) {
          endBaseMs = settledMs;
        } else {
          const base =
            settledMs !== undefined
              ? settledMs + opts.holdAfterSettledMs
              : (commitMs ?? anchorMs) + opts.defaultHoldMs;
          const minEnd = startMs + opts.transitionMs + 300;
          endBaseMs = Math.max(minEnd, base);
        }

        const endMs = clampEndToCuts(startMs, endBaseMs, true);
        if (endMs > startMs) {
          win1EndMs = endMs;
          rawWindows.push({
            actionId,
            geometryEpoch: preFocusEv.geometryEpoch,
            startMs,
            arriveByMs,
            endMs,
            x: preFraming.x,
            y: preFraming.y,
            scale: preFraming.scale,
            reason: preFocusEv.semanticLabel ?? actionId,
          });
        }
      }
    }

    // 若 post_settled 提供了新框（或此前无有效 pre/mark/commit 放大框），仅在 post_settled 时刻之后触发新构图
    if (
      settled &&
      settledFraming &&
      settledMs !== undefined &&
      settledMs < totalDurationMs - 1 &&
      (preFraming === null || hasDistinctSettled)
    ) {
      const settledStartMs = win1EndMs > 0 ? Math.max(settledMs, win1EndMs) : settledMs;
      if (settledStartMs < totalDurationMs - 1) {
        const minEnd = settledStartMs + opts.transitionMs + 300;
        const endBaseMs = Math.max(minEnd, settledMs + opts.holdAfterSettledMs);
        const endMs = clampEndToCuts(settledStartMs, endBaseMs, true);
        if (endMs > settledStartMs) {
          rawWindows.push({
            actionId,
            geometryEpoch: settled.geometryEpoch,
            startMs: settledStartMs,
            endMs,
            x: settledFraming.x,
            y: settledFraming.y,
            scale: settledFraming.scale,
            reason: settled.semanticLabel ?? actionId,
          });
        }
      }
    }
  }

  rawWindows.sort((a, b) => a.startMs - b.startMs || a.endMs - b.endMs);

  // 3. 相邻焦点聚类合并（在 overview 或跨 geometryEpoch 处强制断开，保证关键帧严格单调且不超总时长）
  const clusters: RawFocusWindow[][] = [];
  let currentCluster: RawFocusWindow[] = [];

  for (const win of rawWindows) {
    if (currentCluster.length === 0) {
      currentCluster.push(win);
      continue;
    }
    const prev = currentCluster[currentCluster.length - 1];
    const sameEpoch = win.geometryEpoch === prev.geometryEpoch;
    const hasOverviewBetween = overviewCutsMs.some(
      (ov) => ov > prev.startMs && ov <= win.startMs
    );
    const hasEpochBreakBetween = epochBreaksMs.some(
      (eb) => eb > prev.startMs && eb <= win.startMs
    );

    if (
      sameEpoch &&
      !hasOverviewBetween &&
      !hasEpochBreakBetween &&
      win.startMs - prev.endMs <= opts.mergeGapMs
    ) {
      currentCluster.push(win);
    } else {
      clusters.push(currentCluster);
      currentCluster = [win];
    }
  }
  if (currentCluster.length > 0) {
    clusters.push(currentCluster);
  }

  const zoomSegments: ZoomSegment[] = [];

  for (let cIdx = 0; cIdx < clusters.length; cIdx++) {
    const items = clusters[cIdx];
    const segStart = items[0].startMs;
    const nextClusterStartMs =
      cIdx + 1 < clusters.length ? clusters[cIdx + 1][0].startMs : totalDurationMs;

    let hardLimitMs = Math.min(totalDurationMs, nextClusterStartMs);
    const nextOverview = overviewCutsMs.find((ov) => ov > segStart && ov <= hardLimitMs);
    if (nextOverview !== undefined) {
      hardLimitMs = Math.min(hardLimitMs, nextOverview);
    }
    if (cIdx + 1 < clusters.length && clusters[cIdx + 1][0].geometryEpoch !== items[0].geometryEpoch) {
      const nextEpochBreak = epochBreaksMs.find((eb) => eb > segStart && eb <= hardLimitMs);
      if (nextEpochBreak !== undefined) {
        hardLimitMs = Math.min(hardLimitMs, nextEpochBreak);
      }
    }

    const activeItems = items.filter((it) => it.startMs < hardLimitMs - 2);
    if (activeItems.length === 0 || hardLimitMs - segStart < 2) {
      continue;
    }

    const points: ZoomPoint[] = [
      {
        tMs: segStart,
        x: 0.5,
        y: 0.5,
        scale: 1.0,
        easing: "easeInOutCubic",
      },
    ];
    let cursorMs = segStart;
    const usedActionIds: string[] = [];
    const usedReasons: string[] = [];

    for (let i = 0; i < activeItems.length; i++) {
      const item = activeItems[i];
      const nextItemStart =
        i + 1 < activeItems.length ? activeItems[i + 1].startMs : hardLimitMs - 1;
      const effectiveEnd = Math.min(item.endMs, nextItemStart, hardLimitMs - 1);
      if (effectiveEnd <= cursorMs) {
        continue;
      }

      const itemBaseStart = Math.max(cursorMs, item.startMs);
      let idealArrive = itemBaseStart + opts.transitionMs;
      if (item.arriveByMs !== undefined && item.arriveByMs > cursorMs) {
        idealArrive = Math.min(idealArrive, item.arriveByMs);
      }
      const arriveMs = Math.min(effectiveEnd, Math.max(cursorMs + 1, idealArrive));
      const previous = points[points.length - 1];
      const isLastActive =
        i === activeItems.length - 1 || activeItems[i + 1].startMs >= hardLimitMs - 2;
      let holdEnd: number;
      if (!isLastActive) {
        holdEnd = Math.min(item.endMs, activeItems[i + 1].startMs, hardLimitMs - 1);
      } else if (item.endMs + opts.transitionMs <= hardLimitMs) {
        holdEnd = item.endMs;
      } else {
        const releaseBudget = Math.min(
          opts.transitionMs,
          Math.max(1, Math.floor((hardLimitMs - arriveMs) / 2))
        );
        holdEnd = Math.min(item.endMs, hardLimitMs - releaseBudget);
      }
      const willHold = holdEnd > arriveMs + (!isLastActive ? 1 : 40);

      let holdFraming = { x: item.x, y: item.y, scale: item.scale };

      if (style === "pulse") {
        const establishScale = clamp(1 + (item.scale - 1) * 0.48, opts.minZoom, opts.maxZoom);
        const tightScale = clamp(Math.max(item.scale * 1.12, establishScale + 0.25), opts.minZoom, opts.maxZoom);
        const establishFraming = clampFramingToScale(item.x, item.y, establishScale);
        const tightFraming = clampFramingToScale(item.x, item.y, tightScale);

        const dt = arriveMs - cursorMs;
        if (dt >= 60) {
          const establishMs = cursorMs + Math.round(dt * 0.42);
          const beatEndMs = cursorMs + Math.round(dt * 0.68);
          points.push({
            tMs: establishMs,
            x: establishFraming.x,
            y: establishFraming.y,
            scale: establishFraming.scale,
            easing: "easeOutExpo",
          });
          points.push({
            tMs: beatEndMs,
            x: establishFraming.x,
            y: establishFraming.y,
            scale: establishFraming.scale,
            easing: "linear",
          });
        }
        points.push({
          tMs: arriveMs,
          x: tightFraming.x,
          y: tightFraming.y,
          scale: tightFraming.scale,
          easing: "easeOutExpo",
        });
        holdFraming = tightFraming;
      } else if (style === "drift") {
        if (willHold) {
          const arriveScale = clamp(1 + (item.scale - 1) * 0.78, opts.minZoom, opts.maxZoom);
          const driftScale = clamp(Math.max(item.scale * 1.12, arriveScale + 0.14), opts.minZoom, opts.maxZoom);
          const arriveFraming = clampFramingToScale(item.x, item.y, arriveScale);
          holdFraming = clampFramingToScale(item.x, item.y, driftScale);
          points.push({
            tMs: arriveMs,
            x: arriveFraming.x,
            y: arriveFraming.y,
            scale: arriveFraming.scale,
            easing: "smootherstep",
          });
        } else {
          holdFraming = clampFramingToScale(item.x, item.y, clamp(item.scale, opts.minZoom, opts.maxZoom));
          points.push({
            tMs: arriveMs,
            x: holdFraming.x,
            y: holdFraming.y,
            scale: holdFraming.scale,
            easing: "smootherstep",
          });
        }
      } else {
        if (
          style === "arc" && usedActionIds.length > 0 && arriveMs - cursorMs >= 2 &&
          Math.hypot(item.x - previous.x, item.y - previous.y) > 0.45
        ) {
          // Midpoint of the parabolic zoom dip, with an eased descent and ascent.
          points.push({
            tMs: (cursorMs + arriveMs) / 2,
            x: (previous.x + item.x) / 2,
            y: (previous.y + item.y) / 2,
            scale: Math.max(1, Math.min(previous.scale, item.scale) * 0.72),
            easing: "smootherstep",
          });
        }

        points.push({
          tMs: arriveMs,
          x: item.x,
          y: item.y,
          scale: item.scale,
          easing: style === "snappy"
            ? (usedActionIds.length === 0 ? "easeOutExpo" : "easeOutBack")
            : style === "arc" || style === "steady" ? "smootherstep" : usedActionIds.length === 0 ? "easeInOutCubic" : "spring",
          ...(style === "cut" ? { interpolation: "step" } as const : {}),
        });
      }
      cursorMs = arriveMs;

      if (!usedActionIds.includes(item.actionId)) {
        usedActionIds.push(item.actionId);
      }
      if (usedReasons[usedReasons.length - 1] !== item.reason) {
        usedReasons.push(item.reason);
      }

      if (willHold) {
        points.push({
          tMs: holdEnd,
          x: holdFraming.x,
          y: holdFraming.y,
          scale: holdFraming.scale,
          easing: "linear",
        });
        cursorMs = holdEnd;
      }

      if (isLastActive) {
        break;
      }
    }

    if (points.length < 2) {
      continue;
    }

    const releaseEnd = Math.min(hardLimitMs, cursorMs + opts.transitionMs);
    if (releaseEnd <= cursorMs) {
      continue;
    }

    points.push({
      tMs: releaseEnd,
      x: 0.5,
      y: 0.5,
      scale: 1.0,
      easing: style === "steady" || style === "drift"
        ? "smootherstep"
        : style === "pulse"
          ? "easeOutExpo"
          : "easeInOutCubic",
      ...(style === "cut" ? { interpolation: "step" } as const : {}),
    });

    zoomSegments.push({
      id: `zoom_${zoomSegments.length + 1}`,
      startMs: segStart,
      endMs: releaseEnd,
      points,
      triggerActionIds: usedActionIds,
      reason: usedReasons.join(" -> "),
    });
  }

  return {
    schemaVersion: 1,
    sessionId: manifest.sessionId,
    durationMs: totalDurationMs,
    fps: manifest.fps,
    zoomSegments,
    cursorTrack,
    masks,
  };
}
