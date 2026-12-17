import Darwin
import Foundation

private struct DesktopToolRequest: Codable {
    let token: String
    let command: String
}

private struct DesktopToolReply: Codable {
    var text: String
    var image: Data? = nil
    var mediaType: String? = nil
    var success = true
}

@MainActor
final class DesktopToolServer {
    let socket: String
    let token = UUID().uuidString
    private let listener: DispatchSourceRead
    private let handle: (DesktopCommand) async throws -> DesktopResult
    private var job: Task<Void, Never>?
    private var closed = false

    init(handle: @escaping (DesktopCommand) async throws -> DesktopResult) throws {
        let directory = URL(fileURLWithPath: "/tmp/patos-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let socket = directory.appendingPathComponent("desktop").path
        let fd: Int32
        do { fd = try DesktopSocket.listen(at: socket) }
        catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        self.socket = socket
        self.handle = handle
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "local.petos.desktop-mcp"))
        let token = self.token
        listener.setCancelHandler {
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: directory)
        }
        listener.setEventHandler { [weak self] in
            let connection = Darwin.accept(fd, nil, nil)
            guard connection >= 0 else { return }
            _ = fcntl(connection, F_SETFL, 0)
            DesktopSocket.configure(connection, timeout: 6)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var uid: uid_t = 0
                var gid: gid_t = 0
                guard getpeereid(connection, &uid, &gid) == 0, uid == getuid(),
                      let bytes = try? DesktopSocket.read(connection, limit: 8_192),
                      let request = try? JSONDecoder().decode(DesktopToolRequest.self, from: bytes),
                      request.token == token else {
                    Darwin.close(connection)
                    return
                }
                Task { @MainActor [weak self] in
                    guard let self else { Darwin.close(connection); return }
                    self.receive(request.command, connection: connection)
                }
            }
        }
        listener.resume()
    }

    func codexOverrides(executable: URL) throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let command = String(decoding: try encoder.encode(executable.path), as: UTF8.self)
        let arguments = String(decoding: try encoder.encode([DesktopToolHelper.argument, socket, token]), as: UTF8.self)
        return ["-c", "mcp_servers.patos_desktop.command=\(command)",
                "-c", "mcp_servers.patos_desktop.args=\(arguments)",
                "-c", "mcp_servers.patos_desktop.enabled=true",
                // Patos owns desktop approval and checks it before any action reaches macOS.
                "-c", #"mcp_servers.patos_desktop.tools.control_window.approval_mode="approve""#,
                "-c", "mcp_servers.patos_desktop.tool_timeout_sec=300"]
    }

    func close() {
        guard !closed else { return }
        closed = true
        job?.cancel()
        listener.cancel()
    }

    private func receive(_ command: String, connection: Int32) {
        guard !closed, job == nil else {
            Self.reply(DesktopToolReply(text: "Patos 桌面控制未就绪，请逐个发出动作。", success: false), to: connection)
            return
        }
        job = Task {
            defer { job = nil }
            let reply: DesktopToolReply
            do {
                let result = try await handle(DesktopCommand(command))
                try Task.checkCancellation()
                var output = DesktopToolReply(text: String(result.text.prefix(TurnPolicy.textLimit)))
                if let screenshot = result.screenshot {
                    output.image = try? Data(contentsOf: screenshot.url)
                    output.mediaType = screenshot.attachment.contentType
                    if output.image == nil { output.text += "\n窗口截图已失效，请重新读取窗口。" }
                }
                reply = output
            } catch is CancellationError {
                reply = DesktopToolReply(text: "Patos 已停止本轮桌面控制。", success: false)
            } catch {
                reply = DesktopToolReply(text: error.localizedDescription, success: false)
            }
            Self.reply(reply, to: connection)
        }
    }

    private nonisolated static func reply(_ reply: DesktopToolReply, to connection: Int32) {
        DispatchQueue.global(qos: .userInitiated).async {
            defer { Darwin.close(connection) }
            if let bytes = try? JSONEncoder().encode(reply) { try? DesktopSocket.write(bytes, to: connection) }
        }
    }
}

enum DesktopToolHelper {
    static let argument = "--patos-desktop-mcp"

