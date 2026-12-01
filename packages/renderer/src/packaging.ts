import type { RectBox, RenderConfig, WallpaperGradientConfig } from "@agent-screen-studio/protocol";
import { RendererError } from "./errors.js";

const GRADIENTS = {
  midnight: { type: "gradient", from: "#111827", to: "#312e81", angleDeg: 135 },
  aurora: { type: "gradient", from: "#0f172a", to: "#2dd4bf", angleDeg: 150 },
  sunset: { type: "gradient", from: "#521c58", to: "#ff9166", angleDeg: 125 },
  ocean: { type: "gradient", from: "#0b2447", to: "#19a7ce", angleDeg: 145 },
  graphite: { type: "gradient", from: "#111318", to: "#4b5563", angleDeg: 135 },
  dawn: { type: "gradient", from: "#6d5a9e", to: "#ffd5a6", angleDeg: 120 },
} satisfies Record<string, WallpaperGradientConfig>;

export function resolveWallpaper(value: RenderConfig["wallpaper"]): WallpaperGradientConfig | undefined {
  if (value === undefined || value === "none") return undefined;
  if (typeof value === "string" && Object.hasOwn(GRADIENTS, value)) {
    return GRADIENTS[value as keyof typeof GRADIENTS];
  }
  const hex = (v: unknown): v is string => typeof v === "string" && /^#[a-f0-9]{6}$/i.test(v);
  if (value && typeof value === "object" && value.type === "gradient" && hex(value.from) &&
      hex(value.to) && (value.angleDeg === undefined || Number.isFinite(value.angleDeg))) {
    return value;
  }
  throw new RendererError("INVALID_RENDER_INPUT",
    "wallpaper must be a preset or a gradient with #RRGGBB colors and a finite angle", "config.wallpaper");
}

function distanceToCorner(centerX: string, centerY: string, halfW: string, halfH: string, radius: number): string {
  return `hypot(max(abs(X-(${centerX}))-(${halfW}-${radius}),0),max(abs(Y-(${centerY}))-(${halfH}-${radius}),0))`;
}

/** Draw a fixed canvas once, then reuse it for each output frame. */
export function buildPackagingFilters(
  input: string,
  config: RenderConfig,
  videoRect: RectBox,
  fps: number,
  gradient: WallpaperGradientConfig | undefined
): string[] {
  const { x, y, w, h } = videoRect;
  const radius = Math.min(config.cornerRadiusPx, w / 2, h / 2);
  const filters: string[] = [];
  let foreground = input;
  if (radius > 0) {
    // Compute a single corner-alpha frame once; alphamerge holds it across every frame via repeatlast.
    const distance = distanceToCorner("(W-1)/2", "(H-1)/2", "W/2", "H/2", radius);
    filters.push(
      `color=c=black:s=${w}x${h}:r=${fps},trim=end_frame=1,format=gray,` +
      `geq=lum='255*clip(${radius}+0.5-${distance},0,1)'[cornermask]`
    );
    filters.push(`${input}format=rgba[cornerfg]`);
    filters.push(`[cornerfg][cornermask]alphamerge[rounded]`);
    foreground = "[rounded]";
  }

  let amount = "0";
  if (gradient) {
    const angle = ((gradient.angleDeg ?? 135) % 360) * Math.PI / 180;
    const dx = Math.cos(angle);
    const dy = Math.sin(angle);
    const span = Math.abs(dx) * (config.width - 1) + Math.abs(dy) * (config.height - 1);
    amount = `clip(0.5+((X-(W-1)/2)*(${dx})+(Y-(H-1)/2)*(${dy}))/${span},0,1)`;
  }
  let light = "1";
  if (radius > 0) {
    const distance = distanceToCorner(String(x + (w - 1) / 2), String(y + (h - 1) / 2 + 4),
      String(w / 2), String(h / 2), radius);
    light = `(1-0.32*exp(-pow(max(${distance}-${radius},0)/8,2)/2))`;
  }
  const channels = ["r", "g", "b"].map((channel, i) => {
    let value = `${channel}(X,Y)`;
    if (gradient) {
      const from = Number.parseInt(gradient.from.slice(1 + 2 * i, 3 + 2 * i), 16);
      const to = Number.parseInt(gradient.to.slice(1 + 2 * i, 3 + 2 * i), 16);
      value = `(${from}+(${to - from})*${amount})`;
    }
    return `${channel}='${value}*${light}'`;
  });
  filters.push(
    `color=c=${gradient ? "black" : config.background}:s=${config.width}x${config.height}:r=${fps},` +
    `trim=end_frame=1,format=gbrp,geq=${channels.join(":")},loop=loop=-1:size=1:start=0,setpts=N[wall]`
  );
  filters.push(`[wall]${foreground}overlay=x=${x}:y=${y}:shortest=1:format=rgb,format=yuv420p[out]`);
  return filters;
}
