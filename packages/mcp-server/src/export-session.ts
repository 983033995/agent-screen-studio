#!/usr/bin/env node
import { execFile, spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";
import { applyCameraOverlayToRecipe } from "@agent-screen-studio/renderer";
import { CAMERA_STYLE_PRESETS, compileTimeline, planCamera, parsePrivacyTrack, PlannerError, type PlannerOptions } from "@agent-screen-studio/planner";
import type {
  AutoEditOptions,
  CameraPlan,
  CameraStylePreset,
  ClickEffectStyle,
  ClipLook,
  FocusEvent,
  MaskRegion,
  RenderConfig,
  RecordingAudioSource,
  SessionManifest,
  TimelineProjectV1,
  WallpaperPreset,
} from "@agent-screen-studio/protocol";
import {
  CLICK_EFFECT_STYLES,
  RendererError,
  buildFFmpegRecipe,
  buildHyperFramesScene,
  buildTimelineProject,
  type ExtendedSessionManifest,
} from "@agent-screen-studio/renderer";

export const TIMELINE_PROJECT_FILE = "timeline-project.json";

export function compileExportTimeline(
  manifest: SessionManifest,
  plan: CameraPlan,
  events: FocusEvent[],
  editOptions?: AutoEditOptions
): TimelineProjectV1 {
  return buildTimelineProject({ manifest, plan, timeline: compileTimeline(manifest, plan, events, editOptions) });
}

export function applyEditorCameraPlanOverride(plan: CameraPlan, savedPlan: unknown): CameraPlan {
  if (!savedPlan || typeof savedPlan !== "object") return plan;
  const saved = savedPlan as Partial<CameraPlan>;
  if (saved.editorCameraPlanOverride !== true) return plan;
  if (saved.schemaVersion !== 1 || saved.sessionId !== plan.sessionId || saved.durationMs !== plan.durationMs || !Array.isArray(saved.zoomSegments)) {
    throw new ExportSessionError("INVALID_CAMERA_PLAN", "Edited camera plan does not match this session or its duration", "camera_plan.json");
  }
  return { ...plan, zoomSegments: saved.zoomSegments, editorCameraPlanOverride: true };
}

export function restoreEditedCamera(sessionDir: string, plan: CameraPlan): CameraPlan {
  const saved = path.join(sessionDir, "camera_plan.json");
  if (!fs.existsSync(saved)) return plan;
  return applyEditorCameraPlanOverride(plan, JSON.parse(fs.readFileSync(saved, "utf8")));
}

export interface ExportSessionOptions {
  sessionDir: string;
  encode?: boolean;
  outputFileName?: string;
  ffmpegBin?: string;
  ffprobeBin?: string;
  fastEncode?: boolean;
  encodeTimeoutMs?: number;
  renderConfig?: Partial<RenderConfig>;
  plannerOptions?: PlannerOptions;
  editOptions?: AutoEditOptions;
  mutedAudioSources?: readonly RecordingAudioSource[];
}

export interface ExportSessionResult {
  ok: true;
  sessionId: string;
  sessionDir: string;
  manifestPath: string;
  eventsPath: string;
  cameraPlanPath: string;
  timelineProjectPath: string;
  ffmpegRecipePath: string;
  hyperframesScenePath: string;
  encodedVideoPath: string | null;
  encoder: "libx264" | "h264_videotoolbox" | null;
  planningMs: number;
  encodingMs: number | null;
  durationMs: number;
  sourceDurationMs: number;
  editedDurationMs: number;
  eventCount: number;
  zoomSegmentCount: number;
  maskCount: number;
}

/** Structured error thrown by standalone session export logic. */
export class ExportSessionError extends Error {
  readonly code: string;
  readonly field?: string;

  constructor(code: string, message: string, field?: string) {
    super(message);
    this.name = "ExportSessionError";
    this.code = code;
    this.field = field;
  }
}

export const PRIVACY_TRACK_FILE = "privacy-track.json";

export function readPrivacyTrack(dir: string, manifest: SessionManifest, events: FocusEvent[]): MaskRegion[] | undefined {
  let raw: string;
  try { raw = fs.readFileSync(path.join(dir, PRIVACY_TRACK_FILE), "utf8"); }
  catch (err) {
    if ((err as NodeJS.ErrnoException).code === "ENOENT" && !fs.lstatSync(path.join(dir, PRIVACY_TRACK_FILE), { throwIfNoEntry: false })) return undefined;
    throw err;
  }
  return parsePrivacyTrack(raw, manifest, events);
}
/** drawbox uses source pixels: reject an unverified mapping before any output is replaced. */
export async function verifyMaskMedia(ffprobe: string, mediaPath: string, manifest: SessionManifest, masks: MaskRegion[]) {
  if (!masks.length) return;
  const first = masks[0];
  try {
    const { stdout } = await promisify(execFile)(ffprobe, ["-v", "error", "-select_streams", "v",
      "-show_entries", "stream=width,height,start_time,duration,sample_aspect_ratio:stream_side_data", "-of", "json", mediaPath],
      { timeout: 15_000, maxBuffer: 65536 });
    const videos = JSON.parse(stdout).streams;
    const video = videos?.[0];
    if (videos?.length !== 1 || video?.width !== manifest.sourceWidth || video.height !== manifest.sourceHeight ||
        Number(video.start_time) !== 0 || !(Number(video.duration) > 0 && Number(video.duration) * 1000 <= manifest.durationMs + 0.001) || (video.sample_aspect_ratio && !["1:1","N/A"].includes(video.sample_aspect_ratio)) ||
        video.side_data_list?.some((entry: { side_data_type?: string }) => entry.side_data_type === "Display Matrix")) {
      throw new Error("视频轨数、尺寸、方向、像素比例、起点或时长与录制信息不符");
    }
  } catch (error) {
    throw new PlannerError("UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE",
      `遮罩 ${first.id}（${first.startMs}–${first.endMs} ms）：${error instanceof Error ? error.message : String(error)}`);
  }
}

const RESERVED_FILES = new Set([
  "camera-layout.json",
  "media/camera.mov",
  "manifest.json",
  "events.jsonl",
  PRIVACY_TRACK_FILE,
  "camera_plan.json",
  "edit-draft.json",
  TIMELINE_PROJECT_FILE,
  "ffmpeg-recipe.json",
  "hyperframes-scene.json",
]);

function resolveInsideSessionDir(
  sessionDir: string,
  targetPath: string,
  field: string
): string {
  if (!targetPath || /[\0\r\n]/.test(targetPath)) {
    throw new ExportSessionError(
      "INVALID_PATH",
      `${field} is empty or contains illegal characters`,
      field
    );
  }
  const base = path.resolve(sessionDir);
  const resolved = path.isAbsolute(targetPath)
    ? path.resolve(targetPath)
    : path.resolve(base, targetPath);
  if (resolved !== base && !resolved.startsWith(base + path.sep)) {
    throw new ExportSessionError(
      "PATH_TRAVERSAL",
      `${field} resolves outside session directory`,
      field
    );
  }
  return resolved;
}

function writeFileAtomic(targetPath: string, content: string): void {
  const dir = path.dirname(targetPath);
  const base = path.basename(targetPath);
  const tmpPath = path.join(
    dir,
    `.${base}.tmp.${process.pid}.${crypto.randomBytes(4).toString("hex")}`
  );
  let fd: number | undefined;
  try {
    fd = fs.openSync(tmpPath, "w", 0o644);
    fs.writeFileSync(fd, content, "utf8");
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tmpPath, targetPath);
  } catch (err) {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
        // Ignore close failure
      }
    }
    try {
      fs.rmSync(tmpPath, { force: true });
    } catch {
      // Ignore cleanup failure
    }
    throw err;
  }
}

