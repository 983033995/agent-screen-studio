import type { FocusEvent, MaskRegion, PrivacyTrackV1, SessionManifest } from "@agent-screen-studio/protocol";
import { PlannerError } from "./errors.js";

/** Snapshot of the captured mask IDs prevents stale edits from hiding a newer recording mask. */
export function parsePrivacyTrack(raw: string, manifest: SessionManifest, events: FocusEvent[]): MaskRegion[] {
  try {
    const track = JSON.parse(raw) as Partial<PrivacyTrackV1> | null;
    const seqs = events.filter(e => e.phase === "mask").map(e => e.seq).sort((a, b) => a - b);
    if (track?.schemaVersion !== 1 || track.sessionId !== manifest.sessionId || !Array.isArray(track.masks) ||
        JSON.stringify(seqs) !== JSON.stringify(track.capturedMaskSeqs) || new Set(seqs).size !== seqs.length) {
      throw new Error("脱敏轨格式、会话或录制遮罩已变化，请重新核对");
    }
    const ids = new Set<string>();
    return track.masks.map((row: Partial<PrivacyTrackV1["masks"][number]> | null, index: number) => {
      const { id, bbox, startMs, endMs } = row ?? {};
      if (!id || typeof id !== "string" || ids.has(id) || typeof startMs !== "number" || !Number.isSafeInteger(startMs) ||
          typeof endMs !== "number" || !Number.isSafeInteger(endMs) || startMs < 0 || endMs <= startMs || endMs > manifest.durationMs ||
          !bbox || ![bbox.x, bbox.y, bbox.w, bbox.h].every(Number.isFinite) || bbox.x < 0 || bbox.y < 0 ||
          bbox.w <= 0 || bbox.h <= 0 || bbox.x + bbox.w > 1 || bbox.y + bbox.h > 1) {
        throw new Error(`遮罩 #${index + 1} (${id ?? "?"}, ${startMs}–${endMs} ms)：时间、区域或 ID 无效`);
      }
      ids.add(id);
      return { id, bbox, startMs, endMs, style: "solid", color: "#1c1c1e" };
    });
  } catch (err) {
    throw new PlannerError("INVALID_PRIVACY_TRACK", `privacy-track.json: ${err instanceof Error ? err.message : String(err)}`);
  }
}
