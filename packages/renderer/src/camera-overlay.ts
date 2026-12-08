import { execFile as execFileCallback } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import type { SessionManifest, TimelineProjectV1 } from "@agent-screen-studio/protocol";
import { RendererError } from "./errors.js";
import type { FFmpegRecipe } from "./index.js";

export type CameraOverlayPosition = "topLeft" | "topRight" | "bottomLeft" | "bottomRight";
export type CameraOverlayShape = "roundedRect" | "circle";

export interface CameraOverlayLayoutV1 {
  schemaVersion: 1;
  /** Camera width as a fraction of the output canvas width. */
  size: number;
  /** Corner radius as a fraction of the shorter camera dimension. */
  cornerRadius: number;
  position: CameraOverlayPosition;
  /** Omitted by older session sidecars; those continue to render as rounded rectangles. */
  shape?: CameraOverlayShape;
}

export interface CameraOverlayTrack {
  startOffsetMs: number;
}

export interface CameraOverlayFilters {
  filters: string[];
  output: string;
}

const POSITIONS = new Set<CameraOverlayPosition>(["topLeft", "topRight", "bottomLeft", "bottomRight"]);
const SHAPES = new Set<CameraOverlayShape>(["roundedRect", "circle"]);
const execFile = promisify(execFileCallback);

function finite(value: unknown, field: string, min: number, max: number): number {
  if (typeof value !== "number" || !Number.isFinite(value) || value < min || value > max) {
    throw new RendererError("INVALID_RENDER_INPUT", `${field} must be between ${min} and ${max}`, field);
  }
  return value;
}

function seconds(ms: number): string {
  return Number((ms / 1000).toFixed(6)).toString();
}

/**
 * Overlays a separately captured camera video after the screen canvas has been
 * framed and packaged. Each camera range follows its matching source clip through
 * trimming, reordering and speed changes. The overlay ends when camera media ends,
 * revealing the screen beneath it instead of freezing a last frame.
 *
 * Screen privacy masks do not cover this independent camera layer.
 */
