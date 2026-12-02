import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { spawn, type ChildProcessByStdio } from "node:child_process";
import type { Readable, Writable } from "node:stream";
import type {
  AXNodeInfo,
  AutoEditOptions,
  CaptureMode,
  DisplayInfo,
  FocusEvent,
  FocusPhase,
  PermissionStatus,
  Point2D,
  RecordingAudioSource,
  RectBox,
  WindowInfo,
} from "@agent-screen-studio/protocol";
import { planCamera, type PlannerOptions } from "@agent-screen-studio/planner";
import {
  RendererError,
  buildFFmpegRecipe,
  buildHyperFramesScene,
  type ExtendedSessionManifest,
} from "@agent-screen-studio/renderer";
import type { RenderConfig } from "@agent-screen-studio/protocol";
import { PRIVACY_TRACK_FILE, readPrivacyTrack, restoreEditedCamera, verifyMaskMedia, compileExportTimeline, ExportSessionError, selectExportAudioTracks, resolveFFprobeBin, TIMELINE_PROJECT_FILE, writeLongFFmpegFilterScript } from "./export-session.js";
import { applyCameraOverlayToRecipe } from "@agent-screen-studio/renderer";

export type ActionEffect = "none" | "partial" | "applied" | "unknown";

export interface McpToolErrorPayload {
  code: string;
  message: string;
  retryable: boolean;
  sessionId?: string;
  actionEffect?: ActionEffect;
  details?: Record<string, unknown>;
}

/** Structured MCP tool error mapped into `isError: true` responses. */
export class McpToolError extends Error {
  readonly code: string;
  readonly retryable: boolean;
  readonly sessionId?: string;
  readonly actionEffect?: ActionEffect;
  readonly details?: Record<string, unknown>;
  readonly rejectedByDevice: boolean;

  constructor(payload: McpToolErrorPayload, opts?: { rejectedByDevice?: boolean }) {
    super(payload.message);
    this.name = "McpToolError";
    this.code = payload.code;
    this.retryable = payload.retryable;
    this.sessionId = payload.sessionId;
    this.actionEffect = payload.actionEffect;
    this.details = payload.details;
    this.rejectedByDevice = opts?.rejectedByDevice ?? false;
  }

  toPayload(): McpToolErrorPayload {
    return {
      code: this.code,
      message: this.message,
      retryable: this.retryable,
      ...(this.sessionId !== undefined ? { sessionId: this.sessionId } : {}),
      ...(this.actionEffect !== undefined ? { actionEffect: this.actionEffect } : {}),
      ...(this.details !== undefined ? { details: this.details } : {}),
    };
  }
}

export interface SessionManagerOptions {
  agentCaptureBin: string;
  sessionsRoot: string;
  ffmpegBin: string;
  ffprobeBin?: string;
  readyTimeoutMs?: number;
  commandTimeoutMs: number;
  encodeTimeoutMs: number;
  log: (message: string) => void;
  planCameraFn?: typeof planCamera;
}

export interface StartRecordingInput {
  windowId?: number;
  displayId?: number;
  fps: number;
  allowInput: boolean;
  hideCursor: boolean;
  systemAudio?: boolean;
  microphone?: boolean;
  microphoneDeviceId?: string;
  cameraDeviceId?: string;
}

export interface StartRecordingOutput {
  sessionId: string;
  windowId: number;
  outDir: string;
  status: "recording";
  allowInput: boolean;
  fps: number;
  hideCursor: boolean;
  geometryEpoch: number;
  scaleFactor: number;
  protocolVersion: number;
  captureMode?: CaptureMode;
  displayId?: number;
}

export interface InspectElementsInput {
  windowId: number;
  sessionId?: string;
  query?: string;
  maxDepth?: number;
  limit?: number;
}

export interface PerformActionInput {
  sessionId: string;
  actionId: string;
  expectedGeometryEpoch?: number;
  target: {
    bbox?: RectBox;
    point?: Point2D;
    space?: "window_norm" | "screen";
  };
  action: {
    type: "move" | "click" | "right_click" | "type" | "scroll";
    text?: string;
    deltaY?: number;
    durationMs?: number;
  };
  semanticLabel?: string;
}

export interface MarkFocusInput {
  sessionId: string;
  expectedGeometryEpoch?: number;
  phase: "mark" | "overview" | "mask" | "post_settled";
  actionId?: string;
  bbox?: RectBox;
  semanticLabel?: string;
}

export interface StopAndPlanInput {
  sessionId: string;
  plannerOptions?: PlannerOptions;
  editOptions?: AutoEditOptions;
  outputs?: {
    renderConfig?: Partial<RenderConfig>;
    mutedAudioSources?: RecordingAudioSource[];
    ffmpeg?: {
      recipe?: boolean;
      encode?: boolean;
      outputFileName?: string;
    };
    hyperframes?: {
      scene?: boolean;
    };
  };
}

