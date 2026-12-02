import type {
  CameraPlan,
  MaskRegion,
  RectBox,
  RenderConfig,
  SessionManifest,
  TimelineProjectV1,
  ZoomEasing,
  ZoomSegment,
} from "@agent-screen-studio/protocol";
import { RendererError } from "./errors.js";
import { CLICK_EFFECT_STYLES, buildClickEffects, resolveClickEffectStyle } from "./click-effects.js";
import { buildPackagingFilters, resolveWallpaper } from "./packaging.js";
import { buildTimelineProject, compileTimelineFilters, sourceFrameAt } from "./timeline.js";
import { compileAudioTimelineFilters } from "./audio-timeline.js";

export { RendererError, type RendererErrorCode } from "./errors.js";
export { CLICK_EFFECT_STYLES, resolveClickEffectStyle } from "./click-effects.js";
export { buildTimelineProject } from "./timeline.js";
export { applyCameraOverlayToRecipe, compileCameraOverlayFilters, type CameraOverlayFilters, type CameraOverlayLayoutV1, type CameraOverlayPosition, type CameraOverlayShape } from "./camera-overlay.js";

export type ExtendedSessionManifest = SessionManifest & {
  durationUs?: number;
  anchorHostTimeNsStr?: string;
  geometryEpochs?: Array<{
    geometryEpoch: number;
    startPtsUs: number;
    bounds: RectBox;
    scaleFactor: number;
  }>;
};

export interface RenderInput {
  manifest: ExtendedSessionManifest;
  plan: CameraPlan;
  config?: Partial<RenderConfig>;
  inputPath?: string;
  outputPath?: string;
  timeline?: TimelineProjectV1;
  /** Map the first source audio track through edits. The caller must probe the input first. */
  includeAudio?: boolean;
  /** Select probed input audio ordinals explicitly, including an empty selection. */
  audioTrackIndices?: readonly number[];
}

export interface FFmpegRecipe {
  schemaVersion: 1;
  inputPath: string;
  outputPath: string;
  width: number;
  height: number;
  fps: number;
  durationMs: number;
  expectedFrameCount: number;
  filterGraph: string;
  args: string[];
}

export interface HyperFramesCursorSample {
  tMs: number;
  /** Window-normalized X coordinate [0, 1] */
  x: number;
  /** Window-normalized Y coordinate [0, 1] */
  y: number;
  click: boolean;
  /** Camera-projected normalized viewport X coordinate */
  viewportX: number;
  /** Camera-projected normalized viewport Y coordinate */
  viewportY: number;
  /** Camera-projected output canvas X pixel */
  canvasX: number;
  /** Camera-projected output canvas Y pixel */
  canvasY: number;
  zoomScale: number;
}

export interface HyperFramesMaskTrack {
  id: string;
  startMs: number;
  endMs: number;
  bbox: RectBox;
  sourceRectPx: RectBox;
  style: "solid" | "pixelate";
  color: string;
  label?: string;
}

export interface HyperFramesSceneV1 {
  schemaVersion: 1;
  compositionId: string;
  sessionId: string;
  canvas: {
    width: number;
    height: number;
    fps: number;
    background: string;
  };
  durationMs: number;
  source: {
    path: string;
    width: number;
    height: number;
    fps: number;
    scaleFactor: number;
  };
  videoRectPx: RectBox;
  zoomSegments: ZoomSegment[];
  cursorTrack: HyperFramesCursorSample[];
  masks: HyperFramesMaskTrack[];
  geometryBreaksUs: number[];
  config: RenderConfig;
  /** The scene uses source time; the FFmpeg recipe applies edits. */
  timeAxis?: "source";
}

export interface CameraSample {
  x: number;
  y: number;
  scale: number;
}

export const DEFAULT_RENDER_CONFIG: RenderConfig = {
  width: 1920,
  height: 1080,
  fps: 60,
  background: "#111318",
  paddingRatio: 0,
  cornerRadiusPx: 0,
  motionBlurStrength: 0,
  showFakeCursor: false,
};

interface CameraInterval {
  startMs: number;
  endMs: number;
  from: CameraSample;
  to: CameraSample;
  easing: ZoomEasing;
  step?: boolean;
}