export function compileCameraOverlayFilters(args: {
  timeline: TimelineProjectV1;
  track: CameraOverlayTrack;
  layout: CameraOverlayLayoutV1;
  canvasWidth: number;
  canvasHeight: number;
  fps: number;
  cameraInputIndex: number;
  cameraAspectRatio: number;
  cameraDurationMs: number;
  baseInput?: string;
}): CameraOverlayFilters {
  const { timeline, track, layout } = args;
  if (!timeline || timeline.schemaVersion !== 1 || !Array.isArray(timeline.clips)) {
    throw new RendererError("INVALID_RENDER_INPUT", "timeline must be a TimelineProjectV1", "timeline");
  }
  const offset = finite(track?.startOffsetMs, "cameraTrack.startOffsetMs", 0, Number.MAX_SAFE_INTEGER);
  if (layout?.schemaVersion !== 1) {
    throw new RendererError("INVALID_RENDER_INPUT", "camera layout schemaVersion must be 1", "layout.schemaVersion");
  }
  const size = finite(layout.size, "layout.size", 0.12, 0.5);
  const cornerRadius = finite(layout.cornerRadius, "layout.cornerRadius", 0, 0.5);
  if (!POSITIONS.has(layout.position)) {
    throw new RendererError("INVALID_RENDER_INPUT", "layout.position is invalid", "layout.position");
  }
  const shape = layout.shape ?? "roundedRect";
  if (!SHAPES.has(shape)) {
    throw new RendererError("INVALID_RENDER_INPUT", "layout.shape must be roundedRect or circle", "layout.shape");
  }
  const canvasWidth = finite(args.canvasWidth, "canvasWidth", 2, 16384);
  const canvasHeight = finite(args.canvasHeight, "canvasHeight", 2, 16384);
  const margin = Math.round(Math.min(canvasWidth, canvasHeight) * 0.025);
  // A wide display or a shallow region can be shorter than the requested diameter.
  const maxWidth = shape === "circle" ? canvasHeight - 2 * margin : canvasWidth;
  const width = Math.max(2, Math.floor(Math.min(canvasWidth * size, maxWidth) / 2) * 2);
  const aspectRatio = finite(args.cameraAspectRatio, "cameraAspectRatio", 0.1, 10);
  const cameraDuration = finite(args.cameraDurationMs, "cameraDurationMs", 1, Number.MAX_SAFE_INTEGER);
  const height = Math.max(2, Math.round(width / aspectRatio / 2) * 2);
  const overlayHeight = shape === "circle" ? width : height;
  const alphaRadius = shape === "circle" ? 0.5 : cornerRadius;
  const fps = finite(args.fps, "fps", 1, 240);
  if (!Number.isInteger(args.cameraInputIndex) || args.cameraInputIndex < 1 || args.cameraInputIndex > 31) {
    throw new RendererError("INVALID_RENDER_INPUT", "cameraInputIndex must be an integer >= 1", "cameraInputIndex");
  }
  if (timeline.clips.length === 0) return { filters: [], output: args.baseInput ?? "[out]" };

  const segments = timeline.clips.flatMap((clip, index) => {
    const sourceStart = finite(clip.sourceStartMs, `timeline.clips[${index}].sourceStartMs`, 0, timeline.sourceDurationMs);
    const sourceEnd = finite(clip.sourceEndMs, `timeline.clips[${index}].sourceEndMs`, sourceStart, timeline.sourceDurationMs);
    const speed = finite(clip.speed, `timeline.clips[${index}].speed`, 0.01, 100);
    const outputStart = finite(clip.outputStartMs, `timeline.clips[${index}].outputStartMs`, 0, timeline.outputDurationMs);
    const outputEnd = finite(clip.outputEndMs, `timeline.clips[${index}].outputEndMs`, outputStart, timeline.outputDurationMs);
    const activeStart = Math.max(sourceStart, offset);
    const activeEnd = Math.min(sourceEnd, offset + cameraDuration);
    if (activeEnd <= activeStart || outputEnd <= outputStart) return [];
    const startMs = outputStart + (activeStart - sourceStart) / speed;
    const endMs = Math.min(outputEnd, outputStart + (activeEnd - sourceStart) / speed);
    if (endMs <= startMs) return [];
    return [{ index, localStartMs: activeStart - offset, localEndMs: activeEnd - offset, startMs, endMs, speed }];
  });
  if (segments.length === 0) return { filters: [], output: args.baseInput ?? "[out]" };

  const inputs = segments.map(({ index }) => `[camera-source-${index}]`);
  const maskInputs = segments.map(({ index }) => `[camera-mask-${index}]`);
  const filters: string[] = [
    `[${args.cameraInputIndex}:v]split=${segments.length}${inputs.join("")}`,
    `color=c=white:s=${width}x${overlayHeight}:r=1:d=1,format=gray${alphaRadius > 0 ? `,geq=lum='${roundedAlpha(alphaRadius)}'` : ""},loop=loop=-1:size=1:start=0,fps=${Number(fps.toFixed(6))},setpts=PTS-STARTPTS[camera-mask]`,
    `[camera-mask]split=${segments.length}${maskInputs.join("")}`,
  ];
  const x = layout.position.endsWith("Left")
    ? String(margin)
    : `W-w-${margin}`;
  const y = layout.position.startsWith("top")
    ? String(margin)
    : `H-h-${margin}`;
  let base = args.baseInput ?? "[out]";

  for (const segment of segments) {
    const camera = `[camera-source-${segment.index}]`;
    const processed = `[camera-ready-${segment.index}]`;
    const output = `[camera-composite-${segment.index}]`;
    filters.push(
      `${camera}trim=start=${seconds(segment.localStartMs)}:end=${seconds(segment.localEndMs)},` +
      `setpts=(PTS-STARTPTS)/${Number(segment.speed.toFixed(8))}+${seconds(segment.startMs)}/TB,` +
      `fps=${Number(fps.toFixed(6))},${shape === "circle"
        ? `scale=${width}:${width}:force_original_aspect_ratio=increase,crop=${width}:${width}`
        : `scale=${width}:${height}`},setsar=1,format=rgb24[camera-rgb-${segment.index}];` +
      `[camera-rgb-${segment.index}][camera-mask-${segment.index}]alphamerge,` +
      `trim=start=${seconds(segment.startMs)}:end=${seconds(segment.endMs)}${processed}`,
    );
    filters.push(
      `${base}${processed}overlay=x=${x}:y=${y}:eof_action=pass:repeatlast=0:shortest=0:` +
      `enable='between(t,${seconds(segment.startMs)},${seconds(segment.endMs)})'${output}`,
    );
    base = output;
  }
  return { filters, output: base };
}

