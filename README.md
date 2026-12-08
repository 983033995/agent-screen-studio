<div align="center">
  <img src="docs/assets/app-icon.png" alt="Agent Screen Studio" width="92" />
  <h1>Agent Screen Studio</h1>
  <p><strong>Agent-first macOS desktop screen recorder, semantic focus tracker, and deterministic auto-zoom video pipeline powered by MCP.</strong></p>

  <p>
    <img src="https://img.shields.io/badge/macOS-15%2B-0B1416?style=flat-square&logo=apple&logoColor=white" alt="macOS 15+" />
    <img src="https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6" />
    <img src="https://img.shields.io/badge/TypeScript-5.7-3178C6?style=flat-square&logo=typescript&logoColor=white" alt="TypeScript" />
    <img src="https://img.shields.io/badge/MCP-Stdio-0F766E?style=flat-square" alt="MCP Stdio" />
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-5EEAD4?style=flat-square" alt="MIT License" /></a>
    <a href="https://github.com/983033995/agent-screen-studio/releases/latest"><img src="https://img.shields.io/github/v/release/983033995/agent-screen-studio?label=Release&amp;style=flat-square" alt="Latest release" /></a>
  </p>

  <p>
    <strong>English</strong> &nbsp;|&nbsp; <a href="README.zh-CN.md">简体中文</a>
    &nbsp;&middot;&nbsp;
    <a href="#launch-film">Watch Demo</a>
    &nbsp;&middot;&nbsp;
    <a href="#mcp-integration">MCP Setup</a>
    &nbsp;&middot;&nbsp;
    <a href="#build-from-source">Build from Source</a>
  </p>
</div>

---

## Launch Film

> **Self-recorded via MCP:** Every product clip in this launch film was captured, directed, focused, and timeline-edited autonomously by an agent driving Agent Screen Studio's own built-in Stdio MCP server.

https://github.com/user-attachments/assets/90df8d25-4b8a-4351-94e2-b999ec249277

<p align="center">
  <sub>Inline HD demo &middot; Also available on <a href="https://github.com/983033995/agent-screen-studio/releases/tag/v0.1.0">GitHub Releases (v0.1.0)</a> &middot; <a href="README.zh-CN.md#%E4%BA%A7%E5%93%81%E5%AE%A3%E4%BC%A0%E7%89%87">中文配音版</a></sub>
</p>

---

## Why Agent-First?

Traditional screen recorders (like Screen Studio) can only guess user intent *after* recording by watching raw mouse coordinates. **Agent Screen Studio** unifies window capture, Accessibility tree inspection, input automation, camera planning, and deterministic MP4 rendering into one decoupled contract — so agents operate any macOS app like a real user and emit semantic focus intent *before* and *after* every interaction.

| Stage | Traditional Recorders | Agent Screen Studio |
| :--- | :--- | :--- |
| **Target Discovery** | Manual window selection or pixel heuristics | Live `CGWindowList` + `AXUIElement` tree inspection with normalized bounds |
| **Pre-aim & Zoom** | Reacts after click happens; camera lags cursor | Emits `pre_focus` before input so the camera glides into position by `action_commit` |
| **Async Loading** | Unaware of UI settling; premature zoom-out | Holds cleanly until agent confirms `post_settled`, then smoothly pans or pulls back |
| **Non-click Actions** | Typing, scrolling, and log reading lack zoom cues | Explicit `mark_focus` supports `mark`, `overview`, `mask`, and `post_settled` |
| **Privacy Redaction** | Frame-by-frame manual blur boxes in post | Semantic `mask` tracks derived directly from UI element bounding boxes |

---

## Interface Showcase

