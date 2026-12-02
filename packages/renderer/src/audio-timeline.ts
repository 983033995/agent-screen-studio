import type { TimelineProjectV1 } from "@agent-screen-studio/protocol";

export interface AudioTimelineFilters {
  filters: string[];
  outputSamples: number;
  output: string;
}

/** Map one source audio track through the exact frame-quantized video edit. */
export function compileAudioTimelineFilters(
  timeline: TimelineProjectV1,
  fps: number,
  trackIndex = 0,
  sampleRate = 48_000,
): AudioTimelineFilters | undefined {
  if (timeline.clips.length === 0) return undefined;

  const audioInputs = timeline.clips.map((_, index) => `[audio-${trackIndex}-base-${index}]`);
  const output = trackIndex === 0 ? "[aout]" : `[aout-${trackIndex}]`;
  const sourceSamples = Math.round(timeline.sourceDurationMs * sampleRate / 1000);
  const filters = [
    `[0:a:${trackIndex}]aresample=async=1:first_pts=0:osr=${sampleRate},apad=whole_len=${sourceSamples},atrim=end_sample=${sourceSamples},asplit=${audioInputs.length}${audioInputs.join("")}`,
  ];
  const outputs: string[] = [];
  let exactOutputFrames = 0;
  let outputFrames = 0;

  for (const [index, clip] of timeline.clips.entries()) {
    const startFrame = Math.ceil(clip.sourceStartMs * fps / 1000 - 1e-9);
    const endFrame = Math.ceil(clip.sourceEndMs * fps / 1000 - 1e-9);
    const sourceSamplesStart = Math.round(startFrame * sampleRate / fps);
    const sourceSamplesEnd = Math.round(endFrame * sampleRate / fps);
    exactOutputFrames += (endFrame - startFrame) / clip.speed;
    const clipFrames = Math.round(exactOutputFrames) - outputFrames;
    outputFrames += clipFrames;
    const outputSamples = Math.round(clipFrames * sampleRate / fps);
    const segment = `[audio-${trackIndex}-segment-${index}]`;
    outputs.push(segment);

    const tempo: string[] = [];
    let remaining = clip.speed;
    while (remaining > 2) {
      tempo.push("atempo=2");
      remaining /= 2;
    }
    if (remaining !== 1) tempo.push(`atempo=${Number(remaining.toFixed(8))}`);

    filters.push(
      `${audioInputs[index]}atrim=start_sample=${sourceSamplesStart}:end_sample=${sourceSamplesEnd},asetpts=PTS-STARTPTS,${[
        ...tempo,
        `apad=whole_len=${outputSamples}`,
        `atrim=end_sample=${outputSamples}`,
        "asetpts=N/SR/TB",
      ].join(",")}${segment}`,
    );
  }

  if (outputs.length === 1) {
    filters.push(`${outputs[0]}anull${output}`);
  } else {
    filters.push(`${outputs.join("")}concat=n=${outputs.length}:v=0:a=1${output}`);
  }
  return {
    filters,
    output,
    outputSamples: Math.round(outputFrames * sampleRate / fps),
  };
}
