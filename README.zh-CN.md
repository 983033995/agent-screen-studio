<div align="center">
  <img src="docs/assets/app-icon.png" alt="Agent Screen Studio" width="92" />
  <h1>Agent Screen Studio</h1>
  <p><strong>面向任意 macOS 桌面应用的 Agent-First 自动录屏、语义焦点追踪与智能运镜剪辑系统。</strong></p>

  <p>
    <img src="https://img.shields.io/badge/macOS-15%2B-0B1416?style=flat-square&logo=apple&logoColor=white" alt="macOS 15+" />
    <img src="https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6" />
    <img src="https://img.shields.io/badge/TypeScript-5.7-3178C6?style=flat-square&logo=typescript&logoColor=white" alt="TypeScript" />
    <img src="https://img.shields.io/badge/MCP-Stdio-0F766E?style=flat-square" alt="MCP Stdio" />
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-5EEAD4?style=flat-square" alt="MIT License" /></a>
    <a href="https://github.com/983033995/agent-screen-studio/releases/latest"><img src="https://img.shields.io/github/v/release/983033995/agent-screen-studio?label=Release&amp;style=flat-square" alt="Latest release" /></a>
  </p>

  <p>
    <a href="README.md">English</a> &nbsp;|&nbsp; <strong>简体中文</strong>
    &nbsp;&middot;&nbsp;
    <a href="#产品宣传片">观看宣传片</a>
    &nbsp;&middot;&nbsp;
    <a href="#mcp-接入指南">MCP 接入</a>
    &nbsp;&middot;&nbsp;
    <a href="#从源码构建">源码构建</a>
  </p>
</div>

---

## 产品宣传片

> **由本应用通过 MCP 自己录制剪辑完成：** 本支宣传片中的软件演示镜头、运镜推拉、时间轴分割与导出画面，均由 Agent 调用 Agent Screen Studio 内置的 Stdio MCP 服务自动操控软件自身录制并剪辑输出。

https://github.com/user-attachments/assets/59bcc8e3-a9ba-4f98-a2f5-edf611926e33

<p align="center">
  <sub>点击上方播放器直接预览 &middot; 高清原片下载见 <a href="https://github.com/983033995/agent-screen-studio/releases/tag/v0.1.0">GitHub Releases (v0.1.0)</a> &middot; <a href="README.md#launch-film">English Version</a></sub>
</p>

---

## 为什么选择 Agent-First 架构？

传统录屏剪辑工具（如 Screen Studio / 花录）只能在录屏结束后通过鼠标像素与坐标事后猜测点击意图。**Agent Screen Studio** 将窗口采集、辅助功能控件树（AX）解析、拟人化操作、运镜规划与确定性渲染统一为标准契约，让 AI Agent 在操作任意 macOS 应用的前后主动发出精确控件边界与焦点语义。

| 环节 | 传统人工录屏工具 | Agent Screen Studio |
| :--- | :--- | :--- |
| **目标识别** | 手动选窗或事后猜坐标 | 实时枚举 `CGWindowList` 与 `AXUIElement` 控件树，获取归一化精确坐标 |
| **预瞄运镜** | 点击发生后才补插推近，镜头常滞后于光标 | 操作前发出 `pre_focus`，镜头先平稳到位，最迟在 `action_commit` 对齐落点 |
| **等待加载** | 界面异步渲染时无法判断何时回拉全景 | 由 Agent 确认 `post_settled` 后再平滑过渡到下一焦点或拉回全景 |
| **无点击交互** | 键盘输入、滚动阅读、终端输出无点击即不聚焦 | 支持随时调用 `mark_focus` 标记 `mark` / `overview` / `mask` / `post_settled` |
| **隐私脱敏** | 事后逐帧手动拖拽模糊遮罩矩形 | 直接依据控件边界框生成静态/语义 `mask` 脱敏轨 |

---

## 界面实景概览

