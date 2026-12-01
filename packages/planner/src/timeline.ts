import type {
  AutoEditOptions, CameraPlan, FocusEvent, SessionManifest, TimelineClip, TimelineProjectV1,
} from "@agent-screen-studio/protocol";
import { PlannerError } from "./errors.js";

const ACTIVITY_PHASES = new Set(["pre_focus", "action_commit", "post_settled", "mark", "overview"]);
const EDGE_IDLE_MS = 1200;
const HEAD_PAD_MS = 400;
const TAIL_PAD_MS = 800;
const IDLE_GUARD_MS = 300;
const MIN_SPEEDUP_MS = 2800;

interface Range {
  start: number;
  end: number;
}

/** Compiles a non-destructive edit; camera and mask times stay on the source axis. */
export function compileTimeline(
  manifest: SessionManifest,
  plan: CameraPlan,
  events: FocusEvent[],
  options: AutoEditOptions = {}
): TimelineProjectV1 {
  const duration = plan.durationMs;
  if (manifest.sessionId !== plan.sessionId || !Number.isFinite(duration) || duration < 0) {
    throw new PlannerError("INVALID_ARGUMENT", "Timeline requires a matching session and valid source duration");
  }
  const { autoTrimIdle, idleSpeedup, trimStartMs, trimEndMs, sourceRanges } = options;
  if (sourceRanges !== undefined) {
    if (!Array.isArray(sourceRanges) || sourceRanges.length < 1 || sourceRanges.length > 64) {
      throw new PlannerError("INVALID_ARGUMENT", "Explicit edits require 1 to 64 retained ranges");
    }
    let outputDurationMs = 0;
    const clips: TimelineClip[] = sourceRanges.map((range, idx) => {
      if (!range || !Number.isSafeInteger(range.startMs) || !Number.isSafeInteger(range.endMs) ||
          range.startMs < 0 || range.endMs <= range.startMs || range.endMs > duration) {
        throw new PlannerError("INVALID_ARGUMENT", "Retained ranges must be non-empty and inside the recording");
      }
      const speed = range.speed ?? 1;
      if (!Number.isFinite(speed) || speed < 0.5 || speed > 2 ||
          (range.look !== undefined && !["none", "mono", "warm", "cool"].includes(range.look))) {
        throw new PlannerError("INVALID_ARGUMENT", "Unsupported clip speed or look");
      }
      const outputStartMs = outputDurationMs;
      outputDurationMs += (range.endMs - range.startMs) / speed;
      return {
        id: `clip_${idx + 1}`, sourceStartMs: range.startMs, sourceEndMs: range.endMs,
        outputStartMs, outputEndMs: outputDurationMs, speed, kind: "manual",
        ...(range.look && range.look !== "none" ? { look: range.look } : {}),
      };
    });
    return { schemaVersion: 1, sessionId: manifest.sessionId, sourceDurationMs: duration,
      outputDurationMs, options: { sourceRanges }, clips };
  }
  if (autoTrimIdle !== undefined && typeof autoTrimIdle !== "boolean") {
    throw new PlannerError("INVALID_ARGUMENT", "autoTrimIdle must be boolean");
  }
  if (idleSpeedup !== undefined && idleSpeedup !== false &&
      (!Number.isFinite(idleSpeedup) || idleSpeedup < 1.5 || idleSpeedup > 2.5)) {
    throw new PlannerError("INVALID_ARGUMENT", "idleSpeedup must be false or a number within 1.5..2.5");
  }
  let start = trimStartMs ?? 0;
  let end = trimEndMs ?? duration;
  if (!Number.isFinite(start) || !Number.isFinite(end) || start < 0 || end > duration ||
      (end <= start && (duration !== 0 || trimStartMs !== undefined || trimEndMs !== undefined))) {
    throw new PlannerError("INVALID_ARGUMENT", "Trim bounds must define a non-empty range within the source duration");
  }

  const marks = events
    .filter((event) => ACTIVITY_PHASES.has(event.phase) &&
      Number.isFinite(event.ptsUs) && event.ptsUs >= 0 && event.ptsUs / 1000 <= duration)
    .sort((a, b) => a.ptsUs - b.ptsUs || a.seq - b.seq);
  const activity: Range[] = marks.map((event) => ({ start: event.ptsUs / 1000, end: event.ptsUs / 1000 }));
  if (marks.length > 0) {
    for (const epoch of manifest.geometryEpochs ?? []) {
      const t = epoch.startPtsUs / 1000;
      if (t > 0 && t <= duration) activity.push({ start: t, end: t });
    }
    for (const seg of plan.zoomSegments) {
      activity.push({ start: seg.startMs, end: seg.endMs });
    }
  }
  activity.sort((a, b) => a.start - b.start || a.end - b.end);

  if (autoTrimIdle && activity.length > 0) {
    const first = activity[0].start;
    const last = activity.reduce((max, range) => Math.max(max, range.end), 0);
    const autoStart = trimStartMs === undefined && first > EDGE_IDLE_MS ? first - HEAD_PAD_MS : start;
    const autoEnd = trimEndMs === undefined && duration - last > EDGE_IDLE_MS ? last + TAIL_PAD_MS : end;
    // A manual bound can exclude every activity. In that case it wins over auto trim.
    if (autoEnd > autoStart) {
      start = autoStart;
      end = autoEnd;
    }
  }

  const clips: TimelineClip[] = [];
  let outputDurationMs = 0;
  const append = (a: number, b: number, speed: number) => {
    if (b <= a) return;
    const outputStartMs = outputDurationMs;
    outputDurationMs += (b - a) / speed;
    clips.push({
      id: `clip_${clips.length + 1}`, sourceStartMs: a, sourceEndMs: b,
      outputStartMs, outputEndMs: outputDurationMs, speed,
      kind: speed > 1 ? "idle_speedup" :
        (a === trimStartMs || b === trimEndMs) ? "manual" : "active",
    });
  };

  if (idleSpeedup && activity.length > 0) {
    // Only gaps bounded by activity on both sides are candidates for acceleration.
    let protectedEnd = activity[0].end;
    let cursor = start;
    for (const range of activity.slice(1)) {
      const idleStart = Math.max(start, protectedEnd + IDLE_GUARD_MS);
      const idleEnd = Math.min(end, range.start - IDLE_GUARD_MS);
      if (idleEnd - idleStart >= MIN_SPEEDUP_MS) {
        append(cursor, idleStart, 1);
        append(idleStart, idleEnd, idleSpeedup);
        cursor = idleEnd;
      }
      protectedEnd = Math.max(protectedEnd, range.end);
    }
    append(cursor, end, 1);
  } else {
    append(start, end, 1);
  }

  return {
    schemaVersion: 1, sessionId: manifest.sessionId, sourceDurationMs: duration,
    outputDurationMs, options: { ...options }, clips,
  };
}
