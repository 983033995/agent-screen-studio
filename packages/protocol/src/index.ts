export interface RectBox {
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface Point2D {
  x: number;
  y: number;
}

export interface PermissionStatus {
  screenRecording: boolean;
  accessibility: boolean;
  /** Absent for older native helpers. */
  microphone?: boolean;
}

export interface WindowInfo {
  windowId: number;
  pid: number;
  appName: string;
  bundleId?: string | null;
  title: string;
  bounds: RectBox;
  isOnScreen: boolean;
  layer: number;
}

export type CaptureMode = "window" | "display";

export interface DisplayInfo {
  displayId: number;
  /** Quartz global logical points, with a top-left origin. */
  bounds: RectBox;
  pixelWidth: number;
  pixelHeight: number;
  scaleFactor: number;
  isMain: boolean;
  name?: string | null;
}

export interface AXNodeInfo {
  role: string;
  subrole?: string | null;
  title?: string | null;
  description?: string | null;
  identifier?: string | null;
  bounds: RectBox;
  normalizedBounds?: RectBox | null;
}

export interface GeometryEpochInfo {
  geometryEpoch: number;
  startPtsUs: number;
  bounds: RectBox;
  scaleFactor: number;
}

export type RecordingAudioSource = "system" | "microphone";

export interface RecordingAudioTrack {
  source: RecordingAudioSource;
  index: number;
}

/** Optional independently captured camera movie. Offset is relative to screen-video t=0. */
export interface RecordingCameraTrack {
  /** Session-relative camera movie path. */
  mediaPath: string;
  /** First camera frame position on the screen recording source clock. */
  startOffsetMs: number;
}

export interface SessionManifest {
  schemaVersion: number;
  sessionId: string;
  createdAt: string;
  anchorHostTimeNs: number;
  anchorHostTimeNsStr?: string;
  durationMs: number;
  durationUs?: number;
  fps: number;
  sourceWidth: number;
  sourceHeight: number;
  scaleFactor: number;
  window: WindowInfo;
  showsCursor: boolean;
  mediaPath: string;
  audioTracks?: RecordingAudioTrack[];
  cameraTrack?: RecordingCameraTrack;
  eventsPath: string;
  geometryEpochs?: GeometryEpochInfo[];
  captureMode?: CaptureMode;
  display?: DisplayInfo | null;
  excludedBundleIds?: string[];
}

export type FocusPhase =
  | "pre_focus"
  | "action_commit"
  | "post_settled"
  | "mark"
  | "overview"
  | "mask";

export type FocusOrigin = "agent" | "auto_app_switch";

export interface FocusEvent {
  seq: number;
  actionId: string;
  phase: FocusPhase;
  hostTimeNs: number;
  hostTimeNsStr?: string;
  ptsUs: number;
  geometryEpoch: number;
  space: "window_norm" | "display_norm";
  bbox?: RectBox | null;
  cursor?: Point2D | null;
  click?: boolean | null;
  semanticLabel?: string | null;
  appBundleId?: string | null;
  appPid?: number | null;
  windowId?: number | null;
  origin?: FocusOrigin;
}

export type ActionEffect = "none" | "partial" | "applied" | "unknown";

export interface ActionResult {
  ok: boolean;
  action: string;
  hostTimeNs: number;
  hostTimeNsStr?: string;
  point?: Point2D | null;
  detail?: string | null;
  actionEffect?: ActionEffect;
}

export interface RecordErrorInfo {
  code: string;
  message: string;
  actionEffect?: ActionEffect;
}

export interface RecordReadyMessage {
  type: "ready";
  status: "recording";
  protocolVersion: number;
  sessionId: string;
  windowId: number;
  outDir: string;
  geometryEpoch: number;
  scaleFactor: number;
  captureMode?: CaptureMode;
  displayId?: number;
}

export interface RecordFatalMessage {
  type: "fatal";
  error: RecordErrorInfo;
}

export interface RecordAudioWarningMessage {
  type: "audio_warning";
  source: RecordingAudioSource;
  status: "interrupted" | "resumed";
}

export interface RecordCameraWarningMessage {
  type: "camera_warning";
  message: string;
  interrupted: boolean;
}

export interface RecordCameraPreviewWarningMessage {
  type: "camera_preview_warning";
  message: string;
}

export interface RecordResultMessage<T = unknown> {
  type: "result";
  requestId: string | null;
  ok: boolean;
  data?: T;
  error?: RecordErrorInfo;
}

export interface RecordStoppedMessage {
  type: "stopped";
  sessionId: string;
  manifestPath: string;
  manifest: SessionManifest;
}

export type RecordStdoutMessage =
  | RecordReadyMessage
  | RecordFatalMessage
  | RecordAudioWarningMessage
  | RecordCameraWarningMessage
  | RecordCameraPreviewWarningMessage
  | RecordResultMessage
  | RecordStoppedMessage;

export interface RecordInspectData {
  geometryEpoch: number;
  windowBounds: RectBox;
  nodes: AXNodeInfo[];
}

export interface RecordActData {
  geometryEpoch: number;
  actionResult: ActionResult;
  normalizedPoint?: Point2D | null;
}

export interface RecordEventData {
  geometryEpoch: number;
  event: FocusEvent;
}

export interface RecordStopData {
  sessionId: string;
  manifestPath: string;
  durationMs: number;
  durationUs?: number;
}

export type ZoomEasing = "easeInOutCubic" | "spring" | "linear" | "easeOutExpo" | "easeOutBack" | "smootherstep";
export type CameraStylePreset = "cinematic" | "snappy" | "arc" | "cut" | "steady" | "drift" | "pulse";

export interface ZoomPoint {
  tMs: number;
  /** Normalized center X (0..1) */
  x: number;
  /** Normalized center Y (0..1) */
  y: number;
  scale: number;
  easing: ZoomEasing;
  /** A step holds the preceding framing until this point's tMs. */
  interpolation?: "smooth" | "step";
}

export interface ZoomSegment {
  id: string;
  startMs: number;
  endMs: number;
  points: ZoomPoint[];
  triggerActionIds: string[];
  reason: string;
}

export interface CursorSample {
  tMs: number;
  x: number;
  y: number;
  click: boolean;
}

export interface MaskRegion {
  id: string;
  startMs: number;
  endMs: number;
  bbox: RectBox;
  style: "solid" | "pixelate";
  color: string;
  label?: string;
}

/** Optional privacy-track.json; rows use the uncut source clock and top-left origin. */
export interface PrivacyTrackV1 {
  schemaVersion: 1;
  sessionId: string;
  capturedMaskSeqs: number[];
  masks: Pick<MaskRegion, "id" | "startMs" | "endMs" | "bbox">[];
}

export interface CameraPlan {
  /** If true, retain the edited zoom segments when rebuilding the rest of the plan. */
  editorCameraPlanOverride?: boolean;
  schemaVersion: 1;
  sessionId: string;
  durationMs: number;
  fps: number;
  zoomSegments: ZoomSegment[];
  cursorTrack: CursorSample[];
  masks: MaskRegion[];
}

export type WallpaperPreset = "none" | "midnight" | "aurora" | "sunset" | "ocean" | "graphite" | "dawn";
export type WallpaperGradientConfig = { type: "gradient"; from: string; to: string; angleDeg?: number };
export type ClickEffectStyle = "ring" | "ripple" | "spotlight" | "crosshair" | "press" | "refract" | "focus" | "shutter" | "spark";

export interface RenderConfig {
  width: number;
  height: number;
  fps: number;
  background: string;
  paddingRatio: number;
  cornerRadiusPx: number;
  motionBlurStrength: number;
  showFakeCursor: boolean;
  /** Paint a timed click highlight into the FFmpeg export. */
  showClickEffects?: boolean;
  /** Click highlight geometry style when click effects are enabled (default "ring"). */
  clickEffectStyle?: ClickEffectStyle;
  wallpaper?: WallpaperPreset | WallpaperGradientConfig;
}

export type ClipLook = "none" | "mono" | "warm" | "cool";

export interface SourceEditRange {
  startMs: number;
  endMs: number;
  speed?: number;
  look?: ClipLook;
}

export interface AutoEditOptions {
  autoTrimIdle?: boolean;
  idleSpeedup?: false | number;
  trimStartMs?: number;
  /** Absolute source time, in milliseconds. */
  trimEndMs?: number;
  /** Explicit retained intervals. When present, they replace automatic and edge trims. */
  sourceRanges?: SourceEditRange[];
}

export interface TimelineClip {
  id: string;
  sourceStartMs: number;
  sourceEndMs: number;
  outputStartMs: number;
  outputEndMs: number;
  speed: number;
  kind: "active" | "idle_speedup" | "manual";
  look?: ClipLook;
}

export interface TimelineProjectV1 {
  schemaVersion: 1;
  sessionId: string;
  sourceDurationMs: number;
  outputDurationMs: number;
  options: AutoEditOptions;
  /** Half-open source intervals, in order, before render FPS quantization. */
  clips: TimelineClip[];
}
