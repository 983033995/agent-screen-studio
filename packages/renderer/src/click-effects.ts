import type { CameraPlan, ClickEffectStyle, RenderConfig, TimelineProjectV1 } from "@agent-screen-studio/protocol";

export const CLICK_EFFECT_STYLES = [
  "ring",
  "ripple",
  "spotlight",
  "crosshair",
  "press",
  "refract",
  "focus",
  "shutter",
  "spark",
] as const satisfies readonly ClickEffectStyle[];

interface Pulse {
  start: number;
  end: number;
  x: number;
  y: number;
}

interface SpriteSpec {
  size: number;
  padName: string;
  color: string;
  alphaExpr: string;
}

/**
 * Resolves whether click effects render and which style to paint.
 * Priority: explicit `showClickEffects: false` disables even when `clickEffectStyle` is set;
 * `showClickEffects: true` defaults to `"ring"`; omitted `showClickEffects` follows `clickEffectStyle`.
 */
export function resolveClickEffectStyle(
  config: Pick<RenderConfig, "showClickEffects" | "clickEffectStyle">
): ClickEffectStyle | undefined {
  if (config.showClickEffects === false) return undefined;
  if (config.clickEffectStyle !== undefined) return config.clickEffectStyle;
  if (config.showClickEffects === true) return "ring";
  return undefined;
}

function fmt(n: number): string {
  return String(Number(n.toFixed(3)));
}

type StudioStyle = "press" | "refract" | "focus" | "shutter" | "spark";

function isStudioStyle(style: ClickEffectStyle): style is StudioStyle {
  return (
    style === "press" ||
    style === "refract" ||
    style === "focus" ||
    style === "shutter" ||
    style === "spark"
  );
}

function buildSpriteSpec(style: Exclude<ClickEffectStyle, StudioStyle>, width: number, height: number): SpriteSpec {
  const baseRadius = Math.max(8, Math.min(24, Math.round(Math.min(width, height) * 0.016)));

  switch (style) {
    case "ring": {
      const size = (baseRadius + 2) * 2;
      const center = size / 2;
      const dist = `hypot(X-${center},Y-${center})`;
      return {
        size,
        padName: "click-ring",
        color: "r=78:g=245:b=216",
        alphaExpr: `255*max(0,1-abs(${dist}-${baseRadius - 2})/2)`,
      };
    }
    case "ripple": {
      const outerRadius = Math.round(baseRadius * 1.75);
      const size = (outerRadius + 2) * 2;
      const center = size / 2;
      const innerR = Math.max(4, Math.round(baseRadius * 0.6));
      const outerR = outerRadius - 2;
      const ringWidth = fmt(Math.max(2.0, Math.min(2.6, baseRadius * 0.14)));
      const dist = `hypot(X-${center},Y-${center})`;
      return {
        size,
        padName: "click-ripple",
        color: "r=78:g=245:b=216",
        alphaExpr: `min(255,245*max(0,1-abs(${dist}-${innerR})/${ringWidth})+185*max(0,1-abs(${dist}-${outerR})/${ringWidth}))`,
      };
    }
    case "spotlight": {
      const spotRadius = Math.round(baseRadius * 1.75);
      const size = (spotRadius + 2) * 2;
      const center = size / 2;
      const dist = `hypot(X-${center},Y-${center})`;
      return {
        size,
        padName: "click-spotlight",
        color: "r=120:g=245:b=228",
        alphaExpr: `215*pow(1-min(1,${dist}/${spotRadius}),1.5)`,
      };
    }
    case "crosshair": {
      const armOuter = Math.round(baseRadius * 1.5);
      const gapInner = Math.max(3, Math.round(baseRadius * 0.42));
      const size = (armOuter + 2) * 2;
      const center = size / 2;
      const halfStroke = fmt(Math.max(2.0, Math.min(2.8, baseRadius * 0.16)));
      const dx = `abs(X-${center})`;
      const dy = `abs(Y-${center})`;
      const hArm = `max(0,1-max(0,${gapInner}-${dx}))*max(0,1-max(0,${dx}-${armOuter}))*max(0,1-${dy}/${halfStroke})`;
      const vArm = `max(0,1-max(0,${gapInner}-${dy}))*max(0,1-max(0,${dy}-${armOuter}))*max(0,1-${dx}/${halfStroke})`;
      return {
        size,
        padName: "click-crosshair",
        color: "r=78:g=245:b=216",
        alphaExpr: `255*min(1,${hArm}+${vArm})`,
      };
    }
  }
}