<table>
  <tr>
    <td align="center" width="33%">
      <img src="docs/assets/screen-studio.jpg" alt="录制工作台" />
      <br /><sub><strong>主工作台</strong><br />支持窗口/屏幕/框选录制、壁纸画布与运镜曲线实时预览</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/assets/screen-editor.jpg" alt="时间轴剪辑器" />
      <br /><sub><strong>无损时间轴剪辑器</strong><br />支持分段、分割、倍速、转场、调色与硬件编码导出 MP4</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/assets/screen-mcp.jpg" alt="MCP 接入设置" />
      <br /><sub><strong>一键 MCP 接入</strong><br />根据本机路径自动生成 Stdio MCP 配置，点击即可复制</sub>
    </td>
  </tr>
</table>

---

## 核心功能特性

- **停止即保存**：原片落盘后即可在「成片与会话」打开工程或继续录制。自动生成 MP4 在后台运行，导出失败可以从原会话重试。
- **摄像头画中画**：在录制页打开摄像头并选择设备。开始录制后，独立浮窗会显示实际写入相机轨道的画面；等待首帧或断流时会显示状态。「运镜 → 摄像头画中画 → 形状」可以选择圆形或圆角矩形。圆形会居中裁切人像，矩形保留原始宽高比。两种形状均可调整大小和四角位置；带摄像头轨的会话也可以录后修改并重新导出。若启用了摄像头却没有保存人像轨，会话详情会提示。屏幕上的脱敏遮罩不会遮盖独立摄像头轨。
- **原生零第三方依赖采集 (`native/`)**：纯 Apple 系统框架实现（`ScreenCaptureKit`、`AVFoundation`、`AVKit`、`ApplicationServices`、`CoreGraphics`、`AppKit`、`SwiftUI`、`Network`），录制无系统光标原片（`showsCursor = false`），全部事件基于单调时钟 `mach_continuous_time()` 对齐 `ptsUs`。
- **桌面端 / 菜单栏 / 框选录制**：支持单窗口、全屏与任意显示器拖拽框选录制，支持全局快捷键（`⌃⌥⌘R` 开始/停止、`⌃⌥⌘A` 框选录制）及系统浅色/深色外观同步。
- **7 种智能运镜风格**：`cinematic`、`snappy`、`arc`、`cut`、`steady`、`drift`、`pulse`，支持相邻点击防眩晕聚类、舒适倍率钳制与全景回拉。
- **9 款点击反馈与壁纸预设**：内置多款质感渐变/纯色壁纸，提供 `ring`、`ripple`、`spotlight`、`crosshair`、`press`、`refract`（折光）、`focus`（聚焦）、`shutter`（快门角标）、`spark`（微光星芒）共 9 种点击效果并支持面板实时重放预览。
- **原片时间轴无损精剪**：在「成片与会话」中进入「剪辑原片」，支持出入点裁剪、分割与复制片段、重排顺序、倍速调整、叠化/黑场转场、6 种调色滤镜与草稿保存（`⌘S`），导出优先采用 Apple 硬件编码（`h264_videotoolbox`）并在不可用时自动回退兼容编码。
- **开箱即用独立应用包**：`AgentScreenStudio.app` 内置完整 `node`、`ffmpeg`、`ffprobe`、`agent-capture` 与 MCP 服务，开包即可接入。

---

## 系统架构

```mermaid
flowchart LR
  A["AI Agent / MCP 客户端"] -- "Stdio JSON-RPC" --> B["packages/mcp-server"]
  B -- "JSONL 控制指令 + 采集" --> C["native/ agent-capture (Swift 6)"]
  C -- "media/screen.mov + events.jsonl" --> D["packages/planner"]
  D -- "camera_plan.json + 时间轴" --> E["packages/renderer"]
  E -- "FFmpeg 管线 / 场景描述" --> F["1080p MP4 / 桌面工作台"]
```

1. **[native/](native/)**：Swift 6 原生采集驱动 CLI（`agent-capture`）与 macOS 桌面/菜单栏应用（`AgentScreenStudio.app`）。
2. **[packages/protocol](packages/protocol)**：TypeScript 统一契约定义，与 Swift `Models.swift` 及 [docs/SESSION_SCHEMA.md](docs/SESSION_SCHEMA.md) 保持严格 1:1 同步。
3. **[packages/planner](packages/planner)**：两段式语义运镜规划器与时间轴编译器，处理 `pre_focus` / `action_commit` / `post_settled` 与隐私遮罩轨。
4. **[packages/renderer](packages/renderer) & [packages/mcp-server](packages/mcp-server)**：确定性 FFmpeg 滤镜管线生成器与标准 Stdio MCP 服务端。

