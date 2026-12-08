# Session Bundle 数据契约（v1 + 兼容扩展）

每个录制会话落盘为独立目录 `<sessionDir>/`：

- `manifest.json`：会话元数据、单调时钟锚点、采集模式与几何 epoch 历史（仅在编码完成、事件文件关闭后原子写入）
- `media/screen.mov`：无内嵌系统光标的原片（`showsCursor = false`）
- `events.jsonl`：按时间顺序追加的语义焦点与交互事件
- `camera_plan.json`：由 `CameraPlanner` 生成的声明式运镜、伪光标与遮罩计划
  - 可选 `editorCameraPlanOverride: true` 表示保留本会话手工编辑的 `zoomSegments`（源时间，毫秒）。再次导出时，光标和隐私遮罩仍从当前事件和脱敏轨重新计算，不能用旧计划覆盖。

## 1. 坐标系与时钟约定

- **全局逻辑点坐标**：`CGWindow` / `CGDisplay` / `AXUIElement` / `CGEvent` 使用 macOS Quartz 全局逻辑点（左上原点，允许副屏负坐标；Retina `scaleFactor` 不乘入 `CGEvent` 坐标）。
- **归一化矩形 `RectBox`（`window_norm` / `display_norm`）**：`{ x, y, w, h }`，取值 `[0, 1]`，原点分别位于目标绑定窗口内容区**左上角**（`window_norm`）或当前显示器采集范围（全屏为 `display.bounds`，选区为 `geometryEpochs[].bounds`）**左上角**（`display_norm`）。`inspect-ax` 与自动应用切换都会将目标矩形与参考边界求真实交集，空交集（视口外元素或非目标显示器窗口）会被过滤。
- **归一化点 `Point2D`（`window_norm` / `display_norm`）**：`{ x, y }`，取值 `[0, 1]`，换算公式：`((gx - ref.x) / ref.w, (gy - ref.y) / ref.h)`，原点位于参考边界左上角。
- **单调时钟与 `ptsUs`**：所有时间戳取自同一 `mach_continuous_time()` 单调时钟域，首帧通过 `CMClockGetHostTimeClock()` 与 `mach_continuous_time()` 同瞬采样建立首帧 `framePTS` 到 `anchorHostTimeNs` 的映射（扣除回调与编码延迟），后续事件换算使用无符号整数除法（向下取整）：
  `ptsUs = floor((eventHostTimeNs - anchorHostTimeNs) / 1000)`（对应 Swift `MonotonicClock.ptsUs`：`(eventContinuousNs - anchorContinuousNs) / 1000`）；帧时间 `framePtsUs` 使用四舍五入至微秒。
- **64 位整数安全传输**：`anchorHostTimeNsStr` 与 `hostTimeNsStr` 以十进制字符串形式同步写入 JSON，避免超过 JS `Number.MAX_SAFE_INTEGER`（`2^53 - 1`）时丢失纳秒精度。

## 2. `SessionManifest`、`DisplayInfo` 与 `GeometryEpochInfo`

`SessionManifest` 保持 `schemaVersion = 1` 与 v1 全部必填字段不变，新增以下向后兼容可选字段：

- `captureMode?: "window" | "display"`：采集模式，缺省视为 `"window"`
- `display?: DisplayInfo | null`：`display` 模式下的目标显示器信息：
  - `displayId: number`（`CGDirectDisplayID` / `UInt32`）
  - `bounds: RectBox`（Quartz 全局逻辑点边界，左上原点，允许负坐标）
  - `pixelWidth: number`（显示器原生显示模式像素宽度）
  - `pixelHeight: number`（显示器原生显示模式像素高度）
  - `scaleFactor: number`（显示器原生点像素倍率）
  - `isMain: boolean`（是否为主显示器）
  - `name?: string | null`（显示器本地化名称）