interface PendingCommand {
  resolve: (msg: Record<string, unknown>) => void;
  reject: (err: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

type ActionLifecycleState =
  | { status: "in_flight"; fingerprint: string }
  | { status: "partial"; fingerprint: string; reason: string }
  | { status: "unknown"; fingerprint: string; reason: string }
  | { status: "partially_committed"; fingerprint: string; reason: string }
  | { status: "completed"; fingerprint: string; response: Record<string, unknown> };

interface RecordingSession {
  sessionId: string;
  windowId: number;
  displayId?: number;
  sessionDir: string;
  allowInput: boolean;
  fps: number;
  hideCursor: boolean;
  state: "starting" | "recording" | "stopping" | "stopped" | "failed";
  currentGeometryEpoch: number;
  latestWindowBounds?: RectBox;
  latestWindowBoundsEpoch?: number;
  scaleFactor: number;
  protocolVersion: number;
  child: ChildProcessByStdio<Writable, Readable, Readable>;
  stdoutBuffer: string;
  stderrTail: string[];
  reqSeq: number;
  markSeq: number;
  pendingCommands: Map<string, PendingCommand>;
  readyResolve?: (data: Record<string, unknown>) => void;
  readyReject?: (err: Error) => void;
  stopRequestId?: string;
  stoppedResolve?: (data: Record<string, unknown>) => void;
  stoppedReject?: (err: Error) => void;
  fatalError?: McpToolError;
  mutexTail: Promise<void>;
  committedActions: Set<string>;
  actionStates: Map<string, ActionLifecycleState>;
}

function clamp01(v: number): number {
  return Math.max(0, Math.min(1, v));
}

function writeFileAtomic(targetPath: string, content: string | Uint8Array): void {
  const dir = path.dirname(targetPath);
  const base = path.basename(targetPath);
  const tmpPath = path.join(dir, `.${base}.tmp.${process.pid}.${crypto.randomBytes(4).toString("hex")}`);
  let fd: number | undefined;
  try {
    fd = fs.openSync(tmpPath, "w", 0o644);
    if (typeof content === "string") {
      fs.writeFileSync(fd, content, "utf8");
    } else {
      fs.writeFileSync(fd, content);
    }
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tmpPath, targetPath);
  } catch (err) {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
        // Ignore secondary close error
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

function resolveInsideDir(baseDir: string, relativeOrChildPath: string, field: string, sessionId: string): string {
  if (!relativeOrChildPath || /[\0\r\n]/.test(relativeOrChildPath)) {
    throw new McpToolError({
      code: "INVALID_PATH",
      message: `${field} is empty or contains illegal characters`,
      retryable: false,
      sessionId,
    });
  }
  const resolvedBase = path.resolve(baseDir);
  const resolvedTarget = path.isAbsolute(relativeOrChildPath)
    ? path.resolve(relativeOrChildPath)
    : path.resolve(resolvedBase, relativeOrChildPath);
  if (resolvedTarget !== resolvedBase && !resolvedTarget.startsWith(resolvedBase + path.sep)) {
    throw new McpToolError({
      code: "PATH_TRAVERSAL",
      message: `${field} resolves outside session directory`,
      retryable: false,
      sessionId,
    });
  }
  return resolvedTarget;
}

function synthesizePointBbox(pt: Point2D): RectBox {
  const w = 0.08;
  const h = 0.06;
  const x = Number(clamp01(Math.min(1 - w, Math.max(0, pt.x - w / 2))).toFixed(4));
  const y = Number(clamp01(Math.min(1 - h, Math.max(0, pt.y - h / 2))).toFixed(4));
  return { x, y, w, h };
}

function parseRectBox(raw: unknown): RectBox | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const obj = raw as Record<string, unknown>;
  if (
    typeof obj.x === "number" &&
    Number.isFinite(obj.x) &&
    typeof obj.y === "number" &&
    Number.isFinite(obj.y) &&
    typeof obj.w === "number" &&
    Number.isFinite(obj.w) &&
    obj.w > 0 &&
    typeof obj.h === "number" &&
    Number.isFinite(obj.h) &&
    obj.h > 0
  ) {
    return { x: obj.x, y: obj.y, w: obj.w, h: obj.h };
  }
  return undefined;
}

const RESERVED_SESSION_PATHS = new Set([
  "manifest.json",
  "events.jsonl",
  PRIVACY_TRACK_FILE,
  "camera_plan.json",
  TIMELINE_PROJECT_FILE,
  "ffmpeg-recipe.json",
  "hyperframes-scene.json",
  "media",
  "media/screen.mov",
  "media/camera.mov",
  "camera-layout.json",
]);

function validateSafeEncodeOutputPath(
  sessionDir: string,
  outputFileName: string,
  mediaRelPath: string,
  eventsRelPath: string,
  shouldEncode: boolean,
  sessionId: string
): string {
  const resolvedTarget = resolveInsideDir(
    sessionDir,
    outputFileName,
    "outputs.ffmpeg.outputFileName",
    sessionId
  );
  const resolvedBase = path.resolve(sessionDir);
  const relPosix = path.relative(resolvedBase, resolvedTarget).split(path.sep).join("/");
  const relLower = relPosix.toLowerCase();

  if (relLower === "" || relLower === ".") {
    throw new McpToolError({
      code: "INVALID_OUTPUT_PATH",
      message: "outputs.ffmpeg.outputFileName cannot refer to the session directory itself",
      retryable: false,
      sessionId,
    });
  }

  const segments = relLower.split("/");
  if (
    segments.some(
      (seg) =>
        seg.length === 0 ||
        seg.startsWith(".") ||
        seg.endsWith(".tmp") ||
        seg.includes(".tmp.")
    )
  ) {
    throw new McpToolError({
      code: "INVALID_OUTPUT_PATH",
      message: `outputs.ffmpeg.outputFileName "${outputFileName}" cannot use hidden or .tmp paths`,
      retryable: false,
      sessionId,
    });
  }

  const dynamicReserved = new Set(RESERVED_SESSION_PATHS);
  for (const extra of [mediaRelPath, eventsRelPath]) {
    const norm = extra.split(path.sep).join("/").toLowerCase();
    if (norm) {
      dynamicReserved.add(norm);
      const parent = path.posix.dirname(norm);
      if (parent && parent !== ".") {
        dynamicReserved.add(parent);
      }
    }
  }

  if (dynamicReserved.has(relLower)) {
    throw new McpToolError({
      code: "INVALID_OUTPUT_PATH",
      message: `outputs.ffmpeg.outputFileName "${outputFileName}" conflicts with reserved session path`,
      retryable: false,
      sessionId,
    });
  }

  if (shouldEncode) {
    let targetExists = false;
    try {
      fs.lstatSync(resolvedTarget);
      targetExists = true;
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code !== "ENOENT") {
        throw err;
      }
    }
    if (targetExists) {
      throw new McpToolError({
        code: "OUTPUT_FILE_EXISTS",
        message: `Output target "${outputFileName}" already exists; refusing to overwrite existing file`,
        retryable: false,
        sessionId,
      });
    }
  }

  return resolvedTarget;
}

function terminateChildGracefully(child: ChildProcessByStdio<Writable, Readable, Readable>): void {
  if (child.exitCode !== null || child.killed) {
    return;
  }
  try {
    child.kill("SIGTERM");
  } catch {
    return;
  }
  const forceTimer = setTimeout(() => {
    if (child.exitCode === null) {
      try {
        child.kill("SIGKILL");
      } catch {
        // Ignore already exited
      }
    }
  }, 500);
  forceTimer.unref();
}

/** Coordinates `agent-capture` CLI calls, active recording sessions, and offline planning/export. */
export class SessionManager {
  private readonly opts: SessionManagerOptions;
  private readonly sessions = new Map<string, RecordingSession>();

  constructor(opts: SessionManagerOptions) {
    this.opts = opts;
  }

  /** Terminates any active recording child processes during server shutdown. */
  async dispose(): Promise<void> {
    for (const session of this.sessions.values()) {
      if (session.state === "starting" || session.state === "recording" || session.state === "stopping") {
        terminateChildGracefully(session.child);
      }
    }
  }

  async checkPermissions(): Promise<PermissionStatus> {
    return this.runCaptureJson<PermissionStatus>(["permissions"], "check_permissions");
  }

  async listWindows(app?: string, includeDisplays = false): Promise<{
    windows: WindowInfo[]; count: number; displays?: DisplayInfo[];
  }> {
    const args = ["list-windows"];
    if (app !== undefined && app.trim().length > 0) {
      args.push("--app", app.trim());
    }
    const windows = await this.runCaptureJson<WindowInfo[]>(args, "list_windows");
    return {
      windows,
      count: windows.length,
      ...(includeDisplays ? { displays: await this.runCaptureJson<DisplayInfo[]>(["list-displays"], "list_displays") } : {}),
    };
  }

  async inspectWindowElements(input: InspectElementsInput): Promise<Record<string, unknown>> {
    if (input.sessionId !== undefined) {
      const session = this.getActiveSession(input.sessionId);
      if (session.displayId !== undefined) throw this.unsupportedDisplayAction(session.sessionId);
      if (session.windowId !== input.windowId) {
        throw new McpToolError({
          code: "INVALID_ARGUMENT",
          message: `windowId (${input.windowId}) does not match active recording session windowId (${session.windowId})`,
          retryable: false,
          sessionId: session.sessionId,
        });
      }
      return this.withSessionLock(session, async () => {
        this.assertSessionRecording(session);
        const data = await this.sendSessionCommand(session, {
          op: "inspect",
          ...(input.query !== undefined ? { query: input.query } : {}),
          maxDepth: input.maxDepth ?? 6,
          limit: input.limit ?? 150,
        });
        if (typeof data.geometryEpoch === "number" && Number.isFinite(data.geometryEpoch)) {
          session.currentGeometryEpoch = data.geometryEpoch;
        }
        const bounds = parseRectBox(data.windowBounds);
        if (bounds) {
          session.latestWindowBounds = bounds;
          session.latestWindowBoundsEpoch = session.currentGeometryEpoch;
        }
        return {
          sessionId: session.sessionId,
          windowId: session.windowId,
          source: "session_record",
          ...data,
        };
      });
    }

    const windows = await this.runCaptureJson<WindowInfo[]>(["list-windows"], "list_windows");
    const win = windows.find((w) => w.windowId === input.windowId);
    if (!win) {
      throw new McpToolError({
        code: "WINDOW_NOT_FOUND",
        message: `Window ${input.windowId} not found`,
        retryable: false,
      });
    }

    const args = ["inspect-ax", "--pid", String(win.pid), "--window-id", String(input.windowId)];
    if (input.query !== undefined) {
      args.push("--query", input.query);
    }
    if (input.maxDepth !== undefined) {
      args.push("--max-depth", String(input.maxDepth));
    }
    if (input.limit !== undefined) {
      args.push("--limit", String(input.limit));
    }
    const nodes = await this.runCaptureJson<AXNodeInfo[]>(args, "inspect-ax");
    return {
      windowId: input.windowId,
      pid: win.pid,
      windowBounds: win.bounds,
      source: "inspect_ax",
      nodes,
    };
  }