---

## MCP 接入指南

打开 **Agent Screen Studio → 设置 → MCP 接入**，点击 **复制 JSON** 并粘贴到支持 Stdio MCP 的客户端配置中：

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

### 暴露的 7 个核心 MCP 工具

| 工具名称 | 功能说明 |
| :--- | :--- |
| `check_permissions` | 检查 macOS「屏幕录制」与「辅助功能」权限状态 |
| `list_windows` | 枚举可捕获的桌面窗口与显示器列表及边界坐标 |
| `inspect_window_elements` | 读取目标窗口 `AXUIElement` 控件树及归一化 `[0..1]` 边界框 |
| `start_recording` | 启动单窗口或单显示器无光标高帧率采集 |
| `perform_action_with_focus` | 执行经过边界与遮挡校验的移动/点击/右键/输入/滚轮，并自动成对写入 `pre_focus` 与 `action_commit` |
| `mark_focus` | 在会话中随时打入 `mark`、`overview`、`mask` 或 `post_settled` 语义标记 |
| `stop_and_plan` | 停录、规划运镜关键帧、编译时间轴并按需导出成片 MP4 |

---

## 下载 macOS 应用

从[最新发布版](https://github.com/983033995/agent-screen-studio/releases/latest)下载名称以 `macOS-arm64.zip` 结尾的文件，解压后将 `AgentScreenStudio.app` 拖入「应用程序」。适用于 Apple Silicon 和 macOS 15 及以上。下载页同时提供 SHA-256 校验文件。当前包使用临时签名，未经 Apple 公证。

## 从源码构建

### 环境要求与权限

- **macOS 15+**（Swift 6 / Xcode Command Line Tools）
- **Node.js 20+** 与 **pnpm 10.27.0**
- **FFmpeg / ffprobe**（位于 `PATH` 或通过 `FFMPEG_BIN` / `FFPROBE_BIN` 指定）
- **系统权限**：在「系统设置 → 隐私与安全性」中为运行终端 / MCP 客户端或 `AgentScreenStudio.app` 开启 **屏幕录制** 与 **辅助功能** 权限。

### 构建与验证命令

```bash
# 1. 安装依赖并全量构建（Swift + TypeScript）
pnpm install
pnpm build

# 2. 运行单元测试与只读 CLI 冒烟检查
pnpm test
pnpm smoke

# 3. 打包独立 macOS 桌面与菜单栏应用（dist/AgentScreenStudio.app）
pnpm build:app
open dist/AgentScreenStudio.app
```

更多协议细节与剪辑实测参考：[架构设计](docs/ARCHITECTURE.md) · [会话契约规范](docs/SESSION_SCHEMA.md) · [剪辑调研与性能实测](docs/EDITING_RESEARCH.md)。

---

[打包与发版流程](docs/RELEASING.md)

## 路线图

- [x] **M0**：项目骨架、统一 `Session Bundle` 协议、原生 Swift 采集/AX/驱动 CLI、运镜规划器与 Stdio MCP Server
- [x] **M1**：原生桌面工作台与菜单栏应用、无损时间轴剪辑器、7 种运镜风格、9 款点击反馈、硬件加速 MP4 导出与便携安装包
- [ ] **M2**：多窗口焦点切换、键盘热区自动跟踪与本地语音字幕自动烧录

后续方向见[录屏竞品调研与迭代清单](docs/COMPETITOR_ROADMAP.zh-CN.md)：按优先级列出了参考产品、现有基础与每项的验收标准。

---

## 参与贡献与开源协议

欢迎提交 Issue、Feature Request 与 Pull Request！提交代码前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)（含提交规范与契约同步检查清单），并遵守 [行为准则](CODE_OF_CONDUCT.md)。

本项目基于 [MIT License](LICENSE) 开源。