const VALID_EASINGS = new Set<ZoomEasing>([
  "easeInOutCubic", "spring", "linear", "easeOutExpo", "easeOutBack", "smootherstep",
]);
const BACK_OVERSHOOT = 1.70158;
const COLOR_RE = /^(#[0-9a-fA-F]{6}([0-9a-fA-F]{2})?|0x[0-9a-fA-F]{6}([0-9a-fA-F]{2})?|[a-zA-Z]{2,20})$/;
const SPRING_NORM = 1 - 8 * Math.exp(-7);
const OVERVIEW_CAMERA: CameraSample = { x: 0.5, y: 0.5, scale: 1 };

function assertFinite(value: unknown, field: string, min?: number, max?: number): number {
  if (typeof value !== "number" || !Number.isFinite(value)) {
    throw new RendererError("INVALID_RENDER_INPUT", `${field} must be a finite number`, field);
  }
  if (min !== undefined && value < min) {
    throw new RendererError("INVALID_RENDER_INPUT", `${field} must be >= ${min}`, field);
  }
  if (max !== undefined && value > max) {
    throw new RendererError("INVALID_RENDER_INPUT", `${field} must be <= ${max}`, field);
  }
  return value;
}

function assertPositiveInt(value: unknown, field: string, min = 1): number {
  const num = assertFinite(value, field, min);
  if (!Number.isInteger(num)) {
    throw new RendererError("INVALID_RENDER_INPUT", `${field} must be an integer`, field);
  }
  return num;
}

function assertSafePath(value: unknown, field: string): string {
  if (typeof value !== "string" || value.trim().length === 0) {
    throw new RendererError("INVALID_RENDER_INPUT", `${field} must be a non-empty path`, field);
  }
  if (/[\0\r\n]/.test(value)) {
    throw new RendererError("INVALID_RENDER_INPUT", `${field} contains illegal control characters`, field);
  }
  return value;
}

function assertColor(value: unknown, field: string): string {
  if (typeof value !== "string" || !COLOR_RE.test(value.trim())) {
    throw new RendererError(
      "INVALID_RENDER_INPUT",
      `${field} must be a hex (#RRGGBB / 0xRRGGBB) or named color`,
      field
    );
  }
  return value.trim();
}

function validateNormalizedRect(rect: RectBox, field: string): void {
  if (!rect || typeof rect !== "object") {
    throw new RendererError("INVALID_RENDER_INPUT", `${field} must be an object`, field);
  }
  const x = assertFinite(rect.x, `${field}.x`, 0, 1);
  const y = assertFinite(rect.y, `${field}.y`, 0, 1);
  const w = assertFinite(rect.w, `${field}.w`, 0, 1);
  const h = assertFinite(rect.h, `${field}.h`, 0, 1);
  if (w <= 0) {
    throw new RendererError("INVALID_RENDER_INPUT", `${field}.w must be > 0`, `${field}.w`);
  }
  if (h <= 0) {
    throw new RendererError("INVALID_RENDER_INPUT", `${field}.h must be > 0`, `${field}.h`);
  }
  if (x + w > 1.0001) {
    throw new RendererError("INVALID_RENDER_INPUT", `${field}.x + w exceeds 1`, field);
  }
  if (y + h > 1.0001) {
    throw new RendererError("INVALID_RENDER_INPUT", `${field}.y + h exceeds 1`, field);
  }
}

interface ValidatedRenderContext {
  manifest: ExtendedSessionManifest;
  plan: CameraPlan;
  config: RenderConfig;
  inputPath: string;
  outputPath: string;
  durationMs: number;
  videoRectPx: RectBox;
  intervals: CameraInterval[];
}

function validateAndResolve(input: RenderInput, requireEvenDimensions: boolean): ValidatedRenderContext {
  if (!input || typeof input !== "object") {
    throw new RendererError("INVALID_RENDER_INPUT", "RenderInput must be an object");
  }
  const { manifest, plan } = input;
  if (!manifest || typeof manifest !== "object") {
    throw new RendererError("INVALID_RENDER_INPUT", "manifest is required", "manifest");
  }
  if (!plan || typeof plan !== "object") {
    throw new RendererError("INVALID_RENDER_INPUT", "plan is required", "plan");
  }

  if (manifest.schemaVersion !== 1) {
    throw new RendererError(
      "UNSUPPORTED_SCHEMA_VERSION",
      `Unsupported manifest schemaVersion: ${String(manifest.schemaVersion)}`,
      "manifest.schemaVersion"
    );
  }
  if (plan.schemaVersion !== 1) {
    throw new RendererError(
      "UNSUPPORTED_SCHEMA_VERSION",
      `Unsupported plan schemaVersion: ${String(plan.schemaVersion)}`,
      "plan.schemaVersion"
    );
  }

  if (typeof manifest.sessionId !== "string" || manifest.sessionId.trim().length === 0) {
    throw new RendererError("INVALID_RENDER_INPUT", "manifest.sessionId must be non-empty", "manifest.sessionId");
  }
  if (typeof plan.sessionId !== "string" || plan.sessionId.trim().length === 0) {
    throw new RendererError("INVALID_RENDER_INPUT", "plan.sessionId must be non-empty", "plan.sessionId");
  }
  if (manifest.sessionId !== plan.sessionId) {
    throw new RendererError(
      "SESSION_MISMATCH",
      `manifest.sessionId (${manifest.sessionId}) does not match plan.sessionId (${plan.sessionId})`,
      "plan.sessionId"
    );
  }

  assertPositiveInt(manifest.sourceWidth, "manifest.sourceWidth", 2);
  assertPositiveInt(manifest.sourceHeight, "manifest.sourceHeight", 2);
  assertFinite(manifest.fps, "manifest.fps");
  if (manifest.fps <= 0) {
    throw new RendererError("INVALID_RENDER_INPUT", "manifest.fps must be > 0", "manifest.fps");
  }
  assertFinite(manifest.durationMs, "manifest.durationMs", 0);
  if (manifest.durationUs !== undefined) {
    assertFinite(manifest.durationUs, "manifest.durationUs", 0);
  }

  assertFinite(plan.fps, "plan.fps");
  if (plan.fps <= 0) {
    throw new RendererError("INVALID_RENDER_INPUT", "plan.fps must be > 0", "plan.fps");
  }
  const durationMs = assertFinite(plan.durationMs, "plan.durationMs", 0);

  const partial = input.config ?? {};
  const width = assertPositiveInt(partial.width ?? DEFAULT_RENDER_CONFIG.width, "config.width", 2);
  const height = assertPositiveInt(partial.height ?? DEFAULT_RENDER_CONFIG.height, "config.height", 2);
  if (requireEvenDimensions) {
    if (width % 2 !== 0) {
      throw new RendererError("INVALID_RENDER_INPUT", "config.width must be even for yuv420p output", "config.width");
    }
    if (height % 2 !== 0) {
      throw new RendererError("INVALID_RENDER_INPUT", "config.height must be even for yuv420p output", "config.height");
    }
  }

  const fps = assertFinite(partial.fps ?? plan.fps, "config.fps");
  if (fps <= 0) {
    throw new RendererError("INVALID_RENDER_INPUT", "config.fps must be > 0", "config.fps");
  }
  const background = assertColor(partial.background ?? DEFAULT_RENDER_CONFIG.background, "config.background");
  const paddingRatio = assertFinite(
    partial.paddingRatio ?? DEFAULT_RENDER_CONFIG.paddingRatio,
    "config.paddingRatio",
    0,
    0.45
  );
  const cornerRadiusPx = assertFinite(
    partial.cornerRadiusPx ?? DEFAULT_RENDER_CONFIG.cornerRadiusPx,
    "config.cornerRadiusPx",
    0
  );
  const motionBlurStrength = assertFinite(
    partial.motionBlurStrength ?? DEFAULT_RENDER_CONFIG.motionBlurStrength,
    "config.motionBlurStrength",
    0,
    1
  );
  const showFakeCursor = partial.showFakeCursor ?? DEFAULT_RENDER_CONFIG.showFakeCursor;
  if (typeof showFakeCursor !== "boolean") {
    throw new RendererError("INVALID_RENDER_INPUT", "config.showFakeCursor must be boolean", "config.showFakeCursor");
  }
  if (partial.showClickEffects !== undefined && typeof partial.showClickEffects !== "boolean") {
    throw new RendererError("INVALID_RENDER_INPUT", "config.showClickEffects must be boolean", "config.showClickEffects");
  }
  if (
    partial.clickEffectStyle !== undefined &&
    (typeof partial.clickEffectStyle !== "string" ||
      !(CLICK_EFFECT_STYLES as readonly string[]).includes(partial.clickEffectStyle))
  ) {
    throw new RendererError(
      "INVALID_RENDER_INPUT",
      `config.clickEffectStyle must be one of ${CLICK_EFFECT_STYLES.join(", ")}`,
      "config.clickEffectStyle"
    );
  }

  const config: RenderConfig = {
    width,
    height,
    fps,
    background,
    paddingRatio,
    cornerRadiusPx,
    motionBlurStrength,
    showFakeCursor,
    ...(partial.showClickEffects !== undefined ? { showClickEffects: partial.showClickEffects } : {}),
    ...(partial.clickEffectStyle !== undefined ? { clickEffectStyle: partial.clickEffectStyle } : {}),
    ...(partial.wallpaper !== undefined ? { wallpaper: partial.wallpaper } : {}),
  };
  resolveWallpaper(config.wallpaper);

  if (!Array.isArray(plan.zoomSegments)) {
    throw new RendererError("INVALID_RENDER_INPUT", "plan.zoomSegments must be an array", "plan.zoomSegments");
  }
  if (!Array.isArray(plan.cursorTrack)) {
    throw new RendererError("INVALID_RENDER_INPUT", "plan.cursorTrack must be an array", "plan.cursorTrack");
  }
  if (!Array.isArray(plan.masks)) {
    throw new RendererError("INVALID_RENDER_INPUT", "plan.masks must be an array", "plan.masks");
  }

  let prevSegEnd = -Infinity;
  for (let sIdx = 0; sIdx < plan.zoomSegments.length; sIdx++) {
    const seg = plan.zoomSegments[sIdx];
    const segField = `plan.zoomSegments[${sIdx}]`;
    const startMs = assertFinite(seg.startMs, `${segField}.startMs`, 0);
    const endMs = assertFinite(seg.endMs, `${segField}.endMs`, startMs);
    if (startMs < prevSegEnd) {
      throw new RendererError(
        "INVALID_RENDER_INPUT",
        `${segField}.startMs (${startMs}) overlaps previous segment endMs (${prevSegEnd})`,
        `${segField}.startMs`
      );
    }
    prevSegEnd = endMs;

    if (!Array.isArray(seg.points)) {
      throw new RendererError("INVALID_RENDER_INPUT", `${segField}.points must be an array`, `${segField}.points`);
    }

    let prevT = -Infinity;
    for (let pIdx = 0; pIdx < seg.points.length; pIdx++) {
      const pt = seg.points[pIdx];
      const ptField = `${segField}.points[${pIdx}]`;
      const tMs = assertFinite(pt.tMs, `${ptField}.tMs`, 0);
      if (tMs < prevT) {
        throw new RendererError(
          "INVALID_RENDER_INPUT",
          `${ptField}.tMs (${tMs}) is not monotonically non-decreasing (prev ${prevT})`,
          `${ptField}.tMs`
        );
      }
      prevT = tMs;
      assertFinite(pt.x, `${ptField}.x`, 0, 1);
      assertFinite(pt.y, `${ptField}.y`, 0, 1);
      assertFinite(pt.scale, `${ptField}.scale`, 1);
      if (pt.interpolation !== undefined && pt.interpolation !== "smooth" && pt.interpolation !== "step") {
        throw new RendererError("INVALID_RENDER_INPUT", "Expected smooth or step interpolation", `${ptField}.interpolation`);
      }
      if (!VALID_EASINGS.has(pt.easing)) {
        throw new RendererError(
          "UNSUPPORTED_RENDER_FEATURE",
          `Unsupported easing "${String(pt.easing)}" at ${ptField}.easing`,
          `${ptField}.easing`
        );
      }
    }
  }

  for (let cIdx = 0; cIdx < plan.cursorTrack.length; cIdx++) {
    const sample = plan.cursorTrack[cIdx];
    const cField = `plan.cursorTrack[${cIdx}]`;
    assertFinite(sample.tMs, `${cField}.tMs`, 0);
    assertFinite(sample.x, `${cField}.x`, 0, 1);
    assertFinite(sample.y, `${cField}.y`, 0, 1);
  }

  for (let mIdx = 0; mIdx < plan.masks.length; mIdx++) {
    const mask = plan.masks[mIdx];
    const mField = `plan.masks[${mIdx}]`;
    const mStart = assertFinite(mask.startMs, `${mField}.startMs`, 0);
    assertFinite(mask.endMs, `${mField}.endMs`, mStart);
    validateNormalizedRect(mask.bbox, `${mField}.bbox`);
    assertColor(mask.color, `${mField}.color`);
    if (mask.style !== "solid" && mask.style !== "pixelate") {
      throw new RendererError(
        "UNSUPPORTED_RENDER_FEATURE",
        `Unsupported mask style "${String(mask.style)}" at ${mField}.style`,
        `${mField}.style`
      );
    }
  }

  const inputPath = assertSafePath(input.inputPath ?? manifest.mediaPath, "inputPath");
  const outputPath = assertSafePath(input.outputPath ?? "screen-edited.mp4", "outputPath");
  const videoRectPx = computeVideoRectPx(manifest.sourceWidth, manifest.sourceHeight, width, height, paddingRatio);
  const intervals = buildCameraIntervals(plan.zoomSegments);

  return {
    manifest,
    plan,
    config,
    inputPath,
    outputPath,
    durationMs,
    videoRectPx,
    intervals,
  };
}

function makeEvenAtMost(value: number, limit: number): number {
  const capped = Math.min(Math.floor(value), limit);
  const even = capped - (capped % 2);
  return Math.max(2, even);
}

/** Computes the aspect-preserving fitted video rectangle on the target canvas. */
export function computeVideoRectPx(
  sourceWidth: number,
  sourceHeight: number,
  canvasWidth: number,
  canvasHeight: number,
  paddingRatio: number
): RectBox {
  const availW = Math.max(2, canvasWidth * (1 - 2 * paddingRatio));
  const availH = Math.max(2, canvasHeight * (1 - 2 * paddingRatio));
  const fitScale = Math.min(availW / sourceWidth, availH / sourceHeight);
  const w = makeEvenAtMost(Math.round(sourceWidth * fitScale), canvasWidth);
  const h = makeEvenAtMost(Math.round(sourceHeight * fitScale), canvasHeight);
  const x = Math.floor((canvasWidth - w) / 2);
  const y = Math.floor((canvasHeight - h) / 2);
  return { x, y, w, h };
}

/** Applies the shared normalized easing curve for u in [0, 1]. */
export function applyEasing(u: number, easing: ZoomEasing): number {
  const clamped = Math.max(0, Math.min(1, u));
  if (easing === "linear") {
    return clamped;
  }
  if (easing === "easeInOutCubic") {
    return clamped < 0.5 ? 4 * clamped * clamped * clamped : 1 - 4 * Math.pow(1 - clamped, 3);
  }
  if (easing === "easeOutExpo") {
    return clamped === 0 || clamped === 1 ? clamped : 1 - 2 ** (-10 * clamped);
  }
  if (easing === "easeOutBack") {
    const shifted = clamped - 1;
    return 1 + (BACK_OVERSHOOT + 1) * shifted * shifted * shifted + BACK_OVERSHOOT * shifted * shifted;
  }
  if (easing === "smootherstep") {
    return clamped ** 3 * (clamped * (clamped * 6 - 15) + 10);
  }
  // Critically damped normalized spring (e(0)=0, e(1)=1, monotonic in [0,1])
  return (1 - (1 + 7 * clamped) * Math.exp(-7 * clamped)) / SPRING_NORM;
}

function buildCameraIntervals(zoomSegments: ZoomSegment[]): CameraInterval[] {
  const intervals: CameraInterval[] = [];
  let cursorMs = 0;

  const pushOverview = (startMs: number, endMs: number) => {
    if (endMs > startMs) {
      intervals.push({
        startMs,
        endMs,
        from: OVERVIEW_CAMERA,
        to: OVERVIEW_CAMERA,
        easing: "linear",
      });
    }
  };

  for (const seg of zoomSegments) {
    if (seg.startMs > cursorMs) {
      pushOverview(cursorMs, seg.startMs);
    }

    if (seg.points.length === 0) {
      pushOverview(seg.startMs, seg.endMs);
      cursorMs = Math.max(cursorMs, seg.endMs);
      continue;
    }

    const first = seg.points[0];
    if (first.tMs > seg.startMs) {
      const sample: CameraSample = { x: first.x, y: first.y, scale: first.scale };
      intervals.push({
        startMs: seg.startMs,
        endMs: first.tMs,
        from: sample,
        to: sample,
        easing: "linear",
      });
    }

    for (let i = 0; i < seg.points.length - 1; i++) {
      const p0 = seg.points[i];
      const p1 = seg.points[i + 1];
      if (p1.tMs - p0.tMs < 1e-3) {
        continue;
      }
      intervals.push({
        startMs: p0.tMs,
        endMs: p1.tMs,
        from: { x: p0.x, y: p0.y, scale: p0.scale },
        to: { x: p1.x, y: p1.y, scale: p1.scale },
        easing: p1.easing,
        step: p1.interpolation === "step",
      });
    }

    const last = seg.points[seg.points.length - 1];
    if (seg.endMs > last.tMs) {
      const sample: CameraSample = { x: last.x, y: last.y, scale: last.scale };
      intervals.push({
        startMs: last.tMs,
        endMs: seg.endMs,
        from: sample,
        to: sample,
        easing: "linear",
      });
    }

    cursorMs = Math.max(cursorMs, seg.endMs);
  }

  intervals.push({
    startMs: cursorMs,
    endMs: Number.POSITIVE_INFINITY,
    from: OVERVIEW_CAMERA,
    to: OVERVIEW_CAMERA,
    easing: "linear",
  });

  return intervals;
}

function sampleFromIntervals(intervals: CameraInterval[], tMs: number): CameraSample {
  if (tMs <= 0 || intervals.length === 0) {
    return intervals[0]?.startMs === 0 ? intervals[0].from : OVERVIEW_CAMERA;
  }

  // Binary search over non-overlapping intervals covering [0, +Inf)
  let lo = 0;
  let hi = intervals.length - 1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    const iv = intervals[mid];
    if (tMs < iv.startMs) {
      hi = mid - 1;
    } else if (tMs >= iv.endMs) {
      lo = mid + 1;
    } else {
      if (!Number.isFinite(iv.endMs) || iv.endMs <= iv.startMs) {
        return iv.from;
      }
      const u = (tMs - iv.startMs) / (iv.endMs - iv.startMs);
      const w = iv.step ? 0 : applyEasing(u, iv.easing);
      const position = (a: number, b: number) => {
        const v = a + (b - a) * w;
        return iv.easing === "easeOutBack" ? Math.max(0, Math.min(1, v)) : v;
      };
      return {
        x: position(iv.from.x, iv.to.x),
        y: position(iv.from.y, iv.to.y),
        scale: Math.max(1, iv.from.scale + (iv.to.scale - iv.from.scale) * w),
      };
    }
  }

  return OVERVIEW_CAMERA;
}