- `excludedBundleIds?: string[]`：`display` 模式下请求排除的应用 Bundle ID 列表
- `durationUs?: number`：实际写入视频轨的微秒时长（`durationMs = ceil(durationUs / 1000)`）
- `audioTracks?: { source: "system" | "microphone"; index: number }[]`：原片中独立音轨的映射。`index` 从 `0` 连续编号，仅计音频轨；两路都开启时系统声音在前，单路时该路编号为 `0`。每种来源至多一轨。`[]` 表示录制时两路都关闭；缺省表示旧会话，保留既有首轨导出行为。录音沿用采集流的呈现时间，以写入的首帧视频为零点。
- `cameraTrack?: { mediaPath: "media/camera.mov"; startOffsetMs: number }`：可选的独立摄像头视频。摄像头文件从自己的首有效帧计时，`startOffsetMs` 是该帧相对屏幕视频首帧的非负毫秒偏移；剪切、重排与变速会将摄像头按相同源时间映射。缺省表示没有摄像头层。可选 `camera-layout.json` 使用 `{ schemaVersion: 1, size: 0.25, cornerRadius: 0.15, position: "bottomRight", shape: "roundedRect" }`；`size` 是最终画布宽度比例（0.12–0.5），`cornerRadius` 是摄像头框短边比例（0–0.5），位置可选 `topLeft`、`topRight`、`bottomLeft` 或 `bottomRight`。新增的 `shape` 可设为 `"roundedRect"` 或 `"circle"`；旧布局缺少该字段时沿用圆角矩形。圆形布局先居中裁切摄像头源为正方形，再加圆形透明蒙版，不拉伸原画面。布局文件缺省时用示例默认值。屏幕脱敏遮罩只覆盖屏幕画面，不覆盖摄像头素材；摄像头需独立审片。
- `anchorHostTimeNsStr?: string`：首帧锚点单调时钟纳秒的十进制字符串
- `geometryEpochs?: GeometryEpochInfo[]`：录制期间几何版本序列（`display` 模式下固定仅包含 `geometryEpoch = 1`）：
  - `geometryEpoch: number`（从 `1` 开始单调递增）
  - `startPtsUs: number`（`epoch 1` 为 `0`）
  - `bounds: RectBox`（该 epoch 下窗口或显示器的全局逻辑点边界）
  - `scaleFactor: number`（该 epoch 下的实际捕获像素倍率：`sourceWidth / bounds.w`，在受 `--max-pixel-width` 等比限制时反映实际 `px / pt` 比值，而非屏幕原生倍率）

> **`display` 模式下 `window` 字段兜底约定**：为保持向后兼容，必填的 `window` 字段在 `display` 模式下填充合成展示信息：`windowId: 0`、`pid: 0`、`appName: "Display <id>"`、`title: display.name ?? "Display <id>"`、`bounds: display.bounds`、`isOnScreen: true`、`layer: 0`。Planner 与 Renderer 不应将此兜底字段当作真实应用窗口或输入目标。

## 3. `FocusEvent` 事件字段与阶段（`phase`）

`FocusEvent` 在原有字段基础上新增可选扩展字段（缺省省略，完全兼容旧版）：

- `space: "window_norm" | "display_norm"`：归一化坐标参考空间
- `appBundleId?: string | null`：事件关联的前台应用 Bundle ID
- `appPid?: number | null`：事件关联的前台应用 PID
- `windowId?: number | null`：事件关联的窗口 ID
- `origin?: "agent" | "auto_app_switch"`：事件来源（Agent/人工注入或自动应用切换监测）

事件阶段（`phase`）：

- `pre_focus`：动作发生前，携带即将操作的控件 `bbox` 与语义标签。Planner 以此（无则回退 `mark` / `action_commit`）构建点击前预瞄构图，并在 `action_commit` 之前到达。
- `action_commit`：真实点击/输入提交时刻，携带 `cursor` 与 `click`。
- `post_settled`：页面/弹窗响应渲染稳定。若携带与点击前不同的 `bbox`，Planner 只在 `post_settled` 发生时刻**之后**追加平滑过渡到新框，绝不覆盖点击前预瞄框。
- `mark`：Agent 或交互监听标记的焦点框；在 `display` 模式下，前台应用切换检测（约 150ms 轮询 + 300ms 去抖）也会写入 `phase: "mark"`、`space: "display_norm"`、`origin: "auto_app_switch"`、`semanticLabel: "应用切换: <appName>"` 的焦点事件。
- `overview`：显式要求拉回全景（`scale = 1.0`），并强制切断相邻焦点聚类。
- `mask`：隐私遮罩区域标记（纯色块覆盖敏感控件）；必须携带有限数值的 `bbox`，满足 `w > 0 && h > 0` 且与参考归一化区域 `[0, 1] × [0, 1]` 的交集宽高均 `> 0`。

### 3.1 录后脱敏轨（可选 `privacy-track.json`）

未保存过脱敏轨时，每条录制 `mask` 事件默认覆盖原片全长。剪辑器保存单独的会话文件，不改动录制事件、运镜或剪辑草稿：

