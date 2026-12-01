import Foundation

enum StudioMCPConfiguration {
    private struct Configuration: Encodable {
        let mcpServers: [String: Server]
    }

    private struct Server: Encodable {
        let command: String
        let args: [String]
        let env: [String: String]
    }

    private struct MissingRuntime: LocalizedError {
        let components: [String]

        var errorDescription: String? {
            "无法生成 MCP 配置：找不到 \(components.joined(separator: "、"))。请重新安装完整 App，然后刷新状态。"
        }
    }

    static func json(for paths: ResolvedRuntimePaths) throws -> String {
        guard let node = paths.nodeURL, let entry = paths.mcpEntryURL,
              let capture = paths.agentCaptureURL, let ffmpeg = paths.ffmpegURL else {
            let components = [paths.nodeURL == nil ? "Node.js" : nil,
                              paths.mcpEntryURL == nil ? "包内 MCP 服务" : nil,
                              paths.agentCaptureURL == nil ? "录制助手" : nil,
                              paths.ffmpegURL == nil ? "FFmpeg" : nil]
            throw MissingRuntime(components: components.compactMap { $0 })
        }
        let server = Server(command: node.path, args: [entry.path], env: [
            "AGENT_CAPTURE_BIN": capture.path,
            "SESSIONS_DIR": paths.sessionsRootURL.path,
            "FFMPEG_BIN": ffmpeg.path,
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Configuration(mcpServers: ["agent-screen-studio": server]))
        return String(decoding: data, as: UTF8.self)
    }
}
