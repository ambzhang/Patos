import Foundation

struct RelayLaunch: Sendable {
    let online: Bool
    let error: String?
}

struct RelayGroupSummary: Decodable, Sendable, Equatable {
    let name: String
    let count: Int
    let bound: Int
}

struct RelayPair: Decodable, Sendable {
    struct Member: Decodable, Sendable {
        let name: String
        let instructions: String
    }

    let name: String
    let directory: String
    let members: [Member]

    var invitationHint: String {
        if members.first?.instructions.hasPrefix("PATOS-INVITE L1-") == true {
            return "可用于本机或同一局域网。两端安装新版连接器后，分别发送原文，另一台电脑无需建组。首次绑定 24 小时内有效。"
        }
        return "这组邀请仅限本机。跨电脑协作请检查局域网连接后重新建组。首次绑定 24 小时内有效。"
    }

    func instructions(for index: Int) -> String { members[index].instructions }
}

struct RelayService: Sendable {
    static var appURL: URL {
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == ".app" { return bundle }
        var executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        for _ in 0..<3 { executable.deleteLastPathComponent() }
        return executable
    }

    static var bundledTool: URL {
        appURL.appendingPathComponent("Contents/Resources/Relay/patos")
    }

    var usageLog: URL {
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["PATOS_RELAY_STATE_DIR"], !override.isEmpty {
            let path = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: path).appendingPathComponent("RelayUsage.md")
        }
        let folder = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state")
        return folder.appendingPathComponent("patos/relay/RelayUsage.md")
    }

    func start() -> RelayLaunch {
        do {
            _ = try invoke(PatosCommandLine.isInstalled ? ["start"] : ["start", "--background-only"])
            return RelayLaunch(online: true, error: nil)
        } catch {
            return RelayLaunch(online: false, error: error.localizedDescription)
        }
    }

    func startGroup(count: Int, name: String) throws -> RelayPair {
        let bytes = try invoke(["start", "-n", String(count), "-p", name, "--json"])
        return try JSONDecoder().decode(RelayPair.self, from: bytes)
    }

    func groups() throws -> [RelayGroupSummary] {
        try JSONDecoder().decode([RelayGroupSummary].self, from: invoke(["relay", "list", "--json"]))
    }

    func currentGroup(name: String) throws -> RelayPair? {
        let bytes = try invoke(["relay", "current", "-p", name])
        return try JSONDecoder().decode(RelayPair?.self, from: bytes)
    }

    func pair(_ first: String, _ second: String, name: String) throws -> RelayPair {
        let bytes = try invoke(["relay", "pair", "-p", name, "--json", "--", first, second])
        return try JSONDecoder().decode(RelayPair.self, from: bytes)
    }

    static func command(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [bundledTool.path] + arguments
        return process
    }

    private func invoke(_ arguments: [String]) throws -> Data {
        let process = Self.command(arguments)
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let error = String(decoding: bytes.suffix(800), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw PatosFailure.message(error.isEmpty ? "中继命令执行失败。" : error)
        }
        return bytes
    }

    static let guide: String = {
        let file = appURL.appendingPathComponent("Contents/Resources/RelayHelp.md")
        if let text = try? String(contentsOf: file, encoding: .utf8) {
            return text
        }
        return "运行 patos start 启动中继，或运行 patos start -n 3 生成三份接入说明。"
    }()
}

enum RelayCLI {
    static func run(_ args: [String]) -> Int32? {
        guard let command = args.first, ["start", "relay", "connector", "--version"].contains(command) else { return nil }
        let process = RelayService.command(args)
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            return 1
        }
    }
}
