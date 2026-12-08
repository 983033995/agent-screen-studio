# macOS 版本包

- 根目录 `package.json` 的 `version` 是桌面应用版本，格式为 `X.Y.Z`。`CFBundleShortVersionString`、ZIP 文件名和 Release 标签使用同一版本。应用内的 `ASSBuildCommit` 记录源码提交，`CFBundleVersion` 取该提交可达的提交数；正式构建使用完整 Git 历史。私有工作区库不单独发布。
- 在 macOS 源码检出目录运行 `pnpm install --frozen-lockfile`、`pnpm package:macos`。脚本构建当前架构，生成 ZIP，重新解压并检查版本、架构、签名、运行时依赖、MCP 握手与合成视频导出，结果在 `dist/release/`。公开构建为 Apple Silicon，采用 ad-hoc 签名，未公证。
- 每次向 main 提交代码或创建面向 main 的 PR，CI 通过后会构建 Apple Silicon ZIP，并在 Actions 保留 14 天。普通 main 更新不会覆盖已发布的同版本附件。
- 要发正式版本：在 PR 中提升根包版本，合并到 main。工作流比较推送前后的版本号，在测试和打包通过后为该提交创建 `vX.Y.Z` Release，附上已检查的 ZIP 及 SHA-256 校验文件。无需另打标签。若失败，检查 Actions 日志，可重跑失败的作业；不要移动已发布的标签。
- 验证下载：把 ZIP 和同名 `.sha256` 文件放在同一目录，运行 `shasum -a 256 -c *.zip.sha256`。桌面应用在 GitHub **Releases** 分发，**Packages** 不用于存放应用 ZIP。