  async startRecording(input: StartRecordingInput): Promise<StartRecordingOutput> {
    const displayMode = input.displayId !== undefined;
    const id = displayMode ? input.displayId : input.windowId;
    if ((input.windowId !== undefined) === displayMode || id === undefined ||
        !Number.isInteger(id) || id < 1 || id > 0xffffffff) {
      throw new McpToolError({
        code: "INVALID_ARGUMENT",
        message: "Provide exactly one of windowId or displayId as a positive UInt32",
        retryable: false,
      });
    }
    if (displayMode && input.allowInput) throw this.unsupportedDisplayAction();
    if (input.microphone && !input.microphoneDeviceId) {
      throw new McpToolError({
        code: "INVALID_ARGUMENT",
        message: "microphoneDeviceId is required when microphone=true; choose an ID from list-microphones",
        retryable: false,
      });
    }
    if (!input.microphone && input.microphoneDeviceId) {
      throw new McpToolError({
        code: "INVALID_ARGUMENT",
        message: "microphoneDeviceId requires microphone=true",
        retryable: false,
      });
    }
    fs.mkdirSync(this.opts.sessionsRoot, { recursive: true });
    const { sessionId, sessionDir } = this.createExclusiveSessionDir();

    const args = [
      "record",
      displayMode ? "--display-id" : "--window-id",
      String(id),
      "--out",
      sessionDir,
      "--fps",
      String(input.fps),
      "--hide-cursor",
      String(input.hideCursor),
    ];
    if (input.systemAudio) args.push("--system-audio");
    if (input.cameraDeviceId) args.push("--camera-device", input.cameraDeviceId);
    if (input.microphone && input.microphoneDeviceId) {
      args.push("--microphone", input.microphoneDeviceId);
    }

    let child: ChildProcessByStdio<Writable, Readable, Readable>;
    try {
      child = spawn(this.opts.agentCaptureBin, args, {
        stdio: ["pipe", "pipe", "pipe"],
      });
    } catch (err) {
      fs.rmSync(sessionDir, { recursive: true, force: true });
      throw new McpToolError({
        code: "CAPTURE_EXEC_FAILED",
        message: `Failed to spawn agent-capture: ${err instanceof Error ? err.message : String(err)}`,
        retryable: false,
        sessionId,
      });
    }

    const session: RecordingSession = {
      sessionId,
      windowId: input.windowId ?? 0,
      displayId: input.displayId,
      sessionDir,
      allowInput: input.allowInput,
      fps: input.fps,
      hideCursor: input.hideCursor,
      state: "starting",
      currentGeometryEpoch: 1,
      scaleFactor: 2,
      protocolVersion: 1,
      child,
      stdoutBuffer: "",
      stderrTail: [],
      reqSeq: 0,
      markSeq: 0,
      pendingCommands: new Map(),
      mutexTail: Promise.resolve(),
      committedActions: new Set(),
      actionStates: new Map(),
    };

    this.attachChildListeners(session);

    try {
      const readyTimeoutMs = this.opts.readyTimeoutMs ?? this.opts.commandTimeoutMs;
      const readyPayload = await new Promise<Record<string, unknown>>((resolve, reject) => {
        const timer = setTimeout(() => {
          reject(
            new McpToolError({
              code: "CAPTURE_TIMEOUT",
              message: `Timed out waiting for agent-capture record ready after ${readyTimeoutMs}ms`,
              retryable: true,
              sessionId,
            })
          );
        }, readyTimeoutMs);

        session.readyResolve = (data) => {
          clearTimeout(timer);
          resolve(data);
        };
        session.readyReject = (err) => {
          clearTimeout(timer);
          reject(err);
        };
      });

      const resolvedSessionId =
        typeof readyPayload.sessionId === "string" && readyPayload.sessionId.trim().length > 0
          ? readyPayload.sessionId.trim()
          : sessionId;
      session.sessionId = resolvedSessionId;
      if (displayMode && (readyPayload.captureMode !== "display" || readyPayload.displayId !== id || readyPayload.windowId !== 0)) {
        throw new McpToolError({
          code: "CAPTURE_FATAL",
          message: "agent-capture did not acknowledge the requested display",
          retryable: false,
          sessionId,
        });
      }
      if (typeof readyPayload.geometryEpoch === "number" && Number.isFinite(readyPayload.geometryEpoch)) {
        session.currentGeometryEpoch = readyPayload.geometryEpoch;
      }
      const readyBounds = parseRectBox(readyPayload.windowBounds ?? readyPayload.bounds);
      if (readyBounds) {
        session.latestWindowBounds = readyBounds;
        session.latestWindowBoundsEpoch = session.currentGeometryEpoch;
      }
      if (typeof readyPayload.scaleFactor === "number" && Number.isFinite(readyPayload.scaleFactor)) {
        session.scaleFactor = readyPayload.scaleFactor;
      }
      if (typeof readyPayload.protocolVersion === "number" && Number.isFinite(readyPayload.protocolVersion)) {
        session.protocolVersion = readyPayload.protocolVersion;
      }
      session.state = "recording";
      this.sessions.set(session.sessionId, session);

      return {
        sessionId: session.sessionId,
        windowId: session.windowId,
        outDir: session.sessionDir,
        status: "recording",
        allowInput: session.allowInput,
        fps: session.fps,
        hideCursor: session.hideCursor,
        geometryEpoch: session.currentGeometryEpoch,
        scaleFactor: session.scaleFactor,
        protocolVersion: session.protocolVersion,
        ...(displayMode ? { captureMode: "display", displayId: session.displayId } as const : {}),
      };
    } catch (err) {
      session.state = "failed";
      terminateChildGracefully(child);
      if (err instanceof McpToolError) {
        throw err;
      }
      throw new McpToolError({
        code: "CAPTURE_FATAL",
        message: err instanceof Error ? err.message : String(err),
        retryable: false,
        sessionId,
      });
    }
  }