<table>
  <tr>
    <td align="center" width="33%">
      <img src="docs/assets/screen-studio.jpg" alt="Recording Studio" />
      <br /><sub><strong>Recording Workspace</strong><br />Window/Display/Region capture, live wallpaper &amp; camera presets</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/assets/screen-editor.jpg" alt="Timeline Clip Editor" />
      <br /><sub><strong>Non-Destructive Clip Editor</strong><br />Split, trim, reorder, speed, color look &amp; hardware MP4 export</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/assets/screen-mcp.jpg" alt="MCP Integration Settings" />
      <br /><sub><strong>One-Click MCP Setup</strong><br />Auto-generated Stdio MCP JSON ready for any agent client</sub>
    </td>
  </tr>
</table>

---

## Core Capabilities

- **Zero-Dependency Native Capture (`native/`)**: Built purely on Apple system frameworks (`ScreenCaptureKit`, `AVFoundation`, `AVKit`, `ApplicationServices`, `CoreGraphics`, `AppKit`, `SwiftUI`, `Network`). Captures cursorless raw `.mov` (`showsCursor = false`) synchronized on a single monotonic `mach_continuous_time()` clock.
- **Desktop, Menubar & Area Capture**: Supports single-window, full-display, and drag-to-select region capture, plus global shortcuts (`⌃⌥⌘R` start/stop, `⌃⌥⌘A` region capture) and dark/light system appearance sync.
- **7 Camera Motion Styles**: `cinematic`, `snappy`, `arc`, `cut`, `steady`, `drift`, and `pulse` — with nearby-click clustering, comfortable zoom clamping, and epoch-safe pan recovery.
- **9 Click Feedback & Canvas Presets**: Built-in wallpapers (`midnight`, `aurora`, `sunset`, `ocean`, `graphite`, `dawn`, solid/gradient) and 9 click effects (`ring`, `ripple`, `spotlight`, `crosshair`, `press`, `refract`, `focus`, `shutter`, `spark`) with interactive preview replay.
- **Non-Destructive Timeline Editor**: Trim in/out points, split and duplicate clips, reorder segments, adjust playback speed, apply dissolve/black transitions, pick color looks (`original`, `vivid`, `warm`, `cool`, `clear`, `mono`), save drafts (`⌘S`), and export via Apple hardware encoding (`h264_videotoolbox`) with automatic `libx264` fallback.
- **Self-Contained App Bundle**: `AgentScreenStudio.app` ships with bundled `node`, `ffmpeg`, `ffprobe`, `agent-capture`, and the Stdio MCP server — zero external runtime setup required.

---

## Architecture

```mermaid
flowchart LR
  A["AI Agent / MCP Client"] -- "Stdio JSON-RPC" --> B["packages/mcp-server"]
  B -- "JSONL Control + Raw Capture" --> C["native/ agent-capture (Swift 6)"]
  C -- "media/screen.mov + events.jsonl" --> D["packages/planner"]
  D -- "camera_plan.json + timeline" --> E["packages/renderer"]
  E -- "FFmpeg Pipeline / Scene JSON" --> F["1080p MP4 / Desktop Studio"]
```

1. **[native/](native/)**: Swift 6 native CLI (`agent-capture`) and macOS desktop/menubar app (`AgentScreenStudio.app`) using `ScreenCaptureKit`, `AXUIElement`, and `CGEvent`.
2. **[packages/protocol](packages/protocol)**: Shared TypeScript schema definitions (`SessionManifest`, `FocusEvent`, `CameraPlan`, `ZoomSegment`, `RenderConfig`) kept 1:1 with `Models.swift` and [docs/SESSION_SCHEMA.md](docs/SESSION_SCHEMA.md).
3. **[packages/planner](packages/planner)**: Two-stage semantic camera planner handling `pre_focus`, `action_commit`, `post_settled`, privacy `mask` tracks, and auto-edit timelines.
4. **[packages/renderer](packages/renderer) & [packages/mcp-server](packages/mcp-server)**: Deterministic FFmpeg filtergraph/audio timeline builder and Stdio MCP server exposing 7 automation tools.

---

## MCP Integration

