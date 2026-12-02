import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { fileURLToPath } from "node:url";
import { RendererError } from "@agent-screen-studio/renderer";
import { applyEditorCameraPlanOverride } from "./export-session.js";
import {
  ExportSessionError,
  createAgentScreenStudioServer,
  exportSessionDirectory,
  toToolErrorResult,
} from "./index.js";

test("edited camera plan replaces only zoom segments in the fresh export plan", () => {
  const fresh = {
    schemaVersion: 1 as const, sessionId: "s", durationMs: 5000, fps: 30,
    zoomSegments: [{ id: "new-auto", startMs: 0, endMs: 500, reason: "auto", triggerActionIds: [], points: [] }],
    cursorTrack: [], masks: [],
  };
  const edited = [{ id: "manual-left", startMs: 100, endMs: 900, reason: "manual", triggerActionIds: [], points: [] }];
  const saved = { ...fresh, editorCameraPlanOverride: true, zoomSegments: edited };
  const result = applyEditorCameraPlanOverride(fresh, saved);
  assert.deepEqual(result.zoomSegments, edited);
  assert.deepEqual(result.cursorTrack, fresh.cursorTrack);
  assert.deepEqual(result.masks, fresh.masks);
  assert.equal((result as typeof result & { editorCameraPlanOverride?: boolean }).editorCameraPlanOverride, true);
  assert.deepEqual(applyEditorCameraPlanOverride(fresh, { zoomSegments: edited }), fresh);
  assert.throws(() => applyEditorCameraPlanOverride(fresh, { editorCameraPlanOverride: true }), ExportSessionError);
  assert.throws(() => applyEditorCameraPlanOverride(fresh, { ...saved, sessionId: "other" }), ExportSessionError);
});

function createFakeAgentCaptureScript(dir: string): string {
  const scriptPath = path.join(dir, "fake-agent-capture.mjs");
  const script = `#!/usr/bin/env node
import fs from "node:fs";
import path from "node:path";
import readline from "node:readline";

const args = process.argv.slice(2);
const cmd = args[0];

function argVal(flag) {
  const i = args.indexOf(flag);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : undefined;
}

const mode = process.env.FAKE_CAPTURE_MODE || "normal";
const logPath = process.env.FAKE_CAPTURE_LOG;
function appendLog(entry) {
  if (logPath) {
    fs.appendFileSync(logPath, JSON.stringify(entry) + "\\n");
  }
}

if (cmd === "permissions") {
  process.stdout.write(JSON.stringify({ screenRecording: true, accessibility: true }) + "\\n");
  process.exit(0);
}

if (cmd === "list-windows") {
  const app = argVal("--app");
  const all = [
    {
      windowId: 101,
      pid: 4242,
      appName: "Notes",
      bundleId: "com.apple.Notes",
      title: "Demo Note",
      bounds: { x: 100, y: 100, w: 640, h: 360 },
      isOnScreen: true,
      layer: 0
    },
    {
      windowId: 202,
      pid: 5151,
      appName: "Terminal",
      bundleId: "com.apple.Terminal",
      title: "zsh",
      bounds: { x: 50, y: 50, w: 800, h: 500 },
      isOnScreen: true,
      layer: 0
    }
  ];
  const filtered = app ? all.filter((w) => w.appName.toLowerCase().includes(app.toLowerCase())) : all;
  process.stdout.write(JSON.stringify(filtered) + "\\n");
  process.exit(0);
}

const display = {
  displayId: 55, bounds: { x: -640, y: 0, w: 640, h: 360 },
  pixelWidth: 1280, pixelHeight: 720, scaleFactor: 2, isMain: false
};
if (cmd === "list-displays") {
  process.stdout.write(JSON.stringify([display]) + "\\n");
  process.exit(0);
}

if (cmd === "inspect-ax") {
  const pid = Number(argVal("--pid"));
  const wid = Number(argVal("--window-id") || "0");
  appendLog({ cmd: "inspect-ax", pid, wid, query: argVal("--query") || null });
  process.stdout.write(JSON.stringify([
    {
      role: "AXButton",
      title: "Submit",
      identifier: "btn_submit",
      bounds: { x: 420, y: 200, w: 96, h: 36 },
      normalizedBounds: { x: 0.5, y: 0.28, w: 0.15, h: 0.1 }
    }
  ]) + "\\n");
  process.exit(0);
}

if (cmd === "record") {
  appendLog({ cmd: "record-start", args });
  const displayId = argVal("--display-id");
  const windowId = displayId === undefined ? Number(argVal("--window-id")) : 0;
  const outDir = argVal("--out");
  const fps = Number(argVal("--fps") || "60");
  const hideCursor = argVal("--hide-cursor") !== "false";
  const sessionId = path.basename(outDir);

  if (mode === "fatal_on_start") {
    process.stdout.write(JSON.stringify({
      type: "fatal",
      error: { code: "WINDOW_NOT_CAPTURABLE", message: "Simulated start failure" }
    }) + "\\n");
    process.exit(1);
  }

  if (mode === "timeout_on_start") {
    setTimeout(() => process.exit(0), 5000);
    process.stdin.resume();
    // Never emit ready
  } else {
    fs.mkdirSync(path.join(outDir, "media"), { recursive: true });
    const eventsPath = path.join(outDir, "events.jsonl");
    fs.writeFileSync(eventsPath, "");

    const mediaStub = process.env.FAKE_MEDIA_SOURCE;
    const mediaTarget = path.join(outDir, "media/screen.mov");
    if (mediaStub && fs.existsSync(mediaStub)) {
      fs.copyFileSync(mediaStub, mediaTarget);
    } else {
      fs.writeFileSync(mediaTarget, Buffer.from("fake-mov"));
    }

    let geometryEpoch = 1;
    let seq = 0;

    if (mode === "legacy_ready") {
      process.stdout.write(JSON.stringify({
        status: "recording",
        windowId: String(windowId),
        outDir
      }) + "\\n");
    } else {
      process.stdout.write(JSON.stringify({
        type: "ready",
        status: "recording",
        protocolVersion: 1,
        sessionId,
        windowId,
        ...(displayId === undefined ? {} : { captureMode: "display", displayId: Number(displayId) }),
        outDir,
        geometryEpoch,
        scaleFactor: 2.0
      }) + "\\n");
    }

    const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
    rl.on("line", (line) => {
      const trimmed = line.trim();
      if (!trimmed) return;
      const msg = JSON.parse(trimmed);
      appendLog({ cmd: "record-op", sessionId, ...msg });

      if (msg.op === "inspect") {
        process.stdout.write(JSON.stringify({
          type: "result",
          requestId: msg.requestId,
          ok: true,
          data: {
            geometryEpoch,
            windowBounds: { x: 100, y: 100, w: 640, h: 360 },
            nodes: [
              {
                role: "AXButton",
                title: "Save",
                bounds: { x: 548, y: 316, w: 96, h: 36 },
                normalizedBounds: { x: 0.7, y: 0.6, w: 0.15, h: 0.1 }
              }
            ]
          }
        }) + "\\n");
        return;
      }

      if (msg.op === "act") {
        if (msg.expectedGeometryEpoch !== undefined && msg.expectedGeometryEpoch !== geometryEpoch) {
          process.stdout.write(JSON.stringify({
            type: "result",
            requestId: msg.requestId,
            ok: false,
            error: {
              code: "STALE_GEOMETRY",
              message: "Geometry epoch mismatch",
              actionEffect: "none"
            }
          }) + "\\n");
          return;
        }
        if (mode === "act_timeout") {
          // Simulate lost/delayed act response while process stays alive
          return;
        }
        if (mode === "act_disconnect") {
          process.exit(1);
        }
        if (mode === "act_input_failed_unproven") {
          process.stdout.write(JSON.stringify({
            type: "result",
            requestId: msg.requestId,
            ok: false,
            error: {
              code: "INPUT_FAILED",
              message: "Simulated generic input failure without actionEffect"
            }
          }) + "\\n");
          return;
        }
        if (mode === "act_input_failed_partial") {
          process.stdout.write(JSON.stringify({
            type: "result",
            requestId: msg.requestId,
            ok: false,
            error: {
              code: "INPUT_FAILED",
              message: "Chunked typeText failed after sending first 16 chars",
              actionEffect: "partial"
            }
          }) + "\\n");
          return;
        }
        const normPoint = msg.space === "screen"
          ? { x: Number(((msg.x - 100) / 640).toFixed(4)), y: Number(((msg.y - 100) / 360).toFixed(4)) }
          : { x: msg.x, y: msg.y };
        process.stdout.write(JSON.stringify({
          type: "result",
          requestId: msg.requestId,
          ok: true,
          data: {
            geometryEpoch,
            actionResult: { ok: true, action: msg.action, hostTimeNs: 2500000000, point: { x: 596, y: 334 } },
            normalizedPoint: normPoint
          }
        }) + "\\n");
        return;
      }

      if (msg.op === "event") {
        if (msg.phase === "action_commit" && mode === "commit_stale_geometry") {
          process.stdout.write(JSON.stringify({
            type: "result",
            requestId: msg.requestId,
            ok: false,
            error: {
              code: "STALE_GEOMETRY",
              message: "Window moved immediately after act",
              actionEffect: "none"
            }
          }) + "\\n");
          return;
        }
        if (msg.phase === "action_commit" && mode === "commit_pending_frame") {
          process.stdout.write(JSON.stringify({
            type: "result",
            requestId: msg.requestId,
            ok: false,
            error: {
              code: "GEOMETRY_PENDING_FRAME",
              message: "Awaiting frame confirmation after act",
              actionEffect: "none"
            }
          }) + "\\n");
          return;
        }
        if (msg.phase === "action_commit" && mode === "commit_timeout") {
          // Simulate lost/delayed action_commit receipt after act succeeded
          return;
        }
        if (msg.expectedGeometryEpoch !== undefined && msg.expectedGeometryEpoch !== geometryEpoch) {
          process.stdout.write(JSON.stringify({
            type: "result",
            requestId: msg.requestId,
            ok: false,
            error: {
              code: "STALE_GEOMETRY",
              message: "Geometry epoch mismatch",
              actionEffect: "none"
            }
          }) + "\\n");
          return;
        }
        seq += 1;
        const ptsUs = seq * 400000;
        const ev = {
          seq,
          actionId: msg.actionId || ("ev_" + seq),
          phase: msg.phase,
          hostTimeNs: 1000000000 + ptsUs * 1000,
          ptsUs,
          geometryEpoch,
          space: msg.space || "window_norm",
          bbox: msg.bbox ?? null,
          cursor: msg.cursor ?? null,
          click: msg.click ?? null,
          semanticLabel: msg.semanticLabel ?? null
        };
        fs.appendFileSync(eventsPath, JSON.stringify(ev) + "\\n");
        process.stdout.write(JSON.stringify({
          type: "result",
          requestId: msg.requestId,
          ok: true,
          data: { geometryEpoch, event: ev }
        }) + "\\n");
        return;
      }

      if (msg.op === "stop") {
        const manifest = {
          schemaVersion: 1,
          sessionId,
          createdAt: "2026-11-29T08:00:00Z",
          anchorHostTimeNs: 1000000000,
          durationMs: 4000,
          durationUs: 4000000,
          fps,
          sourceWidth: 640,
          sourceHeight: 360,
          scaleFactor: 2,
          showsCursor: !hideCursor,
          mediaPath: "media/screen.mov",
          eventsPath: "events.jsonl",
          ...(displayId === undefined ? {} : { captureMode: "display", display, excludedBundleIds: [] }),
          geometryEpochs: [
            { geometryEpoch: 1, startPtsUs: 0, bounds: { x: 100, y: 100, w: 640, h: 360 }, scaleFactor: 2 }
          ],
          window: {
            windowId,
            pid: displayId === undefined ? 4242 : 0,
            appName: displayId === undefined ? "Notes" : "Display 55",
            title: displayId === undefined ? "Demo Note" : "Display 55",
            bounds: displayId === undefined ? { x: 100, y: 100, w: 640, h: 360 } : display.bounds,
            isOnScreen: true,
            layer: 0
          }
        };
        const manifestPath = path.join(outDir, "manifest.json");
        fs.writeFileSync(manifestPath, JSON.stringify(manifest, null, 2));
        process.stdout.write(JSON.stringify({
          type: "stopped",
          sessionId,
          manifestPath,
          manifest
        }) + "\\n");
        process.exit(0);
      }
    });
  }
}
`;
  fs.writeFileSync(scriptPath, script, { mode: 0o755 });
  return scriptPath;
}