```json
{"schemaVersion":1,"sessionId":"example","capturedMaskSeqs":[7],"masks":[{"id":"mask_7","startMs":250,"endMs":900,"bbox":{"x":0.3,"y":0.2,"w":0.2,"h":0.1}}]}
```

`capturedMaskSeqs` 必须与原事件中升序、不重复的遮罩序号完全一致。`masks` 是保存后的完整列表，空数组表示用户明确移除了所有遮罩。ID 非空且唯一，时间是原片整数毫秒，包含两个端点；区域是左上原点的归一化矩形，必须完整落在画面内。新增区域与录制区域使用相同的坐标系。文件不可读、版本或会话不符、行无效、几何变化无法验证时拒绝输出视频。

实际导出先在原始视频帧覆盖不透明色块，再转换帧率、运镜、裁剪、变速、转场和画布包装。含遮罩时不提供原片或拼接实时预览，时间轴不显示原片缩略帧。会话列表、菜单栏和会话预览在存在录制遮罩、录制事件不可读或存在脱敏轨文件时都隐藏画面，包括旧缩略图。会话的「另存副本」只接受已有成片；上述受保护会话必须从剪辑器重新导出，不复用无法证明已应用当前遮罩的旧成片。

## 4. `agent-capture` CLI 与 `record` 单行 JSONL 控制协议（stdin / stdout）

新增子命令与参数：

- `agent-capture list-displays`：只读枚举当前活跃显示器，输出 `DisplayInfo[]` JSON。
- `agent-capture list-microphones`：只读枚举已连接的输入设备，输出 `{ id: string; name: string }[]`，不打开设备、不请求授权。
- `agent-capture list-cameras --json`：枚举已连接的摄像头，返回设备 ID 和名称，不打开摄像头。
- `agent-capture permissions`：只读返回 `screenRecording`、`accessibility` 和 `microphone` 权限布尔值；麦克风尚未授权时为 `false`。
- `agent-capture record --window-id <id> --out <dir> ...` 与 `agent-capture record --display-id <id> --out <dir> [--exclude-bundle-id <id>]... [--max-pixel-width 3840] ...`：
  - `--window-id` 与 `--display-id` 互斥，同传或全缺输出 `fatal` (`INVALID_ARGUMENTS`)；
  - 可指定 `--region x,y,w,h`（相对所选显示器左上角的整数逻辑点，必须完整落在单个显示器内）。选区不新增协议字段：`display` 保留物理显示器信息，`window.bounds` 与几何 epoch 记录实际采集范围；事件相对该范围归一化。
  - 默认录制显示器上所有可见窗口，包括 Agent Screen Studio。`--exclude-bundle-id` 可重复指定，仅排除显式匹配的应用；
  - `--max-pixel-width` 默认 `3840`，在 5K/6K 等高分屏上等比约束捕获分辨率以防 H.264 `HighAutoLevel` 超限。
  - 窗口、显示器和选区录制的两路声音均默认关闭。用 `--system-audio` 和 `--microphone <id>` 独立启用；不会自动改用默认设备。系统声音按 ScreenCaptureKit 目标过滤，选区只限制画面范围，不能按像素区域分离系统声音。
  - MCP `start_recording` 的 `systemAudio`、`microphone` 也默认 `false`；显式传 `microphone: true` 时必须同时传 `microphoneDeviceId`，不会自动选默认输入设备。`check_permissions` 只报告麦克风授权状态，不请求授权。
  - 摄像头默认关闭。CLI 使用 `--camera-device <id>`，MCP 使用 `start_recording.cameraDeviceId`。交互式桌面录制还可向 CLI 传入 `--camera-preview-dir <私有临时目录>` 获取实时预览；自动化录制不继承桌面摄像头设置，也不会打开预览浮窗。
  - `export-session --mute-audio system|microphone` 可重复使用；MCP `stop_and_plan` 对应 `outputs.mutedAudioSources`。导出仅映射未静音的命名音轨。

`record` 模式禁止在 stdout 输出多行 pretty JSON；每条消息必须为紧凑单行 JSON + `\n` 并立即刷新缓冲区。

### 4.1 stdout 事件流

1. **就绪行**（首帧视频和每条显式选择的音轨都至少成功写入一个样本后发出；采集启动后 5 秒内缺少所需样本或写入失败则发 `fatal`）：
   ```json
   {"type":"ready","status":"recording","protocolVersion":1,"sessionId":"<id>","windowId":101,"outDir":"/abs/path","geometryEpoch":1,"scaleFactor":2.0,"captureMode":"window"}
   ```
   （`display` 模式下 `windowId` 固定填 `0` 兜底，并携带 `"captureMode":"display","displayId":<id>`；`scaleFactor` 为实际捕获 `pixelWidth / bounds.w`。）