/** Evaluates the shared camera state `{ x, y, scale }` at time `tMs`. */
export function evaluateCameraAtMs(zoomSegments: ZoomSegment[], tMs: number): CameraSample {
  return sampleFromIntervals(buildCameraIntervals(zoomSegments), tMs);
}

interface ScalarPiece {
  startMs: number;
  endMs: number;
  isConstant: boolean;
  constantValue: number;
  expr: string;
}

function fmtNum(n: number): string {
  const rounded = Math.abs(n) < 1e-9 ? 0 : Number(n.toFixed(6));
  return String(rounded);
}

function fmtSec(ms: number): string {
  return fmtNum(ms / 1000);
}

function compileScalarChannelExpr(
  intervals: CameraInterval[],
  pick: (sample: CameraSample) => number,
  position = false
): string {
  const pieces: ScalarPiece[] = [];
  const usePreciseTime = intervals.some((iv) => iv.step ||
    iv.easing === "easeOutExpo" || iv.easing === "easeOutBack" || iv.easing === "smootherstep");
  const time = usePreciseTime ? (ms: number) => String(ms / 1000) : fmtSec;
  const number = usePreciseTime ? String : fmtNum;
  const epsilon = usePreciseTime ? 0 : 1e-7;

  for (const iv of intervals) {
    const v0 = pick(iv.from);
    const v1 = pick(iv.to);
    const delta = v1 - v0;
    const isConst = iv.step || !Number.isFinite(iv.endMs) || Math.abs(delta) <= epsilon;

    let expr: string;
    if (isConst) {
      expr = number(v0);
    } else {
      const t0 = time(iv.startMs);
      const dt = time(iv.endMs - iv.startMs);
      const u = `((it-${t0})/${dt})`;
      if (iv.easing === "linear") {
        expr = `(${number(v0)}+(${number(delta)})*${u})`;
      } else if (iv.easing === "easeInOutCubic") {
        expr = `(${number(v0)}+(${number(delta)})*if(lt(${u},0.5),4*pow(${u},3),1-4*pow(1-${u},3)))`;
      } else if (iv.easing === "spring") {
        expr = `(${number(v0)}+(${number(delta)})*(1-(1+7*${u})*exp(-7*${u}))/${number(SPRING_NORM)})`;
      } else {
        const v = `clip(${u},0,1)`;
        const b = `(${v}-1)`;
        const weight = iv.easing === "easeOutExpo" ? `if(lte(${v},0),0,if(gte(${v},1),1,1-pow(2,-10*${v})))`
          : iv.easing === "easeOutBack" ? `(1+${BACK_OVERSHOOT + 1}*${b}*${b}*${b}+${BACK_OVERSHOOT}*${b}*${b})`
          : `(${v}*${v}*${v}*(${v}*(6*${v}-15)+10))`;
        expr = `(${number(v0)}+(${number(delta)})*${weight})`;
        if (position && iv.easing === "easeOutBack") expr = `clip(${expr},0,1)`;
      }
    }

    const prev = pieces[pieces.length - 1];
    if (
      prev &&
      prev.isConstant &&
      isConst &&
      Math.abs(prev.constantValue - v0) <= epsilon &&
      prev.endMs === iv.startMs
    ) {
      prev.endMs = iv.endMs;
    } else {
      pieces.push({
        startMs: iv.startMs,
        endMs: iv.endMs,
        isConstant: isConst,
        constantValue: v0,
        expr,
      });
    }
  }

  if (pieces.length === 0) {
    return "1";
  }

  const buildTree = (lo: number, hi: number): string => {
    if (lo === hi) {
      return pieces[lo].expr;
    }
    const mid = (lo + hi) >> 1;
    const splitSec = time(pieces[mid].endMs);
    return `if(lt(it,${splitSec}),${buildTree(lo, mid)},${buildTree(mid + 1, hi)})`;
  };

  return buildTree(0, pieces.length - 1);
}

