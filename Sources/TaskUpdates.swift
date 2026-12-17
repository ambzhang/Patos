import Foundation

/// Only the active page participates in AppKit layout. A historical page is pinned
/// by id so a sliding trace doesn't move the reader to a different step.
enum ExecutionPage {
    static let size = 12
    static let retained = 400

    static func range(_ entries: [ExecutionEntry], anchor: UUID?) -> Range<Int> {
        let latest = max(0, entries.count - size)
        let first = anchor.map { id in entries.firstIndex(where: { $0.id == id }) ?? 0 } ?? latest
        return first..<min(entries.count, first + size)
    }
}

/// A protocol reader can keep draining its pipe even while AppKit is tracking a
/// menu. One scheduled delivery per slot, with a synchronous final drain.
final class AgentUpdateBuffer: @unchecked Sendable {
    struct Batch {
        var label: String?
        var text: String?
        var session: String?
        var entries = [ExecutionEntry]()
    }

    private let lock = NSLock()
    private let worker: Bool
    private let agent: String
    private let turn: UUID?
    private let newSession: Bool
    private let apply: @MainActor (Batch) -> Void
    private let interval: DispatchTimeInterval
    private var pending = Batch()
    private var preview = ""
    private var textChanged = false
    private var scheduled = false
    private var closed = false

    init(worker: Bool, agent: String, turn: UUID?, newSession: Bool,
         interval: DispatchTimeInterval = .milliseconds(120), apply: @escaping @MainActor (Batch) -> Void) {
        self.worker = worker
        self.agent = agent
        self.turn = turn
        self.newSession = newSession
        self.interval = interval
        self.apply = apply
    }

    func accept(_ event: AgentEvent) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        switch event {
        case .session(let id):
            pending.session = id
            append(newSession ? "会话已创建" : "会话已续接", String(id.prefix(13)), .success)
        case .operation(let title, let detail, let state):
            pending.label = title
            append(title, detail, state)
        case .activity(let label):
            pending.label = label
        case .text(let text):
            if worker { preview = String(text.suffix(3_500)); textChanged = true }
            else { pending.label = "正在生成协作决定" }
        case .textDelta(let delta):
            if worker {
                preview += delta
                // Amortize trimming. Keep grapheme boundaries when publishing.
                if preview.utf8.count > 32_768 { preview = String(preview.suffix(3_500)) }
                textChanged = true
            } else { pending.label = "正在生成协作决定" }
        }
        let schedule = !scheduled
        scheduled = true
        lock.unlock()
        if schedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in self?.deliver() }
        }
    }

    private func append(_ title: String, _ detail: String?, _ state: OperationState) {
        pending.entries.append(ExecutionEntry(agent: agent, title: title, detail: detail.map { String($0.prefix(1_200)) },
                                              state: state, turnID: turn))
        if pending.entries.count >= 2 * ExecutionPage.retained {
            pending.entries.removeFirst(pending.entries.count - ExecutionPage.retained)
        }
    }

    @MainActor func flushBeforeApproval() { deliver(keepingTimer: true) }

    @MainActor func deliver(finish: Bool = false, keepingTimer: Bool = false) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = finish
        var batch = pending
        pending = Batch()
        if textChanged { batch.text = String(preview.suffix(3_500)); textChanged = false }
        if !keepingTimer { scheduled = false }
        lock.unlock()
        if batch.entries.count > ExecutionPage.retained { batch.entries.removeFirst(batch.entries.count - ExecutionPage.retained) }
        if batch.label != nil || batch.text != nil || !batch.entries.isEmpty { apply(batch) }
    }
}