  async performActionWithFocus(input: PerformActionInput): Promise<Record<string, unknown>> {
    const maybeSession = this.sessions.get(input.sessionId);
    const maybePrior = maybeSession?.actionStates.get(input.actionId);
    if (
      maybeSession?.state === "failed" &&
      (maybePrior?.status === "unknown" ||
        maybePrior?.status === "partial" ||
        maybePrior?.status === "partially_committed")
    ) {
      if (maybePrior.status === "partially_committed") {
        throw new McpToolError({
          code: "ACTION_PARTIALLY_COMMITTED",
          message: `actionId "${input.actionId}" already executed input (${maybePrior.reason}); retry is blocked to prevent duplicate input.`,
          retryable: false,
          sessionId: maybeSession.sessionId,
          actionEffect: "applied",
          details: { actionId: input.actionId },
        });
      }
      const effect = maybePrior.status;
      throw new McpToolError({
        code: effect === "partial" ? "ACTION_EFFECT_PARTIAL" : "ACTION_EFFECT_UNKNOWN",
        message: `actionId "${input.actionId}" previously ran without safe rollback (${effect}); retry is blocked to prevent duplicate input.`,
        retryable: false,
        sessionId: maybeSession.sessionId,
        actionEffect: effect,
        details: { actionId: input.actionId },
      });
    }
    const session = this.getActiveSession(input.sessionId);
    if (session.displayId !== undefined) throw this.unsupportedDisplayAction(session.sessionId);
    if (!session.allowInput) {
      throw new McpToolError({
        code: "INPUT_DISABLED",
        message: "Input actions are disabled for this session; start_recording with allowInput=true to enable.",
        retryable: false,
        sessionId: session.sessionId,
      });
    }

    const space = input.target.space ?? "window_norm";
    if (space === "screen" && !input.target.point) {
      throw new McpToolError({
        code: "INVALID_ARGUMENT",
        message: "target.point is required when target.space is 'screen'",
        retryable: false,
        sessionId: session.sessionId,
      });
    }
    if (space === "window_norm" && !input.target.bbox && !input.target.point) {
      throw new McpToolError({
        code: "INVALID_ARGUMENT",
        message: "target must provide bbox or point coordinates matching target.space",
        retryable: false,
        sessionId: session.sessionId,
      });
    }
    if (input.action.type === "type" && (!input.action.text || input.action.text.length === 0)) {
      throw new McpToolError({
        code: "INVALID_ARGUMENT",
        message: "action.text is required when action.type is 'type'",
        retryable: false,
        sessionId: session.sessionId,
      });
    }

    const fingerprint = JSON.stringify({
      target: input.target,
      action: input.action,
      semanticLabel: input.semanticLabel ?? null,
    });

    return this.withSessionLock(session, async () => {
      this.assertSessionRecording(session);

      const prior = session.actionStates.get(input.actionId);
      if (prior) {
        if (prior.status === "completed") {
          if (prior.fingerprint !== fingerprint) {
            throw new McpToolError({
              code: "IDEMPOTENCY_CONFLICT",
              message: `actionId "${input.actionId}" was already used with a different target or action payload`,
              retryable: false,
              sessionId: session.sessionId,
            });
          }
          return {
            ...prior.response,
            idempotentReplay: true,
          };
        }

        if (prior.status === "partial") {
          throw new McpToolError({
            code: prior.fingerprint !== fingerprint ? "IDEMPOTENCY_CONFLICT" : "ACTION_EFFECT_PARTIAL",
            message: `actionId "${input.actionId}" previously executed partially (${prior.reason}); retry is blocked to prevent duplicate input.`,
            retryable: false,
            sessionId: session.sessionId,
            actionEffect: "partial",
            details: { actionId: input.actionId },
          });
        }

        if (prior.status === "unknown" || prior.status === "in_flight") {
          throw new McpToolError({
            code: prior.fingerprint !== fingerprint ? "IDEMPOTENCY_CONFLICT" : "ACTION_EFFECT_UNKNOWN",
            message: `actionId "${input.actionId}" previously ran without a confirmed device receipt (${prior.status}); retry is blocked to prevent duplicate input.`,
            retryable: false,
            sessionId: session.sessionId,
            actionEffect: "unknown",
            details: { actionId: input.actionId },
          });
        }

        throw new McpToolError({
          code: prior.fingerprint !== fingerprint ? "IDEMPOTENCY_CONFLICT" : "ACTION_PARTIALLY_COMMITTED",
          message: `actionId "${input.actionId}" already executed input (${prior.reason}); retry is blocked to prevent duplicate input.`,
          retryable: false,
          sessionId: session.sessionId,
          actionEffect: "applied",
          details: { actionId: input.actionId },
        });
      }

      let resolvedBbox = input.target.bbox;
      let windowNormPoint: Point2D | undefined;
      let actCoords: Point2D;
      let epochToCheck = input.expectedGeometryEpoch ?? session.currentGeometryEpoch;

      if (space === "screen") {
        const screenPt = input.target.point!;
        const inspectData = await this.sendSessionCommand(session, {
          op: "inspect",
          maxDepth: 1,
          limit: 1,
        });
        const inspectEpoch =
          typeof inspectData.geometryEpoch === "number" && Number.isFinite(inspectData.geometryEpoch)
            ? inspectData.geometryEpoch
            : session.currentGeometryEpoch;
        session.currentGeometryEpoch = inspectEpoch;

        const liveBounds = parseRectBox(inspectData.windowBounds) ?? session.latestWindowBounds;
        if (liveBounds) {
          session.latestWindowBounds = liveBounds;
          session.latestWindowBoundsEpoch = inspectEpoch;
        }

        if (input.expectedGeometryEpoch !== undefined && inspectEpoch !== input.expectedGeometryEpoch) {
          throw new McpToolError({
            code: "STALE_GEOMETRY",
            message: `Expected geometryEpoch ${input.expectedGeometryEpoch} does not match live geometryEpoch ${inspectEpoch}`,
            retryable: true,
            sessionId: session.sessionId,
          });
        }
        if (!liveBounds) {
          throw new McpToolError({
            code: "GEOMETRY_UNAVAILABLE",
            message: "Unable to resolve live windowBounds for screen-space action",
            retryable: true,
            sessionId: session.sessionId,
          });
        }

        const normX = (screenPt.x - liveBounds.x) / liveBounds.w;
        const normY = (screenPt.y - liveBounds.y) / liveBounds.h;
        if (
          !Number.isFinite(normX) ||
          !Number.isFinite(normY) ||
          normX < 0 ||
          normX > 1 ||
          normY < 0 ||
          normY > 1
        ) {
          throw new McpToolError({
            code: "TARGET_OUT_OF_WINDOW",
            message: `Screen point (${screenPt.x}, ${screenPt.y}) falls outside window bounds`,
            retryable: false,
            sessionId: session.sessionId,
          });
        }

        windowNormPoint = {
          x: Number(normX.toFixed(4)),
          y: Number(normY.toFixed(4)),
        };
        resolvedBbox = resolvedBbox ?? synthesizePointBbox(windowNormPoint);
        actCoords = screenPt;
        epochToCheck = inspectEpoch;
      } else {
        resolvedBbox =
          resolvedBbox ??
          (input.target.point ? synthesizePointBbox(input.target.point) : undefined);
        windowNormPoint =
          input.target.point ??
          (resolvedBbox
            ? {
                x: Number((resolvedBbox.x + resolvedBbox.w / 2).toFixed(4)),
                y: Number((resolvedBbox.y + resolvedBbox.h / 2).toFixed(4)),
              }
            : undefined);
        actCoords = windowNormPoint!;
      }

      // 1. pre_focus
      const preFocusData = await this.sendSessionCommand(session, {
        op: "event",
        expectedGeometryEpoch: epochToCheck,
        actionId: input.actionId,
        phase: "pre_focus",
        ...(resolvedBbox ? { bbox: resolvedBbox } : {}),
        ...(windowNormPoint ? { cursor: windowNormPoint } : {}),
        click: false,
        ...(input.semanticLabel !== undefined ? { semanticLabel: input.semanticLabel } : {}),
      });
      if (typeof preFocusData.geometryEpoch === "number") {
        session.currentGeometryEpoch = preFocusData.geometryEpoch;
      }

      // 2. act — register in-flight BEFORE dispatch so timeout/disconnect never allows blind replay
      session.actionStates.set(input.actionId, { status: "in_flight", fingerprint });
      let actData: Record<string, unknown>;
      try {
        actData = await this.sendSessionCommand(session, {
          op: "act",
          expectedGeometryEpoch: epochToCheck,
          action: input.action.type,
          space,
          x: actCoords.x,
          y: actCoords.y,
          ...(input.action.text !== undefined ? { text: input.action.text } : {}),
          ...(input.action.deltaY !== undefined ? { deltaY: input.action.deltaY } : {}),
          durationMs: input.action.durationMs ?? 240,
        });
      } catch (err) {
        if (
          err instanceof McpToolError &&
          err.rejectedByDevice &&
          err.actionEffect === "none"
        ) {
          session.actionStates.delete(input.actionId);
          throw err;
        }
        const reason = err instanceof Error ? err.message : String(err);
        if (err instanceof McpToolError && err.actionEffect === "partial") {
          session.actionStates.set(input.actionId, {
            status: "partial",
            fingerprint,
            reason,
          });
          throw new McpToolError({
            code: err.code || "ACTION_EFFECT_PARTIAL",
            message: `Action "${input.actionId}" partially executed (${reason}); automatic retry is blocked to prevent duplicate input.`,
            retryable: false,
            sessionId: session.sessionId,
            actionEffect: "partial",
            details: {
              actionId: input.actionId,
              causeCode: err.code,
            },
          });
        }
        if (err instanceof McpToolError && err.actionEffect === "applied") {
          session.actionStates.set(input.actionId, {
            status: "partially_committed",
            fingerprint,
            reason,
          });
          throw new McpToolError({
            code: err.code || "ACTION_PARTIALLY_COMMITTED",
            message: `Action "${input.actionId}" already executed (${reason}); automatic retry is blocked.`,
            retryable: false,
            sessionId: session.sessionId,
            actionEffect: "applied",
            details: {
              actionId: input.actionId,
              causeCode: err.code,
            },
          });
        }
        session.actionStates.set(input.actionId, {
          status: "unknown",
          fingerprint,
          reason,
        });
        throw new McpToolError({
          code:
            err instanceof McpToolError && err.rejectedByDevice
              ? err.code
              : "ACTION_EFFECT_UNKNOWN",
          message: `Action "${input.actionId}" outcome is unknown (${reason}); automatic retry is blocked to prevent duplicate input.`,
          retryable: false,
          sessionId: session.sessionId,
          actionEffect: "unknown",
          details: {
            actionId: input.actionId,
            causeCode: err instanceof McpToolError ? err.code : "INTERNAL_ERROR",
          },
        });
      }

      session.actionStates.set(input.actionId, {
        status: "partially_committed",
        fingerprint,
        reason: "act succeeded; awaiting action_commit",
      });
      const actEpoch =
        typeof actData.geometryEpoch === "number" ? actData.geometryEpoch : epochToCheck;
      session.currentGeometryEpoch = actEpoch;

      const normalizedPoint =
        actData.normalizedPoint && typeof actData.normalizedPoint === "object"
          ? (actData.normalizedPoint as Point2D)
          : windowNormPoint;

      // 3. action_commit — act has already executed; failures here must never tell caller to retry input
      let commitData: Record<string, unknown>;
      try {
        commitData = await this.sendSessionCommand(session, {
          op: "event",
          expectedGeometryEpoch: actEpoch,
          actionId: input.actionId,
          phase: "action_commit",
          ...(resolvedBbox ? { bbox: resolvedBbox } : {}),
          ...(normalizedPoint ? { cursor: normalizedPoint } : {}),
          click: input.action.type === "click" || input.action.type === "right_click",
          ...(input.semanticLabel !== undefined ? { semanticLabel: input.semanticLabel } : {}),
        });
      } catch (err) {
        const reason = err instanceof Error ? err.message : String(err);
        const causeCode = err instanceof McpToolError ? err.code : "INTERNAL_ERROR";
        session.actionStates.set(input.actionId, {
          status: "partially_committed",
          fingerprint,
          reason: `${causeCode}: ${reason}`,
        });
        throw new McpToolError({
          code: "ACTION_PARTIALLY_COMMITTED",
          message: `Action "${input.actionId}" input was applied (${causeCode}), but recording action_commit failed (${reason}); do not retry input.`,
          retryable: false,
          sessionId: session.sessionId,
          actionEffect: "applied",
          details: {
            actionId: input.actionId,
            causeCode,
            geometryEpoch: actEpoch,
            ...(normalizedPoint ? { normalizedPoint } : {}),
          },
        });
      }

      const finalEpoch =
        typeof commitData.geometryEpoch === "number" ? commitData.geometryEpoch : actEpoch;
      session.currentGeometryEpoch = finalEpoch;
      session.committedActions.add(input.actionId);

      const response: Record<string, unknown> = {
        ok: true,
        idempotentReplay: false,
        sessionId: session.sessionId,
        actionId: input.actionId,
        geometryEpoch: finalEpoch,
        preFocusEvent: preFocusData.event ?? null,
        actionResult: actData.actionResult ?? null,
        normalizedPoint: normalizedPoint ?? null,
        commitEvent: commitData.event ?? null,
      };
      session.actionStates.set(input.actionId, { status: "completed", fingerprint, response });
      return response;
    });
  }

