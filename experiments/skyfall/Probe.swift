import Foundation
import SkyfallCore

// Decision-only experiment. No action handler, keyboard events or model tool execution.
struct Node: Codable {
    let id: String
    let role: String
    let label: String
}

struct Request: Decodable {
    @MainActor static func front(_ task: String) throws -> Request {
        let snapshot = try AXCatalog().capture(includeApps: false)
        let packet = snapshot.merging(["task": task]) { _, new in new }
        return try JSONDecoder().decode(Request.self, from: JSONSerialization.data(withJSONObject: packet))
    }

    let task: String
    var app: String?
    var controls: [Node]?
    var truncated: Bool?
}

func output(_ fields: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
    FileHandle.standardOutput.write(data + Data([10]))
}

func clean(_ text: String, limit: Int) -> String {
    String(text.prefix(limit)).replacingOccurrences(of: "<|", with: "＜|")
        .replacingOccurrences(of: "|>", with: "|＞").replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
}

func elapsed(_ start: TimeInterval) -> Int {
    Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
}

func predict(_ request: Request, model: any Model) throws -> [String: Any] {
    let start = ProcessInfo.processInfo.systemUptime
    let task = request.task.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !task.isEmpty, task.count <= 320, !task.contains("<|"), !task.contains("|>") else {
        throw SkyfallError("Expected a short non-empty request without model tokens")
    }
    // Bound the tree and keep each surviving source id; the model's letters
    // are temporary indices, never stable AX identifiers.
    let controls = request.controls ?? []
    var budget = 2500
    var nodes: [Element] = []
    var seen = Set<String>()
    for row in controls {
        let role = clean(row.role, limit: 40)
        let label = clean(row.label, limit: 80).replacingOccurrences(of: "\"", with: "’")
        guard !AXCatalog.protectedField(role, label: label), !row.id.isEmpty, seen.insert(row.id).inserted else {
            continue
        }
        budget -= role.utf8.count + label.utf8.count + 6
        if budget < 0 || nodes.count >= modelIds().count { break }
        nodes.append(Element(id: row.id, role: role, label: label, x: 0, y: 0, width: 0, height: 0, enabled: true))
    }
    let summary = routerSummary(nodes)
    let app = request.app.map { clean($0, limit: 60) }
    let prefill = try model.prepareRouter(appName: app, summary: summary)
    let choice = try model.route(task)
    var result: [String: Any] = [
        "route": choice.route?.rawValue ?? "none", "route_p": choice.p, "router_prefill_ms": Int(prefill),
        "controls": nodes.count, "limited": request.truncated == true || nodes.count < controls.count,
        "low_confidence": choice.p < ROUTE_THRESHOLD, "executed": false
    ]
    if let route = choice.route {
        switch route {
        case .click:
            if !nodes.isEmpty {
                let elements = nodes.map { ModelElement(role: $0.role, label: $0.label) }
                _ = try model.prepare(elements)
                let decision = try model.decide(elements, task: task, shortlist: nil)
                result["target_p"] = decision.p
                if let index = decision.index, nodes.indices.contains(index) {
                    let node = nodes[index]
                    let check = try model.verify(label: node.label, role: node.role, task: task)
                    result["target_id"] = node.id
                    result["label"] = node.label
                    result["verify"] = check.text
                    result["verify_p"] = check.pYes
                }
            }
        case .open, .type, .press, .scroll, .answer:
            let prompt = routePrompt(route, task: task, summary: summary)
            result["reply"] = try model.generate(prompt, maxTokens: route == .answer ? 64 : 24)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        case .ask, .decline: break
        }
    }
    result["ms"] = elapsed(start)
    return result
}

#if !TEST_PROBE
@main
struct SkyfallProbe {
    @MainActor static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("Skyfall: \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor static func run() throws {
        var args = Array(CommandLine.arguments.dropFirst())
        if let relative = Bundle.main.object(forInfoDictionaryKey: "SkyfallModel") as? String {
            let model = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relative)
            args = [model.path, Bundle.main.bundleURL.deletingLastPathComponent().path, "--panel"]
        }
        guard args.count >= 3 else { throw SkyfallError("Expected model, runtime and request") }
        let runtime = URL(fileURLWithPath: args[1])
        let model = try FfiModel(model: URL(fileURLWithPath: args[0]),
                                 libOverride: runtime.appendingPathComponent("liblitert-lm.dylib"),
                                 dispatchOverride: runtime, speculativeDecoding: false)
        if args[2] == "--panel" {
            PreviewPanel.launch(model)
            return
        }
        let load = try model.ensureReady()
        FileHandle.standardError.write(Data("Skyfall ready (load \(Int(load)) ms)\n".utf8))
        switch args[2] {
        case "--jsonl":
            while let line = readLine() {
                do {
                    let req = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
                    try output(predict(req, model: model))
                } catch { try output(["error": String(describing: error), "executed": false]) }
            }
        case "--front":
            guard args.count == 4 else { throw SkyfallError("--front 'request'") }
            try output(predict(Request.front(args[3]), model: model))
        case "--point":
            guard args.count >= 5, FileManager.default.isReadableFile(atPath: args[3]) else {
                throw SkyfallError("--point image.png 'target'")
            }
            for target in args.dropFirst(4) {
                let start = ProcessInfo.processInfo.systemUptime
                do {
                    let point = try model.ground(image: URL(fileURLWithPath: args[3]), target: target)
                    guard (0...1000).contains(point.x), (0...1000).contains(point.y) else {
                        throw SkyfallError("Point outside image")
                    }
                    try output(["target": target, "x": point.x, "y": point.y, "scale": 1000,
                                "ms": elapsed(start), "executed": false])
                } catch {
                    try output(["target": target, "error": String(describing: error), "executed": false])
                }
            }
        default:
            guard args.count == 3, !args[2].hasPrefix("--") else { throw SkyfallError("Invalid arguments") }
            try output(predict(Request(task: args[2]), model: model))
        }
    }
}
#endif
