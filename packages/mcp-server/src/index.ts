#!/usr/bin/env node
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";
import { CLICK_EFFECT_STYLES, RendererError } from "@agent-screen-studio/renderer";
import { CAMERA_STYLE_PRESETS, type planCamera } from "@agent-screen-studio/planner";
import { z } from "zod";
import { McpToolError, SessionManager } from "./session-manager.js";

export {
  McpToolError,
  SessionManager,
  type ActionEffect,
  type McpToolErrorPayload,
} from "./session-manager.js";
export {
  ExportSessionError,
  exportSessionDirectory,
  type ExportSessionOptions,
  type ExportSessionResult,
} from "./export-session.js";

export interface CreateServerOptions {
  agentCaptureBin?: string;
  sessionsRoot?: string;
  ffmpegBin?: string;
  ffprobeBin?: string;
  readyTimeoutMs?: number;
  commandTimeoutMs?: number;
  encodeTimeoutMs?: number;
  log?: (message: string) => void;
  planCameraFn?: typeof planCamera;
}

const DEFAULT_REPO_ROOT = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "../../.."
);

const rectBoxSchema = z
  .object({
    x: z.number().min(0).max(1),
    y: z.number().min(0).max(1),
    w: z.number().gt(0).max(1),
    h: z.number().gt(0).max(1),
  })
  .refine((r) => r.x + r.w <= 1.0001 && r.y + r.h <= 1.0001, {
    message: "Normalized rect box must fit within [0, 1]",
  });

const point2DSchema = z.object({
  x: z.number().finite(),
  y: z.number().finite(),
});

const targetSchema = z
  .object({
    bbox: rectBoxSchema.optional(),
    point: point2DSchema.optional(),
    space: z.enum(["window_norm", "screen"]).optional(),
  })
  .superRefine((val, ctx) => {
    if (!val.bbox && !val.point) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        message: "target must include at least one of 'bbox' or 'point'",
      });
    }
    const space = val.space ?? "window_norm";
    if (space === "window_norm" && val.point) {
      if (val.point.x < 0 || val.point.x > 1 || val.point.y < 0 || val.point.y > 1) {
        ctx.addIssue({
          code: z.ZodIssueCode.custom,
          path: ["point"],
          message: "target.point coordinates must be within [0, 1] when space='window_norm'",
        });
      }
    }
  });

const actionSchema = z
  .object({
    type: z.enum(["move", "click", "right_click", "type", "scroll"]),
    text: z.string().optional(),
    deltaY: z.number().int().optional(),
    durationMs: z.number().int().min(0).max(5000).optional(),
  })
  .superRefine((val, ctx) => {
    if (val.type === "type" && (!val.text || val.text.length === 0)) {
      ctx.addIssue({
        code: z.ZodIssueCode.custom,
        path: ["text"],
        message: "action.text is required when action.type='type'",
      });
    }
  });

function toToolSuccess(payload: unknown): CallToolResult {
  return {
    content: [{ type: "text", text: JSON.stringify(payload) }],
  };
}

interface StructuredDomainError extends Error {
  code: string;
  field?: string;
  retryable?: boolean;
}

function isStructuredDomainError(err: unknown): err is StructuredDomainError {
  if (!(err instanceof Error)) return false;
  const candidate = err as Partial<StructuredDomainError>;
  if (typeof candidate.code !== "string" || candidate.code.trim().length === 0) {
    return false;
  }
  return (
    err instanceof RendererError ||
    err.name === "PlannerError" ||
    err.name === "RendererError"
  );
}

/** Converts thrown MCP, Planner, Renderer, or unexpected errors into MCP tool error responses. */
export function toToolErrorResult(err: unknown, sessionId?: string): CallToolResult {
  if (err instanceof McpToolError) {
    return {
      isError: true,
      content: [{ type: "text", text: JSON.stringify(err.toPayload()) }],
    };
  }
  if (isStructuredDomainError(err)) {
    const field = typeof err.field === "string" && err.field.length > 0 ? err.field : undefined;
    return {
      isError: true,
      content: [
        {
          type: "text",
          text: JSON.stringify({
            code: err.code,
            message: err.message,
            retryable: typeof err.retryable === "boolean" ? err.retryable : false,
            ...(sessionId ? { sessionId } : {}),
            ...(field ? { details: { field } } : {}),
          }),
        },
      ],
    };
  }
  return {
    isError: true,
    content: [
      {
        type: "text",
        text: JSON.stringify({
          code: "INTERNAL_ERROR",
          message: err instanceof Error ? err.message : String(err),
          retryable: false,
          ...(sessionId ? { sessionId } : {}),
        }),
      },
    ],
  };
}

async function runTool(
  sessionId: string | undefined,
  fn: () => Promise<unknown>
): Promise<CallToolResult> {
  try {
    const result = await fn();
    return toToolSuccess(result);
  } catch (err) {
    return toToolErrorResult(err, sessionId);
  }
}