  async markFocus(input: MarkFocusInput): Promise<Record<string, unknown>> {
    const session = this.getActiveSession(input.sessionId);

    if ((input.phase === "mark" || input.phase === "mask") && !input.bbox) {
      throw new McpToolError({
        code: "INVALID_ARGUMENT",
        message: `bbox is required when phase is '${input.phase}'`,
        retryable: false,
        sessionId: session.sessionId,
      });
    }

    if (input.phase === "post_settled") {
      if (!input.actionId || input.actionId.trim().length === 0) {
        throw new McpToolError({
          code: "INVALID_ARGUMENT",
          message: "actionId is required when phase is 'post_settled'",
          retryable: false,
          sessionId: session.sessionId,
        });
      }
      if (!session.committedActions.has(input.actionId)) {
        throw new McpToolError({
          code: "INVALID_STATE",
          message: `post_settled references unknown or uncommitted actionId "${input.actionId}"`,
          retryable: false,
          sessionId: session.sessionId,
        });
      }
    }

    return this.withSessionLock(session, async () => {
      this.assertSessionRecording(session);
      const epochToCheck = input.expectedGeometryEpoch ?? session.currentGeometryEpoch;
      const actionId =
        input.actionId && input.actionId.trim().length > 0
          ? input.actionId.trim()
          : `${input.phase}_${++session.markSeq}`;

      const eventPayload: Record<string, unknown> = {
        op: "event",
        expectedGeometryEpoch: epochToCheck,
        actionId,
        phase: input.phase as FocusPhase,
        ...(session.displayId !== undefined ? { space: "display_norm" } : {}),
        ...(input.bbox !== undefined && input.phase !== "overview" ? { bbox: input.bbox } : {}),
        ...(input.semanticLabel !== undefined ? { semanticLabel: input.semanticLabel } : {}),
      };

      const data = await this.sendSessionCommand(session, eventPayload);
      if (typeof data.geometryEpoch === "number" && Number.isFinite(data.geometryEpoch)) {
        session.currentGeometryEpoch = data.geometryEpoch;
      }

      return {
        ok: true,
        sessionId: session.sessionId,
        phase: input.phase,
        actionId,
        geometryEpoch: session.currentGeometryEpoch,
        event: data.event ?? null,
      };
    });
  }

