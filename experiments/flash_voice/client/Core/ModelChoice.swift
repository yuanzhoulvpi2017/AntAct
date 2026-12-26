import Foundation

enum ModelProvider: String, CaseIterable, Identifiable {
  case deepseek, moonshot, glm, openai
  var id: String { rawValue }
  var name: String {
    switch self {
    case .deepseek: "DeepSeek"
    case .moonshot: "Moonshot"
    case .glm: "智谱 GLM"
    case .openai: "OpenAI"
    }
  }
  var host: String {
    switch self {
    case .deepseek: "api.deepseek.com"
    case .moonshot: "api.moonshot.cn"
    case .glm: "open.bigmodel.cn"
    case .openai: "api.openai.com"
    }
  }
  var models: [ModelSpec] { Self.catalog[rawValue] ?? [] }
  private static let catalog: [String: [ModelSpec]] = {
    // Both the picker and the Python transport consume the same model IDs.
    let folder = Bundle.main.resourceURL ?? Bundle.main.bundleURL
    let url = folder.appendingPathComponent("voice/models.json")
    guard let data = try? Data(contentsOf: url),
      let choices = try? JSONDecoder().decode([String: [ModelSpec]].self, from: data)
    else { return [:] }
    return choices
  }()
}

struct ModelSpec: Identifiable, Codable, Equatable {
  let id: String
  let name: String
  let vision: Bool
}

struct ModelChoice: Equatable {
  let provider: ModelProvider
  let model: ModelSpec

  static let original = ModelChoice(provider: .deepseek,
    model: ModelSpec(id: "deepseek-flash", name: "DeepSeek Flash", vision: true))

  static func lookup(provider: String, model: String) -> Self? {
    guard let p = ModelProvider(rawValue: provider),
      let spec = p.models.first(where: { $0.id == model }) else { return nil }
    return ModelChoice(provider: p, model: spec)
  }

  static func load(_ defaults: UserDefaults?, for selected: ModelProvider? = nil) -> Self {
    let provider = selected ?? ModelProvider(rawValue: defaults?.string(forKey: "modelProvider") ?? "") ?? .deepseek
    let models = provider.models
    let id = defaults?.string(forKey: "modelID." + provider.rawValue)
    guard let model = models.first(where: { $0.id == id }) ?? models.first else { return .original }
    return Self(provider: provider, model: model)
  }

  func save(_ defaults: UserDefaults?) {
    defaults?.set(model.id, forKey: "modelID." + provider.rawValue)
    defaults?.set(provider.rawValue, forKey: "modelProvider")
  }

  var selection: [String: String] { ["provider": provider.rawValue, "model": model.id] }
}

struct ModelRoutes: Equatable {
  var main: ModelChoice = .original
  var child: ModelChoice?
  var vision: ModelChoice?

  var desktop: ModelChoice { child ?? main }
  var observer: ModelChoice? {
    let choice = vision ?? desktop
    return choice.model.vision ? choice : nil
  }
  var providers: Set<ModelProvider> { Set([main, child, vision].compactMap { $0?.provider }) }

  static func load(_ defaults: UserDefaults?) -> Self {
    func selected(_ role: String) -> ModelChoice? {
      guard let saved = defaults?.dictionary(forKey: role) as? [String: String],
        let provider = saved["provider"], let id = saved["model"] else { return nil }
      return .lookup(provider: provider, model: id)
    }
    return Self(main: .load(defaults), child: selected("childModel"), vision: selected("visionModel"))
  }

  func save(_ defaults: UserDefaults?) {
    main.save(defaults)
    defaults?.set(child?.selection, forKey: "childModel")
    defaults?.set(vision?.selection, forKey: "visionModel")
  }

  func configuration(keys: [ModelProvider: String]) -> [String: Any]? {
    var selected = ["main": main.selection]
    selected["child"] = child?.selection
    selected["vision"] = vision?.selection
    guard vision?.model.vision != false else { return nil }
    var required: [String: String] = [:]
    for provider in providers {
      guard let key = keys[provider], !key.isEmpty else { return nil }
      required[provider.rawValue] = key
    }
    return ["op": "configure", "roles": selected, "keys": required]
  }
}
