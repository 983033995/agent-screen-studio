export type RendererErrorCode =
  | "INVALID_RENDER_INPUT"
  | "UNSUPPORTED_SCHEMA_VERSION"
  | "SESSION_MISMATCH"
  | "UNSUPPORTED_RENDER_FEATURE";

/** Structured error thrown by renderer builders with machine-readable code and field path. */
export class RendererError extends Error {
  readonly code: RendererErrorCode;
  readonly field?: string;

  constructor(code: RendererErrorCode, message: string, field?: string) {
    super(message);
    this.name = "RendererError";
    this.code = code;
    this.field = field;
  }
}
