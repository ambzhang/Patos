import AppKit
import Combine
import SwiftUI

@main enum PatosPerformanceCheck {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        for inspector in [false, true] {
            _ = measure(count: 6, expanded: false, inspector: inspector)
            let small = measure(count: 40, expanded: true, inspector: inspector)
            let long = measure(count: 400, expanded: true, inspector: inspector)
            let closed = measure(count: 400, expanded: false, inspector: inspector)
            // A relative geometry budget is independent of machine load and catches
            // accidental eager layout even when the process is otherwise idle.
            guard long.height <= small.height * 1.10, long.height > closed.height,
                  long.update < max(80, small.update * 4) else {
                throw PatosFailure.message("执行过程布局超出预算")
            }
        }
        try await runStore(fixture: CommandLine.arguments[1])
    }

    @MainActor static func measure(count: Int, expanded: Bool, inspector: Bool) -> (height: CGFloat, update: Double) {
        let rows = (0..<count).map { ExecutionEntry(agent: "测试 Agent", title: "工具执行记录 \($0)",
            detail: String(repeating: "隔离测试记录。", count: 16), state: .progress) }
        let prompt = ChatMessage(.user, "性能验收")
        @ViewBuilder func body(_ rows: [ExecutionEntry]) -> some View {
            if inspector {
                InspectorExecutionTurn(group: ExecutionTurnGroup(prompt: prompt, entries: rows),
                                       running: true, expanded: .constant(expanded)).frame(width: 550)
            } else {
                InlineExecutionGroup(entries: rows, running: true, expanded: .constant(expanded)).frame(width: 550)
            }
        }
        let now = { ProcessInfo.processInfo.systemUptime }
        let start = now()
        let host = NSHostingView(rootView: body(rows))
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let initial = (now() - start) * 1_000
        var live = rows, times = [Double]()
        for i in 0..<4 {
            live.removeFirst()
            live.append(ExecutionEntry(agent: "测试 Agent", title: "追加 \(i)", detail: "测试", state: .success))
            let t = now()
            host.rootView = body(live)
            _ = host.fittingSize
            host.layoutSubtreeIfNeeded()
            times.append((now() - t) * 1_000)
        }
        times.sort()
        let update = (times[1] + times[2]) / 2
        print(String(format: "%@ rows=%d expanded=%@ height=%.0f first_ms=%.2f median_update_ms=%.2f",
                     inspector ? "inspector" : "chat", count, String(expanded), size.height, initial, update))
        fflush(stdout)
        return (size.height, update)
    }

    @MainActor private static func runStore(fixture: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PatosPerf-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("fixture-gate"), withIntermediateDirectories: true)
        let store = PatosStore(directory: root)
        guard FileManager.default.isExecutableFile(atPath: fixture), var project = store.project else {
            throw PatosFailure.message("无法启动隔离的性能夹具")
        }
        project.workers = (0..<3).map { AgentSlot(name: "W\($0)", provider: .codex) }
        project.maxDelegations = 3
        store.savePaths(["codex": fixture])
        guard store.configure(project) else { throw PatosFailure.message("夹具配置失败") }
        var previews = 0
        let observer = store.live.$roles.sink { _ in previews += 1 }
        defer { observer.cancel() }
        let start = ProcessInfo.processInfo.systemUptime
        guard store.send("隔离性能验收") else { throw PatosFailure.message("无法启动夹具任务") }
        while store.isRunning {
            if ProcessInfo.processInfo.systemUptime - start > 45 {
                store.stop()
                throw PatosFailure.message("超过 45 秒仍未收到模拟 Agent 的完整结果")
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let saved = try JSONDecoder().decode(AppData.self, from: Data(contentsOf: root.appendingPathComponent("projects.json")))
        guard let p = saved.projects.first, !p.interruptedRun,
              p.trace.count == ExecutionPage.retained, p.messages.last?.text == "ALL-THREE-RETURNED",
              p.workers.allSatisfy({ $0.session != nil }),
              Set(p.messages.filter { $0.kind == .worker }.map(\.text)) ==
                Set((0..<3).map { "RESULT-\($0) " + String(repeating: "鸭", count: 2_400) }),
              previews < 200 else {
            throw PatosFailure.message("并发回包、最终汇总、持久化或界面更新次数未达标 (\(previews))")
        }
        print(String(format: "3 workers, 7200 text deltas, 480 tool events, %d activity publications, %.2f s", previews, elapsed))
    }
}