function parseToolText(res: { content: Array<{ type: string; text?: string }> }): Record<string, unknown> {
  const first = res.content[0];
  assert.ok(first && first.type === "text" && typeof first.text === "string");
  return JSON.parse(first.text) as Record<string, unknown>;
}

async function connectTestClient(options: Parameters<typeof createAgentScreenStudioServer>[0]) {
  const { server } = createAgentScreenStudioServer(options);
  const client = new Client({ name: "test-client", version: "1.0.0" });
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  return {
    client,
    close: async () => {
      await client.close();
      await server.close();
    },
  };
}

test("registers exact 7 MCP tools", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-tools-test-"));
  const fakeBin = createFakeAgentCaptureScript(tmpDir);
  const { client, close } = await connectTestClient({
    agentCaptureBin: fakeBin,
    sessionsRoot: path.join(tmpDir, "sessions"),
    log: () => {},
  });

  try {
    const listed = await client.listTools();
    const names = listed.tools.map((t) => t.name).sort();
    assert.deepEqual(names, [
      "check_permissions",
      "inspect_window_elements",
      "list_windows",
      "mark_focus",
      "perform_action_with_focus",
      "start_recording",
      "stop_and_plan",
    ]);
  } finally {
    await close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("MCP display mode lists displays, refuses input and exports the shared timeline", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-display-"));
  const { client, close } = await connectTestClient({
    agentCaptureBin: createFakeAgentCaptureScript(dir), sessionsRoot: path.join(dir, "sessions"),
    log: () => {},
  });
  const call = async (name: string, args: Record<string, unknown>) => {
    const reply = await client.callTool({ name, arguments: args });
    return parseToolText(reply as never);
  };
  try {
    assert.equal((await call("list_windows", {})).displays, undefined);
    const listed = await call("list_windows", { includeDisplays: true });
    assert.deepEqual(listed.displays, [{
      displayId: 55, bounds: { x: -640, y: 0, w: 640, h: 360 },
      pixelWidth: 1280, pixelHeight: 720, scaleFactor: 2, isMain: false,
    }]);
    assert.equal((await call("start_recording", { windowId: 101, displayId: 55 })).code, "INVALID_ARGUMENT");
    assert.equal((await call("start_recording", { displayId: 55, allowInput: true })).actionEffect, "none");
    const started = await call("start_recording", { displayId: 55 });
    assert.equal(started.captureMode, "display");
    assert.equal(started.displayId, 55);
    assert.equal(started.windowId, 0);
    const { sessionId } = started;
    const inspect = await call("inspect_window_elements", { sessionId, windowId: 101 });
    assert.equal(inspect.code, "UNSUPPORTED_CAPTURE_MODE");
    assert.equal(inspect.actionEffect, "none");
    const action = await call("perform_action_with_focus", {
      sessionId, actionId: "click", target: { point: { x: 0.5, y: 0.5 } }, action: { type: "click" },
    });
    assert.equal(action.code, "UNSUPPORTED_CAPTURE_MODE");
    assert.equal(action.actionEffect, "none");
    const marked = await call("mark_focus", { sessionId, phase: "mark", bbox: { x: 0.1, y: 0.1, w: 0.1, h: 0.1 } });
    assert.equal((marked.event as { space: string }).space, "display_norm");
    const stopped = await call("stop_and_plan", {
      sessionId, plannerOptions: { cameraStyle: "cut" }, editOptions: { trimStartMs: 200, trimEndMs: 2000 },
      outputs: { renderConfig: { wallpaper: "ocean", cornerRadiusPx: 12 } },
    });
    assert.equal(stopped.durationMs, 4000);
    assert.equal(stopped.sourceDurationMs, 4000);
    assert.equal(stopped.editedDurationMs, 1800);
    const project = JSON.parse(fs.readFileSync(stopped.timelineProjectPath as string, "utf8"));
    assert.deepEqual(project.clips.map((c: { sourceStartMs: number; sourceEndMs: number }) =>
      [c.sourceStartMs, c.sourceEndMs]), [[200, 2000]]);
    const camera = JSON.parse(fs.readFileSync(stopped.cameraPlanPath as string, "utf8"));
    assert.equal(camera.zoomSegments[0].startMs, 400);
    assert.equal(camera.zoomSegments[0].points[1].interpolation, "step");
    const recipe = JSON.parse(fs.readFileSync(stopped.ffmpegRecipePath as string, "utf8"));
    assert.match(recipe.filterGraph, /zoompan=.*trim=start_frame=12:end_frame=120.*geq=/);
    camera.editorCameraPlanOverride = true;
    camera.zoomSegments = [];
    fs.writeFileSync(stopped.cameraPlanPath as string, JSON.stringify(camera));
    const replanned = await call("stop_and_plan", { sessionId });
    const reopened = JSON.parse(fs.readFileSync(replanned.cameraPlanPath as string, "utf8"));
    assert.deepEqual(reopened.zoomSegments, [], "MCP must retain the user's removal of the automatic camera move");
    assert.equal(reopened.editorCameraPlanOverride, true);
  } finally {
    await close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("MCP recording audio is opt-in and forwards an explicitly selected microphone", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-audio-input-"));
  const logPath = path.join(dir, "capture.log");
  const oldLog = process.env.FAKE_CAPTURE_LOG;
  process.env.FAKE_CAPTURE_LOG = logPath;
  const { client, close } = await connectTestClient({
    agentCaptureBin: createFakeAgentCaptureScript(dir), sessionsRoot: path.join(dir, "sessions"), log: () => {},
  });
  const call = async (args: Record<string, unknown>) => {
    const reply = await client.callTool({ name: "start_recording", arguments: args });
    return parseToolText(reply as never);
  };
  try {
    const defaultStart = await call({ windowId: 101 });
    assert.ok(defaultStart.sessionId);
    const optedInStart = await call({
      windowId: 101, systemAudio: true, microphone: true, microphoneDeviceId: "device-test-123", cameraDeviceId: "camera-test",
    });
    assert.ok(optedInStart.sessionId);
    const starts = fs.readFileSync(logPath, "utf8").trim().split("\n").map((line) => JSON.parse(line))
      .filter((entry: { cmd?: string }) => entry.cmd === "record-start") as Array<{ args: string[] }>;
    assert.equal(starts.length, 2);
    assert.ok(!starts[0].args.includes("--system-audio"));
    assert.ok(!starts[0].args.includes("--microphone"));
    assert.ok(!starts[0].args.includes("--camera-device"));
    assert.equal(starts[1].args[starts[1].args.indexOf("--camera-device") + 1], "camera-test");
    assert.ok(starts[1].args.includes("--system-audio"));
    assert.deepEqual(starts[1].args.slice(starts[1].args.indexOf("--microphone")), ["--microphone", "device-test-123"]);

    assert.equal((await call({ windowId: 101, microphone: true })).code, "INVALID_ARGUMENT");
    assert.equal((await call({ windowId: 101, microphoneDeviceId: "device-test-123" })).code, "INVALID_ARGUMENT");
  } finally {
    await close();
    if (oldLog === undefined) delete process.env.FAKE_CAPTURE_LOG;
    else process.env.FAKE_CAPTURE_LOG = oldLog;
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("runs full MCP workflow with allowInput guard, idempotency, mark_focus, and stop_and_plan artifacts", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-e2e-test-"));
  const fakeBin = createFakeAgentCaptureScript(tmpDir);
  const logPath = path.join(tmpDir, "capture.log.jsonl");
  const sessionsRoot = path.join(tmpDir, "sessions");
  process.env.FAKE_CAPTURE_LOG = logPath;
  delete process.env.FAKE_CAPTURE_MODE;
  delete process.env.FAKE_MEDIA_SOURCE;

  const { client, close } = await connectTestClient({
    agentCaptureBin: fakeBin,
    sessionsRoot,
    log: () => {},
  });

  try {
    // 1. check_permissions
    const permRes = await client.callTool({ name: "check_permissions", arguments: {} });
    assert.ok(!permRes.isError);
    assert.deepEqual(parseToolText(permRes as never), {
      screenRecording: true,
      accessibility: true,
    });

    // 2. list_windows
    const listRes = await client.callTool({ name: "list_windows", arguments: { app: "Notes" } });
    assert.ok(!listRes.isError);
    const listData = parseToolText(listRes as never) as { windows: Array<{ windowId: number }>; count: number };
    assert.equal(listData.count, 1);
    assert.equal(listData.windows[0].windowId, 101);

    // 3. inspect_window_elements (without sessionId -> read-only inspect-ax)
    const axRes = await client.callTool({
      name: "inspect_window_elements",
      arguments: { windowId: 101, query: "Submit" },
    });
    assert.ok(!axRes.isError);
    const axData = parseToolText(axRes as never) as { source: string; nodes: unknown[] };
    assert.equal(axData.source, "inspect_ax");
    assert.equal(axData.nodes.length, 1);

    // 4. start_recording with default allowInput=false -> INPUT_DISABLED guard
    const roStartRes = await client.callTool({
      name: "start_recording",
      arguments: { windowId: 101 },
    });
    assert.ok(!roStartRes.isError);
    const roStartData = parseToolText(roStartRes as never) as { sessionId: string; allowInput: boolean };
    assert.equal(roStartData.allowInput, false);

    const disabledRes = await client.callTool({
      name: "perform_action_with_focus",
      arguments: {
        sessionId: roStartData.sessionId,
        actionId: "act_blocked",
        target: { bbox: { x: 0.7, y: 0.6, w: 0.15, h: 0.1 } },
        action: { type: "click" },
      },
    });
    assert.equal(disabledRes.isError, true);
    assert.equal(parseToolText(disabledRes as never).code, "INPUT_DISABLED");

    const roStopRes = await client.callTool({
      name: "stop_and_plan",
      arguments: { sessionId: roStartData.sessionId },
    });
    assert.ok(!roStopRes.isError);

    // 5. start_recording with allowInput=true
    const rwStartRes = await client.callTool({
      name: "start_recording",
      arguments: { windowId: 101, fps: 30, allowInput: true },
    });
    assert.ok(!rwStartRes.isError);
    const rwStartData = parseToolText(rwStartRes as never) as {
      sessionId: string;
      outDir: string;
      allowInput: boolean;
      geometryEpoch: number;
    };
    assert.equal(rwStartData.allowInput, true);
    assert.equal(rwStartData.geometryEpoch, 1);
    assert.notEqual(rwStartData.sessionId, roStartData.sessionId);

    // 6. inspect_window_elements WITH sessionId -> stdin op:"inspect"
    const liveInspectRes = await client.callTool({
      name: "inspect_window_elements",
      arguments: { windowId: 101, sessionId: rwStartData.sessionId },
    });
    assert.ok(!liveInspectRes.isError);
    const liveInspectData = parseToolText(liveInspectRes as never) as {
      source: string;
      geometryEpoch: number;
      nodes: unknown[];
    };
    assert.equal(liveInspectData.source, "session_record");
    assert.equal(liveInspectData.geometryEpoch, 1);
    assert.equal(liveInspectData.nodes.length, 1);

    // 7. perform_action_with_focus -> pre_focus -> act -> action_commit
    const actArgs = {
      sessionId: rwStartData.sessionId,
      actionId: "act_save",
      expectedGeometryEpoch: 1,
      target: { bbox: { x: 0.7, y: 0.6, w: 0.15, h: 0.1 } },
      action: { type: "click" as const, durationMs: 220 },
      semanticLabel: "Save Button",
    };
    const actRes1 = await client.callTool({ name: "perform_action_with_focus", arguments: actArgs });
    assert.ok(!actRes1.isError);
    assert.equal(parseToolText(actRes1 as never).idempotentReplay, false);

    // Replay same actionId -> idempotentReplay: true, no duplicate act
    const actRes2 = await client.callTool({ name: "perform_action_with_focus", arguments: actArgs });
    assert.ok(!actRes2.isError);
    assert.equal(parseToolText(actRes2 as never).idempotentReplay, true);

    // Same actionId with different payload -> IDEMPOTENCY_CONFLICT
    const actConflict = await client.callTool({
      name: "perform_action_with_focus",
      arguments: {
        ...actArgs,
        action: { type: "right_click" },
      },
    });
    assert.equal(actConflict.isError, true);
    assert.equal(parseToolText(actConflict as never).code, "IDEMPOTENCY_CONFLICT");

    // 8. mark_focus validations & valid calls
    const badMark = await client.callTool({
      name: "mark_focus",
      arguments: { sessionId: rwStartData.sessionId, phase: "mark" },
    });
    assert.equal(badMark.isError, true);
    assert.equal(parseToolText(badMark as never).code, "INVALID_ARGUMENT");

    const badSettled = await client.callTool({
      name: "mark_focus",
      arguments: { sessionId: rwStartData.sessionId, phase: "post_settled", actionId: "unknown_act" },
    });
    assert.equal(badSettled.isError, true);
    assert.equal(parseToolText(badSettled as never).code, "INVALID_STATE");

    const goodSettled = await client.callTool({
      name: "mark_focus",
      arguments: {
        sessionId: rwStartData.sessionId,
        phase: "post_settled",
        actionId: "act_save",
        bbox: { x: 0.3, y: 0.3, w: 0.4, h: 0.3 },
        semanticLabel: "Saved Banner",
      },
    });
    assert.ok(!goodSettled.isError);

    const maskRes = await client.callTool({
      name: "mark_focus",
      arguments: {
        sessionId: rwStartData.sessionId,
        phase: "mask",
        bbox: { x: 0.1, y: 0.2, w: 0.25, h: 0.08 },
        semanticLabel: "Secret Token",
      },
    });
    assert.ok(!maskRes.isError);

    const overviewRes = await client.callTool({
      name: "mark_focus",
      arguments: { sessionId: rwStartData.sessionId, phase: "overview" },
    });
    assert.ok(!overviewRes.isError);

    // 9. stop_and_plan -> camera_plan.json, ffmpeg-recipe.json, hyperframes-scene.json
    const stopRes = await client.callTool({
      name: "stop_and_plan",
      arguments: {
        sessionId: rwStartData.sessionId,
        outputs: { renderConfig: { width: 640, height: 360 } },
      },
    });
    assert.ok(!stopRes.isError);
    const stopData = parseToolText(stopRes as never) as {
      cameraPlanPath: string;
      ffmpegRecipePath: string;
      hyperframesScenePath: string;
      encodedVideoPath: string | null;
    };
    assert.equal(stopData.encodedVideoPath, null);
    assert.ok(fs.existsSync(stopData.cameraPlanPath));
    assert.ok(fs.existsSync(stopData.ffmpegRecipePath));
    assert.ok(fs.existsSync(stopData.hyperframesScenePath));

    const planJson = JSON.parse(fs.readFileSync(stopData.cameraPlanPath, "utf8")) as {
      sessionId: string;
      zoomSegments: unknown[];
      masks: unknown[];
    };
    assert.equal(planJson.sessionId, rwStartData.sessionId);
    assert.equal(planJson.zoomSegments.length, 1);
    assert.equal(planJson.masks.length, 1);

    const recipeJson = JSON.parse(fs.readFileSync(stopData.ffmpegRecipePath, "utf8")) as {
      schemaVersion: number;
      filterGraph: string;
      args: string[];
    };
    assert.equal(recipeJson.schemaVersion, 1);
    assert.ok(recipeJson.filterGraph.includes("drawbox="));
    assert.ok(recipeJson.filterGraph.includes("zoompan="));

    const sceneJson = JSON.parse(fs.readFileSync(stopData.hyperframesScenePath, "utf8")) as {
      schemaVersion: number;
      zoomSegments: unknown[];
      cursorTrack: unknown[];
      masks: unknown[];
    };
    assert.equal(sceneJson.schemaVersion, 1);
    assert.equal(sceneJson.zoomSegments.length, 1);
    assert.equal(sceneJson.masks.length, 1);

    // Verify exact command sequence sent to fake agent-capture for rw session
    const logLines = fs
      .readFileSync(logPath, "utf8")
      .trim()
      .split("\n")
      .map((l) => JSON.parse(l) as Record<string, unknown>)
      .filter((entry) => entry.sessionId === rwStartData.sessionId);

    assert.deepEqual(
      logLines.map((e) => `${String(e.op)}:${String(e.phase ?? e.action ?? "")}`),
      [
        "inspect:",
        "event:pre_focus",
        "act:click",
        "event:action_commit",
        "event:post_settled",
        "event:mask",
        "event:overview",
        "stop:",
      ]
    );
  } finally {
    delete process.env.FAKE_CAPTURE_LOG;
    await close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("propagates STALE_GEOMETRY, fatal start, timeout, legacy ready, and real ffmpeg encode", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-fault-test-"));
  const fakeBin = createFakeAgentCaptureScript(tmpDir);
  const sessionsRoot = path.join(tmpDir, "sessions");

  try {
    // A. Fatal on start
    process.env.FAKE_CAPTURE_MODE = "fatal_on_start";
    {
      const { client, close } = await connectTestClient({
        agentCaptureBin: fakeBin,
        sessionsRoot,
        log: () => {},
      });
      try {
        const res = await client.callTool({ name: "start_recording", arguments: { windowId: 101 } });
        assert.equal(res.isError, true);
        assert.equal(parseToolText(res as never).code, "WINDOW_NOT_CAPTURABLE");
      } finally {
        await close();
      }
    }

    // B. Timeout on start
    process.env.FAKE_CAPTURE_MODE = "timeout_on_start";
    {
      const { client, close } = await connectTestClient({
        agentCaptureBin: fakeBin,
        sessionsRoot,
        commandTimeoutMs: 250,
        log: () => {},
      });
      try {
        const res = await client.callTool({ name: "start_recording", arguments: { windowId: 101 } });
        assert.equal(res.isError, true);
        const errPayload = parseToolText(res as never);
        assert.equal(errPayload.code, "CAPTURE_TIMEOUT");
        assert.equal(errPayload.retryable, true);
      } finally {
        await close();
      }
    }

    // C. Legacy ready + STALE_GEOMETRY + real ffmpeg encode
    const syntheticMov = path.join(tmpDir, "synthetic.mov");
    const gen = spawnSync(
      "ffmpeg",
      [
        "-hide_banner",
        "-loglevel",
        "error",
        "-f",
        "lavfi",
        "-i",
        "testsrc2=size=640x360:rate=30",
        "-f",
        "lavfi",
        "-i",
        "sine=frequency=440:sample_rate=48000:duration=1",
        "-map",
        "0:v:0",
        "-map",
        "1:a:0",
        "-t",
        "4",
        "-pix_fmt",
        "yuv420p",
        "-c:a",
        "aac",
        "-y",
        syntheticMov,
      ],
      { encoding: "utf8" }
    );
    assert.equal(gen.status, 0, `Synthetic MOV creation failed: ${gen.stderr}`);

    process.env.FAKE_CAPTURE_MODE = "legacy_ready";
    process.env.FAKE_MEDIA_SOURCE = syntheticMov;
    {
      const { client, close } = await connectTestClient({
        agentCaptureBin: fakeBin,
        sessionsRoot,
        log: () => {},
      });
      try {
        const startRes = await client.callTool({
          name: "start_recording",
          arguments: { windowId: 101, fps: 30, allowInput: true },
        });
        assert.ok(!startRes.isError);
        const { sessionId } = parseToolText(startRes as never) as { sessionId: string };

        // Stale epoch triggers retryable STALE_GEOMETRY
        const staleRes = await client.callTool({
          name: "perform_action_with_focus",
          arguments: {
            sessionId,
            actionId: "act_stale",
            expectedGeometryEpoch: 99,
            target: { bbox: { x: 0.2, y: 0.2, w: 0.2, h: 0.1 } },
            action: { type: "click" },
          },
        });
        assert.equal(staleRes.isError, true);
        const staleErr = parseToolText(staleRes as never);
        assert.equal(staleErr.code, "STALE_GEOMETRY");
        assert.equal(staleErr.retryable, true);
        assert.equal(staleErr.actionEffect, "none");

        // Because STALE_GEOMETRY explicitly proved actionEffect === "none", retrying same actionId succeeds
        const retryAfterNone = await client.callTool({
          name: "perform_action_with_focus",
          arguments: {
            sessionId,
            actionId: "act_stale",
            expectedGeometryEpoch: 1,
            target: { bbox: { x: 0.2, y: 0.2, w: 0.2, h: 0.1 } },
            action: { type: "click" },
          },
        });
        assert.ok(!retryAfterNone.isError, JSON.stringify(retryAfterNone));

        // Unsupported render config surfaces structured UNSUPPORTED_RENDER_FEATURE
        const badExport = await client.callTool({
          name: "stop_and_plan",
          arguments: {
            sessionId,
            outputs: { renderConfig: { showFakeCursor: true } },
          },
        });
        assert.equal(badExport.isError, true);
        assert.equal(parseToolText(badExport as never).code, "UNSUPPORTED_RENDER_FEATURE");

        // Retry export on stopped session with valid config and real ffmpeg encode=true
        const goodExport = await client.callTool({
          name: "stop_and_plan",
          arguments: {
            sessionId,
            outputs: {
              renderConfig: { width: 640, height: 360, fps: 30 },
              ffmpeg: { encode: true, outputFileName: "edited.mp4" },
            },
          },
        });
        assert.ok(!goodExport.isError);
        const exported = parseToolText(goodExport as never) as { encodedVideoPath: string };
        assert.ok(fs.existsSync(exported.encodedVideoPath));
        assert.ok(fs.statSync(exported.encodedVideoPath).size > 1000);
        const streams = JSON.parse(spawnSync("ffprobe", ["-v", "error", "-show_entries", "stream=codec_type,duration", "-of", "json", exported.encodedVideoPath], { encoding: "utf8" }).stdout)
          .streams as Array<{ codec_type: string; duration?: string }>;
        const exportedAudio = streams.find((stream) => stream.codec_type === "audio");
        assert.ok(exportedAudio, "stop_and_plan must preserve the source recording audio");
        const exportedVideo = streams.find((stream) => stream.codec_type === "video");
        assert.ok(exportedVideo, "stop_and_plan must preserve the source video");
        assert.ok(Math.abs(Number(exportedAudio.duration) - Number(exportedVideo.duration)) < 0.05,
          `exported audio (${exportedAudio.duration}) must match video (${exportedVideo.duration})`);
      } finally {
        await close();
      }
    }
  } finally {
    delete process.env.FAKE_CAPTURE_MODE;
    delete process.env.FAKE_MEDIA_SOURCE;
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("runs CLI entrypoint over real StdioClientTransport without polluting stdout", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-stdio-test-"));
  const fakeBin = createFakeAgentCaptureScript(tmpDir);
  const entryPath = fileURLToPath(new URL("./index.js", import.meta.url));
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [entryPath],
    env: {
      ...process.env,
      AGENT_CAPTURE_BIN: fakeBin,
      SESSIONS_DIR: path.join(tmpDir, "sessions"),
    } as Record<string, string>,
    stderr: "pipe",
  });
  const client = new Client({ name: "stdio-test-client", version: "1.0.0" });

  try {
    await client.connect(transport);
    const listed = await client.listTools();
    assert.equal(listed.tools.length, 7);
    const permRes = await client.callTool({ name: "check_permissions", arguments: {} });
    assert.ok(!permRes.isError);
    assert.deepEqual(parseToolText(permRes as never), {
      screenRecording: true,
      accessibility: true,
    });
  } finally {
    await client.close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("rejects reserved session paths and existing output targets without overwriting source files", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-overwrite-guard-"));
  const fakeBin = createFakeAgentCaptureScript(tmpDir);
  const sessionsRoot = path.join(tmpDir, "sessions");
  const syntheticMov = path.join(tmpDir, "synthetic.mov");

  const gen = spawnSync(
    "ffmpeg",
    [
      "-hide_banner",
      "-loglevel",
      "error",
      "-f",
      "lavfi",
      "-i",
      "testsrc2=size=640x360:rate=30",
      "-t",
      "1",
      "-pix_fmt",
      "yuv420p",
      "-y",
      syntheticMov,
    ],
    { encoding: "utf8" }
  );
  assert.equal(gen.status, 0, `Synthetic MOV creation failed: ${gen.stderr}`);

  delete process.env.FAKE_CAPTURE_MODE;
  process.env.FAKE_MEDIA_SOURCE = syntheticMov;
  const { client, close } = await connectTestClient({
    agentCaptureBin: fakeBin,
    sessionsRoot,
    log: () => {},
  });

  try {
    const startRes = await client.callTool({
      name: "start_recording",
      arguments: { windowId: 101, fps: 30, allowInput: true },
    });
    assert.ok(!startRes.isError);
    const { sessionId, outDir } = parseToolText(startRes as never) as {
      sessionId: string;
      outDir: string;
    };

    const markRes = await client.callTool({
      name: "mark_focus",
      arguments: {
        sessionId,
        phase: "mark",
        bbox: { x: 0.2, y: 0.2, w: 0.2, h: 0.1 },
      },
    });
    assert.ok(!markRes.isError);

    const stopRes = await client.callTool({
      name: "stop_and_plan",
      arguments: {
        sessionId,
        outputs: { renderConfig: { width: 640, height: 360, fps: 30 } },
      },
    });
    assert.ok(!stopRes.isError);

    const mediaFile = path.join(outDir, "media/screen.mov");
    const manifestFile = path.join(outDir, "manifest.json");
    const eventsFile = path.join(outDir, "events.jsonl");
    const origMedia = fs.readFileSync(mediaFile);
    const origManifest = fs.readFileSync(manifestFile, "utf8");
    const origEvents = fs.readFileSync(eventsFile, "utf8");

    for (const reservedName of [
      "media/screen.mov",
      "manifest.json",
      "events.jsonl",
      "camera_plan.json",
      "ffmpeg-recipe.json",
      "hyperframes-scene.json",
      "manifest.json.tmp",
      ".hidden-output.mp4",
    ]) {
      const badRes = await client.callTool({
        name: "stop_and_plan",
        arguments: {
          sessionId,
          outputs: {
            renderConfig: { width: 640, height: 360, fps: 30 },
            ffmpeg: { encode: true, outputFileName: reservedName },
          },
        },
      });
      assert.equal(badRes.isError, true, `${reservedName} should be rejected`);
      const payload = parseToolText(badRes as never);
      assert.equal(payload.code, "INVALID_OUTPUT_PATH");
      assert.equal(payload.retryable, false);
    }

    // Existing custom file cannot be overwritten
    const existingTarget = path.join(outDir, "preexisting.mp4");
    fs.writeFileSync(existingTarget, "do-not-overwrite");
    const existsRes = await client.callTool({
      name: "stop_and_plan",
      arguments: {
        sessionId,
        outputs: {
          renderConfig: { width: 640, height: 360, fps: 30 },
          ffmpeg: { encode: true, outputFileName: "preexisting.mp4" },
        },
      },
    });
    assert.equal(existsRes.isError, true);
    assert.equal(parseToolText(existsRes as never).code, "OUTPUT_FILE_EXISTS");
    assert.equal(fs.readFileSync(existingTarget, "utf8"), "do-not-overwrite");

    // First encode to a fresh path succeeds, second encode to the same path is blocked
    const okEncode = await client.callTool({
      name: "stop_and_plan",
      arguments: {
        sessionId,
        outputs: {
          renderConfig: { width: 640, height: 360, fps: 30 },
          ffmpeg: { encode: true, outputFileName: "fresh-edited.mp4" },
        },
      },
    });
    assert.ok(!okEncode.isError);
    assert.ok(fs.existsSync(path.join(outDir, "fresh-edited.mp4")));

    const dupEncode = await client.callTool({
      name: "stop_and_plan",
      arguments: {
        sessionId,
        outputs: {
          renderConfig: { width: 640, height: 360, fps: 30 },
          ffmpeg: { encode: true, outputFileName: "fresh-edited.mp4" },
        },
      },
    });
    assert.equal(dupEncode.isError, true);
    assert.equal(parseToolText(dupEncode as never).code, "OUTPUT_FILE_EXISTS");

    // Original session artifacts remain byte-for-byte intact
    assert.deepEqual(fs.readFileSync(mediaFile), origMedia);
    assert.equal(fs.readFileSync(manifestFile, "utf8"), origManifest);
    assert.equal(fs.readFileSync(eventsFile, "utf8"), origEvents);
  } finally {
    delete process.env.FAKE_MEDIA_SOURCE;
    await close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("blocks duplicate actionId replay after act timeout or disconnect", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-act-unknown-test-"));
  const fakeBin = createFakeAgentCaptureScript(tmpDir);
  const logPath = path.join(tmpDir, "capture.log.jsonl");
  const sessionsRoot = path.join(tmpDir, "sessions");
  process.env.FAKE_CAPTURE_LOG = logPath;

  try {
    // 1. Timeout on act -> marks actionId unknown and blocks retry
    process.env.FAKE_CAPTURE_MODE = "act_timeout";
    {
      const { client, close } = await connectTestClient({
        agentCaptureBin: fakeBin,
        sessionsRoot,
        readyTimeoutMs: 5000,
        commandTimeoutMs: 350,
        log: () => {},
      });
      try {
        const startRes = await client.callTool({
          name: "start_recording",
          arguments: { windowId: 101, allowInput: true },
        });
        assert.ok(!startRes.isError, JSON.stringify(startRes));
        const { sessionId } = parseToolText(startRes as never) as { sessionId: string };

        const actArgs = {
          sessionId,
          actionId: "act_timeout_1",
          target: { bbox: { x: 0.4, y: 0.4, w: 0.2, h: 0.1 } },
          action: { type: "click" as const },
        };
        const firstTry = await client.callTool({
          name: "perform_action_with_focus",
          arguments: actArgs,
        });
        assert.equal(firstTry.isError, true);
        const firstPayload = parseToolText(firstTry as never);
        assert.equal(firstPayload.code, "ACTION_EFFECT_UNKNOWN");
        assert.equal(firstPayload.retryable, false);
        assert.equal(firstPayload.actionEffect, "unknown");

        const retrySame = await client.callTool({
          name: "perform_action_with_focus",
          arguments: actArgs,
        });
        assert.equal(retrySame.isError, true);
        const retryPayload = parseToolText(retrySame as never);
        assert.equal(retryPayload.code, "ACTION_EFFECT_UNKNOWN");
        assert.equal(retryPayload.retryable, false);
        assert.equal(retryPayload.actionEffect, "unknown");

        const actDispatches = fs
          .readFileSync(logPath, "utf8")
          .trim()
          .split("\n")
          .map((l) => JSON.parse(l) as Record<string, unknown>)
          .filter((entry) => entry.sessionId === sessionId && entry.op === "act");
        assert.equal(actDispatches.length, 1, "act must only be sent once when timeout occurs");
      } finally {
        await close();
      }
    }

    // 2. Disconnect during act -> marks actionId unknown and blocks retry
    process.env.FAKE_CAPTURE_MODE = "act_disconnect";
    {
      const { client, close } = await connectTestClient({
        agentCaptureBin: fakeBin,
        sessionsRoot,
        commandTimeoutMs: 1000,
        log: () => {},
      });
      try {
        const startRes = await client.callTool({
          name: "start_recording",
          arguments: { windowId: 101, allowInput: true },
        });
        assert.ok(!startRes.isError);
        const { sessionId } = parseToolText(startRes as never) as { sessionId: string };

        const actArgs = {
          sessionId,
          actionId: "act_drop_1",
          target: { bbox: { x: 0.4, y: 0.4, w: 0.2, h: 0.1 } },
          action: { type: "click" as const },
        };
        const firstTry = await client.callTool({
          name: "perform_action_with_focus",
          arguments: actArgs,
        });
        assert.equal(firstTry.isError, true);
        const firstPayload = parseToolText(firstTry as never);
        assert.equal(firstPayload.code, "ACTION_EFFECT_UNKNOWN");
        assert.equal(firstPayload.retryable, false);
        assert.equal(firstPayload.actionEffect, "unknown");

        const retryDrop = await client.callTool({
          name: "perform_action_with_focus",
          arguments: actArgs,
        });
        assert.equal(retryDrop.isError, true);
        const retryPayload = parseToolText(retryDrop as never);
        assert.equal(retryPayload.code, "ACTION_EFFECT_UNKNOWN");
        assert.equal(retryPayload.retryable, false);
        assert.equal(retryPayload.actionEffect, "unknown");

        const actDispatches = fs
          .readFileSync(logPath, "utf8")
          .trim()
          .split("\n")
          .map((l) => JSON.parse(l) as Record<string, unknown>)
          .filter((entry) => entry.sessionId === sessionId && entry.op === "act");
        assert.equal(actDispatches.length, 1, "act must only be sent once on disconnect");
      } finally {
        await close();
      }
    }
  } finally {
    delete process.env.FAKE_CAPTURE_MODE;
    delete process.env.FAKE_CAPTURE_LOG;
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("derives normalized pre_focus bbox from screen coordinates before act and rejects out-of-window points", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-screen-prefocus-test-"));
  const fakeBin = createFakeAgentCaptureScript(tmpDir);
  const logPath = path.join(tmpDir, "capture.log.jsonl");
  const sessionsRoot = path.join(tmpDir, "sessions");
  delete process.env.FAKE_CAPTURE_MODE;
  delete process.env.FAKE_MEDIA_SOURCE;
  process.env.FAKE_CAPTURE_LOG = logPath;

  const { client, close } = await connectTestClient({
    agentCaptureBin: fakeBin,
    sessionsRoot,
    log: () => {},
  });

  try {
    const startRes = await client.callTool({
      name: "start_recording",
      arguments: { windowId: 101, allowInput: true },
    });
    assert.ok(!startRes.isError);
    const { sessionId } = parseToolText(startRes as never) as { sessionId: string };

    // Out-of-window screen point is rejected before pre_focus or act
    const oobRes = await client.callTool({
      name: "perform_action_with_focus",
      arguments: {
        sessionId,
        actionId: "act_screen_oob",
        target: { space: "screen", point: { x: 950, y: 280 } },
        action: { type: "click" },
      },
    });
    assert.equal(oobRes.isError, true);
    assert.equal(parseToolText(oobRes as never).code, "TARGET_OUT_OF_WINDOW");

    // In-window screen point (420, 280) on windowBounds {100, 100, 640, 360} -> normalized (0.5, 0.5)
    const okRes = await client.callTool({
      name: "perform_action_with_focus",
      arguments: {
        sessionId,
        actionId: "act_screen_center",
        target: { space: "screen", point: { x: 420, y: 280 } },
        action: { type: "click" },
        semanticLabel: "Center Canvas",
      },
    });
    assert.ok(!okRes.isError);
    const okData = parseToolText(okRes as never) as {
      preFocusEvent: { bbox: { x: number; y: number; w: number; h: number }; cursor: { x: number; y: number } };
      normalizedPoint: { x: number; y: number };
    };
    assert.deepEqual(okData.normalizedPoint, { x: 0.5, y: 0.5 });
    assert.ok(okData.preFocusEvent.bbox);
    assert.deepEqual(okData.preFocusEvent.bbox, { x: 0.46, y: 0.47, w: 0.08, h: 0.06 });
    assert.deepEqual(okData.preFocusEvent.cursor, { x: 0.5, y: 0.5 });

    const ops = fs
      .readFileSync(logPath, "utf8")
      .trim()
      .split("\n")
      .map((l) => JSON.parse(l) as Record<string, unknown>)
      .filter((e) => e.sessionId === sessionId);
    assert.deepEqual(
      ops.map((e) => `${String(e.op)}:${String(e.phase ?? e.action ?? "")}`),
      ["inspect:", "inspect:", "event:pre_focus", "act:click", "event:action_commit"]
    );
  } finally {
    delete process.env.FAKE_CAPTURE_LOG;
    await close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("blocks replay on act failure unless device explicitly proves actionEffect='none'", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-act-effect-guard-"));
  const fakeBin = createFakeAgentCaptureScript(tmpDir);
  const logPath = path.join(tmpDir, "capture.log.jsonl");
  const sessionsRoot = path.join(tmpDir, "sessions");
  process.env.FAKE_CAPTURE_LOG = logPath;

  try {
    // 1. Generic INPUT_FAILED without explicit actionEffect="none" blocks replay
    process.env.FAKE_CAPTURE_MODE = "act_input_failed_unproven";
    {
      const { client, close } = await connectTestClient({
        agentCaptureBin: fakeBin,
        sessionsRoot,
        log: () => {},
      });
      try {
        const startRes = await client.callTool({
          name: "start_recording",
          arguments: { windowId: 101, allowInput: true },
        });
        assert.ok(!startRes.isError, JSON.stringify(startRes));
        const { sessionId } = parseToolText(startRes as never) as { sessionId: string };

        const args = {
          sessionId,
          actionId: "act_unproven_1",
          target: { bbox: { x: 0.3, y: 0.3, w: 0.2, h: 0.1 } },
          action: { type: "click" as const },
        };
        const first = await client.callTool({ name: "perform_action_with_focus", arguments: args });
        assert.equal(first.isError, true);
        const firstErr = parseToolText(first as never);
        assert.equal(firstErr.code, "INPUT_FAILED");
        assert.equal(firstErr.retryable, false);
        assert.equal(firstErr.actionEffect, "unknown");

        const retry = await client.callTool({ name: "perform_action_with_focus", arguments: args });
        assert.equal(retry.isError, true);
        const retryErr = parseToolText(retry as never);
        assert.equal(retryErr.code, "ACTION_EFFECT_UNKNOWN");
        assert.equal(retryErr.retryable, false);
        assert.equal(retryErr.actionEffect, "unknown");

        const dispatches = fs
          .readFileSync(logPath, "utf8")
          .trim()
          .split("\n")
          .map((l) => JSON.parse(l) as Record<string, unknown>)
          .filter((e) => e.sessionId === sessionId && e.op === "act");
        assert.equal(dispatches.length, 1);
      } finally {
        await close();
      }
    }

    // 2. Explicit actionEffect="partial" (e.g. chunked typeText partial send) locks actionId
    process.env.FAKE_CAPTURE_MODE = "act_input_failed_partial";
    {
      const { client, close } = await connectTestClient({
        agentCaptureBin: fakeBin,
        sessionsRoot,
        log: () => {},
      });
      try {
        const startRes = await client.callTool({
          name: "start_recording",
          arguments: { windowId: 101, allowInput: true },
        });
        assert.ok(!startRes.isError, JSON.stringify(startRes));
        const { sessionId } = parseToolText(startRes as never) as { sessionId: string };

        const args = {
          sessionId,
          actionId: "act_partial_type",
          target: { bbox: { x: 0.2, y: 0.4, w: 0.4, h: 0.1 } },
          action: { type: "type" as const, text: "0123456789abcdef_remaining" },
        };
        const first = await client.callTool({ name: "perform_action_with_focus", arguments: args });
        assert.equal(first.isError, true);
        const firstErr = parseToolText(first as never);
        assert.equal(firstErr.code, "INPUT_FAILED");
        assert.equal(firstErr.retryable, false);
        assert.equal(firstErr.actionEffect, "partial");

        const retrySame = await client.callTool({ name: "perform_action_with_focus", arguments: args });
        assert.equal(retrySame.isError, true);
        const retryErr = parseToolText(retrySame as never);
        assert.equal(retryErr.code, "ACTION_EFFECT_PARTIAL");
        assert.equal(retryErr.retryable, false);
        assert.equal(retryErr.actionEffect, "partial");

        const retryConflict = await client.callTool({
          name: "perform_action_with_focus",
          arguments: {
            ...args,
            action: { type: "type" as const, text: "other_text" },
          },
        });
        assert.equal(retryConflict.isError, true);
        const conflictErr = parseToolText(retryConflict as never);
        assert.equal(conflictErr.code, "IDEMPOTENCY_CONFLICT");
        assert.equal(conflictErr.retryable, false);
        assert.equal(conflictErr.actionEffect, "partial");

        const dispatches = fs
          .readFileSync(logPath, "utf8")
          .trim()
          .split("\n")
          .map((l) => JSON.parse(l) as Record<string, unknown>)
          .filter((e) => e.sessionId === sessionId && e.op === "act");
        assert.equal(dispatches.length, 1);
      } finally {
        await close();
      }
    }
  } finally {
    delete process.env.FAKE_CAPTURE_MODE;
    delete process.env.FAKE_CAPTURE_LOG;
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("preserves PlannerError and RendererError stable codes via toToolErrorResult and stop_and_plan", async () => {
  class SimulatedPlannerError extends Error {
    readonly code: string;
    constructor(code: string, message: string) {
      super(message);
      this.name = "PlannerError";
      this.code = code;
    }
  }

  // 1. Direct toToolErrorResult checks
  const plannerRes1 = toToolErrorResult(
    new SimulatedPlannerError("MASK_GEOMETRY_UNRESOLVED", "Mask bbox cannot be mapped across scale change"),
    "sess_abc"
  );
  assert.equal(plannerRes1.isError, true);
  assert.deepEqual(parseToolText(plannerRes1 as never), {
    code: "MASK_GEOMETRY_UNRESOLVED",
    message: "Mask bbox cannot be mapped across scale change",
    retryable: false,
    sessionId: "sess_abc",
  });

  const plannerRes2 = toToolErrorResult(
    new SimulatedPlannerError("UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE", "Mask invalid after resize"),
    "sess_abc"
  );
  assert.equal(plannerRes2.isError, true);
  assert.equal(parseToolText(plannerRes2 as never).code, "UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE");

  const rendererRes = toToolErrorResult(
    new RendererError("UNSUPPORTED_RENDER_FEATURE", "pixelate not supported", "plan.masks[0].style"),
    "sess_abc"
  );
  assert.equal(rendererRes.isError, true);
  assert.deepEqual(parseToolText(rendererRes as never), {
    code: "UNSUPPORTED_RENDER_FEATURE",
    message: "pixelate not supported",
    retryable: false,
    sessionId: "sess_abc",
    details: { field: "plan.masks[0].style" },
  });

  const genericRes = toToolErrorResult(new Error("unexpected crash"), "sess_abc");
  assert.equal(genericRes.isError, true);
  assert.equal(parseToolText(genericRes as never).code, "INTERNAL_ERROR");

  // 2. End-to-end stop_and_plan propagates PlannerError code to MCP client
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-planner-error-test-"));
  const fakeBin = createFakeAgentCaptureScript(tmpDir);
  delete process.env.FAKE_CAPTURE_MODE;
  delete process.env.FAKE_MEDIA_SOURCE;

  const { client, close } = await connectTestClient({
    agentCaptureBin: fakeBin,
    sessionsRoot: path.join(tmpDir, "sessions"),
    log: () => {},
    planCameraFn: () => {
      throw new SimulatedPlannerError(
        "MASK_GEOMETRY_UNRESOLVED",
        "Privacy mask cannot be verified after geometry epoch change"
      );
    },
  });

  try {
    const startRes = await client.callTool({
      name: "start_recording",
      arguments: { windowId: 101 },
    });
    assert.ok(!startRes.isError, JSON.stringify(startRes));
    const { sessionId } = parseToolText(startRes as never) as { sessionId: string };

    const stopRes = await client.callTool({
      name: "stop_and_plan",
      arguments: { sessionId },
    });
    assert.equal(stopRes.isError, true);
    const errPayload = parseToolText(stopRes as never);
    assert.equal(errPayload.code, "MASK_GEOMETRY_UNRESOLVED");
    assert.equal(errPayload.retryable, false);
    assert.equal(errPayload.sessionId, sessionId);
  } finally {
    await close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("reports retryable=false and actionEffect='applied' on first response when action_commit fails after act", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-action-commit-fail-"));
  const fakeBin = createFakeAgentCaptureScript(tmpDir);
  const logPath = path.join(tmpDir, "capture.log.jsonl");
  const sessionsRoot = path.join(tmpDir, "sessions");
  process.env.FAKE_CAPTURE_LOG = logPath;
  delete process.env.FAKE_MEDIA_SOURCE;

  const scenarios: Array<{ mode: string; expectedCause: string; timeoutMs: number }> = [
    { mode: "commit_stale_geometry", expectedCause: "STALE_GEOMETRY", timeoutMs: 2000 },
    { mode: "commit_pending_frame", expectedCause: "GEOMETRY_PENDING_FRAME", timeoutMs: 2000 },
    { mode: "commit_timeout", expectedCause: "CAPTURE_TIMEOUT", timeoutMs: 350 },
  ];

  try {
    for (const sc of scenarios) {
      process.env.FAKE_CAPTURE_MODE = sc.mode;
      const { client, close } = await connectTestClient({
        agentCaptureBin: fakeBin,
        sessionsRoot,
        readyTimeoutMs: 5000,
        commandTimeoutMs: sc.timeoutMs,
        log: () => {},
      });

      try {
        const startRes = await client.callTool({
          name: "start_recording",
          arguments: { windowId: 101, allowInput: true },
        });
        assert.ok(!startRes.isError, JSON.stringify(startRes));
        const { sessionId } = parseToolText(startRes as never) as { sessionId: string };

        const actionArgs = {
          sessionId,
          actionId: `act_${sc.mode}`,
          target: { bbox: { x: 0.4, y: 0.4, w: 0.2, h: 0.1 } },
          action: { type: "click" as const },
        };

        // First response MUST declare input was applied and must NOT be marked retryable
        const first = await client.callTool({
          name: "perform_action_with_focus",
          arguments: actionArgs,
        });
        assert.equal(first.isError, true);
        const firstPayload = parseToolText(first as never) as {
          code: string;
          retryable: boolean;
          actionEffect: string;
          details?: { causeCode?: string };
        };
        assert.equal(firstPayload.code, "ACTION_PARTIALLY_COMMITTED");
        assert.equal(firstPayload.retryable, false);
        assert.equal(firstPayload.actionEffect, "applied");
        assert.equal(firstPayload.details?.causeCode, sc.expectedCause);

        // Replay with same actionId is also blocked without re-sending act
        const replay = await client.callTool({
          name: "perform_action_with_focus",
          arguments: actionArgs,
        });
        assert.equal(replay.isError, true);
        const replayPayload = parseToolText(replay as never) as {
          code: string;
          retryable: boolean;
          actionEffect: string;
        };
        assert.equal(replayPayload.code, "ACTION_PARTIALLY_COMMITTED");
        assert.equal(replayPayload.retryable, false);
        assert.equal(replayPayload.actionEffect, "applied");

        const actDispatches = fs
          .readFileSync(logPath, "utf8")
          .trim()
          .split("\n")
          .map((l) => JSON.parse(l) as Record<string, unknown>)
          .filter((entry) => entry.sessionId === sessionId && entry.op === "act");
        assert.equal(actDispatches.length, 1, `act must execute only once in mode ${sc.mode}`);
      } finally {
        await close();
      }
    }
  } finally {
    delete process.env.FAKE_CAPTURE_MODE;
    delete process.env.FAKE_CAPTURE_LOG;
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("exportSessionDirectory and CLI render MP4, support re-export overwrite, and protect source media", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "export-session-cli-"));
  const sessionDir = path.join(tmpDir, "sess_export_test");
  const mediaDir = path.join(sessionDir, "media");
  fs.mkdirSync(mediaDir, { recursive: true });
  const mediaPath = path.join(mediaDir, "screen.mov");

  const gen = spawnSync(
    "ffmpeg",
    [
      "-hide_banner",
      "-loglevel",
      "error",
      "-f",
      "lavfi",
      "-i",
      "testsrc2=size=640x360:rate=30",
      "-t",
      "1.2",
      "-pix_fmt",
      "yuv420p",
      "-y",
      mediaPath,
    ],
    { encoding: "utf8" }
  );
  assert.equal(gen.status, 0, `Synthetic MOV creation failed: ${gen.stderr}`);
  const origMediaBytes = fs.readFileSync(mediaPath);

  const manifest = {
    schemaVersion: 1,
    sessionId: "sess_export_test",
    createdAt: new Date().toISOString(),
    anchorHostTimeNs: 1000000,
    anchorHostTimeNsStr: "1000000",
    durationMs: 1200,
    durationUs: 1200000,
    fps: 30,
    sourceWidth: 640,
    sourceHeight: 360,
    scaleFactor: 2,
    window: {
      windowId: 101,
      pid: 1234,
      appName: "TestApp",
      bundleId: "com.example.TestApp",
      title: "Demo Window",
      bounds: { x: 100, y: 100, w: 320, h: 180 },
      isOnScreen: true,
      layer: 0,
    },
    showsCursor: false,
    mediaPath: "media/screen.mov",
    eventsPath: "events.jsonl",
    geometryEpochs: [
      {
        geometryEpoch: 1,
        startPtsUs: 0,
        bounds: { x: 100, y: 100, w: 320, h: 180 },
        scaleFactor: 2,
      },
    ],
  };
  fs.writeFileSync(path.join(sessionDir, "manifest.json"), JSON.stringify(manifest, null, 2));

  const events = [
    {
      seq: 1,
      actionId: "mark_1",
      phase: "mark",
      hostTimeNs: 1300000,
      ptsUs: 300000,
      geometryEpoch: 1,
      space: "window_norm",
      bbox: { x: 0.25, y: 0.25, w: 0.25, h: 0.25 },
      cursor: { x: 0.375, y: 0.375 },
      click: true,
      semanticLabel: "Primary CTA",
    },
  ];
  fs.writeFileSync(
    path.join(sessionDir, "events.jsonl"),
    events.map((ev) => JSON.stringify(ev)).join("\n") + "\n"
  );

  try {
    // 1. Direct API export
    const first = await exportSessionDirectory({
      sessionDir,
      encode: true,
      renderConfig: { width: 640, height: 360, fps: 30 },
    });
    assert.equal(first.ok, true);
    assert.ok(fs.existsSync(first.cameraPlanPath));
    assert.equal(first.editedDurationMs, 1200);
    assert.ok(fs.existsSync(first.timelineProjectPath));
    assert.ok(fs.existsSync(first.ffmpegRecipePath));
    assert.ok(fs.existsSync(first.hyperframesScenePath));
    assert.ok(first.encodedVideoPath && fs.existsSync(first.encodedVideoPath));
    assert.ok(fs.statSync(first.encodedVideoPath!).size > 0);
    assert.ok(first.zoomSegmentCount >= 1);

    // 2. CLI re-export overwrites screen-edited.mp4 cleanly with new presets
    const exportCli = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "export-session.js");
    const cliHelp = spawnSync(process.execPath, [exportCli, "--help"], { encoding: "utf8" });
    assert.equal(cliHelp.status, 0);

    const cliRes = spawnSync(
      process.execPath,
      [
        exportCli,
        "--session-dir",
        sessionDir,
        "--encode",
        "true",
        "--width",
        "640",
        "--height",
        "360",
        "--fps",
        "30",
        "--max-zoom",
        "2.0",
        "--padding-ratio",
        "0.06",
        "--camera-style", "snappy",
        "--wallpaper", "midnight",
        "--corner-radius", "12",
        "--motion-blur", "0.3",
        "--auto-trim-idle",
        "--idle-speedup", "2",
        "--trim-start-ms", "200",
        "--trim-end-ms", "1000",
      ],
      { encoding: "utf8" }
    );
    assert.equal(cliRes.status, 0, `export-session CLI failed: ${cliRes.stdout} ${cliRes.stderr}`);
    const parsedCli = JSON.parse(cliRes.stdout.trim()) as {
      ok: boolean;
      encodedVideoPath: string | null;
      zoomSegmentCount: number;
      timelineProjectPath: string;
      sourceDurationMs: number;
      editedDurationMs: number;
    };
    assert.equal(parsedCli.ok, true);
    assert.ok(parsedCli.encodedVideoPath && fs.existsSync(parsedCli.encodedVideoPath));
    assert.equal(parsedCli.sourceDurationMs, 1200);
    assert.equal(parsedCli.editedDurationMs, 800);
    assert.ok(fs.existsSync(parsedCli.timelineProjectPath));

    const recipeAfterReexport = JSON.parse(
      fs.readFileSync(path.join(sessionDir, "ffmpeg-recipe.json"), "utf8")
    ) as { filterGraph: string };
    assert.match(recipeAfterReexport.filterGraph, /tmix=.*trim=start_frame=6:end_frame=30.*overlay=/);

    const manualCli = spawnSync(process.execPath, [exportCli, "--session-dir", sessionDir,
      "--width", "640", "--height", "360", "--fps", "30", "--fast-export", "--click-effects",
      "--camera-style", "steady", "--wallpaper", "dawn", "--padding-ratio", "0.04",
      "--keep-range", "100:400", "--keep-range", "700:1000"], { encoding: "utf8" });
    assert.equal(manualCli.status, 0, `${manualCli.stdout} ${manualCli.stderr}`);
    const manual = JSON.parse(manualCli.stdout);
    assert.equal(manual.editedDurationMs, 600);
    assert.ok(["h264_videotoolbox", "libx264"].includes(manual.encoder));
    assert.ok(manual.planningMs >= 0 && manual.encodingMs > 0);
    const manualRecipe = JSON.parse(fs.readFileSync(manual.ffmpegRecipePath, "utf8"));
    assert.ok(manualRecipe.args.includes(manual.encoder));
    assert.match(manualRecipe.filterGraph, /click-ring/);
    const manualProbe = spawnSync("ffprobe", ["-v", "error", "-count_frames", "-select_streams", "v:0",
      "-show_entries", "stream=nb_read_frames", "-of", "csv=p=0", manual.encodedVideoPath], { encoding: "utf8" });
    assert.equal(manualProbe.status, 0, manualProbe.stderr);
    assert.equal(manualProbe.stdout.trim(), "18");

    // CLI --click-effect works standalone and overrides default ring when combined with --click-effects
    const rippleCli = spawnSync(process.execPath, [exportCli, "--session-dir", sessionDir,
      "--width", "640", "--height", "360", "--fps", "30", "--click-effect", "ripple",
      "--output-name", "ripple.mp4"], { encoding: "utf8" });
    assert.equal(rippleCli.status, 0, `${rippleCli.stdout} ${rippleCli.stderr}`);
    const rippleParsed = JSON.parse(rippleCli.stdout);
    const rippleRecipe = JSON.parse(fs.readFileSync(rippleParsed.ffmpegRecipePath, "utf8"));
    assert.match(rippleRecipe.filterGraph, /\[click-ripple\]/);
    assert.ok(rippleParsed.encodedVideoPath && fs.statSync(rippleParsed.encodedVideoPath).size > 0);

    const crosshairCli = spawnSync(process.execPath, [exportCli, "--session-dir", sessionDir,
      "--width", "640", "--height", "360", "--fps", "30", "--click-effects", "--click-effect", "crosshair",
      "--encode", "false"], { encoding: "utf8" });
    assert.equal(crosshairCli.status, 0, `${crosshairCli.stdout} ${crosshairCli.stderr}`);
    const crosshairRecipe = JSON.parse(fs.readFileSync(JSON.parse(crosshairCli.stdout).ffmpegRecipePath, "utf8"));
    assert.match(crosshairRecipe.filterGraph, /\[click-crosshair\]/);

    const badStyleCli = spawnSync(process.execPath, [exportCli, "--session-dir", sessionDir,
      "--click-effect", "invalid-style"], { encoding: "utf8" });
    assert.notEqual(badStyleCli.status, 0);
    assert.equal(JSON.parse(badStyleCli.stdout).code, "INVALID_ARGUMENT");

    const badCameraCli = spawnSync(process.execPath, [exportCli, "--session-dir", sessionDir,
      "--camera-style", "orbit"], { encoding: "utf8" });
    assert.notEqual(badCameraCli.status, 0);
    assert.equal(JSON.parse(badCameraCli.stdout).code, "INVALID_ARGUMENT");

    const driftShutterCli = spawnSync(process.execPath, [exportCli, "--session-dir", sessionDir,
      "--width", "640", "--height", "360", "--fps", "30", "--camera-style", "drift",
      "--click-effect", "shutter", "--encode", "false"], { encoding: "utf8" });
    assert.equal(driftShutterCli.status, 0, `${driftShutterCli.stdout} ${driftShutterCli.stderr}`);
    const driftShutterRes = JSON.parse(driftShutterCli.stdout) as { ffmpegRecipePath: string; cameraPlanPath: string };
    const driftShutterRecipe = JSON.parse(fs.readFileSync(driftShutterRes.ffmpegRecipePath, "utf8")) as { filterGraph: string };
    assert.match(driftShutterRecipe.filterGraph, /\[click-shutter-0\]/);
    const driftPlan = JSON.parse(fs.readFileSync(driftShutterRes.cameraPlanPath, "utf8")) as {
      zoomSegments: Array<{ points: Array<{ easing: string; scale: number }> }>;
    };
    assert.equal(driftPlan.zoomSegments[0].points[1].easing, "smootherstep");
    assert.equal(driftPlan.zoomSegments[0].points[2].easing, "linear");
    assert.ok(driftPlan.zoomSegments[0].points[2].scale > driftPlan.zoomSegments[0].points[1].scale);

    const pulseSparkCli = spawnSync(process.execPath, [exportCli, "--session-dir", sessionDir,
      "--width", "640", "--height", "360", "--fps", "30", "--camera-style", "pulse",
      "--click-effect", "spark", "--output-name", "pulse-spark.mp4"], { encoding: "utf8" });
    assert.equal(pulseSparkCli.status, 0, `${pulseSparkCli.stdout} ${pulseSparkCli.stderr}`);
    const pulseSparkRes = JSON.parse(pulseSparkCli.stdout) as {
      ffmpegRecipePath: string;
      cameraPlanPath: string;
      encodedVideoPath: string | null;
    };
    const pulseSparkRecipe = JSON.parse(fs.readFileSync(pulseSparkRes.ffmpegRecipePath, "utf8")) as { filterGraph: string };
    assert.match(pulseSparkRecipe.filterGraph, /\[click-spark-0\]/);
    const pulsePlan = JSON.parse(fs.readFileSync(pulseSparkRes.cameraPlanPath, "utf8")) as {
      zoomSegments: Array<{ points: Array<{ easing: string; scale: number }> }>;
    };
    assert.equal(pulsePlan.zoomSegments[0].points[1].easing, "easeOutExpo");
    assert.equal(pulsePlan.zoomSegments[0].points[2].easing, "linear");
    assert.ok(pulsePlan.zoomSegments[0].points[3].scale > pulsePlan.zoomSegments[0].points[2].scale);
    assert.ok(pulseSparkRes.encodedVideoPath && fs.statSync(pulseSparkRes.encodedVideoPath).size > 0);

    // Switch precedence in exportSessionDirectory: showClickEffects: false wins over clickEffectStyle
    const disabledClickRes = await exportSessionDirectory({
      sessionDir,
      encode: false,
      renderConfig: { width: 640, height: 360, fps: 30, showClickEffects: false, clickEffectStyle: "spotlight" },
    });
    const disabledRecipe = JSON.parse(fs.readFileSync(disabledClickRes.ffmpegRecipePath, "utf8"));
    assert.doesNotMatch(disabledRecipe.filterGraph, /click-(ring|ripple|spotlight|crosshair)/);

    // A working FFmpeg without VideoToolbox should still produce the requested MP4.
    const configuredFFmpeg = path.join(tmpDir, "ffmpeg-no-videotoolbox");
    fs.writeFileSync(configuredFFmpeg, `#!${process.execPath}\nconst { spawnSync } = require("node:child_process");\n` +
      `const args = process.argv.slice(2); if (args.includes("h264_videotoolbox")) process.exit(1);\n` +
      `process.exit(spawnSync("ffmpeg", args, { stdio: "inherit" }).status ?? 1);\n`, { mode: 0o755 });
    const fallback = await exportSessionDirectory({ sessionDir, ffmpegBin: configuredFFmpeg, fastEncode: true,
      renderConfig: { width: 640, height: 360, fps: 30 }, outputFileName: "fallback.mp4" });
    assert.equal(fallback.encoder, "libx264");
    assert.ok(fallback.encodedVideoPath && fs.statSync(fallback.encodedVideoPath).size > 0);

    const largeGraphEvents = Array.from({ length: 1100 }, (_, i) => ({
      ...events[0], seq: i + 1, actionId: `click_${i}`, ptsUs: i * 1000, bbox: undefined,
      cursor: { x: (i % 31) / 31, y: 0.5 },
    }));
    fs.writeFileSync(path.join(sessionDir, "events.jsonl"), largeGraphEvents.map((event) => JSON.stringify(event)).join("\n") + "\n");
    const longGraph = await exportSessionDirectory({ sessionDir, renderConfig: { width: 640, height: 360, fps: 30, showClickEffects: true },
      outputFileName: "long-graph.mp4" });
    const graphText = JSON.parse(fs.readFileSync(longGraph.ffmpegRecipePath, "utf8")).filterGraph;
    assert.ok(Buffer.byteLength(graphText) >= 48 * 1024, "fixture must use a filter file");
    assert.ok(longGraph.encodedVideoPath && fs.statSync(longGraph.encodedVideoPath).size > 0);
    assert.ok(!fs.readdirSync(sessionDir).some((file) => file.endsWith(".filters")));

    // 3. Reject overwriting protected source media
    await assert.rejects(
      () =>
        exportSessionDirectory({
          sessionDir,
          encode: true,
          outputFileName: "media/screen.mov",
        }),
      (err: unknown) => err instanceof ExportSessionError && err.code === "INVALID_OUTPUT_PATH"
    );
    await assert.rejects(
      () => exportSessionDirectory({ sessionDir, outputFileName: "Timeline-Project.json" }),
      (err: unknown) => err instanceof ExportSessionError && err.code === "INVALID_OUTPUT_PATH"
    );
    assert.deepEqual(fs.readFileSync(mediaPath), origMediaBytes);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("export-session.js runs standalone in bundled pipeline layout without relative imports", () => {
  const distDir = path.dirname(fileURLToPath(import.meta.url));
  const exportDistPath = path.join(distDir, "export-session.js");
  const compiledSource = fs.readFileSync(exportDistPath, "utf8");
  assert.doesNotMatch(
    compiledSource,
    /(?:^|[^\w$])(?:from|import|require)\s*(?:\(\s*)?["']\.\.?\//m,
    "compiled export-session.js must not import relative sibling or parent modules"
  );

  const packagesRoot = path.resolve(distDir, "../..");
  const bundleDir = fs.mkdtempSync(path.join(os.tmpdir(), "ass-bundled-pipeline-"));
  try {
    fs.writeFileSync(
      path.join(bundleDir, "package.json"),
      JSON.stringify({ name: "agent-screen-studio-bundled-pipeline", private: true, type: "module" })
    );
    const bundledEntry = path.join(bundleDir, "export-session.js");
    fs.copyFileSync(exportDistPath, bundledEntry);

    for (const pkg of ["protocol", "planner", "renderer"]) {
      const srcPkgDir = path.join(packagesRoot, pkg);
      const dstPkgDir = path.join(bundleDir, "node_modules/@agent-screen-studio", pkg);
      fs.mkdirSync(dstPkgDir, { recursive: true });
      fs.copyFileSync(path.join(srcPkgDir, "package.json"), path.join(dstPkgDir, "package.json"));
      fs.cpSync(path.join(srcPkgDir, "dist"), path.join(dstPkgDir, "dist"), { recursive: true });
    }

    const helpRes = spawnSync(process.execPath, [bundledEntry, "--help"], {
      cwd: bundleDir,
      encoding: "utf8",
    });
    assert.equal(helpRes.status, 0, `standalone export-session.js failed: ${helpRes.stderr}`);
    assert.match(helpRes.stdout, /agent-screen-studio-export/);
  } finally {
    fs.rmSync(bundleDir, { recursive: true, force: true });
  }
});

test("MCP stop_and_plan supports renderConfig.clickEffectStyle and enforces showClickEffects precedence", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "mcp-click-style-"));
  const fakeBin = createFakeAgentCaptureScript(tmpDir);
  const sessionsRoot = path.join(tmpDir, "sessions");
  delete process.env.FAKE_CAPTURE_MODE;
  delete process.env.FAKE_MEDIA_SOURCE;

  const { client, close } = await connectTestClient({
    agentCaptureBin: fakeBin,
    sessionsRoot,
    log: () => {},
  });

  try {
    const start1 = await client.callTool({
      name: "start_recording",
      arguments: { windowId: 101, allowInput: true },
    });
    assert.ok(!start1.isError, JSON.stringify(start1));
    const { sessionId: sid1 } = parseToolText(start1 as never) as { sessionId: string };

    await client.callTool({
      name: "perform_action_with_focus",
      arguments: {
        sessionId: sid1,
        actionId: "click_1",
        target: { point: { x: 0.5, y: 0.5 } },
        action: { type: "click" },
      },
    });

    const stop1 = await client.callTool({
      name: "stop_and_plan",
      arguments: {
        sessionId: sid1,
        outputs: {
          renderConfig: { width: 640, height: 360, fps: 30, clickEffectStyle: "spotlight" },
          ffmpeg: { recipe: true, encode: false },
          hyperframes: { scene: true },
        },
      },
    });
    assert.ok(!stop1.isError, JSON.stringify(stop1));
    const res1 = parseToolText(stop1 as never) as { ffmpegRecipePath: string; hyperframesScenePath: string };
    const recipe1 = JSON.parse(fs.readFileSync(res1.ffmpegRecipePath, "utf8")) as { filterGraph: string };
    assert.match(recipe1.filterGraph, /\[click-spotlight\]/);
    const scene1 = JSON.parse(fs.readFileSync(res1.hyperframesScenePath, "utf8")) as { config: { clickEffectStyle?: string } };
    assert.equal(scene1.config.clickEffectStyle, "spotlight");

    // Second session: showClickEffects: false overrides clickEffectStyle
    const start2 = await client.callTool({
      name: "start_recording",
      arguments: { windowId: 101, allowInput: true },
    });
    assert.ok(!start2.isError, JSON.stringify(start2));
    const { sessionId: sid2 } = parseToolText(start2 as never) as { sessionId: string };

    await client.callTool({
      name: "perform_action_with_focus",
      arguments: {
        sessionId: sid2,
        actionId: "click_2",
        target: { point: { x: 0.4, y: 0.4 } },
        action: { type: "click" },
      },
    });

    const invalidStop = await client.callTool({
      name: "stop_and_plan",
      arguments: {
        sessionId: sid2,
        outputs: {
          renderConfig: { clickEffectStyle: "burst" as never },
        },
      },
    });
    assert.equal(invalidStop.isError, true);

    const stop2 = await client.callTool({
      name: "stop_and_plan",
      arguments: {
        sessionId: sid2,
        outputs: {
          renderConfig: { width: 640, height: 360, fps: 30, showClickEffects: false, clickEffectStyle: "ripple" },
          ffmpeg: { recipe: true, encode: false },
        },
      },
    });
    assert.ok(!stop2.isError, JSON.stringify(stop2));
    const res2 = parseToolText(stop2 as never) as { ffmpegRecipePath: string };
    const recipe2 = JSON.parse(fs.readFileSync(res2.ffmpegRecipePath, "utf8")) as { filterGraph: string };
    assert.doesNotMatch(recipe2.filterGraph, /click-(ring|ripple|spotlight|crosshair)/);

    // Third session: MCP stop_and_plan supports new cameraStyle ("drift"/"pulse") & clickEffectStyle ("shutter"/"spark")
    const start3 = await client.callTool({
      name: "start_recording",
      arguments: { windowId: 101, allowInput: true },
    });
    assert.ok(!start3.isError, JSON.stringify(start3));
    const { sessionId: sid3 } = parseToolText(start3 as never) as { sessionId: string };

    await client.callTool({
      name: "perform_action_with_focus",
      arguments: {
        sessionId: sid3,
        actionId: "click_3",
        target: { point: { x: 0.35, y: 0.65 } },
        action: { type: "click" },
      },
    });

    const invalidCamStop = await client.callTool({
      name: "stop_and_plan",
      arguments: {
        sessionId: sid3,
        plannerOptions: { cameraStyle: "orbit" as never },
      },
    });
    assert.equal(invalidCamStop.isError, true);

    const stop3 = await client.callTool({
      name: "stop_and_plan",
      arguments: {
        sessionId: sid3,
        plannerOptions: { cameraStyle: "drift" },
        outputs: {
          renderConfig: { width: 640, height: 360, fps: 30, clickEffectStyle: "shutter" },
          ffmpeg: { recipe: true, encode: false },
          hyperframes: { scene: true },
        },
      },
    });
    assert.ok(!stop3.isError, JSON.stringify(stop3));
    const res3 = parseToolText(stop3 as never) as {
      cameraPlanPath: string;
      ffmpegRecipePath: string;
      hyperframesScenePath: string;
    };
    const recipe3 = JSON.parse(fs.readFileSync(res3.ffmpegRecipePath, "utf8")) as { filterGraph: string };
    assert.match(recipe3.filterGraph, /\[click-shutter-0\]/);
    const scene3 = JSON.parse(fs.readFileSync(res3.hyperframesScenePath, "utf8")) as { config: { clickEffectStyle?: string } };
    assert.equal(scene3.config.clickEffectStyle, "shutter");
    const plan3 = JSON.parse(fs.readFileSync(res3.cameraPlanPath, "utf8")) as {
      zoomSegments: Array<{ points: Array<{ easing: string; scale: number }> }>;
    };
    assert.ok(plan3.zoomSegments.length >= 1);
    assert.equal(plan3.zoomSegments[0].points[2].easing, "linear");
    assert.ok(plan3.zoomSegments[0].points[2].scale > plan3.zoomSegments[0].points[1].scale);
  } finally {
    await close();
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});