function readEventsJsonl(eventsPath: string): FocusEvent[] {
  if (!fs.existsSync(eventsPath)) {
    throw new ExportSessionError("INVALID_SESSION_EVENTS", "找不到录制事件文件，无法验证脱敏轨");
  }
  const raw = fs.readFileSync(eventsPath, "utf8");
  const lines = raw.split(/\r?\n/);
  const events: FocusEvent[] = [];
  for (let i = 0; i < lines.length; i++) {
    const trimmed = lines[i].trim();
    if (!trimmed) continue;
    try {
      events.push(JSON.parse(trimmed) as FocusEvent);
    } catch (err) {
      throw new ExportSessionError(
        "INVALID_SESSION_EVENTS",
        `Corrupted events.jsonl at line ${i + 1}: ${err instanceof Error ? err.message : String(err)}`
      );
    }
  }
  return events;
}

function validateOutputTarget(
  sessionDir: string,
  outputFileName: string,
  relMediaPath: string,
  relEventsPath: string
): string {
  const normalizedName = outputFileName.trim();
  if (!normalizedName || /[\0\r\n]/.test(normalizedName)) {
    throw new ExportSessionError(
      "INVALID_OUTPUT_PATH",
      "outputFileName must be a non-empty relative path inside the session directory",
      "outputFileName"
    );
  }
  if (path.isAbsolute(normalizedName)) {
    throw new ExportSessionError(
      "INVALID_OUTPUT_PATH",
      "outputFileName must be relative to the session directory",
      "outputFileName"
    );
  }
  const absTarget = resolveInsideSessionDir(sessionDir, normalizedName, "outputFileName");
  const relTarget = path.relative(sessionDir, absTarget);
  if (!relTarget || relTarget === "." || relTarget.startsWith("..")) {
    throw new ExportSessionError(
      "INVALID_OUTPUT_PATH",
      "outputFileName must point inside the session directory",
      "outputFileName"
    );
  }

  const baseName = path.basename(relTarget);
  if (baseName.startsWith(".") || baseName.endsWith(".tmp")) {
    throw new ExportSessionError(
      "INVALID_OUTPUT_PATH",
      `outputFileName "${relTarget}" cannot use hidden or temporary names`,
      "outputFileName"
    );
  }
  if (
    RESERVED_FILES.has(relTarget.toLowerCase()) ||
    relTarget.toLowerCase() === relMediaPath.toLowerCase() ||
    relTarget.toLowerCase() === relEventsPath.toLowerCase()
  ) {
    throw new ExportSessionError(
      "INVALID_OUTPUT_PATH",
      `outputFileName "${relTarget}" conflicts with protected session source or metadata files`,
      "outputFileName"
    );
  }

  return absTarget;
}

