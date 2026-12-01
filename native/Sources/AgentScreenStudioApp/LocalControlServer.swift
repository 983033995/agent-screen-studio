import Foundation
import Network
import Security

struct ControlDescriptor: Codable, Equatable, Sendable {
    let pid: Int32
    let port: UInt16
    let token: String
    let bundlePath: String
    let updatedAt: String
}

struct ControlHTTPRequest: Sendable {
    let method: String
    let path: String
    let body: Data
}

struct ControlHTTPResponse: Sendable {
    let statusCode: Int
    let statusText: String
    let body: Data

    static func json<T: Encodable>(_ value: T, statusCode: Int = 200, statusText: String = "OK") -> ControlHTTPResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return ControlHTTPResponse(statusCode: statusCode, statusText: statusText, body: data)
    }

    static func error(code: String, message: String, statusCode: Int = 400, statusText: String = "Bad Request") -> ControlHTTPResponse {
        struct ErrorEnvelope: Encodable {
            let ok = false
            let error: Detail
            struct Detail: Encodable {
                let code: String
                let message: String
            }
        }
        return json(
            ErrorEnvelope(error: .init(code: code, message: message)),
            statusCode: statusCode,
            statusText: statusText
        )
    }
}

final class LocalControlServer: @unchecked Sendable {
    typealias RequestHandler = @MainActor @Sendable (ControlHTTPRequest) async -> ControlHTTPResponse

    static let defaultPort: UInt16 = 47829
    private static let maxBodyBytes = 256 * 1024

    let token: String
    private let queue = DispatchQueue(label: "agent.screen.studio.control.http")
    private let descriptorPaths: [URL]
    private let bundlePath: String
    private let handler: RequestHandler

    private let stateLock = NSLock()
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var stopped = false

    init(
        descriptorPaths: [URL],
        bundlePath: String = Bundle.main.bundlePath,
        token: String = LocalControlServer.generateToken(),
        handler: @escaping RequestHandler
    ) {
        self.descriptorPaths = descriptorPaths
        self.bundlePath = bundlePath
        self.token = token
        self.handler = handler
    }

    static func defaultDescriptorPaths(sessionsRootURL: URL, fileManager: FileManager = .default) -> [URL] {
        let appSupport = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgentScreenStudio/control.json")
        let sessionControl = sessionsRootURL.appendingPathComponent(".studio-control.json")
        return [appSupport, sessionControl]
    }

    @discardableResult
    func start(preferredPort: UInt16? = LocalControlServer.defaultPort) async -> UInt16? {
        if let port = preferredPort,
           let actual = try? await startListener(on: NWEndpoint.Port(rawValue: port)) {
            writeDescriptors(port: actual)
            return actual
        }
        if let fallback = try? await startListener(on: .any) {
            writeDescriptors(port: fallback)
            return fallback
        }
        return nil
    }

    func stop() {
        stateLock.lock()
        stopped = true
        let active = listener
        listener = nil
        stateLock.unlock()
        active?.cancel()
    }

    private func startListener(on port: NWEndpoint.Port?) async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host.ipv4(.loopback),
            port: port ?? .any
        )

        let nwListener = try NWListener(using: params)

        return try await withCheckedThrowingContinuation { continuation in
            final class ResumeFlag: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    if done { return false }
                    done = true
                    return true
                }
            }
            let flag = ResumeFlag()

            nwListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let assigned = nwListener.port?.rawValue, assigned > 0, flag.claim() {
                        self?.stateLock.lock()
                        self?.listener = nwListener
                        self?.boundPort = assigned
                        self?.stateLock.unlock()
                        continuation.resume(returning: assigned)
                    }
                case .failed(let error), .waiting(let error):
                    if flag.claim() {
                        nwListener.cancel()
                        continuation.resume(throwing: error)
                    }
                case .cancelled:
                    if flag.claim() {
                        continuation.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            nwListener.start(queue: queue)
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        readHTTPRequest(on: connection, buffer: Data())
    }

    private func readHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if let error {
                _ = error
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            if accumulated.count > Self.maxBodyBytes + 32 * 1024 {
                self.sendResponse(
                    .error(code: "PAYLOAD_TOO_LARGE", message: "Request too large", statusCode: 413, statusText: "Payload Too Large"),
                    on: connection
                )
                return
            }

            if let headerRange = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = accumulated[..<headerRange.lowerBound]
                let bodyStart = headerRange.upperBound
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    self.sendResponse(.error(code: "BAD_REQUEST", message: "Invalid HTTP headers"), on: connection)
                    return
                }

                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else {
                    self.sendResponse(.error(code: "BAD_REQUEST", message: "Missing request line"), on: connection)
                    return
                }
                let parts = requestLine.split(separator: " ")
                guard parts.count >= 2 else {
                    self.sendResponse(.error(code: "BAD_REQUEST", message: "Malformed request line"), on: connection)
                    return
                }
                let method = String(parts[0]).uppercased()
                let rawTarget = String(parts[1])
                let pathOnly = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                        headers[key] = val
                    }
                }

                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                if contentLength < 0 || contentLength > Self.maxBodyBytes {
                    self.sendResponse(
                        .error(code: "PAYLOAD_TOO_LARGE", message: "Content-Length exceeds limit", statusCode: 413, statusText: "Payload Too Large"),
                        on: connection
                    )
                    return
                }

                let receivedBodyCount = accumulated.count - bodyStart
                if receivedBodyCount < contentLength && !isComplete {
                    self.readHTTPRequest(on: connection, buffer: accumulated)
                    return
                }

                let bodyData: Data
                if contentLength > 0, accumulated.count >= bodyStart + contentLength {
                    bodyData = accumulated[bodyStart..<(bodyStart + contentLength)]
                } else {
                    bodyData = accumulated[bodyStart...]
                }

                let authHeader = headers["authorization"] ?? ""
                guard authHeader == "Bearer \(self.token)" else {
                    self.sendResponse(
                        .error(code: "UNAUTHORIZED", message: "Missing or invalid Bearer token", statusCode: 401, statusText: "Unauthorized"),
                        on: connection
                    )
                    return
                }

                let req = ControlHTTPRequest(method: method, path: pathOnly, body: Data(bodyData))
                Task { @MainActor in
                    let resp = await self.handler(req)
                    self.sendResponse(resp, on: connection)
                }
                return
            }

            if isComplete {
                connection.cancel()
            } else {
                self.readHTTPRequest(on: connection, buffer: accumulated)
            }
        }
    }

    private func sendResponse(_ response: ControlHTTPResponse, on connection: NWConnection) {
        let header = [
            "HTTP/1.1 \(response.statusCode) \(response.statusText)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(response.body.count)",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")
        var fullData = Data(header.utf8)
        fullData.append(response.body)

        connection.send(content: fullData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func writeDescriptors(port: UInt16) {
        let formatter = ISO8601DateFormatter()
        let descriptor = ControlDescriptor(
            pid: ProcessInfo.processInfo.processIdentifier,
            port: port,
            token: token,
            bundlePath: bundlePath,
            updatedAt: formatter.string(from: Date())
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(descriptor) else { return }

        let fm = FileManager.default
        for dst in descriptorPaths {
            do {
                let dir = dst.deletingLastPathComponent()
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let tmp = dir.appendingPathComponent(".\(dst.lastPathComponent).tmp.\(UUID().uuidString)")
                try data.write(to: tmp, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
                if fm.fileExists(atPath: dst.path) {
                    try fm.removeItem(at: dst)
                }
                try fm.moveItem(at: tmp, to: dst)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
            } catch {
                // Non-fatal if a secondary path is temporarily unreachable
            }
        }
    }

    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