/** Computes conservative outward-rounded pixel rect in source media space so edge pixels are never uncovered. */
export function computeMaskSourceRectPx(
  bbox: RectBox,
  sourceWidth: number,
  sourceHeight: number
): RectBox {
  const left = Math.max(0, Math.min(sourceWidth - 1, Math.floor(bbox.x * sourceWidth)));
  const top = Math.max(0, Math.min(sourceHeight - 1, Math.floor(bbox.y * sourceHeight)));
  const right = Math.max(left + 1, Math.min(sourceWidth, Math.ceil((bbox.x + bbox.w) * sourceWidth)));
  const bottom = Math.max(top + 1, Math.min(sourceHeight, Math.ceil((bbox.y + bbox.h) * sourceHeight)));
  return {
    x: left,
    y: top,
    w: right - left,
    h: bottom - top,
  };
}

function buildDrawboxFilter(mask: MaskRegion, sourceWidth: number, sourceHeight: number): string {
  const { x, y, w, h } = computeMaskSourceRectPx(mask.bbox, sourceWidth, sourceHeight);
  const startSec = (mask.startMs / 1000).toFixed(3);
  const endSec = (mask.endMs / 1000).toFixed(3);
  return `drawbox=x=${x}:y=${y}:w=${w}:h=${h}:color=${mask.color.trim()}:t=fill:enable='between(t,${startSec},${endSec})'`;
}