/** Move long filter graphs out of the OS-limited argument list for both export entry points. */
export function writeLongFFmpegFilterScript(
  args: string[], sessionDir: string, temporaryOutputName: string
): string | undefined {
  const index = args.findIndex((arg) => arg === "-filter_complex" || arg === "-vf");
  if (index < 0 || Buffer.byteLength(args[index + 1]) < 48 * 1024) return undefined;
  const name = `${temporaryOutputName}.filters`;
  const graphPath = path.join(sessionDir, name);
  const scriptFlag = args[index] === "-vf" ? "-filter_script:v" : "-filter_complex_script";
  fs.writeFileSync(graphPath, args[index + 1], { flag: "wx", mode: 0o600 });
  args.splice(index, 2, scriptFlag, name);
  return graphPath;
}

async function runFFmpegToTarget(
  ffmpegBin: string,
  sessionDir: string,
  recipeArgs: string[],
  finalOutputPath: string,
  timeoutMs: number
): Promise<void> {
  const tmpName = `.export-${process.pid}-${crypto.randomBytes(4).toString("hex")}.mp4`;
  const tmpAbsPath = path.join(sessionDir, tmpName);
  const encodeArgs = [...recipeArgs.slice(0, -1), "-f", "mp4", tmpName];
  let graphPath: string | undefined;

  try {
    graphPath = writeLongFFmpegFilterScript(encodeArgs, sessionDir, tmpName);
    await new Promise<void>((resolve, reject) => {
      let child;
      try {
        child = spawn(ffmpegBin, encodeArgs, {
          cwd: sessionDir,
          stdio: ["ignore", "pipe", "pipe"],
        });
      } catch (err) {
        reject(
          new ExportSessionError(
            "FFMPEG_FAILED",
            `Failed to spawn ffmpeg: ${err instanceof Error ? err.message : String(err)}`
          )
        );
        return;
      }

      const errChunks: Buffer[] = [];
      let settled = false;
      const timer = setTimeout(() => {
        if (settled) return;
        settled = true;
        try {
          child.kill("SIGKILL");
        } catch {
          // Ignore kill failure
        }
        reject(
          new ExportSessionError(
            "FFMPEG_TIMEOUT",
            `FFmpeg encode timed out after ${timeoutMs}ms`
          )
        );
      }, timeoutMs);

      child.stdout.resume();
      child.stderr.on("data", (chunk: Buffer) => errChunks.push(chunk));
      child.on("error", (err) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        reject(new ExportSessionError("FFMPEG_FAILED", `FFmpeg error: ${err.message}`));
      });
      child.on("close", (code) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (code !== 0) {
          const stderrText = Buffer.concat(errChunks).toString("utf8").trim();
          reject(
            new ExportSessionError(
              "FFMPEG_FAILED",
              `FFmpeg exited with code ${String(code)}${stderrText ? `: ${stderrText.slice(-300)}` : ""}`
            )
          );
          return;
        }
        resolve();
      });
    });

    if (!fs.existsSync(tmpAbsPath) || fs.statSync(tmpAbsPath).size <= 0) {
      throw new ExportSessionError(
        "FFMPEG_FAILED",
        "FFmpeg completed without producing a non-empty MP4 output"
      );
    }

    fs.mkdirSync(path.dirname(finalOutputPath), { recursive: true });
    fs.renameSync(tmpAbsPath, finalOutputPath);
  } catch (err) {
    try {
      fs.rmSync(tmpAbsPath, { force: true });
    } catch {
      // Ignore cleanup failure
    }
    throw err;
  } finally {
    if (graphPath) fs.rmSync(graphPath, { force: true });
  }
}