2. **指令回执行**：
   - 成功：`{"type":"result","requestId":"<id>","ok":true,"data":{...}}`（其中 `act` 的 `actionResult` 携带 `actionEffect: "applied"`）
   - 失败：`{"type":"result","requestId":"<id>","ok":false,"error":{"code":"STALE_GEOMETRY","message":"...","actionEffect":"none"}}`（其中 `error.actionEffect?: "none" | "partial" | "applied" | "unknown"` 严格区分“未投递任何 `CGEvent` (`none`)”与“部分分块/移动后失败 (`partial`)”，仅 `"none"` 可安全重试）
3. **停止完成行**（停止流、完成编码、关闭 `events.jsonl` 并原子 rename 写入 `manifest.json` 后发出）：
   ```json
   {"type":"stopped","sessionId":"<id>","manifestPath":"/abs/path/manifest.json","manifest":{...}}
   ```
4. **致命错误行**（以非 0 退出码退出；发生未决几何失效时立即发出 `fatal` 并在 `stop()` 中拒绝提交完整 `manifest.json`）：
   ```json
   {"type":"fatal","error":{"code":"CAPTURE_FAILED","message":"..."}}
   ```
5. **音轨状态行**（`ready` 之后；某路连续约 2 秒没有成功写入样本时提示一次，恢复写入时发送 `resumed`）：
   ```json
   {"type":"audio_warning","source":"microphone","status":"interrupted"}
   ```
   `source` 为 `system` 或 `microphone`，`status` 为 `interrupted` 或 `resumed`。
6. **摄像头状态行**（可在摄像头预热时、录制中或封装时发生）：
   ```json
   {"type":"camera_warning","message":"摄像头已断开","interrupted":true}
   ```
   `interrupted: true` 表示摄像头画面暂时停止，`false` 表示采集恢复；`message` 是面向用户的说明。此事件不修改屏幕视频或已录制的摄像头片段。
7. **预览不可用**（交互录制，可能早于 `ready`）：
   ```json
   {"type":"camera_preview_warning","message":"摄像头实时预览不可用；录制继续。"}
   ```
   只表示桌面预览不可用，不表示独立人像轨中断。预览帧不进入会话目录。

### 4.2 stdin 指令集

- `inspect`：在 `window` 模式下校验绑定窗口并返回当前 `geometryEpoch`、`windowBounds` 与交集过滤后的 `nodes`；在 `display` 模式下返回 `UNSUPPORTED_CAPTURE_MODE`（`actionEffect: "none"`）：
  `{"requestId":"...","op":"inspect","query":"...","maxDepth":6,"limit":150}`
- `act`：在 `window` 模式下同步校验 `expectedGeometryEpoch`、窗口存在性、归一化范围/遮挡/前台焦点后执行拟人输入；在 `display` 模式下返回 `UNSUPPORTED_CAPTURE_MODE`（`actionEffect: "none"`）：
  `{"requestId":"...","op":"act","expectedGeometryEpoch":1,"action":"move|click|right_click|type|scroll","space":"window_norm|screen","x":0.5,"y":0.5,"text":"...","deltaY":-120,"durationMs":240}`
- `event`：校验 `expectedGeometryEpoch`（若提供）并追加写入 `events.jsonl`（兼容无 `requestId`；`display` 模式下自动使用 `space: "display_norm"`）：
  `{"requestId":"...","op":"event","expectedGeometryEpoch":1,"actionId":"...","phase":"pre_focus|action_commit|post_settled|mark|overview|mask","bbox":{...},"cursor":{...},"click":true,"semanticLabel":"..."}`
- `stop`（或 stdin EOF）：停止采集、完成编码并原子写入 `manifest.json`，输出 `result`（若有 `requestId`）与 `stopped` 后退出 `0`。

### 4.3 结构化错误码