function assertFFmpegSupport(ctx: ValidatedRenderContext): void {
  for (let i = 0; i < ctx.plan.masks.length; i++) {
    const mask = ctx.plan.masks[i];
    if (mask.style !== "solid") {
      throw new RendererError(
        "UNSUPPORTED_RENDER_FEATURE",
        `FFmpeg backend does not support mask style "${mask.style}" (only "solid" is supported)`,
        `plan.masks[${i}].style`
      );
    }
  }
  if (ctx.config.showFakeCursor) {
    throw new RendererError(
      "UNSUPPORTED_RENDER_FEATURE",
      "FFmpeg backend does not support showFakeCursor=true",
      "config.showFakeCursor"
    );
  }
  if (ctx.config.motionBlurStrength > 0 && ctx.plan.masks.length > 0) {
    throw new RendererError(
      "UNSUPPORTED_RENDER_FEATURE",
      "Temporal mixing is disabled for sessions with privacy masks",
      "config.motionBlurStrength"
    );
  }
}

function buildMotionBlur(
  ctx: ValidatedRenderContext, timeline: TimelineProjectV1, fps: number
): { mix: string; enable: string } {
  const boundaries = new Set<number>();
  const addBoundary = (ms: number) => {
    if (ms > 0 && ms < timeline.sourceDurationMs && Number.isFinite(ms)) {
      boundaries.add(sourceFrameAt(ms, fps));
    }
  };
  for (const epoch of ctx.manifest.geometryEpochs ?? []) addBoundary(epoch.startPtsUs / 1000);
  for (const clip of timeline.clips) addBoundary(clip.sourceStartMs);
  for (const segment of ctx.plan.zoomSegments) {
    addBoundary(segment.startMs);
    addBoundary(segment.endMs);
    for (const point of segment.points) {
      if (point.interpolation === "step") addBoundary(point.tMs);
    }
  }
  const enable = [...boundaries].sort((a, b) => a - b).map((n) => `not(eq(n,${n}))`).join("*");
  // tmix weights start at the oldest frame; keep at most 25% of the previous frame.
  const previous = ctx.config.motionBlurStrength * 0.25;
  return { mix: `tmix=frames=2:weights='${fmtNum(previous)} ${fmtNum(1 - previous)}'`, enable };
}