function canUseHardwareEncoder(ffmpeg: string, width: number, height: number, fps: number): Promise<boolean> {
  if (process.platform !== "darwin") return Promise.resolve(false);
  return new Promise((resolve) => {
    execFile(ffmpeg, ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
      `color=s=${width}x${height}:r=${fps}`, "-frames:v", "1", "-c:v", "h264_videotoolbox",
      "-allow_sw", "0", "-q:v", "65", "-f", "null", "-"], { timeout: 5000 }, (error) => resolve(!error));
  });
}

function probeAudioTrackCount(ffprobe: string, mediaPath: string): Promise<number> {
  return new Promise((resolve, reject) => {
    execFile(ffprobe, ["-v", "error", "-select_streams", "a", "-show_entries", "stream=codec_type", "-of", "json", mediaPath],
      { timeout: 15_000, maxBuffer: 64 * 1024 }, (error, stdout, stderr) => {
        if (error) {
          reject(new ExportSessionError("FFPROBE_FAILED", `Failed to inspect source audio with ffprobe (${ffprobe}). Set FFPROBE_BIN to a matching ffprobe executable if needed. ${stderr.trim() || error.message}`));
          return;
        }
        try {
          const result = JSON.parse(stdout) as { streams?: Array<{ codec_type?: string }> };
          resolve(result.streams?.filter((stream) => stream.codec_type === "audio").length ?? 0);
        } catch (err) {
          reject(new ExportSessionError("FFPROBE_FAILED", `ffprobe returned invalid stream metadata: ${err instanceof Error ? err.message : String(err)}`));
        }
      });
  });
}

export async function selectExportAudioTracks(
  ffprobe: string, mediaPath: string, manifest: SessionManifest,
  mutedSources: readonly RecordingAudioSource[] = [],
): Promise<number[]> {
  const count = await probeAudioTrackCount(ffprobe, mediaPath);
  if (manifest.audioTracks === undefined) {
    if (mutedSources.length) {
      throw new ExportSessionError("AUDIO_TRACKS_UNKNOWN", "This recording has no named audio tracks to mute");
    }
    return count ? [0] : [];
  }
  const tracks = manifest.audioTracks;
  if (!Array.isArray(tracks) || tracks.length !== count ||
      tracks.some((track, index) => !track || track.index !== index ||
        !["system", "microphone"].includes(track.source)) ||
      new Set(tracks.map((track) => track.source)).size !== count) {
    throw new ExportSessionError("INVALID_MANIFEST", "Audio track descriptors do not match the source movie", "audioTracks");
  }
  return tracks.filter((track) => !mutedSources.includes(track.source)).map((track) => track.index);
}

export function resolveFFprobeBin(ffmpegBin: string, explicit?: string): string {
  if (explicit) return explicit;
  if (process.env.FFPROBE_BIN) return process.env.FFPROBE_BIN;
  if (ffmpegBin.includes(path.sep)) {
    const sibling = path.join(path.dirname(ffmpegBin), process.platform === "win32" ? "ffprobe.exe" : "ffprobe");
    if (fs.existsSync(sibling)) return sibling;
  }
  return "ffprobe";
}

