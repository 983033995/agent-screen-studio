# 系统架构设计（Architecture）

## 1. 为什么 Agent-First 录屏优于事后猜测？

| 环节 | 传统人工录屏（Screen Studio / 花录） | Agent Screen Studio |
|---|---|---|
| **预瞄阶段** | 只能在点击发生时事后补插推近，镜头常滞后于光标 | `pre_focus` 在点击前发出，镜头先平稳到位，最迟在 `action_commit` 对齐目标 |
| **等待加载** | 点击后界面异步渲染，软件不知何时切回全景 | `post_settled` 由 Agent 确认 UI 稳定后再从 `post_settled` 时刻起平滑过渡到新框或拉回全景 |
| **无点击交互** | 键盘输入、滚动阅读、终端日志无点击即不聚焦 | Agent 可随时调用 `mark_focus` 为任意区域/弹窗打语义焦点 |
| **隐私保护** | 事后人工一帧帧拉遮罩矩形 | Agent 直接标记密码/密钥/Token 控件 `bbox` 生成 `mask` 轨 |

## 2. 进程与数据流

```text
Agent (Antigravity / Codex / Claude)
  │  MCP (Stdio JSON-RPC)
  ▼
packages/mcp-server (Node.js)
  ├── spawn: agent-capture record --window-id <id> --out <sessionDir>
  │          或 agent-capture record --display-id <id> --out <sessionDir> [--exclude-bundle-id <id>]... [--max-pixel-width 3840]
  │     ├── stdin  <-- 单行 JSONL 控制指令 (inspect / act / event / stop)
  │     ├── stdout --> 单行 JSONL 状态事件 (ready / result / stopped / fatal)
  │     └── 落盘   --> media/screen.mov (showsCursor=false) + events.jsonl + 原子 rename manifest.json
  ├── exec:  agent-capture permissions / list-windows / list-displays / inspect-ax / act (只读诊断/独立调用)
  └── call:  packages/planner -> camera_plan.json (两段式 pre_focus/post_settled 构图 + epoch/overview 断聚)
             packages/renderer -> ffmpeg 命令行 / hyperframes-scene.json
```

## 3. 核心一致性与安全不变量

1. **首帧落盘门控与原子提交**：`agent-capture record` 仅在首帧 PTS/单调时钟映射校验通过且首帧像素真正写入 `AVAssetWriterInputPixelBufferAdaptor` 后发出 `ready`（异常 PTS 或 `>= 5s` 延迟显式失败）；停录时校验不存在 `GEOMETRY_MAPPING_UNRESOLVED` 且 `sessionStarted && frameCount > 0 && writer.status == .completed`，关闭 `events.jsonl` 后再原子 `rename` 写入 `manifest.json`。
2. **原生持有会话时钟与帧确认 `geometryEpoch`**：首帧通过 `CMClockGetHostTimeClock()` 与 `mach_continuous_time()` 同瞬映射消除回调/编码延迟偏移，所有事件 `ptsUs` 与 `geometryEpochs` 对齐到实际写入帧；`window` 模式下空闲轮询检测到平移仅标记为待确认态（`GEOMETRY_PENDING_FRAME` 期间拒绝输入），仅在下一帧成功 `append` 后发布新 epoch，窗口消失、缩放或跨屏映射无法确认时立即发 `fatal`（`GEOMETRY_MAPPING_UNRESOLVED`）并拒绝提交正常录制；`display` 模式下基于 `SCContentFilter(display:excludingApplications:exceptingWindows:)` 固定 `geometryEpoch = 1`，单应用遮挡/移位不误报，仅在显示器断开或原点/分辨率/原生 scale 变化时触发 `GEOMETRY_MAPPING_UNRESOLVED`，并将 `manifest.scaleFactor` 写为受 `--max-pixel-width` 等比缩放后的实际 `pixelWidth / bounds.w`。
3. **窗口级 AX 消歧、副作用语义与遮挡/焦点校验**：`window` 模式下 `inspect-ax` 与会话内 `inspect` 校验 `windowId` 归属目标 `pid`、对重叠加标题消歧（无法唯一确定则返回 `AMBIGUOUS_AX_WINDOW`），并仅保留与窗口边界非空相交的节点；`act`（含 `move` / `click` / `right_click` / `scroll` / `type`）在投递前核验归一化范围、同 PID z-order 遮挡、AX 命中测试及 `kAXFocusedWindowAttribute` 焦点，前置拦截明确返回 `actionEffect: "none"`，分块/多步部分输入失败明确返回 `actionEffect: "partial"` 阻断重放；`display` 模式下 stdin `inspect` / `act` 明确返回 `UNSUPPORTED_CAPTURE_MODE`（`actionEffect: "none"`），前台应用切换由 150ms 监控器结合 `NSWorkspace.didActivateApplicationNotification`（300ms 去抖）交集归一化为 `display_norm` `mark` 事件（`origin: "auto_app_switch"`）。
4. **严格时间边界、不覆盖预瞄与脱敏保护**：`CameraPlanner` 绝不用 `post_settled.bbox` 覆盖 `pre_focus.bbox`，所有关键帧 `tMs` 严格单调递增且不超过 `manifest.durationMs`，在显式 `overview` 或跨 `geometryEpoch` 边界处强制切断聚类；存在静态隐私遮罩且发生缩放或未确认 `geometryEpoch` 变化时直接拒绝导出（`UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE`）。