/** Builds a deterministic, shell-free FFmpeg command recipe and filtergraph. */
export function buildFFmpegRecipe(input: RenderInput): FFmpegRecipe {
  const ctx = validateAndResolve(input, true);
  assertFFmpegSupport(ctx);

  const { manifest, plan, config, inputPath, outputPath, durationMs, videoRectPx, intervals } = ctx;
  const targetFps = config.fps;
  const fps = Number(fmtNum(targetFps));
  const timeline = buildTimelineProject(input);
  const edit = compileTimelineFilters(timeline, fps);
  const audioEdits = (input.audioTrackIndices ?? (input.includeAudio ? [0] : []))
    .flatMap((index) => {
      const edit = compileAudioTimelineFilters(timeline, fps, index);
      return edit ? [{ ...edit, index }] : [];
    });
  const clickStyle = resolveClickEffectStyle(config);
  const clickEffects = clickStyle ?
    buildClickEffects(plan, timeline, manifest.sourceWidth, manifest.sourceHeight, fps, clickStyle) : undefined;
  const gradient = resolveWallpaper(config.wallpaper);
  const fullBleed = videoRectPx.x === 0 && videoRectPx.y === 0 &&
    videoRectPx.w === config.width && videoRectPx.h === config.height;
  const packaged = config.cornerRadiusPx > 0 || (gradient !== undefined && !fullBleed);
  const blur = config.motionBlurStrength > 0 ? buildMotionBlur(ctx, timeline, fps) : undefined;
  const complex = edit !== undefined || packaged || Boolean(blur?.enable) || clickEffects !== undefined || audioEdits.length > 0;
  const expectedFrameCount = edit?.outputFrames ??
    (durationMs === 0 ? 0 : Math.max(1, Math.round((durationMs / 1000) * targetFps)));

  // Protect original samples before fps duplicates them, and cover any held frame
  // presented inside a timed mask after conversion (including gaps in VFR input).
  const maskFilter = (mask: MaskRegion) => buildDrawboxFilter(mask, manifest.sourceWidth, manifest.sourceHeight);
  const sourceTiming = ["setpts=PTS-STARTPTS",
    ...plan.masks.map(maskFilter), `fps=${fmtNum(targetFps)}`,
    ...plan.masks.filter(mask => mask.startMs > 0 || mask.endMs < durationMs).map(maskFilter)];
  const filters: string[] = clickEffects ? [] : sourceTiming;

  const rawZ = compileScalarChannelExpr(intervals, (s) => s.scale);
  const zExpr = rawZ === "1" ? "1" : `max(1,${rawZ})`;
  const cxExpr = compileScalarChannelExpr(intervals, (s) => s.x, true);
  const cyExpr = compileScalarChannelExpr(intervals, (s) => s.y, true);

  const xExpr = `clip((${cxExpr})*iw-iw/zoom/2,0,iw-iw/zoom)`;
  const yExpr = `clip((${cyExpr})*ih-ih/zoom/2,0,ih-ih/zoom)`;

  filters.push(
    `zoompan=z='${zExpr}':x='${xExpr}':y='${yExpr}':d=1:s=${videoRectPx.w}x${videoRectPx.h}:fps=${fmtNum(targetFps)}`
  );
  filters.push("setsar=1");
  if (blur && !blur.enable) filters.push(blur.mix);

  const pad = `pad=${config.width}:${config.height}:(ow-iw)/2:(oh-ih)/2:color=${config.background}`;
  let filterGraph: string;
  if (complex) {
    const graph = clickEffects ? [`[0:v]${sourceTiming.join(",")}[click-base]`, ...clickEffects] : [];
    graph.push(`${clickEffects ? "[click-source]" : "[0:v]"}${filters.join(",")}${blur?.enable ? "[unmixed]" : "[source]"}`);
    if (blur?.enable) {
      // tmix's own bypass returns its oldest buffered frame. Select the unfiltered
      // current frame at discontinuities instead, keeping the two branches in sync.
      graph.push(
        "[unmixed]split=2[current][blendinput]",
        `[blendinput]${blur.mix}[mixed]`,
        `[current][mixed]blend=all_expr=B:enable='${blur.enable}'[source]`
      );
    }
    graph.push(...(edit?.filters ?? []));
    graph.push(...audioEdits.flatMap(({ filters: audioFilters }) => audioFilters));
    const foreground = edit ? "[edited]" : "[source]";
    if (packaged) graph.push(...buildPackagingFilters(foreground, config, videoRectPx, fps, gradient));
    else graph.push(`${foreground}${pad},format=yuv420p[out]`);
    filterGraph = graph.join(";");
  } else {
    filterGraph = [...filters, pad, "format=yuv420p"].join(",");
  }

  const args: string[] = [
    "-hide_banner",
    "-loglevel",
    "error",
    "-y",
    "-i",
    inputPath,
    ...(complex
      ? ["-filter_complex", filterGraph, "-map", "[out]", ...audioEdits.flatMap(({ output }) => ["-map", output])]
      : ["-vf", filterGraph]),
    ...(audioEdits.length ? ["-c:a", "aac", "-aac_coder", "fast", "-b:a", "192k", "-ar", "48000",
      ...audioEdits.flatMap(({ index }, ordinal) => {
        const source = manifest.audioTracks?.find((track) => track.index === index)?.source;
        return source ? [`-metadata:s:a:${ordinal}`, `handler_name=${source}`] : [];
      })] : ["-an"]),
    "-c:v",
    "libx264",
    "-preset",
    "veryfast",
    "-crf",
    "18",
    "-pix_fmt",
    "yuv420p",
    "-movflags",
    "+faststart",
    ...(edit ? ["-fps_mode", "passthrough"] : ["-r", fmtNum(targetFps)]),
    outputPath,
  ];

  return {
    schemaVersion: 1,
    inputPath,
    outputPath,
    width: config.width,
    height: config.height,
    fps: targetFps,
    durationMs: edit ? expectedFrameCount * 1000 / fps : durationMs,
    expectedFrameCount,
    filterGraph,
    args,
  };
}

