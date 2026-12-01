import type { CameraPlan, SessionManifest, TimelineProjectV1 } from "@agent-screen-studio/protocol";
import { RendererError } from "./errors.js";

interface TimelineInput {
  manifest: SessionManifest;
  plan: CameraPlan;
  timeline?: TimelineProjectV1;
}

function invalid(message: string): never {
  throw new RendererError("INVALID_RENDER_INPUT", message, "timeline");
}

/** Validates a compiled timeline, or builds the identity project for unedited input. */
export function buildTimelineProject({ manifest, plan, timeline }: TimelineInput): TimelineProjectV1 {
  const duration = plan.durationMs;
  if (timeline === undefined) {
    return {
      schemaVersion: 1, sessionId: manifest.sessionId, sourceDurationMs: duration,
      outputDurationMs: duration, options: {},
      clips: duration > 0 ? [{
        id: "clip_1", sourceStartMs: 0, sourceEndMs: duration,
        outputStartMs: 0, outputEndMs: duration, speed: 1, kind: "active",
      }] : [],
    };
  }
  if (!timeline || timeline.schemaVersion !== 1 || timeline.sessionId !== manifest.sessionId ||
      timeline.sourceDurationMs !== duration || !Array.isArray(timeline.clips) ||
      (timeline.clips.length === 0) !== (duration === 0)) {
    invalid("Timeline must match the recording session and source duration");
  }
  // Each clip adds a branch to the filter graph. Bound the graph before building it.
  if (timeline.clips.length > 64) invalid("Timeline has more than 64 clips");
  let previousEnd = 0;
  let output = 0;
  for (const clip of timeline.clips) {
    if (!clip) invalid("Timeline clip is missing");
    const { sourceStartMs, sourceEndMs, speed, outputStartMs, outputEndMs } = clip;
    if (![sourceStartMs, sourceEndMs, speed, outputStartMs, outputEndMs].every(Number.isFinite) ||
        sourceStartMs < (clip.kind === "manual" ? 0 : previousEnd) || sourceEndMs <= sourceStartMs || sourceEndMs > duration ||
        (clip.kind === "manual" ? speed < 0.5 || speed > 2 : speed !== 1 && (speed < 1.5 || speed > 2.5)) ||
        (clip.look !== undefined && !["none", "mono", "warm", "cool"].includes(clip.look)) ||
        outputEndMs <= outputStartMs || Math.abs(outputStartMs - output) > 1e-6) {
      invalid("Timeline clips must have ordered source bounds, continuous output bounds and a supported speed");
    }
    if (clip.kind !== "manual" && speed > 1 && plan.zoomSegments.some((seg) => sourceStartMs < seg.endMs && sourceEndMs > seg.startMs)) {
      invalid("A speedup clip overlaps a protected camera segment");
    }
    output += (sourceEndMs - sourceStartMs) / speed;
    if (Math.abs(outputEndMs - output) > 1e-6) invalid("Timeline clip output duration does not match its source range and speed");
    previousEnd = sourceEndMs;
  }
  if (!Number.isFinite(timeline.outputDurationMs) || Math.abs(timeline.outputDurationMs - output) > 1e-6) {
    invalid("Timeline output duration does not match its clips");
  }
  return timeline;
}

export function sourceFrameAt(ms: number, fps: number): number {
  // The first CFR frame with a timestamp at or after this source boundary.
  return Math.ceil(ms * fps / 1000 - 1e-9);
}

export function compileTimelineFilters(project: TimelineProjectV1, fps: number) {
  const { clips, sourceDurationMs } = project;
  if (clips.length === 0 || (clips.length === 1 && clips[0].speed === 1 && (!clips[0].look || clips[0].look === "none") &&
      clips[0].sourceStartMs === 0 && clips[0].sourceEndMs === sourceDurationMs)) {
    return undefined;
  }
  const filters: string[] = [];
  const sources = clips.map((_, i) => `[slice${i}]`);
  const outputs = clips.map((_, i) => `[clip${i}]`);
  if (clips.length > 1) filters.push(`[source]split=${clips.length}${sources.join("")}`);
  let exactOutputFrames = 0;
  let outputFrames = 0;
  for (const [i, clip] of clips.entries()) {
    const start = sourceFrameAt(clip.sourceStartMs, fps);
    const end = sourceFrameAt(clip.sourceEndMs, fps);
    exactOutputFrames += (end - start) / clip.speed;
    const frameCount = Math.round(exactOutputFrames) - outputFrames;
    if (frameCount < 1) invalid(`Clip ${clip.id} is shorter than one frame at ${fps} fps`);
    outputFrames += frameCount;
    const input = clips.length === 1 ? "[source]" : sources[i];
    const speedFilters = clip.speed === 1 ? "setpts=PTS-STARTPTS" :
      `settb=AVTB,setpts=(PTS-STARTPTS)/${clip.speed},fps=${fps}:start_time=0:round=up,tpad=stop_mode=clone:stop_duration=1,trim=end_frame=${frameCount}`;
    const grade = { none: "", mono: ",hue=s=0", warm: ",colorbalance=rm=.08:bm=-.08",
      cool: ",colorbalance=rm=-.08:bm=.08" }[clip.look ?? "none"];
    filters.push(`${input}trim=start_frame=${start}:end_frame=${end},${speedFilters}${grade}${outputs[i]}`);
  }
  const joined = clips.length === 1 ? outputs[0] : "[joined]";
  if (clips.length > 1) filters.push(`${outputs.join("")}concat=n=${clips.length}:v=1:a=0${joined}`);
  filters.push(`${joined}settb=1/(${fps}),setpts=N[edited]`);
  return { filters, outputFrames };
}