- `STALE_GEOMETRY`：`expectedGeometryEpoch` 与当前绑定 `geometryEpoch` 不一致（`actionEffect: "none"`）
- `GEOMETRY_PENDING_FRAME`：`window` 模式下监控检测到窗口发生平移但下一帧视频尚未成功写入，暂挂待确认期间拒绝 `inspect`/`act`/`event`（`actionEffect: "none"`），待下一帧写入确认后再以该帧 `ptsUs` 发布新 epoch
- `GEOMETRY_MAPPING_UNRESOLVED`：录制窗口尺寸/跨屏缩放变化、窗口消失或内容映射偏离固定 1:1 画幅（或 `display` 模式下显示器断开、原点/分辨率/原生 scale 变化），立即触发 `fatal`、拒绝后续 `act`/`event` 并在 `stop()` 中拒绝提交正常 `manifest.json`
- `UNSUPPORTED_CAPTURE_MODE`：当前采集模式不支持该 stdin 操作（如在 `display` 模式下调用 `inspect` 或 `act`，`actionEffect: "none"`）
- `AMBIGUOUS_AX_WINDOW`：同应用多个窗口位置重叠且标题无法唯一消歧，拒绝猜测 AX 子树
- `TARGET_OUT_OF_WINDOW`：坐标超出 `[0, 1]` 窗口归一化范围、当前窗口全局边界或无坐标滚动时当前光标不在窗口内（`actionEffect: "none"`）
- `TARGET_OCCLUDED`：目标坐标被其他窗口（含同 PID 兄弟窗口）遮挡或 AX 命中测试落入其他窗口
- `WINDOW_NOT_FOCUSED`：键盘输入时目标应用未处于前台焦点、绑定窗口非同应用最前窗口或 `kAXFocusedWindowAttribute` 不匹配（`actionEffect: "none"`）
- `WINDOW_NOT_FOUND`：绑定窗口或目标显示器未找到或不可用
- `PERMISSION_DENIED`：缺少 Screen Recording、Accessibility 或显式请求的声音授权
- `INPUT_FAILED`：`CGEvent` 构造或投递失败（附带 `actionEffect: "none" | "partial" | "unknown"`，分块输入部分成功时必须为 `"partial"`）
- `CAPTURE_FAILED`：首帧超时、首帧 PTS/时钟差异常（含 `>= 5s`）、流异常或编码器未正常完成
- `UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE`（Planner）：存在静态隐私遮罩（`mask`）且会话发生窗口缩放/跨缩放倍率/未确认的 `geometryEpoch` 变化时，拒绝导出可能失效的脱敏计划
- `INVALID_MASK_BBOX`（Planner）：`phase: "mask"` 事件缺少 `bbox`、包含非有限/非正宽高，或裁剪到 `[0, 1] × [0, 1]` 后完全位于参考区域外导致交集宽高 `<= 0`，拒绝静默跳过并中止生成计划
- `INVALID_COMMAND` / `INVALID_ARGUMENT` / `INVALID_ARGUMENTS` / `UNKNOWN_OP` / `PAYLOAD_TOO_LARGE`：非法输入或互斥/缺失参数（绝不将敏感原文回显至 stderr）

## 5. `TimelineProjectV1`（`timeline-project.json`）

启用自动精剪（`autoTrimIdle` / `idleSpeedup`）或手动裁剪后，导出管线会在 `<sessionDir>/timeline-project.json` 落盘非破坏性剪辑工程描述（原片 `media/screen.mov`、`events.jsonl` 与 `camera_plan.json` 保持源时间轴不变）：

- `schemaVersion: 1`：工程结构版本
- `sessionId: string`：所属会话 ID
- `sourceDurationMs: number`：源视频总时长（毫秒，允许 JSON 浮点）
- `outputDurationMs: number`：剪辑拼接后的目标输出总时长（毫秒，允许 JSON 浮点）
- `options: { autoTrimIdle?: boolean, idleSpeedup?: false | number, trimStartMs?: number, trimEndMs?: number, sourceRanges?: { startMs: number, endMs: number, speed?: number, look?: ClipLook }[] }`：自动/手动精剪参数（`idleSpeedup` 启用时取值 `[1.5, 2.5]`）。存在 `sourceRanges` 时，按数组顺序拼接指定的源半开区间，覆盖自动精剪和首尾裁剪；允许 1–64 段，毫秒为整数；允许重复或重排原片区间，输出时间始终连续。
- `clips: TimelineClip[]`：按输出顺序排列的片段列表：
  - `id: string`：片段标识
  - `sourceStartMs: number` / `sourceEndMs: number`：源时间轴区间（毫秒，允许 JSON 浮点）
  - `outputStartMs: number` / `outputEndMs: number`：输出时间轴区间（毫秒，允许 JSON 浮点）
  - `speed: number`：手动片段播放倍速为 0.5–2；自动空闲加速为 1.5–2.5，自动规划不会加速焦点缩放段
  - `look?: ClipLook`：手动画面风格，`none`（默认）、`mono`、`warm`、`cool`
  - `kind: "active" | "idle_speedup" | "manual"`：片段来源分类