export interface AgentScreenStudioMcpInstance {
  server: McpServer;
  manager: SessionManager;
}

/** Creates and configures the Stdio MCP server with the 7 capture/action/plan tools. */
export function createAgentScreenStudioServer(
  options: CreateServerOptions = {}
): AgentScreenStudioMcpInstance {
  const log = options.log ?? ((msg: string) => console.error(msg));
  const agentCaptureBin =
    options.agentCaptureBin ??
    process.env.AGENT_CAPTURE_BIN ??
    path.resolve(DEFAULT_REPO_ROOT, "native/.build/debug/agent-capture");
  const sessionsRoot =
    options.sessionsRoot ??
    process.env.SESSIONS_DIR ??
    path.resolve(DEFAULT_REPO_ROOT, "sessions");
  const ffmpegBin = options.ffmpegBin ?? process.env.FFMPEG_BIN ?? "ffmpeg";
  const ffprobeBin = options.ffprobeBin ?? process.env.FFPROBE_BIN;

  const manager = new SessionManager({
    agentCaptureBin,
    sessionsRoot,
    ffmpegBin,
    ffprobeBin,
    readyTimeoutMs: options.readyTimeoutMs,
    commandTimeoutMs: options.commandTimeoutMs ?? 15_000,
    encodeTimeoutMs: options.encodeTimeoutMs ?? 120_000,
    log,
    planCameraFn: options.planCameraFn,
  });

  const server = new McpServer({
    name: "agent-screen-studio",
    version: "0.1.0",
  });

  const originalClose = server.close.bind(server);
  server.close = async () => {
    await manager.dispose();
    await originalClose();
  };

  // 1. check_permissions
  server.registerTool(
    "check_permissions",
    {
      description:
        "Check macOS Screen Recording and Accessibility permissions required by agent-capture.",
      inputSchema: {},
    },
    async () => runTool(undefined, () => manager.checkPermissions())
  );

  // 2. list_windows
  server.registerTool(
    "list_windows",
    {
      description: "List capturable macOS windows and, when requested, displays.",
      inputSchema: {
        app: z.string().min(1).optional(),
        includeDisplays: z.boolean().optional(),
      },
    },
    async (args) => runTool(undefined, () => manager.listWindows(args.app, args.includeDisplays))
  );

  // 3. inspect_window_elements
  server.registerTool(
    "inspect_window_elements",
    {
      description:
        "Inspect Accessibility UI elements for a window (uses active recording session stdin when sessionId is passed, or read-only inspect-ax otherwise).",
      inputSchema: {
        windowId: z.number().int().positive(),
        sessionId: z.string().min(1).optional(),
        query: z.string().optional(),
        maxDepth: z.number().int().min(1).max(32).optional(),
        limit: z.number().int().min(1).max(1000).optional(),
      },
    },
    async (args) =>
      runTool(args.sessionId, () =>
        manager.inspectWindowElements({
          windowId: args.windowId,
          sessionId: args.sessionId,
          query: args.query,
          maxDepth: args.maxDepth,
          limit: args.limit,
        })
      )
  );

  // 4. start_recording
  server.registerTool(
    "start_recording",
    {
      description:
        "Start recording exactly one window or display. Audio is off by default; opt in with systemAudio and/or microphone. microphone=true requires a device ID from list-microphones as microphoneDeviceId. Input actions are available only in window mode.",
      inputSchema: {
        windowId: z.number().int().positive().max(0xffffffff).optional(),
        displayId: z.number().int().positive().max(0xffffffff).optional(),
        fps: z.number().int().min(1).max(120).optional(),
        allowInput: z.boolean().optional(),
        hideCursor: z.boolean().optional(),
        systemAudio: z.boolean().optional(),
        microphone: z.boolean().optional(),
        microphoneDeviceId: z.string().min(1).optional(),
        cameraDeviceId: z.string().min(1).optional().describe("Optional camera ID from agent-capture list-cameras --json. Camera recording is off unless selected."),
      },
    },
    async (args) =>
      runTool(undefined, () =>
        manager.startRecording({
          windowId: args.windowId,
          displayId: args.displayId,
          fps: args.fps ?? 60,
          allowInput: args.allowInput ?? false,
          hideCursor: args.hideCursor ?? true,
          systemAudio: args.systemAudio ?? false,
          microphone: args.microphone ?? false,
          microphoneDeviceId: args.microphoneDeviceId,
          cameraDeviceId: args.cameraDeviceId,
        })
      )
  );

  // 5. perform_action_with_focus
  server.registerTool(
    "perform_action_with_focus",
    {
      description:
        "Perform an idempotent, geometry-checked input action wrapped with pre_focus and action_commit focus events.",
      inputSchema: {
        sessionId: z.string().min(1),
        actionId: z.string().min(1),
        expectedGeometryEpoch: z.number().int().nonnegative().optional(),
        target: targetSchema,
        action: actionSchema,
        semanticLabel: z.string().optional(),
      },
    },
    async (args) =>
      runTool(args.sessionId, () =>
        manager.performActionWithFocus({
          sessionId: args.sessionId,
          actionId: args.actionId,
          expectedGeometryEpoch: args.expectedGeometryEpoch,
          target: args.target,
          action: args.action,
          semanticLabel: args.semanticLabel,
        })
      )
  );

  // 6. mark_focus
  server.registerTool(
    "mark_focus",
    {
      description:
        "Emit a semantic focus/mask/overview/post_settled marker event into an active recording session.",
      inputSchema: {
        sessionId: z.string().min(1),
        expectedGeometryEpoch: z.number().int().nonnegative().optional(),
        phase: z.enum(["mark", "overview", "mask", "post_settled"]),
        actionId: z.string().min(1).optional(),
        bbox: rectBoxSchema.optional(),
        semanticLabel: z.string().optional(),
      },
    },
    async (args) =>
      runTool(args.sessionId, () =>
        manager.markFocus({
          sessionId: args.sessionId,
          expectedGeometryEpoch: args.expectedGeometryEpoch,
          phase: args.phase,
          actionId: args.actionId,
          bbox: args.bbox,
          semanticLabel: args.semanticLabel,
        })
      )
  );

  // 7. stop_and_plan
  server.registerTool(
    "stop_and_plan",
    {
      description:
        "Stop recording, compile a camera plan and timeline project, and optionally encode the edited MP4.",
      inputSchema: {
        sessionId: z.string().min(1),
        plannerOptions: z
          .object({
            leadInMs: z.number().positive().optional(),
            transitionMs: z.number().positive().optional(),
            defaultHoldMs: z.number().positive().optional(),
            holdAfterSettledMs: z.number().positive().optional(),
            mergeGapMs: z.number().nonnegative().optional(),
            minZoom: z.number().min(1).optional(),
            maxZoom: z.number().min(1).optional(),
            cameraStyle: z.enum(CAMERA_STYLE_PRESETS).optional(),
          })
          .optional(),
        editOptions: z.object({
          autoTrimIdle: z.boolean().optional(),
          idleSpeedup: z.union([z.literal(false), z.number().min(1.5).max(2.5)]).optional(),
          trimStartMs: z.number().nonnegative().optional(),
          trimEndMs: z.number().positive().optional(),
          sourceRanges: z.array(z.object({ startMs: z.number().int().nonnegative(), endMs: z.number().int().positive(),
            speed: z.number().min(0.5).max(2).optional(), look: z.enum(["none", "mono", "warm", "cool"]).optional() })).min(1).max(64).optional(),
        }).optional(),
        outputs: z
          .object({
            mutedAudioSources: z.array(z.enum(["system", "microphone"])).max(2).optional(),
            renderConfig: z
              .object({
                width: z.number().int().positive().optional(),
                height: z.number().int().positive().optional(),
                fps: z.number().positive().optional(),
                background: z.string().optional(),
                paddingRatio: z.number().min(0).max(0.45).optional(),
                cornerRadiusPx: z.number().min(0).optional(),
                motionBlurStrength: z.number().min(0).max(1).optional(),
                showFakeCursor: z.boolean().optional(),
                showClickEffects: z.boolean().optional(),
                clickEffectStyle: z.enum(CLICK_EFFECT_STYLES).optional(),
                wallpaper: z.union([
                  z.enum(["none", "midnight", "aurora", "sunset", "ocean", "graphite", "dawn"]),
                  z.object({
                    type: z.literal("gradient"),
                    from: z.string().regex(/^#[0-9a-f]{6}$/i),
                    to: z.string().regex(/^#[0-9a-f]{6}$/i),
                    angleDeg: z.number().finite().optional(),
                  }),
                ]).optional(),
              })
              .optional(),
            ffmpeg: z
              .object({
                recipe: z.boolean().optional(),
                encode: z.boolean().optional(),
                outputFileName: z.string().min(1).optional(),
              })
              .optional(),
            hyperframes: z
              .object({
                scene: z.boolean().optional(),
              })
              .optional(),
          })
          .optional(),
      },
    },
    async (args) =>
      runTool(args.sessionId, () =>
        manager.stopAndPlan({
          sessionId: args.sessionId,
          plannerOptions: args.plannerOptions,
          editOptions: args.editOptions,
          outputs: args.outputs,
        })
      )
  );

  return { server, manager };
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

if (isMainEntrypoint()) {
  const { server } = createAgentScreenStudioServer();
  const transport = new StdioServerTransport();

  const handleSignal = () => {
    server
      .close()
      .catch((err) => {
        console.error(`[agent-screen-studio-mcp] shutdown error: ${String(err)}`);
      })
      .finally(() => {
        process.exit(0);
      });
  };
  process.on("SIGINT", handleSignal);
  process.on("SIGTERM", handleSignal);

  server.connect(transport).catch((err) => {
    console.error(`[agent-screen-studio-mcp] fatal startup error: ${String(err)}`);
    process.exit(1);
  });
}
