# Contributing to Agent Screen Studio

Thank you for contributing to **Agent Screen Studio**! Please review these guidelines before opening a pull request.

## Development Setup

- **macOS 15+** with Xcode Command Line Tools (Swift 6)
- **Node.js 20+** and **pnpm 9+**
- **FFmpeg / ffprobe** installed in `PATH`

```bash
pnpm install
pnpm build
pnpm test
pnpm smoke
```

## Non-Negotiable Architecture Rules

1. **Single Source of Truth for Contracts**: Field names, enums, normalized `[0..1]` top-left coordinates, and event payloads across these three files must remain strictly synchronized 1:1:
   - `docs/SESSION_SCHEMA.md`
   - `native/Sources/AgentCaptureCLI/Models.swift`
   - `packages/protocol/src/index.ts`
2. **Zero External Dependencies in `native/`**: Keep `native/` strictly limited to Apple system frameworks (`ScreenCaptureKit`, `AVFoundation`, `AVKit`, `ApplicationServices`, `CoreGraphics`, `AppKit`, `SwiftUI`, `Network`). Do not introduce third-party Swift packages.
3. **Unified Monotonic Clock**: All focus event `ptsUs` values must be derived from `mach_continuous_time()` relative to the first-frame host anchor. Never mix wall-clock `Date` timestamps into timeline/camera math.
4. **Safe Automated Testing**: Automated test suites must remain read-only (`--help`, `permissions`, `list-windows`, `inspect-ax`, synthetic fixtures) and never send real mouse clicks or keystrokes to arbitrary desktop windows without user confirmation.

## Verification Before Opening a PR

- If you modified Swift code (`native/`):
  ```bash
  pnpm build:native
  ```
- If you modified TypeScript code (`packages/`):
  ```bash
  pnpm build:ts && pnpm test
  ```
- If you modified packaging scripts (`scripts/`):
  ```bash
  pnpm smoke
  ```

## Commit Convention

This repository follows **Conventional Commits**:

```text
<type>(<scope>): <short imperative summary>
```

### Allowed Types

- `feat`: New user-facing or MCP capability
- `fix`: Bug fix
- `docs`: Documentation or README changes only
- `refactor`: Code restructuring without behavior change
- `perf`: Encoding, rendering, or capture performance improvement
- `test`: Adding or updating tests
- `chore`: Build scripts, CI, dependencies, or repository maintenance

### Recommended Scopes

`native` · `app` · `mcp` · `planner` · `renderer` · `protocol` · `docs` · `ci`

### Examples

```text
feat(planner): add hold-dolly interpolation for drift camera preset
fix(native): guard window geometry epoch during cross-display move
docs(readme): update MCP Stdio configuration example
```

## Pull Request Process

1. Fork the repository and create a branch from `main`.
2. Keep changes focused on one coherent topic.
3. Fill out `.github/PULL_REQUEST_TEMPLATE.md` completely, including actual verification commands run and their results.
4. Ensure CI checks pass before requesting review.