function studioSize(style: StudioStyle, width: number, height: number): number {
  const base = Math.max(4, Math.min(18, Math.round(Math.min(width, height) * 0.011)));
  if (style === "shutter" || style === "spark") return base * 6;
  return base * (style === "focus" ? 10 : style === "refract" ? 4 : 3) + (style === "press" && base % 2 ? 1 : 0);
}

interface StagedSpriteParams {
  start: number;
  end: number;
  shade: string;
  alpha: string;
}

function buildStageSprites(style: StudioStyle, size: number): StagedSpriteParams[] {
  const radius = size / 2;

  if (style === "shutter") {
    const dx = `abs(X-${radius})`;
    const dy = `abs(Y-${radius})`;
    const halfT = Math.max(1.25, Math.min(2.6, size * 0.042));
    const stages = [
      { start: 0, end: 0.04, opacity: 0.52, extent: 0.88 },
      { start: 0.04, end: 0.11, opacity: 1.0, extent: 0.58 },
      { start: 0.11, end: 0.17, opacity: 0.60, extent: 0.68 },
      { start: 0.17, end: 0.24, opacity: 0.24, extent: 0.80 },
    ];
    return stages.map((stage) => {
      const extent = radius * stage.extent;
      const armLen = Math.max(3, extent * 0.48);
      const innerCut = Math.max(1.5, extent - armLen);
      const hMask =
        `clip(1-abs(${dy}-${fmt(extent)})/${fmt(halfT)},0,1)*` +
        `clip((${dx}-${fmt(innerCut)})/0.8,0,1)*clip((${fmt(extent + halfT)}-${dx})/0.8,0,1)`;
      const vMask =
        `clip(1-abs(${dx}-${fmt(extent)})/${fmt(halfT)},0,1)*` +
        `clip((${dy}-${fmt(innerCut)})/0.8,0,1)*clip((${fmt(extent + halfT)}-${dy})/0.8,0,1)`;
      return {
        start: stage.start,
        end: stage.end,
        shade: "r=238:g=246:b=255",
        alpha: `${fmt(220 * stage.opacity)}*min(1,${hMask}+${vMask})`,
      };
    });
  }

  if (style === "spark") {
    const dx = `abs(X-${radius})`;
    const dy = `abs(Y-${radius})`;
    const dDiag = `(abs(${dx}-${dy})*0.7071)`;
    const rRadial = `((${dx}+${dy})*0.7071)`;
    const halfW = Math.max(1.35, Math.min(2.6, size * 0.048));
    const stages = [
      { start: 0, end: 0.04, opacity: 0.82, inner: 0.14, outer: 0.52, core: 0.34, coreOpacity: 0.95 },
      { start: 0.04, end: 0.11, opacity: 1.0, inner: 0.24, outer: 0.78, core: 0.20, coreOpacity: 0.55 },
      { start: 0.11, end: 0.17, opacity: 0.66, inner: 0.44, outer: 0.92, core: 0, coreOpacity: 0 },
      { start: 0.17, end: 0.24, opacity: 0.28, inner: 0.66, outer: 0.98, core: 0, coreOpacity: 0 },
    ];
    return stages.map((stage) => {
      const rayMask =
        `clip(1-${dDiag}/${fmt(halfW)},0,1)*` +
        `clip((${rRadial}-${fmt(radius * stage.inner)})/1.2,0,1)*` +
        `clip((${fmt(radius * stage.outer)}-${rRadial})/1.5,0,1)`;
      const coreExpr =
        stage.core > 0 ? `+${fmt(stage.coreOpacity)}*clip(1-${rRadial}/${fmt(radius * stage.core)},0,1)` : "";
      return {
        start: stage.start,
        end: stage.end,
        shade: "r=255:g=244:b=214",
        alpha: `${fmt(230 * stage.opacity)}*min(1,${rayMask}${coreExpr})`,
      };
    });
  }

  const distance = `hypot(X-${radius},Y-${radius})`;
  const stages = [
    { start: 0, end: 0.04, opacity: 0.38, expansion: 0.86 },
    { start: 0.04, end: 0.11, opacity: 1, expansion: 1 },
    { start: 0.11, end: 0.17, opacity: 0.58, expansion: 1.14 },
    { start: 0.17, end: 0.24, opacity: 0.24, expansion: 1.24 },
  ];
  const shade = style === "focus" ? "r=0:g=0:b=0" : "r=244:g=248:b=250";
  const strength = style === "focus" ? 62 : style === "press" ? 168 : 155;
  return stages.map((stage) => {
    const ring = Math.min(radius - 2, radius * (style === "press" ? 0.53 : 0.72) * stage.expansion);
    const shape = style === "focus"
      ? `clip((${distance}-${fmt(radius * 0.29 * stage.expansion)})/${fmt(radius * 0.18)},0,1)*clip((${radius}-${distance})/${fmt(radius * 0.28)},0,1)`
      : `max(0,1-abs(${distance}-${fmt(ring)})/${style === "press" ? 1.1 : 1.6})`;
    return {
      start: stage.start,
      end: stage.end,
      shade,
      alpha: `${fmt(strength * stage.opacity)}*(${shape})`,
    };
  });
}