/** Exports a declarative HyperFrames scene manifest aligned with the shared camera sampling curves. */
export function buildHyperFramesScene(input: RenderInput): HyperFramesSceneV1 {
  const ctx = validateAndResolve(input, false);
  const { manifest, plan, config, inputPath, durationMs, videoRectPx, intervals } = ctx;

  const cursorTrack: HyperFramesCursorSample[] = plan.cursorTrack.map((sample) => {
    const tMs = Math.round(sample.tMs);
    const cam = sampleFromIntervals(intervals, tMs);
    const cropW = 1 / cam.scale;
    const cropH = 1 / cam.scale;
    const cropX = Math.max(0, Math.min(1 - cropW, cam.x - cropW / 2));
    const cropY = Math.max(0, Math.min(1 - cropH, cam.y - cropH / 2));
    const viewportX = Number(((sample.x - cropX) / cropW).toFixed(4));
    const viewportY = Number(((sample.y - cropY) / cropH).toFixed(4));
    return {
      tMs,
      x: sample.x,
      y: sample.y,
      click: Boolean(sample.click),
      viewportX,
      viewportY,
      canvasX: Number((videoRectPx.x + viewportX * videoRectPx.w).toFixed(2)),
      canvasY: Number((videoRectPx.y + viewportY * videoRectPx.h).toFixed(2)),
      zoomScale: Number(cam.scale.toFixed(4)),
    };
  });

  const masks: HyperFramesMaskTrack[] = plan.masks.map((mask) => ({
    id: mask.id,
    startMs: Math.round(mask.startMs),
    endMs: Math.round(mask.endMs),
    bbox: mask.bbox,
    sourceRectPx: computeMaskSourceRectPx(mask.bbox, manifest.sourceWidth, manifest.sourceHeight),
    style: mask.style,
    color: mask.color,
    label: mask.label,
  }));

  const geometryBreaksUs =
    manifest.geometryEpochs && manifest.geometryEpochs.length > 0
      ? [...manifest.geometryEpochs]
          .map((e) => e.startPtsUs)
          .sort((a, b) => a - b)
      : [0];

  return {
    schemaVersion: 1,
    compositionId: `composition_${manifest.sessionId}`,
    sessionId: manifest.sessionId,
    canvas: {
      width: config.width,
      height: config.height,
      fps: config.fps,
      background: config.background,
    },
    durationMs: Math.round(durationMs),
    source: {
      path: inputPath,
      width: manifest.sourceWidth,
      height: manifest.sourceHeight,
      fps: manifest.fps,
      scaleFactor: manifest.scaleFactor,
    },
    videoRectPx,
    zoomSegments: plan.zoomSegments,
    cursorTrack,
    masks,
    geometryBreaksUs,
    config,
    ...(input.timeline && input.timeline.outputDurationMs !== durationMs ? { timeAxis: "source" } as const : {}),
  };
}