  async stopAndPlan(input: StopAndPlanInput): Promise<Record<string, unknown>> {
    const session = this.sessions.get(input.sessionId);
    if (!session) {
      throw new McpToolError({
        code: "SESSION_NOT_FOUND",
        message: `Session "${input.sessionId}" not found`,
        retryable: false,
        sessionId: input.sessionId,
      });
    }

    return this.withSessionLock(session, async () => {
      if (session.state === "failed") {
        throw (
          session.fatalError ??
          new McpToolError({
            code: "CAPTURE_FATAL",
            message: "Recording session failed before completion",
            retryable: false,
            sessionId: session.sessionId,
          })
        );
      }

      let manifestPath = path.join(session.sessionDir, "manifest.json");
      if (session.state === "recording") {
        session.state = "stopping";
        const stoppedPayload = await this.sendStopAndAwaitStopped(session);
        session.state = "stopped";
        if (typeof stoppedPayload.manifestPath === "string" && stoppedPayload.manifestPath.length > 0) {
          manifestPath = resolveInsideDir(
            session.sessionDir,
            stoppedPayload.manifestPath,
            "manifestPath",
            session.sessionId
          );
        }
      } else if (session.state !== "stopped") {
        throw new McpToolError({
          code: "INVALID_STATE",
          message: `Cannot stop session in state '${session.state}'`,
          retryable: false,
          sessionId: session.sessionId,
        });
      }

      if (!fs.existsSync(manifestPath)) {
        throw new McpToolError({
          code: "MANIFEST_MISSING",
          message: `Session manifest.json not found at ${manifestPath}`,
          retryable: false,
          sessionId: session.sessionId,
        });
      }

      let manifest: ExtendedSessionManifest;
      try {
        manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8")) as ExtendedSessionManifest;
      } catch (err) {
        throw new McpToolError({
          code: "INVALID_MANIFEST",
          message: `Failed to parse manifest.json: ${err instanceof Error ? err.message : String(err)}`,
          retryable: false,
          sessionId: session.sessionId,
        });
      }

      const eventsPath = resolveInsideDir(
        session.sessionDir,
        manifest.eventsPath || "events.jsonl",
        "manifest.eventsPath",
        session.sessionId
      );
      const relEventsPath = path.relative(session.sessionDir, eventsPath);
      const mediaAbsPath = resolveInsideDir(
        session.sessionDir,
        manifest.mediaPath || "media/screen.mov",
        "manifest.mediaPath",
        session.sessionId
      );
      const relInputPath = path.relative(session.sessionDir, mediaAbsPath);
      if ([relEventsPath, relInputPath].some((p) => p.toLowerCase() === TIMELINE_PROJECT_FILE)) {
        throw new McpToolError({
          code: "INVALID_MANIFEST",
          message: "Session source conflicts with the timeline project artifact",
          retryable: false,
          sessionId: session.sessionId,
        });
      }

      const renderConfig = input.outputs?.renderConfig;
      const writeRecipe = input.outputs?.ffmpeg?.recipe !== false;
      const shouldEncode = input.outputs?.ffmpeg?.encode === true;
      const writeScene = input.outputs?.hyperframes?.scene !== false;
      const outputFileName = input.outputs?.ffmpeg?.outputFileName ?? "screen-edited.mp4";
      const encodedTargetPath = validateSafeEncodeOutputPath(
        session.sessionDir,
        outputFileName,
        relInputPath,
        relEventsPath,
        shouldEncode,
        session.sessionId
      );
      const relOutputPath = path.relative(session.sessionDir, encodedTargetPath);
      const ffprobeBin = resolveFFprobeBin(this.opts.ffmpegBin, this.opts.ffprobeBin);
      let audioTrackIndices: number[] = [];
      if ((shouldEncode || (writeRecipe && manifest.audioTracks?.length)) && fs.existsSync(mediaAbsPath)) {
        try {
          audioTrackIndices = await selectExportAudioTracks(ffprobeBin, mediaAbsPath, manifest, input.outputs?.mutedAudioSources);
        } catch (err) {
          const message = err instanceof Error ? err.message : String(err);
          throw new McpToolError({
            code: err instanceof ExportSessionError ? err.code : "FFPROBE_FAILED",
            message,
            retryable: false,
            sessionId: session.sessionId,
          });
        }
      }

      const events = this.readEventsJsonl(eventsPath, session.sessionId);

      const planner = this.opts.planCameraFn ?? planCamera;
      let plan: ReturnType<typeof planCamera>;
      let timeline: ReturnType<typeof compileExportTimeline>;
      try {
        plan = planner(manifest, events, input.plannerOptions, readPrivacyTrack(session.sessionDir, manifest, events));
        plan = restoreEditedCamera(session.sessionDir, plan);
        if (shouldEncode) await verifyMaskMedia(ffprobeBin, mediaAbsPath, manifest, plan.masks);
        timeline = compileExportTimeline(manifest, plan, events, input.editOptions);
      } catch (err) {
        if (err instanceof McpToolError) {
          throw err;
        }
        const maybePlannerErr = err as Partial<Error & { code: unknown; field: unknown }>;
        if (
          err instanceof Error &&
          (err.name === "PlannerError" || err instanceof RendererError) &&
          typeof maybePlannerErr.code === "string" &&
          maybePlannerErr.code.trim().length > 0
        ) {
          const field =
            typeof maybePlannerErr.field === "string" && maybePlannerErr.field.length > 0
              ? maybePlannerErr.field
              : undefined;
          throw new McpToolError({
            code: maybePlannerErr.code,
            message: err.message,
            retryable: false,
            sessionId: session.sessionId,
            ...(field ? { details: { field } } : {}),
          });
        }
        throw err;
      }
      const cameraPlanPath = path.join(session.sessionDir, "camera_plan.json");
      const timelineProjectPath = path.join(session.sessionDir, TIMELINE_PROJECT_FILE);
      const renderInput = { manifest, plan, timeline, config: renderConfig, inputPath: relInputPath, audioTrackIndices };

      let ffmpegRecipePath: string | null = null;
      let hyperframesScenePath: string | null = null;
      let encodedVideoPath: string | null = null;

      try {
        const recipe = writeRecipe || shouldEncode
          ? await applyCameraOverlayToRecipe(buildFFmpegRecipe({ ...renderInput, outputPath: relOutputPath }),
              timeline, session.sessionDir, manifest, ffprobeBin)
          : undefined;
        const scene = writeScene ? buildHyperFramesScene(renderInput) : undefined;
        writeFileAtomic(cameraPlanPath, JSON.stringify(plan, null, 2) + "\n");
        writeFileAtomic(timelineProjectPath, JSON.stringify(timeline, null, 2) + "\n");
        if (recipe) {
          if (writeRecipe) {
            ffmpegRecipePath = path.join(session.sessionDir, "ffmpeg-recipe.json");
            writeFileAtomic(ffmpegRecipePath, JSON.stringify(recipe, null, 2) + "\n");
          }
          if (shouldEncode) {
            await this.runFFmpegEncode(session.sessionDir, recipe.args, encodedTargetPath, session.sessionId);
            encodedVideoPath = encodedTargetPath;
          }
        }

        if (scene) {
          hyperframesScenePath = path.join(session.sessionDir, "hyperframes-scene.json");
          writeFileAtomic(hyperframesScenePath, JSON.stringify(scene, null, 2) + "\n");
        }
      } catch (err) {
        if (err instanceof RendererError) {
          throw new McpToolError({
            code: err.code,
            message: err.message,
            retryable: false,
            sessionId: session.sessionId,
            ...(err.field ? { details: { field: err.field } } : {}),
          });
        }
        throw err;
      }

      return {
        sessionId: session.sessionId,
        sessionDir: session.sessionDir,
        manifestPath,
        eventsPath,
        cameraPlanPath,
        timelineProjectPath,
        ffmpegRecipePath,
        hyperframesScenePath,
        encodedVideoPath,
        durationMs: manifest.durationMs,
        sourceDurationMs: timeline.sourceDurationMs,
        editedDurationMs: timeline.outputDurationMs,
        eventCount: events.length,
        zoomSegmentCount: plan.zoomSegments.length,
        maskCount: plan.masks.length,
      };
    });
  }

  private unsupportedDisplayAction(sessionId?: string): McpToolError {
    return new McpToolError({
      code: "UNSUPPORTED_CAPTURE_MODE",
      message: "Display sessions do not support inspecting elements or sending input",
      retryable: false,
      actionEffect: "none",
      sessionId,
    });
  }

  private createExclusiveSessionDir(): { sessionId: string; sessionDir: string } {
    for (let attempt = 0; attempt < 5; attempt++) {
      const sessionId = `sess_${Date.now()}_${crypto.randomBytes(4).toString("hex")}`;
      const sessionDir = path.join(this.opts.sessionsRoot, sessionId);
      try {
        fs.mkdirSync(sessionDir, { recursive: false });
        return { sessionId, sessionDir };
      } catch (err) {
        if ((err as NodeJS.ErrnoException).code === "EEXIST") {
          continue;
        }
        throw err;
      }
    }
    throw new McpToolError({
      code: "SESSION_CONFLICT",
      message: "Could not allocate exclusive session directory",
      retryable: true,
    });
  }

  private getActiveSession(sessionId: string): RecordingSession {
    const session = this.sessions.get(sessionId);
    if (!session) {
      throw new McpToolError({
        code: "SESSION_NOT_FOUND",
        message: `Session "${sessionId}" not found`,
        retryable: false,
        sessionId,
      });
    }
    if (session.state === "stopped" || session.state === "stopping") {
      throw new McpToolError({
        code: "SESSION_ALREADY_STOPPED",
        message: `Session "${sessionId}" is already ${session.state}`,
        retryable: false,
        sessionId,
      });
    }
    if (session.state === "failed") {
      throw (
        session.fatalError ??
        new McpToolError({
          code: "CAPTURE_FATAL",
          message: `Session "${sessionId}" failed unexpectedly`,
          retryable: false,
          sessionId,
        })
      );
    }
    return session;
  }

  private assertSessionRecording(session: RecordingSession): void {
    if (session.state !== "recording") {
      if (session.state === "failed" && session.fatalError) {
        throw session.fatalError;
      }
      throw new McpToolError({
        code: "SESSION_ALREADY_STOPPED",
        message: `Session "${session.sessionId}" is in state '${session.state}'`,
        retryable: false,
        sessionId: session.sessionId,
      });
    }
  }

  private withSessionLock<T>(session: RecordingSession, fn: () => Promise<T>): Promise<T> {
    const result = session.mutexTail.then(fn, fn);
    session.mutexTail = result.then(
      () => undefined,
      () => undefined
    );
    return result;
  }