/** The rings, brackets, sparks, and feathered vignette use small precomputed sprites. The refraction uses a live, enlarged local crop. */
function buildStudioPulse(
  style: StudioStyle, active: Pulse[], size: number, width: number, height: number, fps: number,
  position: (axis: "x" | "y", window?: (pulse: Pulse) => [number, number] | undefined) => string,
): string[] {
  const result: string[] = [];
  const radius = size / 2;
  const distance = `hypot(X-${radius},Y-${radius})`;
  let stream = "click-base";
  if (style === "refract" && active.some(p => p.x >= 0 && p.y >= 0 && p.x + size <= width && p.y + size <= height)) {
    const bounded = (axis: "x" | "y") =>
      `clip(${position(axis)},0,${(axis === "x" ? width : height) - size})`;
    const alpha = `190*clip((${radius - 1}-${distance})/3,0,1)`;
    result.push(
      "[click-base]split=2[click-lens-base][click-lens-content]",
      `[click-lens-content]crop=${size}:${size}:x='${bounded("x")}':y='${bounded("y")}':exact=1,scale=${size + 4}:${size + 4}:flags=bilinear,crop=${size}:${size},format=yuv444p[click-lens-zoom]`,
      `nullsrc=s=${size}x${size}:r=${fps},trim=end_frame=1,format=gray,geq=lum='${alpha}'[click-lens-mask]`,
      "[click-lens-zoom][click-lens-mask]alphamerge[click-lens-pixels]",
      `[click-lens-base][click-lens-pixels]overlay=x='${position("x", p =>
        p.x >= 0 && p.y >= 0 && p.x + size <= width && p.y + size <= height
          ? [p.start + 0.02, Math.min(p.start + 0.15, p.end)] : undefined
      )}':y='${position("y")}':shortest=0[click-refracted]`,
    );
    stream = "click-refracted";
  }
  const stages = buildStageSprites(style, size);
  for (const [index, stage] of stages.entries()) {
    const sprite = `click-${style}-${index}`;
    const output = index === stages.length - 1 ? "click-source" : `${sprite}-mixed`;
    const x = position("x", p => [p.start + stage.start, Math.min(p.end, p.start + stage.end)]);
    result.push(
      `nullsrc=s=${size}x${size}:r=${fps},trim=end_frame=1,format=rgba,geq=${stage.shade}:a='${stage.alpha}'[${sprite}]`,
      `[${stream}][${sprite}]overlay=x='${x}':y='${position("y")}':eof_action=repeat:shortest=0[${output}]`,
    );
    stream = output;
  }
  return result;
}

