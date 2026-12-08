# 剪辑调研与性能实测

## 剪辑方案

录后编辑复用现有的源时间轴和 FFmpeg 渲染器。原生编辑器将保留的区间另存为会话内 `edit-draft.json`，通过 AVComposition 立即预览拼接，导出时传给 `--keep-range startMs:endMs`。运镜、事件和遮罩仍在源时间上计算，随后按保留区间输出。此版是单源精剪：分割、删除区间、撤销、保存草稿和导出；素材导入、多轨、音频编辑、字幕、拖拽调整运镜仍待实现。

| 来源 | 核对到的能力 | 对本应用的启发 |
| --- | --- | --- |
| [OpenCut](https://github.com/OpenCut-app/OpenCut) / [Classic](https://github.com/OpenCut-app/opencut-classic) | MIT；新版正在重写，README 将 Rust 核心、Editor API、MCP、无头渲染列为接下来的能力。Classic 是上游目前推荐使用的旧版。 | 参考时间轴交互；等 Editor API 稳定后再评估工程互通。 |
| [Concat](https://github.com/jub0t/Concat) | AGPL-3.0；支持本地字幕、多轨、关键帧、分割与波纹编辑；动效卡可在选择前播放。 | 参考卡片动效和实时预览，不引入源码或运行时。 |
| [AutoClip](https://github.com/zhouxiaoka/autoclip) | MIT；面向长视频转短视频，提供字幕、候选片段、封面和发布内容，使用 FFmpeg 及语音识别。 | 后续可评估可选的字幕与高光建议；其 AI 管线不替代直接编辑。 |
| [FreeCut](https://github.com/walterlow/freecut) | MIT；浏览器多轨、关键帧、即时预览和撤销，使用 WebCodecs 等 Web 技术。 | 参考剪接与撤销交互；内嵌浏览器编辑器会引入另一套播放和导出路径。 |
| [Screen Studio](https://screen.studio/guide/adding-editing-zooms) | 支持录后增删缩放、用拖拽改长度、按点击自动定位或手动取景。 | 下一步优先考虑可直接编辑的缩放轨，并预览真实原片的画布效果。 |
| [CapCut](https://www.capcut.com/features/how-to-split-a-video-capcut-workflow) | 以播放头分割，再删除或预览拼接；官方流程建议检查切口两侧。 | 此版先让录后删错、剪头尾和预览拼接在 App 里闭环。 |

本次按上述交互与工作流独立实现，未把第三方编辑器代码打包进 Swift App。

## 编码实测

FFmpeg 8.1.2，源为 8 秒 `testsrc2`，1080p60，含一次推近回拉，输出保留 4% 留白。两个编码器采用同一滤镜图，各三次取墙钟中位数。每份成片均用 `ffprobe -count_frames` 解码核对：1920×1080、60 fps、480 帧、`yuv420p`。

| 场景 | libx264 veryfast CRF 18 | VideoToolbox H.264（`-q:v 65`） | 文件大小（软件 → 硬件） |
| --- | ---: | ---: | ---: |
| 默认纯色画布 | 3.51 秒 | 2.35 秒 | 13.8 → 18.6 MB |
| 极光壁纸，16 px 圆角 | 5.67 秒 | 4.69 秒 | 11.8 → 16.3 MB |

dsh 的独立实验还验证了全铺满画布、无圆角时可跳过隐藏的壁纸（10 秒 1080p60 合成样本，墙钟中位数 7.0 → 5.5 秒，解码后的 `framemd5` 一致）。该优化不适用于仍能看见壁纸的画布。合成素材不代表真实录屏的时长、大小或文字画质；界面保留软件编码选项。

## 2026-12-02：短实录导出超时

25.534 秒的双音轨实录在原版遇到 300 秒超时，原始 MOV 已落盘。用应用内置的 FFmpeg 9.1 单测麦克风轨：相同的同步、补静音、裁切滤镜和 192 kb/s 设置，默认 AAC 编码写 MP4 超过 20 秒仍未结束；只切换到 `-aac_coder fast` 后约 0.60 秒完成。保留原先的首帧对齐、两条独立音轨、壁纸和点击效果。新版 release 包从会话副本重新规划并导出 1920×1080 / 60 fps：编码 10.916 秒，命令总耗时 12.89 秒，1532 视频帧及两条命名音轨。该数字是此素材在测试机上的一次实测，不是固定耗时承诺。