桌面剪辑器还支持 v2 草稿（`edit-draft.json` 的 `version: 2`）：按播放顺序存储带稳定 ID 的片段、源区间、速度、调色参数和片尾转场。旧版区间数组与空草稿可直接读取。使用叠化等进阶编辑时，先在完整源时间轴渲染运镜、遮罩和点击反馈，再以与拼接预览相同的 AVFoundation 合成应用调色和转场。此时 `timeline-project.json` 使用 `schemaVersion: 2`，列出的成片区间可能因叠化重叠；`sourcePassRecipe` 仅描述第一步。

## 6. `RenderConfig` 点击效果契约（`showClickEffects` 与 `clickEffectStyle`）

导出渲染配置 `RenderConfig`（以及 Swift `StudioExportOptions` / `StudioClickEffectStyle`）约定以下点击高亮字段：

- `ClickEffectStyle`：`"ring" | "ripple" | "spotlight" | "crosshair" | "press" | "refract" | "focus" | "shutter" | "spark"`
  - `ring`：默认空心光环（兼容既有行为）
  - `ripple`：同心双环波纹
  - `spotlight`：中心填充柔光聚点
  - `crosshair`：空心十字准星刻度
  - `press`：中性色细描边，短促出现后消退（桌面工作台默认）
  - `refract`：以点击点为中心的局部放大折射与细玻璃描边
  - `focus`：保持点击中心清晰，对周边小范围施加羽化压暗
  - `shutter`：四角 L 形取景角标向点击中心快速收拢锁定后消退（中心与中轴保持通透）
  - `spark`：短促菱形中心闪光配合四条 45° 斜向星芒沿对角线向外飞散消退
- `showClickEffects?: boolean`：保留的点击高亮总开关。
- `clickEffectStyle?: ClickEffectStyle`：点击高亮样式（在启用且未显式指定时默认 `"ring"`）。
- **开关优先级**：
  1. 当 `showClickEffects === false` 时始终关闭点击高亮，即使同时提供了 `clickEffectStyle`；
  2. 当 `showClickEffects === true` 时启用点击高亮，使用 `clickEffectStyle ?? "ring"`；
  3. 当 `showClickEffects` 缺省（`undefined`）时，若提供了有效的 `clickEffectStyle` 则启用对应样式（兼容 CLI `--click-effect <style>` 与 MCP 仅传 `renderConfig.clickEffectStyle`），否则关闭。
- **坐标、遮罩与切片边界约定**：
  - 点击高亮在源视频坐标系（`sourceWidth × sourceHeight`）叠加，位于隐私遮罩（`drawbox`）之后、运镜裁剪（`zoompan`）之前；
  - 仅在 `TimelineProjectV1.clips` 保留的源时间片段 `[sourceStartMs, sourceEndMs)` 内触发，脉冲结束时刻受所在片段 `sourceEndMs` 截断，绝不越界到已裁剪或相邻切片；
  - 若脉冲时间窗与像素包围盒与任意 `MaskRegion` 相交，则抑制该次点击高亮，避免泄露遮罩区域内交互位置。

## 7. `PlannerOptions.cameraStyle` 运镜风格契约

`CameraPlanner`（以及 Swift `ExportCameraStyle`）约定以下运镜风格枚举 `CameraStylePreset`：

- `cinematic`（默认）：柔顺 S 曲线推拉衔接（首段 `easeInOutCubic`，平移 `spring`，默认过渡 `360ms`）
- `snappy`：疾速推近并带微回弹（首段 `easeOutExpo`，后续 `easeOutBack`，默认过渡 `220ms`）
- `arc`：大跨度平移（归一化距离 `> 0.45`）时先向全景回拉至中点 `scale * 0.72` 再推近目标
- `cut`：零插值硬切（`interpolation: "step"`，过渡窗口压缩至 `<= 80ms`）
- `steady`：长过渡匀缓推移，无过冲回弹（`smootherstep`，默认过渡 `540ms`）
- `drift`：呼吸缓推（`smootherstep` 平滑入位至约 `78%` 缩放深度后，在停留区间保持 `linear` 持续慢推放大至峰值，随后平滑拉回）
- `pulse`：两段定焦（`easeOutExpo` 先快速切至约 `48%` 广角定位框短暂停顿，再二次 `easeOutExpo` 急速推近特写倍率，随后利落拉回）