function hardwareArgs(args: string[]): string[] {
  const encoder = args.indexOf("-c:v");
  return [...args.slice(0, encoder), "-c:v", "h264_videotoolbox", "-allow_sw", "0", "-q:v", "65",
    ...args.slice(encoder + 6)];
}

/** Plans camera motion and exports recipe/scene/MP4 outputs for a recorded session directory. */
export async function exportSessionDirectory(
  options: ExportSessionOptions
): Promise<ExportSessionResult> {
  const sessionDir = path.resolve(options.sessionDir);
  if (!fs.existsSync(sessionDir) || !fs.statSync(sessionDir).isDirectory()) {
    throw new ExportSessionError(
      "SESSION_NOT_FOUND",
      `Session directory does not exist: ${sessionDir}`,
      "sessionDir"
    );
  }

  const manifestPath = path.join(sessionDir, "manifest.json");
  if (!fs.existsSync(manifestPath)) {
    throw new ExportSessionError(
      "MANIFEST_MISSING",
      `manifest.json not found in ${sessionDir}`,
      "manifestPath"
    );
  }

  let manifest: ExtendedSessionManifest;
  try {
    manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8")) as ExtendedSessionManifest;
  } catch (err) {
    throw new ExportSessionError(
      "INVALID_MANIFEST",
      `Failed to parse manifest.json: ${err instanceof Error ? err.message : String(err)}`
    );
  }

  const eventsPath = resolveInsideSessionDir(
    sessionDir,
    manifest.eventsPath || "events.jsonl",
    "manifest.eventsPath"
  );
  const mediaAbsPath = resolveInsideSessionDir(
    sessionDir,
    manifest.mediaPath || "media/screen.mov",
    "manifest.mediaPath"
  );

  const relEventsPath = path.relative(sessionDir, eventsPath);
  const relInputPath = path.relative(sessionDir, mediaAbsPath);
  if ([relEventsPath, relInputPath].some((p) => p.toLowerCase() === TIMELINE_PROJECT_FILE)) {
    throw new ExportSessionError("INVALID_MANIFEST", "Session source conflicts with the timeline project artifact");
  }
  const outputFileName = options.outputFileName ?? "screen-edited.mp4";
  const finalOutputAbsPath = validateOutputTarget(
    sessionDir,
    outputFileName,
    relInputPath,
    relEventsPath
  );
  const relOutputPath = path.relative(sessionDir, finalOutputAbsPath);

  const events = readEventsJsonl(eventsPath);
  const planningStarted = performance.now();
  const shouldEncode = options.encode !== false;
  const ffmpegBin = options.ffmpegBin ?? process.env.FFMPEG_BIN ?? "ffmpeg";
  const ffprobeBin = resolveFFprobeBin(ffmpegBin, options.ffprobeBin);
  const audioTrackIndices = (shouldEncode || manifest.audioTracks?.length) && fs.existsSync(mediaAbsPath)
    ? await selectExportAudioTracks(ffprobeBin, mediaAbsPath, manifest, options.mutedAudioSources)
    : [];

  let plan;
  let timeline;
  let recipe;
  let scene;
  try {
    plan = planCamera(manifest, events, options.plannerOptions, readPrivacyTrack(sessionDir, manifest, events));
    plan = restoreEditedCamera(sessionDir, plan);
    if (shouldEncode) await verifyMaskMedia(ffprobeBin, mediaAbsPath, manifest, plan.masks);
    timeline = compileExportTimeline(manifest, plan, events, options.editOptions);
    const renderInput = { manifest, plan, timeline, config: options.renderConfig, inputPath: relInputPath, audioTrackIndices };
    recipe = await applyCameraOverlayToRecipe(buildFFmpegRecipe({ ...renderInput, outputPath: relOutputPath }),
      timeline, sessionDir, manifest, ffprobeBin);
    scene = buildHyperFramesScene(renderInput);
  } catch (err) {
    if (err instanceof RendererError) {
      throw new ExportSessionError(err.code, err.message, err.field);
    }
    if (err instanceof PlannerError) throw new ExportSessionError(err.code, err.message);
    throw err;
  }
  const planningMs = Math.round(performance.now() - planningStarted);

  const cameraPlanPath = path.join(sessionDir, "camera_plan.json");
  writeFileAtomic(cameraPlanPath, JSON.stringify(plan, null, 2) + "\n");

  const timelineProjectPath = path.join(sessionDir, TIMELINE_PROJECT_FILE);
  writeFileAtomic(timelineProjectPath, JSON.stringify(timeline, null, 2) + "\n");

  const ffmpegRecipePath = path.join(sessionDir, "ffmpeg-recipe.json");
  writeFileAtomic(ffmpegRecipePath, JSON.stringify(recipe, null, 2) + "\n");

  const hyperframesScenePath = path.join(sessionDir, "hyperframes-scene.json");
  writeFileAtomic(hyperframesScenePath, JSON.stringify(scene, null, 2) + "\n");

  let encodedVideoPath: string | null = null;
  let encoder: ExportSessionResult["encoder"] = null;
  let encodingMs: number | null = null;

  if (shouldEncode) {
    if (!fs.existsSync(mediaAbsPath)) {
      throw new ExportSessionError(
        "SOURCE_MEDIA_MISSING",
        `Source recording file not found: ${mediaAbsPath}`,
        "manifest.mediaPath"
      );
    }
    const timeoutMs = options.encodeTimeoutMs ?? 300_000;
    const encodingStarted = performance.now();
    if (options.fastEncode && await canUseHardwareEncoder(ffmpegBin, recipe.width, recipe.height, recipe.fps)) {
      const fastArgs = hardwareArgs(recipe.args);
      try {
        await runFFmpegToTarget(ffmpegBin, sessionDir, fastArgs, finalOutputAbsPath, timeoutMs);
        encoder = "h264_videotoolbox";
        writeFileAtomic(ffmpegRecipePath, JSON.stringify({ ...recipe, args: fastArgs }, null, 2) + "\n");
      } catch (err) {
        // Retry encoder failures, but keep input, filter, I/O and timeout errors visible.
        if (!(err instanceof ExportSessionError) || err.code !== "FFMPEG_FAILED" ||
            !/videotoolbox|VTCompressionSession/i.test(err.message)) throw err;
      }
    }
    if (!encoder) {
      await runFFmpegToTarget(ffmpegBin, sessionDir, recipe.args, finalOutputAbsPath, timeoutMs);
      encoder = "libx264";
    }
    encodingMs = Math.round(performance.now() - encodingStarted);
    encodedVideoPath = finalOutputAbsPath;
  }

  return {
    ok: true,
    sessionId: manifest.sessionId,
    sessionDir,
    manifestPath,
    eventsPath,
    cameraPlanPath,
    timelineProjectPath,
    ffmpegRecipePath,
    hyperframesScenePath,
    encodedVideoPath,
    encoder,
    planningMs,
    encodingMs,
    durationMs: manifest.durationMs,
    sourceDurationMs: timeline.sourceDurationMs,
    editedDurationMs: timeline.outputDurationMs,
    eventCount: events.length,
    zoomSegmentCount: plan.zoomSegments.length,
    maskCount: plan.masks.length,
  };
}

