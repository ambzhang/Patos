import AppKit
import SwiftUI
import Foundation

@main enum ProjectLoad {
    static let now = { ProcessInfo.processInfo.systemUptime }
    static func emit(_ fields: [String:Any]) {
        guard let b = try? JSONSerialization.data(withJSONObject:fields,options:[.sortedKeys]) else { return }
        print(String(decoding:b,as:UTF8.self)); fflush(stdout)
    }
    static func stats(_ workload:String,_ op:String,_ times:[Double], _ extra:[String:Any] = [:]) {
        let a = times.sorted()
        let p = { (n:Double) -> Double in a[max(0,Int(ceil(n * Double(a.count)))-1)] }
        var fields = extra
        fields["workload"]=workload; fields["metric"]=op; fields["n"]=a.count
        fields["median_ms"]=p(0.5); fields["p95_ms"]=p(0.95); fields["max_ms"]=a.last!
        emit(fields)
    }
    static func require(_ ok:Bool,_ msg:String) throws { if !ok { throw PatosFailure.message(msg) } }
    static func ms(_ work: () throws -> Void) rethrows -> Double {
        let t=now(); try work(); return (now()-t)*1000
    }
    static func disk(_ root:URL) throws -> AppData {
        try JSONDecoder().decode(AppData.self,from:Data(contentsOf:root.appendingPathComponent("projects.json")))
    }
    static func dirs(_ root:URL) throws {
        try FileManager.default.createDirectory(at:root.appendingPathComponent("fixture-gate"),withIntermediateDirectories:true)
    }
    @MainActor static func empty(_ root:URL) throws {
        var store=PatosStore(directory:root)
        var times=[Double](), last=1
        for i in 2...200 {
            times.append(ms { store.addProject("新项目-\(i)") })
            try require(store.project?.name=="新项目-\(i)" && store.data.projects.count==i,"create/active mismatch")
            if [10,50,100,200].contains(i) {
                stats("empty-\(i)","sequential_create",times,["start_project_count":last])
                last=i; times=[]
            }
        }
        let ids=store.data.projects.map(\.id)
        var switches=[Double]()
        for i in 0..<40 {
            let id=ids[(i*73)%ids.count]
            switches.append(ms { store.select(id) })
            try require(store.project?.id==id,"wrong target")
        }
        stats("empty-200","switch",switches)
        let before=store.data.activeProjectID
        let reload=ms { store=PatosStore(directory:root) }
        stats("empty-200","reopen",[reload])
        try require(store.data.projects.map(\.id)==ids && before==store.data.activeProjectID,"empty reload mismatch")
        var deletes=[Double]()
        for id in ids.suffix(20).reversed() { deletes.append(ms { store.deleteProject(id) }) }
        stats("empty-200","delete",deletes)
        let saved=try disk(root)
        try require(saved.projects.map(\.id)==Array(ids.prefix(180)),"deletion persistence mismatch")
        emit(["workload":"empty-200","verified":true])
    }
    static func seed(_ count:Int,_ root:URL) throws -> [UUID] {
        let projects=(0..<count).map { n -> PatosProject in
            var p=PatosProject(name:"验收项目-\(n)")
            for t in 0..<12 {
                p.messages.append(ChatMessage(.user,"测试提问 \(n).\(t)"))
                let a="P\(n)-A\(t)\n\n**结论**\n\n" + String(repeating:"测试正文包含可读的回答内容。",count:24)
                p.messages.append(ChatMessage(.answer,a,provider:.codex,senderID:p.primary.id))
            }
            let users = p.messages.filter { $0.kind == .user }
            p.trace=(0..<400).map { i in ExecutionEntry(agent:"模拟 Agent",title:"工具记录 \(i)",
                detail:String(repeating:"本地模拟执行记录。",count:10),state:.success,turnID:users[min(11,i*12/400)].id) }
            return p
        }
        var a=AppData(); a.projects=projects; a.activeProjectID=projects[0].id
        try JSONEncoder().encode(a).write(to:root.appendingPathComponent("projects.json"),options:.atomic)
        return projects.map(\.id)
    }
    static func expectHistory(_ p:PatosProject,_ i:Int) -> Bool {
        p.name=="验收项目-\(i)" && p.messages.count==24 && p.trace.count==400 &&
            p.messages.last?.text.hasPrefix("P\(i)-A11")==true
    }
    @MainActor static func history(_ n:Int,_ root:URL,_ fixture:String) async throws {
        let ids=try seed(n,root), w="history-\(n)"
        let file=root.appendingPathComponent("projects.json")
        emit(["workload":w,"bytes":try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0])
        var loaded:PatosStore?
        var openTimes=[Double]()
        for _ in 0..<3 {
            loaded=nil
            openTimes.append(ms { loaded=PatosStore(directory:root) })
        }
        let s=loaded!; try require(s.issue==nil && s.data.projects.count==n,"load failed")
        stats(w,"reopen",openTimes)
        var adds=[Double](), deletes=[Double](), switches=[Double](), noops=[Double]()
        for i in 0..<20 {
            adds.append(ms { s.addProject("临时新增-\(i)") })
            guard let new=s.project?.id else { throw PatosFailure.message("no new project") }
            try require(!ids.contains(new) && s.data.projects.count==n+1,"create failed")
            switches.append(ms { s.select(ids[(i*7)%n]) })
            try require(s.project?.id==ids[(i*7)%n],"wrong selection")
            noops.append(ms { s.select(s.data.activeProjectID) })
            deletes.append(ms { s.deleteProject(new) })
            try require(s.data.projects.count==n,"delete failed")
        }
        stats(w,"create",adds); stats(w,"switch",switches); stats(w,"reselect",noops); stats(w,"delete",deletes)
        // Isolate the cost of re-encoding and of the atomic write on identical content.
        let snapshot=s.data; var enc=[Double](), writes=[Double](), b=Data()
        for _ in 0..<5 {
            enc.append(try ms { b=try JSONEncoder().encode(snapshot) })
            writes.append(try ms { try b.write(to:root.appendingPathComponent("write-control.json"),options:.atomic) })
        }
        stats(w,"encode_all_projects_control",enc); stats(w,"atomic_write_control",writes)
        if n==1 || n==100 { try await taskRun(s, ids, n, fixture) }
        let persisted=try disk(root)
        try require(persisted.projects.map(\.id)==ids && persisted.projects.enumerated().allSatisfy{ expectHistory($0.element,$0.offset) },"history integrity mismatch")
        try require(!persisted.projects.contains(where:{$0.interruptedRun}) && persisted.activeProjectID==s.project?.id,"active state mismatch")
        emit(["workload":w,"verified":true])
    }
    @MainActor static func taskRun(_ s:PatosStore,_ ids:[UUID],_ n:Int,_ fixture:String) async throws {
        let w="history-\(n)"
            s.addProject("执行任务专用"); var job=s.project!
            job.workers=(0..<3).map { AgentSlot(name:"W\($0)",provider:.codex) }; job.maxDelegations=3
            s.savePaths(["codex":fixture]); try require(s.configure(job),"fixture configure failed")
            let t=now(); var last=t, gaps=[Double]()
            try require(s.send("并行性能验收"),"fixture send failed")
            s.select(ids[0]); s.addProject("运行中禁止添加")
            try require(s.project?.id==job.id && s.data.projects.count==n+1,"active job isolation failed")
            while s.isRunning {
                try await Task.sleep(nanoseconds:10_000_000)
                let current=now(); gaps.append((current-last)*1000); last=current
                try require(current-t<120,"fixture timed out")
            }
            stats(w,"three_worker_turn",[(now()-t)*1000])
            if !gaps.isEmpty { stats(w,"main_actor_10ms_probe_gap",gaps) }
            try require(s.project?.messages.last?.text=="ALL-THREE-RETURNED" && s.project?.messages.filter({$0.kind == .worker}).count==3,"fixture result failed")
            s.deleteProject(job.id)
    }
    @MainActor static func ui(_ n:Int,_ root:URL) async throws {
        let ids=try seed(n,root), s=PatosStore(directory:root), w="window-\(n)"
        _=NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
        // Isolated helper bundle supplies a no-op relay executable. Never use a real relay.
        let relay=try String(contentsOf:RelayService.bundledTool,encoding:.utf8)
        try require(relay.contains("PATOS_BENCH_NOOP"),"test relay not isolated")
        let view=WorkspaceView(store:s,background:.constant(.sage),appearance:.constant(.light))
        let host=NSHostingView(rootView:view)
        let win=NSWindow(contentRect:NSRect(x:0,y:0,width:1180,height:790),styleMask:[.titled,.resizable],backing:.buffered,defer:false)
        win.isReleasedWhenClosed=false; win.contentView=host
        defer { win.close() }
        func find(_ v:NSView,_ tag:String)->Bool {
            if let t=v as? MessageTextView, t.string.hasPrefix(tag) { return true }
            return v.subviews.contains { find($0,tag) }
        }
        func displayed(_ i:Int) async throws {
            let deadline=now()+4
            repeat {
                win.contentView?.layoutSubtreeIfNeeded(); win.displayIfNeeded()
                if find(host,"P\(i)-A11") { return }
                try await Task.sleep(nanoseconds:2_000_000)
            } while now()<deadline
            throw PatosFailure.message("could not observe target project's final answer in NSHostingView")
        }
        try await displayed(0)
        var times=[Double](), backend=[Double]()
        for i in 1...20 {
            let idx=(i*7)%n, t=now()
            backend.append(ms { s.select(ids[idx]) })
            try await displayed(idx)
            times.append((now()-t)*1000)
        }
        stats(w,"selection_to_target_text",times); stats(w,"switch_store_inside_ui",backend)
        emit(["workload":w,"verified":true])
    }
    @MainActor static func main() async {
        if ProcessInfo.processInfo.environment["PATOS_PREPARE_BENCH"]=="1" { return }
        let a=CommandLine.arguments
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("PatosProjectBench-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        do {
            try require(a.count>=3,"usage: executable fixture empty|history|ui [count]")
            try dirs(root)
            switch a[2] {
            case "empty": try empty(root)
            case "history": try await history(Int(a[3])!,root,a[1])
            case "task":
                let n=Int(a[3])!, ids=try seed(n,root)
                let store=PatosStore(directory:root)
                try await taskRun(store,ids,n,a[1])
                let saved=try disk(root)
                try require(saved.projects.map(\.id)==ids && saved.projects.enumerated().allSatisfy{expectHistory($0.element,$0.offset)},"task data check")
                emit(["workload":"task-repeat-\(n)","verified":true])
            case "ui": try await ui(Int(a[3])!,root)
            default: throw PatosFailure.message("unknown workload")
            }
        } catch { emit(["error":error.localizedDescription]); exit(1) }
    }
}