  private attachChildListeners(session: RecordingSession): void {
    const { child } = session;

    child.stdin.on("error", (err) => {
      this.opts.log(`[agent-capture stdin error ${session.sessionId}] ${err.message}`);
    });

    child.stderr.on("data", (chunk: Buffer) => {
      const text = chunk.toString("utf8");
      for (const line of text.split(/\r?\n/)) {
        const trimmed = line.trim();
        if (!trimmed) continue;
        session.stderrTail.push(trimmed);
        if (session.stderrTail.length > 20) {
          session.stderrTail.shift();
        }
        this.opts.log(`[agent-capture ${session.sessionId}] ${trimmed}`);
      }
    });

    child.stdout.on("data", (chunk: Buffer) => {
      session.stdoutBuffer += chunk.toString("utf8");
      while (true) {
        const nlIdx = session.stdoutBuffer.indexOf("\n");
        if (nlIdx === -1) break;
        const rawLine = session.stdoutBuffer.slice(0, nlIdx).trim();
        session.stdoutBuffer = session.stdoutBuffer.slice(nlIdx + 1);
        if (!rawLine) continue;
        this.handleChildStdoutLine(session, rawLine);
      }
    });

    child.on("error", (err) => {
      const fatal = new McpToolError({
        code: "CAPTURE_EXEC_FAILED",
        message: `agent-capture process error: ${err.message}`,
        retryable: false,
        sessionId: session.sessionId,
      });
      this.failSession(session, fatal);
    });

    child.on("close", (code, signal) => {
      const remaining = session.stdoutBuffer.trim();
      session.stdoutBuffer = "";
      if (remaining) {
        this.handleChildStdoutLine(session, remaining);
      }

      if (session.state === "stopping" && code === 0) {
        const fallbackManifest = path.join(session.sessionDir, "manifest.json");
        if (session.stoppedResolve && fs.existsSync(fallbackManifest)) {
          const resolve = session.stoppedResolve;
          session.stoppedResolve = undefined;
          session.stoppedReject = undefined;
          resolve({ manifestPath: fallbackManifest });
          return;
        }
      }

      if (session.state !== "stopped") {
        const detail = session.stderrTail.slice(-3).join(" | ");
        const fatal = new McpToolError({
          code: "CAPTURE_FATAL",
          message: `agent-capture exited unexpectedly (code=${String(code)}, signal=${String(signal)})${detail ? `: ${detail}` : ""}`,
          retryable: false,
          sessionId: session.sessionId,
        });
        this.failSession(session, fatal);
      }
    });
  }

  private handleChildStdoutLine(session: RecordingSession, rawLine: string): void {
    let msg: Record<string, unknown>;
    try {
      msg = JSON.parse(rawLine) as Record<string, unknown>;
    } catch {
      // Ignore non-JSON trailing lines only if stopping with legacy pretty output; otherwise log
      this.opts.log(`[agent-capture non-JSON stdout ${session.sessionId}] ${rawLine.slice(0, 160)}`);
      return;
    }

    const msgType = typeof msg.type === "string" ? msg.type : undefined;

    if (msgType === "ready" || (!msgType && msg.status === "recording")) {
      if (session.readyResolve) {
        const resolve = session.readyResolve;
        session.readyResolve = undefined;
        session.readyReject = undefined;
        resolve(msg);
      }
      return;
    }

    if (msgType === "fatal") {
      const errObj =
        msg.error && typeof msg.error === "object"
          ? (msg.error as Record<string, unknown>)
          : undefined;
      const code = typeof errObj?.code === "string" ? errObj.code : "CAPTURE_FATAL";
      const message =
        typeof errObj?.message === "string" ? errObj.message : "agent-capture reported fatal error";
      this.failSession(
        session,
        new McpToolError({
          code,
          message,
          retryable: false,
          sessionId: session.sessionId,
        })
      );
      return;
    }

    if (msgType === "result") {
      const requestId = typeof msg.requestId === "string" ? msg.requestId : undefined;
      if (!requestId) return;
      if (session.stopRequestId === requestId && msg.ok === false && session.stoppedReject) {
        const errObj =
          msg.error && typeof msg.error === "object"
            ? (msg.error as Record<string, unknown>)
            : undefined;
        const reject = session.stoppedReject;
        session.stoppedResolve = undefined;
        session.stoppedReject = undefined;
        reject(
          new McpToolError({
            code: typeof errObj?.code === "string" ? errObj.code : "CAPTURE_STOP_FAILED",
            message:
              typeof errObj?.message === "string" ? errObj.message : "agent-capture rejected stop",
            retryable: false,
            sessionId: session.sessionId,
          })
        );
        return;
      }
      const pending = session.pendingCommands.get(requestId);
      if (!pending) return;
      session.pendingCommands.delete(requestId);
      clearTimeout(pending.timer);
      pending.resolve(msg);
      return;
    }

    if (msgType === "stopped") {
      if (session.stoppedResolve) {
        const resolve = session.stoppedResolve;
        session.stoppedResolve = undefined;
        session.stoppedReject = undefined;
        resolve(msg);
      }
      return;
    }
  }

  private failSession(session: RecordingSession, err: McpToolError): void {
    if (session.state === "stopped") {
      return;
    }
    session.state = "failed";
    if (!session.fatalError) {
      session.fatalError = err;
    }
    for (const [actionId, st] of session.actionStates.entries()) {
      if (st.status === "in_flight") {
        session.actionStates.set(actionId, {
          status: "unknown",
          fingerprint: st.fingerprint,
          reason: err.message,
        });
      }
    }
    if (session.readyReject) {
      const reject = session.readyReject;
      session.readyResolve = undefined;
      session.readyReject = undefined;
      reject(err);
    }
    if (session.stoppedReject) {
      const reject = session.stoppedReject;
      session.stoppedResolve = undefined;
      session.stoppedReject = undefined;
      reject(err);
    }
    for (const [reqId, pending] of session.pendingCommands.entries()) {
      clearTimeout(pending.timer);
      pending.reject(err);
      session.pendingCommands.delete(reqId);
    }
  }

  private async sendSessionCommand(
    session: RecordingSession,
    payload: Record<string, unknown>
  ): Promise<Record<string, unknown>> {
    if (session.child.exitCode !== null || !session.child.stdin.writable) {
      throw (
        session.fatalError ??
        new McpToolError({
          code: "CAPTURE_FATAL",
          message: "agent-capture stdin is closed",
          retryable: false,
          sessionId: session.sessionId,
        })
      );
    }

    const requestId = `req_${++session.reqSeq}_${crypto.randomBytes(3).toString("hex")}`;
    const line = JSON.stringify({ requestId, ...payload }) + "\n";

    const response = await new Promise<Record<string, unknown>>((resolve, reject) => {
      const timer = setTimeout(() => {
        session.pendingCommands.delete(requestId);
        reject(
          new McpToolError({
            code: "CAPTURE_TIMEOUT",
            message: `Timed out waiting for agent-capture result for op '${String(payload.op)}'`,
            retryable: true,
            sessionId: session.sessionId,
          })
        );
      }, this.opts.commandTimeoutMs);

      session.pendingCommands.set(requestId, { resolve, reject, timer });
      session.child.stdin.write(line, "utf8", (writeErr) => {
        if (writeErr) {
          const pending = session.pendingCommands.get(requestId);
          if (pending) {
            session.pendingCommands.delete(requestId);
            clearTimeout(pending.timer);
            reject(
              new McpToolError({
                code: "CAPTURE_FATAL",
                message: `Failed writing to agent-capture stdin: ${writeErr.message}`,
                retryable: false,
                sessionId: session.sessionId,
              })
            );
          }
        }
      });
    });

    if (response.ok === false) {
      const errObj =
        response.error && typeof response.error === "object"
          ? (response.error as Record<string, unknown>)
          : undefined;
      const code = typeof errObj?.code === "string" ? errObj.code : "CAPTURE_COMMAND_FAILED";
      const message =
        typeof errObj?.message === "string"
          ? errObj.message
          : `agent-capture rejected op '${String(payload.op)}'`;
      const rawEffect = errObj?.actionEffect;
      const actionEffect: ActionEffect | undefined =
        rawEffect === "none" ||
        rawEffect === "partial" ||
        rawEffect === "applied" ||
        rawEffect === "unknown"
          ? rawEffect
          : undefined;
      const retryable =
        (code === "STALE_GEOMETRY" || code === "GEOMETRY_PENDING_FRAME") &&
        (payload.op !== "act" || actionEffect === "none");
      throw new McpToolError(
        {
          code,
          message,
          retryable,
          sessionId: session.sessionId,
          ...(actionEffect !== undefined ? { actionEffect } : {}),
        },
        { rejectedByDevice: true }
      );
    }

    return response.data && typeof response.data === "object"
      ? (response.data as Record<string, unknown>)
      : {};
  }