function printUsage(): void {
  const usage = [
    "agent-screen-studio-export — plan camera motion and render session MP4",
    "",
    "Usage:",
    "  export-session --session-dir <dir> [options]",
    "",
    "Options:",
    "  --session-dir <dir>     Path to recorded session directory (required)",
    "  --encode <true|false>   Whether to run ffmpeg MP4 export (default: true)",
    "  --output-name <file>    Output MP4 path relative to session dir (default: screen-edited.mp4)",
    "  --width <int>           Canvas output width",
    "  --height <int>          Canvas output height",
    "  --fps <int>             Output frames per second",
    "  --padding-ratio <num>   Background padding ratio (0..0.45)",
    "  --background <color>    Canvas background color (e.g. #111318)",
    "  --fast-export           Prefer Apple hardware H.264; fall back to libx264",
    `  --camera-style <name>   ${CAMERA_STYLE_PRESETS.join(", ")} (default: cinematic)`,
    "  --wallpaper <name>      none, midnight, aurora, sunset, ocean, graphite, or dawn (default: none)",
    "  --corner-radius <num>   Video corner radius in pixels",
    "  --motion-blur <num>     Temporal blend strength (0..1; unavailable with masks)",
    "  --click-effects         Show recorded click highlights in the MP4",
    `  --click-effect <style>  ${CLICK_EFFECT_STYLES.join(", ")} (default: ring)`,
    "  --keep-range <ms:ms>    Append start:end[:speed:look] in playback order",
    "  --auto-trim-idle        Trim idle edges without changing the source",
    "  --mute-audio <source>   Omit system or microphone audio (repeatable)",
    "  --idle-speedup <num>    Idle playback speed (1.5..2.5, or 1 to disable)",
    "  --trim-start-ms <num>   Hard start on the source timeline",
    "  --trim-end-ms <num>     Hard end on the source timeline",
    "  --min-zoom <num>        Minimum zoom scale",
    "  --max-zoom <num>        Maximum zoom scale",
    "  --lead-in-ms <int>      Pre-focus lead-in window (ms)",
    "  --hold-ms <int>         Default focus hold duration (ms)",
    "  --ffmpeg-bin <path>     Path to ffmpeg binary",
    "  --help                  Show this help text",
  ].join("\n");
  process.stdout.write(usage + "\n");
}