Open **Agent Screen Studio → Settings → MCP Setup** and click **Copy JSON** to generate a ready-to-use Stdio configuration for any MCP-compatible client:

```json
{
  "mcpServers": {
    "agent-screen-studio": {
      "command": "/Applications/AgentScreenStudio.app/Contents/Helpers/node",
      "args": [
        "/Applications/AgentScreenStudio.app/Contents/Resources/pipeline/mcp/index.js"
      ],
      "env": {
        "AGENT_CAPTURE_BIN": "/Applications/AgentScreenStudio.app/Contents/Helpers/agent-capture",
        "FFMPEG_BIN": "/Applications/AgentScreenStudio.app/Contents/Helpers/ffmpeg",
        "SESSIONS_DIR": "~/Movies/AgentScreenStudio/Sessions"
      }
    }
  }
}
```

### Available MCP Tools (7)

| Tool | Purpose |
| :--- | :--- |
| `check_permissions` | Verify macOS Screen Recording & Accessibility permissions |
| `list_windows` | Enumerate capturable windows and displays with bounds and PIDs |
| `inspect_window_elements` | Inspect `AXUIElement` accessibility trees with normalized `[0..1]` bounding boxes |
| `start_recording` | Start cursorless window or display capture with monotonic clock alignment |
| `perform_action_with_focus` | Execute geometry-checked `move`, `click`, `right_click`, `type`, or `scroll` wrapped in `pre_focus` + `action_commit` |
| `mark_focus` | Emit semantic `mark`, `overview`, `mask`, or `post_settled` events mid-session |
| `stop_and_plan` | Stop recording, plan camera keyframes, compile timeline, and encode MP4 |

---

## Download the macOS app

Get the `macOS-arm64.zip` archive from the [latest release](https://github.com/983033995/agent-screen-studio/releases/latest), extract it, and move `AgentScreenStudio.app` to Applications. The binary runs on Apple Silicon with macOS 15 or later. A SHA-256 checksum is included on the release page. The app is ad-hoc signed and is not notarized by Apple.

## Build from Source

### Prerequisites

- **macOS 15+** (Apple Silicon or Intel, Swift 6 / Xcode Command Line Tools)
- **Node.js 20+** and **pnpm 10.27.0**
- **FFmpeg / ffprobe** in `PATH` (or via `FFMPEG_BIN` / `FFPROBE_BIN`)
- **macOS Permissions**: Enable **Screen Recording** and **Accessibility** in *System Settings → Privacy & Security* for your terminal/MCP host or `AgentScreenStudio.app`.

### Commands

```bash
# 1. Install workspace dependencies and build Swift + TypeScript
pnpm install
pnpm build

# 2. Run unit tests & read-only CLI smoke checks
pnpm test
pnpm smoke

# 3. Package portable macOS desktop & menubar app (dist/AgentScreenStudio.app)
pnpm build:app
open dist/AgentScreenStudio.app
```

[Release process](docs/RELEASING.md)

For architectural contracts and performance benchmarks, see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), [docs/SESSION_SCHEMA.md](docs/SESSION_SCHEMA.md), and [docs/EDITING_RESEARCH.md](docs/EDITING_RESEARCH.md).

---

## Roadmap

- [x] **M0**: Unified `Session Bundle` contract, Swift `agent-capture` CLI, semantic camera planner, and Stdio MCP server
- [x] **M1**: Native macOS desktop & menubar Studio, non-destructive clip editor, 7 camera styles, 9 click effects, hardware MP4 export, and portable app bundle
- [ ] **M2**: Multi-window focus handoff, keyboard hotspot tracking, and on-device speech caption burn-in

---

## Contributing & License

Contributions, bug reports, and MCP client compatibility feedback are welcome! Please read [CONTRIBUTING.md](CONTRIBUTING.md), follow [Conventional Commits](CONTRIBUTING.md#commit-convention), and abide by our [Code of Conduct](CODE_OF_CONDUCT.md).

Released under the [MIT License](LICENSE).
