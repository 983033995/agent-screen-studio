# AGENTS.md — Agent Screen Studio 项目规范

1. **契约单一真源**：`docs/SESSION_SCHEMA.md`、`native/Sources/AgentCaptureCLI/Models.swift` 与 `packages/protocol/src/index.ts` 中的字段名、枚举值与坐标系约定（归一化 `0..1`，左上原点）必须严格保持 1:1 同步。
2. **原生层零外部依赖**：`native/` 保持纯 Apple 系统框架实现（`ScreenCaptureKit`、`AVFoundation`、`AVKit`、`ApplicationServices`、`CoreGraphics`、`AppKit`、`SwiftUI`、`Network`），不引入第三方 Swift 包。
3. **单调时钟锚点统一**：所有焦点事件时间必须基于同一单调时钟（`mach_continuous_time()`）相对于录制首帧锚点换算 `ptsUs`，禁止混用 wall-clock `Date` 计算动画时间。
4. **安全操作边界**：自动化测试与只读校验严禁在未经用户确认的情况下向任意桌面窗口发送真实点击或键盘输入；使用 `--help`、`permissions`、`list-windows`、`inspect-ax` 或合成事件夹具测试。
5. **变更验证**：修改 Swift 代码需执行 `pnpm build:native`；修改 TypeScript 代码需执行 `pnpm build:ts && pnpm test`。