function parseFiniteNumberArg(value: string, flag: string): number {
  const num = Number(value);
  if (!Number.isFinite(num)) {
    throw new ExportSessionError("INVALID_ARGUMENT", `${flag} must be a finite number`, flag);
  }
  return num;
}

function parseIntegerArg(value: string, flag: string): number {
  const num = parseFiniteNumberArg(value, flag);
  if (!Number.isInteger(num)) {
    throw new ExportSessionError("INVALID_ARGUMENT", `${flag} must be an integer`, flag);
  }
  return num;
}

function parseCliArgs(argv: string[]): ExportSessionOptions | "help" {
  let sessionDir: string | undefined;
  let encode = true;
  let outputFileName: string | undefined;
  let ffmpegBin: string | undefined;
  let fastEncode = false;
  const renderConfig: Partial<RenderConfig> = {};
  const plannerOptions: PlannerOptions = {};
  const editOptions: AutoEditOptions = {};
  const mutedAudioSources: RecordingAudioSource[] = [];

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--help" || arg === "-h") {
      return "help";
    }
    const next = argv[i + 1];
    const requireValue = (): string => {
      if (next === undefined) {
        throw new ExportSessionError("INVALID_ARGUMENT", `Missing value for ${arg}`, arg);
      }
      i += 1;
      return next;
    };

    switch (arg) {
      case "--session-dir":
        sessionDir = requireValue();
        break;
      case "--encode": {
        const raw = requireValue().toLowerCase();
        if (raw !== "true" && raw !== "false") {
          throw new ExportSessionError(
            "INVALID_ARGUMENT",
            "--encode must be 'true' or 'false'",
            "--encode"
          );
        }
        encode = raw === "true";
        break;
      }
      case "--output-name":
        outputFileName = requireValue();
        break;
      case "--ffmpeg-bin":
        ffmpegBin = requireValue();
        break;
      case "--fast-export":
        fastEncode = true;
        break;
      case "--width":
        renderConfig.width = parseIntegerArg(requireValue(), "--width");
        break;
      case "--height":
        renderConfig.height = parseIntegerArg(requireValue(), "--height");
        break;
      case "--fps":
        renderConfig.fps = parseIntegerArg(requireValue(), "--fps");
        break;
      case "--padding-ratio":
        renderConfig.paddingRatio = parseFiniteNumberArg(requireValue(), "--padding-ratio");
        break;
      case "--background":
        renderConfig.background = requireValue();
        break;
      case "--camera-style": {
        const raw = requireValue();
        if (!(CAMERA_STYLE_PRESETS as readonly string[]).includes(raw)) {
          throw new ExportSessionError(
            "INVALID_ARGUMENT",
            `--camera-style must be one of ${CAMERA_STYLE_PRESETS.join(", ")}`,
            arg
          );
        }
        plannerOptions.cameraStyle = raw as CameraStylePreset;
        break;
      }
      case "--wallpaper":
        renderConfig.wallpaper = requireValue() as WallpaperPreset;
        break;
      case "--corner-radius":
        renderConfig.cornerRadiusPx = parseFiniteNumberArg(requireValue(), arg);
        break;
      case "--motion-blur":
        renderConfig.motionBlurStrength = parseFiniteNumberArg(requireValue(), arg);
        break;
      case "--click-effects":
        renderConfig.showClickEffects = true;
        break;
      case "--click-effect": {
        const raw = requireValue();
        if (!(CLICK_EFFECT_STYLES as readonly string[]).includes(raw)) {
          throw new ExportSessionError(
            "INVALID_ARGUMENT",
            `--click-effect must be one of ${CLICK_EFFECT_STYLES.join(", ")}`,
            arg
          );
        }
        renderConfig.clickEffectStyle = raw as ClickEffectStyle;
        break;
      }
      case "--keep-range": {
        const raw = requireValue();
        if (!/^\d+:\d+(?::(?:\d+(?:\.\d+)?):(none|mono|warm|cool))?$/.test(raw)) {
          throw new ExportSessionError("INVALID_ARGUMENT", "--keep-range must use startMs:endMs[:speed:look]", arg);
        }
        const [a, b, speed, look] = raw.split(":");
        (editOptions.sourceRanges ??= []).push({ startMs: Number(a), endMs: Number(b),
          ...(speed !== undefined ? { speed: Number(speed), look: look as ClipLook } : {}) });
        break;
      }
      case "--mute-audio": {
        const source = requireValue();
        if (source !== "system" && source !== "microphone") {
          throw new ExportSessionError("INVALID_ARGUMENT", "--mute-audio must be system or microphone", arg);
        }
        mutedAudioSources.push(source);
        break;
      }
      case "--auto-trim-idle":
        editOptions.autoTrimIdle = true;
        break;
      case "--idle-speedup": {
        const speed = parseFiniteNumberArg(requireValue(), arg);
        editOptions.idleSpeedup = speed === 1 ? false : speed;
        break;
      }
      case "--trim-start-ms":
        editOptions.trimStartMs = parseFiniteNumberArg(requireValue(), arg);
        break;
      case "--trim-end-ms":
        editOptions.trimEndMs = parseFiniteNumberArg(requireValue(), arg);
        break;
      case "--min-zoom":
        plannerOptions.minZoom = parseFiniteNumberArg(requireValue(), "--min-zoom");
        break;
      case "--max-zoom":
        plannerOptions.maxZoom = parseFiniteNumberArg(requireValue(), "--max-zoom");
        break;
      case "--lead-in-ms":
        plannerOptions.leadInMs = parseIntegerArg(requireValue(), "--lead-in-ms");
        break;
      case "--hold-ms":
        plannerOptions.defaultHoldMs = parseIntegerArg(requireValue(), "--hold-ms");
        break;
      default:
        throw new ExportSessionError("INVALID_ARGUMENT", `Unknown option: ${arg}`, arg);
    }
  }

  if (!sessionDir || sessionDir.trim().length === 0) {
    throw new ExportSessionError(
      "INVALID_ARGUMENT",
      "--session-dir is required",
      "--session-dir"
    );
  }

  return {
    sessionDir,
    encode,
    outputFileName,
    ffmpegBin,
    fastEncode,
    mutedAudioSources,
    renderConfig: Object.keys(renderConfig).length > 0 ? renderConfig : undefined,
    plannerOptions: Object.keys(plannerOptions).length > 0 ? plannerOptions : undefined,
    editOptions: Object.keys(editOptions).length > 0 ? editOptions : undefined,
  };
}

function isMainEntrypoint(): boolean {
  if (!process.argv[1]) return false;
  try {
    return (
      fs.realpathSync(process.argv[1]) ===
      fs.realpathSync(fileURLToPath(import.meta.url))
    );
  } catch {
    return false;
  }
}

async function runCli(): Promise<void> {
  try {
    const parsed = parseCliArgs(process.argv.slice(2));
    if (parsed === "help") {
      printUsage();
      process.exit(0);
    }
    const result = await exportSessionDirectory(parsed);
    process.stdout.write(JSON.stringify(result) + "\n");
    process.exit(0);
  } catch (err) {
    const code = err instanceof ExportSessionError ? err.code : "EXPORT_FAILED";
    const message = err instanceof Error ? err.message : String(err);
    process.stdout.write(JSON.stringify({ ok: false, code, message }) + "\n");
    process.exit(1);
  }
}

if (isMainEntrypoint()) {
  void runCli();
}