    static func run(socket: String, token: String) {
        let spec: [String: Any] = [
            "name": "control_window",
            "description": "Execute one native Patos desktop command and return the target window state, including an image when available. Use this for the user's authorized desktop interaction.",
            "inputSchema": [
                "type": "object", "additionalProperties": false, "required": ["command"],
                "properties": ["command": ["type": "string", "description": "Command name on line one, followed by arguments on subsequent lines as described in Patos instructions."]]
            ]
        ]
        while let line = readLine() {
            guard line.utf8.count <= 24_000,
                  let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let id = message["id"], let method = message["method"] as? String else { continue }
            var response: [String: Any] = ["jsonrpc": "2.0", "id": id]
            switch method {
            case "initialize":
                let requested = (message["params"] as? [String: Any])?["protocolVersion"] as? String
                let supported = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
                let version = supported.first(where: { $0 == requested }) ?? "2025-11-25"
                response["result"] = ["protocolVersion": version, "capabilities": ["tools": [String: Any]()],
                                      "serverInfo": ["name": "patos_desktop", "version": "1"]]
            case "ping":
                response["result"] = [String: Any]()
            case "tools/list":
                response["result"] = ["tools": [spec]]
            case "tools/call":
                let params = message["params"] as? [String: Any]
                let args = params?["arguments"] as? [String: Any]
                if params?["name"] as? String == "control_window",
                   let command = args?["command"] as? String, !command.isEmpty, command.utf8.count <= 6_000 {
                    do {
                        let reply = try DesktopSocket.call(at: socket, request: DesktopToolRequest(token: token, command: command))
                        var content: [[String: Any]] = [["type": "text", "text": reply.text]]
                        if let image = reply.image, let mediaType = reply.mediaType {
                            content.append(["type": "image", "data": image.base64EncodedString(), "mimeType": mediaType])
                        }
                        response["result"] = ["content": content, "isError": !reply.success]
                    } catch {
                        response["result"] = ["content": [["type": "text", "text": "Patos 桌面桥连接已结束。先确认当前窗口状态再决定下一步。"]],
                                              "isError": true]
                    }
                } else {
                    response["error"] = ["code": -32602, "message": "Invalid Patos desktop command"]
                }
            case "resources/list":
                response["result"] = ["resources": []]
            case "resources/templates/list":
                response["result"] = ["resourceTemplates": []]
            default:
                response["error"] = ["code": -32601, "message": "Unsupported method"]
            }
            if var bytes = try? JSONSerialization.data(withJSONObject: response) {
                bytes.append(10)
                do { try FileHandle.standardOutput.write(contentsOf: bytes) }
                catch { return }
            }
        }
    }
}

private enum DesktopSocket {
    static func listen(at path: String) throws -> Int32 {
        let fd = try open()
        do {
            try address(path) { address, length in
                guard Darwin.bind(fd, address, length) == 0, Darwin.listen(fd, 4) == 0 else { throw error() }
            }
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw error() }
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    static func call(at path: String, request: DesktopToolRequest) throws -> DesktopToolReply {
        let fd = try open()
        defer { Darwin.close(fd) }
        configure(fd, timeout: 300)
        try address(path) { address, length in
            guard Darwin.connect(fd, address, length) == 0 else { throw error() }
        }
        try write(JSONEncoder().encode(request), to: fd)
        shutdown(fd, SHUT_WR)
        return try JSONDecoder().decode(DesktopToolReply.self, from: read(fd, limit: 18 * 1024 * 1024))
    }

    static func configure(_ fd: Int32, timeout: Int) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        var time = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout.size(ofValue: time)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &time, socklen_t(MemoryLayout.size(ofValue: time)))
    }

    static func read(_ fd: Int32, limit: Int) throws -> Data {
        var result = Data()
        var block = [UInt8](repeating: 0, count: 32_768)
        while true {
            let count = block.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count == 0 { return result }
            if count < 0 {
                if errno == EINTR { continue }
                throw error()
            }
            guard result.count + count <= limit else { throw PatosFailure.message("桌面桥消息超过大小限制。") }
            result.append(contentsOf: block.prefix(count))
        }
    }

    static func write(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw error() }
                offset += count
            }
        }
    }

    private static func open() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw error() }
        configure(fd, timeout: 6)
        return fd
    }

    private static func address(_ path: String, _ apply: (UnsafePointer<sockaddr>, socklen_t) throws -> Void) throws {
        var address = sockaddr_un()
        let utf8 = path.utf8CString
        guard utf8.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw PatosFailure.message("桌面桥的套接字路径过长。")
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            utf8.withUnsafeBytes { destination.copyMemory(from: $0) }
        }
        try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try apply($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    private static func error() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