  private async sendStopAndAwaitStopped(session: RecordingSession): Promise<Record<string, unknown>> {
    if (session.child.exitCode !== null) {
      const fallbackManifest = path.join(session.sessionDir, "manifest.json");
      if (session.child.exitCode === 0 && fs.existsSync(fallbackManifest)) {
        return { manifestPath: fallbackManifest };
      }
      throw (
        session.fatalError ??
        new McpToolError({
          code: "CAPTURE_FATAL",
          message: "agent-capture exited before stop",
          retryable: false,
          sessionId: session.sessionId,
        })
      );
    }

    const requestId = `req_${++session.reqSeq}_${crypto.randomBytes(3).toString("hex")}`;
    session.stopRequestId = requestId;
    const stoppedPromise = new Promise<Record<string, unknown>>((resolve, reject) => {
      const timer = setTimeout(() => {
        session.stoppedResolve = undefined;
        session.stoppedReject = undefined;
        terminateChildGracefully(session.child);
        reject(
          new McpToolError({
            code: "CAPTURE_TIMEOUT",
            message: `Timed out waiting for agent-capture stopped event after ${this.opts.commandTimeoutMs}ms`,
            retryable: true,
            sessionId: session.sessionId,
          })
        );
      }, this.opts.commandTimeoutMs);

      session.stoppedResolve = (data) => {
        clearTimeout(timer);
        resolve(data);
      };
      session.stoppedReject = (err) => {
        clearTimeout(timer);
        reject(err);
      };
    });

    const stopLine = JSON.stringify({ requestId, op: "stop" }) + "\n";
    session.child.stdin.write(stopLine, "utf8", (writeErr) => {
      if (writeErr && session.stoppedReject) {
        session.stoppedReject(
          new McpToolError({
            code: "CAPTURE_FATAL",
            message: `Failed writing stop command: ${writeErr.message}`,
            retryable: false,
            sessionId: session.sessionId,
          })
        );
      }
    });

    return stoppedPromise;
  }

  private readEventsJsonl(eventsPath: string, sessionId: string): FocusEvent[] {
    if (!fs.existsSync(eventsPath)) {
      throw new McpToolError({ code: "INVALID_SESSION_EVENTS", message: "找不到录制事件文件，无法验证脱敏轨", retryable: false, sessionId });
    }
    const raw = fs.readFileSync(eventsPath, "utf8");
    const events: FocusEvent[] = [];
    const lines = raw.split(/\r?\n/);
    for (let i = 0; i < lines.length; i++) {
      const trimmed = lines[i].trim();
      if (!trimmed) continue;
      try {
        events.push(JSON.parse(trimmed) as FocusEvent);
      } catch (err) {
        throw new McpToolError({
          code: "INVALID_SESSION_EVENTS",
          message: `Corrupted events.jsonl at line ${i + 1}: ${err instanceof Error ? err.message : String(err)}`,
          retryable: false,
          sessionId,
        });
      }
    }
    return events;
  }

  private async runCaptureJson<T>(args: string[], opLabel: string): Promise<T> {
    const stdout = await new Promise<string>((resolve, reject) => {
      let child: ChildProcessByStdio<null, Readable, Readable>;
      try {
        child = spawn(this.opts.agentCaptureBin, args, {
          stdio: ["ignore", "pipe", "pipe"],
        });
      } catch (err) {
        reject(
          new McpToolError({
            code: "CAPTURE_EXEC_FAILED",
            message: `Failed to spawn agent-capture (${opLabel}): ${err instanceof Error ? err.message : String(err)}`,
            retryable: false,
          })
        );
        return;
      }

      const outChunks: Buffer[] = [];
      const errChunks: Buffer[] = [];
      let settled = false;

      const timer = setTimeout(() => {
        if (settled) return;
        settled = true;
        try {
          child.kill("SIGKILL");
        } catch {
          // Ignore kill error
        }
        reject(
          new McpToolError({
            code: "CAPTURE_TIMEOUT",
            message: `agent-capture ${opLabel} timed out after ${this.opts.commandTimeoutMs}ms`,
            retryable: true,
          })
        );
      }, this.opts.commandTimeoutMs);

      child.stdout.on("data", (c: Buffer) => outChunks.push(c));
      child.stderr.on("data", (c: Buffer) => errChunks.push(c));
      child.on("error", (err) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        reject(
          new McpToolError({
            code: "CAPTURE_EXEC_FAILED",
            message: `agent-capture ${opLabel} error: ${err.message}`,
            retryable: false,
          })
        );
      });
      child.on("close", (code) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        const stdoutText = Buffer.concat(outChunks).toString("utf8");
        const stderrText = Buffer.concat(errChunks).toString("utf8").trim();
        if (code !== 0) {
          reject(
            new McpToolError({
              code: "CAPTURE_EXEC_FAILED",
              message: `agent-capture ${opLabel} exited with code ${String(code)}${stderrText ? `: ${stderrText}` : ""}`,
              retryable: false,
            })
          );
          return;
        }
        resolve(stdoutText);
      });
    });

    try {
      return JSON.parse(stdout) as T;
    } catch (err) {
      throw new McpToolError({
        code: "CAPTURE_EXEC_FAILED",
        message: `agent-capture ${opLabel} returned invalid JSON: ${err instanceof Error ? err.message : String(err)}`,
        retryable: false,
      });
    }
  }

  private async runFFmpegEncode(
    sessionDir: string,
    recipeArgs: string[],
    finalOutputPath: string,
    sessionId: string
  ): Promise<void> {
    const tmpName = `.${path.basename(finalOutputPath, ".mp4")}.tmp.${process.pid}.${crypto.randomBytes(4).toString("hex")}.mp4`;
    const tmpAbsPath = path.join(sessionDir, tmpName);
    const encodeArgs = [...recipeArgs.slice(0, -1), tmpName];
    let graphPath: string | undefined;

    try {
      graphPath = writeLongFFmpegFilterScript(encodeArgs, sessionDir, tmpName);
      await new Promise<void>((resolve, reject) => {
        let child: ChildProcessByStdio<null, Readable, Readable>;
        try {
          child = spawn(this.opts.ffmpegBin, encodeArgs, {
            cwd: sessionDir,
            stdio: ["ignore", "pipe", "pipe"],
          });
        } catch (err) {
          reject(
            new McpToolError({
              code: "FFMPEG_FAILED",
              message: `Failed to spawn ffmpeg: ${err instanceof Error ? err.message : String(err)}`,
              retryable: true,
              sessionId,
            })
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
            new McpToolError({
              code: "FFMPEG_TIMEOUT",
              message: `FFmpeg encode timed out after ${this.opts.encodeTimeoutMs}ms`,
              retryable: true,
              sessionId,
            })
          );
        }, this.opts.encodeTimeoutMs);

        child.stdout.resume();
        child.stderr.on("data", (c: Buffer) => errChunks.push(c));
        child.on("error", (err) => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          reject(
            new McpToolError({
              code: "FFMPEG_FAILED",
              message: `FFmpeg error: ${err.message}`,
              retryable: true,
              sessionId,
            })
          );
        });
        child.on("close", (code) => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          if (code !== 0) {
            const stderrText = Buffer.concat(errChunks).toString("utf8").trim();
            reject(
              new McpToolError({
                code: "FFMPEG_FAILED",
                message: `FFmpeg exited with code ${String(code)}${stderrText ? `: ${stderrText.slice(-300)}` : ""}`,
                retryable: true,
                sessionId,
              })
            );
            return;
          }
          resolve();
        });
      });

      fs.mkdirSync(path.dirname(finalOutputPath), { recursive: true });
      try {
        fs.linkSync(tmpAbsPath, finalOutputPath);
        fs.rmSync(tmpAbsPath, { force: true });
      } catch (linkErr) {
        if ((linkErr as NodeJS.ErrnoException).code === "EEXIST") {
          throw new McpToolError({
            code: "OUTPUT_FILE_EXISTS",
            message: `Output target "${path.relative(sessionDir, finalOutputPath)}" already exists; refusing to overwrite`,
            retryable: false,
            sessionId,
          });
        }
        throw linkErr;
      }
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
}
