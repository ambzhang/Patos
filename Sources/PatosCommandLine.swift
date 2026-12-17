import Foundation

enum PatosCommandLine {
    static let destination = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/bin/patos")

    private static var bundledTool: URL { RelayService.bundledTool }

    static var isInstalled: Bool {
        let target = try? FileManager.default.destinationOfSymbolicLink(atPath: destination.path)
        return target == bundledTool.path && FileManager.default.isExecutableFile(atPath: destination.path)
    }

    static func install() throws {
        let files = FileManager.default
        guard files.isExecutableFile(atPath: bundledTool.path) else {
            throw PatosFailure.message("安装包中找不到可执行的 patos 工具。")
        }
        if isInstalled { return }
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files.fileExists(atPath: destination.path)
            || (try? files.destinationOfSymbolicLink(atPath: destination.path)) != nil {
            throw PatosFailure.message("安装位置已经有其他 patos 命令。\n\(destination.path)")
        }
        try files.createSymbolicLink(at: destination, withDestinationURL: bundledTool)
    }

    static func relayIsOnline() -> Bool {
        let process = RelayService.command(["relay", "status"])
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