/** One reusable transparent click sprite, positioned on the source before camera motion and masking. */
export function buildClickEffects(
  plan: CameraPlan,
  timeline: TimelineProjectV1,
  width: number,
  height: number,
  fps: number,
  style: ClickEffectStyle = "ring"
): string[] | undefined {
  const spec = isStudioStyle(style) ? undefined : buildSpriteSpec(style, width, height);
  const size = spec?.size ?? studioSize(style as StudioStyle, width, height);
  const pulses: Pulse[] = [];
  const ordered = plan.cursorTrack
    .filter(
      (sample) =>
        sample.click && Number.isFinite(sample.tMs) && Number.isFinite(sample.x) && Number.isFinite(sample.y)
    )
    .sort((a, b) => a.tMs - b.tMs);

  for (const click of ordered) {
    const clip = timeline.clips.find((c) => click.tMs >= c.sourceStartMs && click.tMs < c.sourceEndMs);
    if (!clip) continue;
    const endMs = Math.min(click.tMs + 240, clip.sourceEndMs);
    const x = Math.round(Math.max(0, Math.min(1, click.x)) * (width - 1) - size / 2);
    const y = Math.round(Math.max(0, Math.min(1, click.y)) * (height - 1) - size / 2);
    // Suppress the entire highlight if it can reveal the location of an interaction behind a mask.
    if (
      plan.masks.some(
        (mask) =>
          mask.startMs < endMs &&
          mask.endMs >= click.tMs &&
          x / width < mask.bbox.x + mask.bbox.w &&
          (x + size) / width > mask.bbox.x &&
          y / height < mask.bbox.y + mask.bbox.h &&
          (y + size) / height > mask.bbox.y
      )
    ) {
      continue;
    }
    const start = click.tMs / 1000;
    const last = pulses.at(-1);
    if (last && last.end > start) last.end = start;
    pulses.push({ start, end: endMs / 1000, x, y });
  }
  const active = pulses.filter((pulse) => pulse.end > pulse.start);
  if (!active.length) return undefined;

  // Use a balanced expression to bound evaluation work for long sessions. NAN hides the sprite.
  const position = (axis: "x" | "y", timeWindow?: (p: Pulse) => [number, number] | undefined): string => {
    const search = (lo: number, hi: number): string => {
      if (hi - lo === 1) {
        const p = active[lo];
        if (axis === "y" || (!timeWindow && isStudioStyle(style))) return String(p[axis]);
        const range = timeWindow ? timeWindow(p) : [p.start, p.end];
        if (!range || range[1] <= range[0]) return "NAN";
        return `if(gte(t,${range[0]})*lt(t,${range[1]}),${p.x},NAN)`;
      }
      const mid = (lo + hi) >> 1;
      return `if(lt(t,${active[mid].start}),${search(lo, mid)},${search(mid, hi)})`;
    };
    return search(0, active.length);
  };

  if (isStudioStyle(style)) return buildStudioPulse(style, active, size, width, height, fps, position);
  if (!spec) return undefined;
  const { padName, color, alphaExpr } = spec;
  return [
    `nullsrc=s=${size}x${size}:r=${fps},trim=end_frame=1,format=rgba,geq=${color}:a='${alphaExpr}'[${padName}]`,
    `[click-base][${padName}]overlay=x='${position("x")}':y='${position("y")}':eof_action=repeat:shortest=0[click-source]`,
  ];
}
