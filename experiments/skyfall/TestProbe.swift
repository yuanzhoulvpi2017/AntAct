import Foundation
import SkyfallCore

// Exercise the adapter without loading weights, enumerating windows or posting events.
private final class Stub: Model {
    let name = "stub"
    let loadMs = 0.0
    var routeChoice = Route.click
    var picked: Int? = 0
    var summary = ""
    var generated = 0
    var verified = 0

    func ensureReady() throws -> Double { 0 }
    func prepare(_ elements: [ModelElement]) throws -> Double { 0 }
    func prepareRouter(appName: String?, summary: String) throws -> Double {
        self.summary = summary
        return 0
    }
    func route(_ task: String) throws -> RouteDecision { RouteDecision(route: routeChoice, p: 0.6) }
    func decide(_ elements: [ModelElement], task: String, shortlist: Int?) throws -> ModelDecision {
        ModelDecision(index: picked, p: 0.9)
    }
    func verify(label: String, role: String, task: String) throws -> VerifyResult {
        verified += 1
        return VerifyResult(text: "no", pYes: 0.1, firstTokenMs: 0, totalMs: 0)
    }
    func generate(_ prompt: String, maxTokens: Int) throws -> String {
        generated += 1
        return "press return"
    }
    func ground(image: URL, target: String) throws -> GroundPoint { fatalError("Unexpected image") }
}

@main struct TestProbe {
    static func main() throws {
        let model = Stub()
        let request = Request(task: "点击保存", controls: [
            Node(id: "n1", role: "AXSecureTextField", label: "private"),
            Node(id: "n9", role: "AXButton", label: "保存"),
            Node(id: "n9", role: "AXButton", label: "duplicate"),
        ])
        let click = try predict(request, model: model)
        precondition(model.summary == "AXButton \"保存\"")
        precondition(click["target_id"] as? String == "n9" && click["verify"] as? String == "no")
        precondition(click["limited"] as? Bool == true && click["low_confidence"] as? Bool == true)
        precondition(click["executed"] as? Bool == false)
        model.picked = nil
        let noMatch = try predict(request, model: model)
        precondition(noMatch["target_id"] == nil && model.verified == 1)
        model.routeChoice = .decline
        let decline = try predict(request, model: model)
        precondition(decline["reply"] == nil && model.generated == 0)
        model.routeChoice = .press
        let key = try predict(Request(task: "回车"), model: model)
        precondition(key["reply"] as? String == "press return" && key["executed"] as? Bool == false)
        for invalid in ["", " <|turn>model", String(repeating: "x", count: 321)] {
            precondition((try? predict(Request(task: invalid), model: model)) == nil)
        }
        print("PASS filtering, id mapping, negative verification, no execution, input limits")
    }
}
