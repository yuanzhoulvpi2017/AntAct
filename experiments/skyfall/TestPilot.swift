import Foundation
import SkyfallCore

@MainActor private final class FakeDesktop: PilotDesktop {
    var pressed: (String) -> Void = { _ in }
    var observed = 0
    var actions = [AXCatalog.Plan]()
    var needsApproval = false
    var failFirst = false
    func reset() {}
    func observe() async throws -> Surface {
        observed += 1
        return Surface(title: "窗口", items: [.init(id: "f\(observed)", name: "发送", actions: ["press"])])
    }
    func prepare(_ plan: AXCatalog.Plan, effect: AXCatalog.Effect) throws -> (title: String, approval: Bool) {
        if failFirst { failFirst = false; throw PilotIssue("stale") }
        return ("操作", needsApproval)
    }
    func perform(_ plan: AXCatalog.Plan, approved: Bool) async throws -> String {
        precondition(!needsApproval || approved)
        actions.append(plan)
        return "已发出"
    }
}

@main struct TestPilot {
    @MainActor static func wait(_ pilot: Pilot) async throws {
        for _ in 0..<12000 {
            try await Task.sleep(nanoseconds: 10_000_000)
            if !pilot.isActive && pilot.phase != .ready { return }
        }
        throw PilotIssue("Pilot did not settle")
    }
    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 3 {
            let dir = URL(fileURLWithPath: CommandLine.arguments[2])
            let model = try FfiModel(model: URL(fileURLWithPath: CommandLine.arguments[1]),
                libOverride: dir.appendingPathComponent("liblitert-lm.dylib"), dispatchOverride: dir,
                speculativeDecoding: false)
            let engine = PilotEngine(model)
            print("Load", try await engine.warm())
            let desk = PracticeDesktop()
            let p = Pilot(mode: .sandbox, desktop: desk, settle: 0, interpret: { try await engine.interpret($0) }) { input in
                let raw = try await engine.next(input)
                print(input.screen.observation, input.screen.menu, "->", raw.debugDescription)
                fflush(stdout)
                return raw
            }
            p.submit("打开浏览器，然后搜索芒果TV")
            try await wait(p)
            print(p.phase.rawValue, p.events)
            guard desk.result == "芒果TV" && p.phase == .done && p.receipts.count == 3 else { exit(1) }
            for (phrase, expected) in [("暂停一下", RequestKind.pause), ("继续", .resume),
                                        ("改成西瓜视频", .edit), ("现在做到了哪一步？", .question),
                                        ("关闭地图", .action), ("关闭计算器", .action), ("取消", .cancel)] {
                let kind = try await engine.interpret(phrase)
                print(phrase, kind.rawValue)
                if kind != expected { exit(1) }
            }
            var edited = false
            p.changed = {
                if !edited && p.phase == .observing && p.receipts == ["打开 浏览器"] {
                    edited = true
                    Task { @MainActor in
                        let turn = p.onset()
                        p.transcript("改成西瓜视频", token: turn)
                    }
                }
            }
            p.submit("打开浏览器，然后搜索芒果TV")
            try await wait(p)
            print(p.phase.rawValue, p.receipts)
            p.changed = {}
            if !edited || desk.result != "西瓜视频" || p.receipts.contains("填写 地址和搜索栏 芒果TV") { exit(1) }
            return
        }
        let desktop = PracticeDesktop()
        var commands = ["打开 浏览器", "填写 地址和搜索栏 茶", "回车", "完成 已搜索茶"]
        let session = Pilot(mode: .sandbox, desktop: desktop, settle: 0) { _ in commands.removeFirst() }
        session.submit("测试")
        try await wait(session)
        precondition(session.phase == .done && desktop.result == "茶" && commands.isEmpty)
        let fake = FakeDesktop()
        let preview = Pilot(mode: .preview, desktop: fake, settle: 0) { _ in "点击 发送" }
        preview.submit("预览")
        try await wait(preview)
        precondition(preview.phase == .preview && fake.actions.isEmpty)
        let read = Pilot(mode: .control, desktop: fake, settle: 0) { turn in
            precondition(turn.readOnly)
            return "点击 发送"
        }
        read.submit("解释一下", readOnly: true)
        try await wait(read)
        precondition(fake.actions.isEmpty)
        var old: CheckedContinuation<String, Never>?
        let interrupted = Pilot(mode: .control, desktop: fake, settle: 0) { turn in
            if turn.goal == "旧" { return await withCheckedContinuation { old = $0 } }
            return "回答 无操作"
        }
        interrupted.submit("旧")
        while old == nil { await Task.yield() }
        let token = interrupted.onset()
        interrupted.transcript("新", token: token)
        old?.resume(returning: "点击 发送")
        try await wait(interrupted)
        precondition(interrupted.goal == "新" && fake.actions.isEmpty && interrupted.phase == .done)
        let stale = interrupted.onset()
        interrupted.cancel()
        interrupted.transcript("过期", token: stale)
        precondition(interrupted.phase == .cancelled && interrupted.goal.isEmpty)
        fake.needsApproval = true
        let gated = Pilot(mode: .control, desktop: fake, settle: 0) { _ in "点击 发送" }
        gated.submit("发送")
        try await wait(gated)
        precondition(gated.phase == .confirmation && fake.actions.isEmpty)
        gated.pause()
        gated.approve()
        precondition(fake.actions.isEmpty)
        gated.resume()
        try await wait(gated)
        gated.approve()
        gated.approve()
        try await wait(gated)
        precondition(gated.phase == .paused && fake.actions.count == 1)
        let retry = FakeDesktop()
        retry.failFirst = true
        var feedback = [String]()
        let repair = Pilot(mode: .control, desktop: retry, settle: 0) { turn in
            feedback.append(turn.feedback)
            return "点击 发送"
        }
        repair.submit("测试")
        try await wait(repair)
        precondition(feedback[1] == "stale" && retry.actions == [.press(["f2"])] && repair.phase == .paused)
        let screen = Surface(title: "test", items: [
            .init(id: "1", name: "提交", actions:["press"]),
            .init(id: "2", name: "提交", actions:["press"])
        ])
        for invalid in ["点击 提交", "回车", "打开 /tmp/app", "点击 提交\n回车", "shell echo"] {
            precondition((try? Step.decode(invalid, on: screen)) == nil)
        }
        print("PASS Pilot loop, preview, read-only, interruption, stale transcript, approval, retry and replay guards")
    }
}