/** Expression for the reusable 1-frame rounded-rectangle alpha mask. */
function roundedAlpha(radiusRatio: number): string {
  const r = `(min(W,H)*${Number(radiusRatio.toFixed(6))})`;
  const corner =
    `(lt(X,${r})*lt(Y,${r})*gt(pow(X-${r},2)+pow(Y-${r},2),pow(${r},2)))+` +
    `(gt(X,W-${r})*lt(Y,${r})*gt(pow(X-(W-${r}),2)+pow(Y-${r},2),pow(${r},2)))+` +
    `(lt(X,${r})*gt(Y,H-${r})*gt(pow(X-${r},2)+pow(Y-(H-${r}),2),pow(${r},2)))+` +
    `(gt(X,W-${r})*gt(Y,H-${r})*gt(pow(X-(W-${r}),2)+pow(Y-(H-${r}),2),pow(${r},2)))`;
  return `if(${corner},0,255)`;
}

/**
 * Adds the optional camera file to an already-built renderer recipe. Session paths
 * are deliberately restricted to media/camera.mov and resolved through realpath
 * so a crafted manifest or symlink cannot export an arbitrary local file.
 */
export async function applyCameraOverlayToRecipe(
  recipe: FFmpegRecipe,
  timeline: TimelineProjectV1,
  sessionDir: string,
  manifest: SessionManifest,
  ffprobeBin: string,
): Promise<FFmpegRecipe> {
  if (!manifest.cameraTrack) return recipe;
  const track = manifest.cameraTrack;
  finite(track.startOffsetMs, "manifest.cameraTrack.startOffsetMs", 0, Number.MAX_SAFE_INTEGER);
  if (track.mediaPath !== "media/camera.mov") {
    throw new RendererError("INVALID_RENDER_INPUT", "cameraTrack.mediaPath must be media/camera.mov", "manifest.cameraTrack.mediaPath");
  }
  // A legacy static screen recording can end before the first webcam frame.
  // Preserve the original screen/audio edit; there are no camera pixels to mix.
  if (track.startOffsetMs >= manifest.durationMs) return recipe;
  let sessionReal: string;
  let cameraReal: string;
  try {
    sessionReal = fs.realpathSync(sessionDir);
    cameraReal = fs.realpathSync(path.join(sessionReal, "media", "camera.mov"));
    const stat = fs.statSync(cameraReal);
    if (!stat.isFile() || !cameraReal.startsWith(sessionReal + path.sep)) throw new Error("camera media is not a regular file inside the session");
  } catch (error) {
    throw new RendererError("INVALID_RENDER_INPUT", `camera movie is unavailable or outside the session: ${error instanceof Error ? error.message : String(error)}`, "manifest.cameraTrack.mediaPath");
  }

  let probe: { streams?: Array<{ codec_type?: string; width?: number; height?: number; duration?: string }>; format?: { duration?: string } };
  try {
    const { stdout } = await execFile(ffprobeBin, [
      "-v", "error", "-select_streams", "v:0", "-show_entries",
      "stream=codec_type,width,height,duration:format=duration", "-of", "json", cameraReal,
    ], { timeout: 15_000, maxBuffer: 64 * 1024 });
    probe = JSON.parse(stdout) as typeof probe;
  } catch (error) {
    throw new RendererError("INVALID_RENDER_INPUT", `ffprobe could not validate camera media: ${error instanceof Error ? error.message : String(error)}`, "manifest.cameraTrack.mediaPath");
  }
  const video = probe.streams?.[0];
  const cameraDuration = Number(video?.duration ?? probe.format?.duration);
  if (video?.codec_type !== "video" || !(Number(video.width) > 0) || !(Number(video.height) > 0) ||
      !(cameraDuration > 0) || !Number.isFinite(cameraDuration)) {
    throw new RendererError("INVALID_RENDER_INPUT", "camera movie has no valid video stream, dimensions, or duration", "manifest.cameraTrack.mediaPath");
  }

  let layout: CameraOverlayLayoutV1 = {
    schemaVersion: 1, size: 0.25, cornerRadius: 0.15, position: "bottomRight",
  };
  const layoutPath = path.join(sessionReal, "camera-layout.json");
  if (fs.existsSync(layoutPath)) {
    try {
      const layoutReal = fs.realpathSync(layoutPath);
      if (!layoutReal.startsWith(sessionReal + path.sep)) throw new Error("camera layout is outside the session");
      if (!fs.statSync(layoutReal).isFile()) throw new Error("camera layout is not a regular file");
      layout = JSON.parse(fs.readFileSync(layoutReal, "utf8")) as CameraOverlayLayoutV1;
    } catch (error) {
      throw new RendererError("INVALID_RENDER_INPUT", `camera-layout.json is invalid: ${error instanceof Error ? error.message : String(error)}`, "camera-layout.json");
    }
  }
  const filters = compileCameraOverlayFilters({
    timeline, track, layout, canvasWidth: recipe.width, canvasHeight: recipe.height,
    fps: recipe.fps, cameraInputIndex: 1, cameraAspectRatio: Number(video.width) / Number(video.height),
    cameraDurationMs: cameraDuration * 1000,
  });
  if (filters.filters.length === 0) return recipe;

  const args = [...recipe.args];
  const primaryInput = args.findIndex((value) => value === "-i");
  const filterIndex = args.findIndex((value) => value === "-filter_complex" || value === "-vf");
  if (primaryInput < 0 || args[primaryInput + 1] !== recipe.inputPath || filterIndex < 0 || filterIndex + 1 >= args.length) {
    throw new RendererError("INVALID_RENDER_INPUT", "FFmpeg recipe does not have the expected single-video input and filter graph");
  }
  args.splice(primaryInput + 2, 0, "-i", cameraReal);

  const currentFilterIndex = args.findIndex((value) => value === "-filter_complex" || value === "-vf");
  let graph = args[currentFilterIndex + 1];
  if (args[currentFilterIndex] === "-vf") {
    graph = `[0:v]${graph}[out]`;
    args.splice(currentFilterIndex, 2, "-filter_complex", graph);
  }
  graph = [graph, ...filters.filters].join(";");
  const finalFilterIndex = args.findIndex((value) => value === "-filter_complex");
  args[finalFilterIndex + 1] = graph;

  let hasCameraMap = false;
  for (let i = 0; i < args.length - 1; i++) {
    if (args[i] !== "-map") continue;
    if (args[i + 1] === "[out]") {
      args[i + 1] = filters.output;
      hasCameraMap = true;
    }
  }
  if (!hasCameraMap) {
    const codecIndex = args.findIndex((value) => value === "-c:v");
    args.splice(codecIndex < 0 ? args.length - 1 : codecIndex, 0, "-map", filters.output);
  }
  return { ...recipe, filterGraph: graph, args };
}
