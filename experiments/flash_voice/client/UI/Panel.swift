import AVFoundation
import AppKit
import SwiftUI

@MainActor final class VoiceSession: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
  enum Theme: String, CaseIterable {
    case system = "跟随系统"
    case light = "现代浅色"
    case dark = "现代深色"
    var appearance: NSAppearance? {
      switch self {
      case .system: return nil
      case .light: return NSAppearance(named: .aqua)
      case .dark: return NSAppearance(named: .darkAqua)
      }
    }
  }
  private let defaults: UserDefaults?
  @Published var agentOptions: AgentOptions {
    didSet {
      agentOptions.save(to: defaults)
      connection.agentOptions = agentOptions
    }
  }
  @Published var settingsPage: SettingsPage = .tools
  var openSettings: () -> Void = {}
  var closeSettings: () -> Void = {}
  static let defaultTransparency = 0.70
  @Published var transparency: Double {
    didSet { defaults?.set(transparency, forKey: "panelTransparency") }
  }
  @Published var pinned: Bool {
    didSet {
      defaults?.set(pinned, forKey: "panelPinned")
      setPinned(pinned)
    }
  }
  var setPinned: (Bool) -> Void = { _ in }
  var resetWindow: () -> Void = {}
  @Published var sharedChrome: Bool {
    didSet {
      defaults?.set(sharedChrome, forKey: "sharedChrome")
      connection.sharedChrome = sharedChrome
    }
  }
  @Published var theme: Theme {
    didSet {
      defaults?.set(theme.rawValue, forKey: "theme")
      setAppearance(theme.appearance)
    }
  }
  var setAppearance: (NSAppearance?) -> Void = { _ in }
  enum Link { case connecting, online, offline }
  @Published var link: Link = .connecting
  @Published var configuring = false
  @Published var keyError = ""
  @Published private(set) var routes: ModelRoutes
  var modelChoice: ModelChoice { routes.main }
  @Published var savedProviders = Set<ModelProvider>()
  @Published var installingExtension = false
  @Published var extensionReady = Connection.extensionPrepared
  @Published var dialogue = Dialogue()
  @Published var listening = false
  @Published var micStarting = false
  @Published var inputMode: VoiceInput.Mode?
  @Published var draft = ""
  @Published var input = ""
  @Published var reading = false
  @Published var speaking = false
  @Published var expanded = false
  @Published var notice: String?
  let meter = VoiceMeter()
  var resize: (Bool) -> Void = { _ in }

  private let connection = Connection()
  private let voice = Dictation()
  private let speaker = AVSpeechSynthesizer()
  private var narration = ReplyNarration()
  private var noticeTimeout: Task<Void, Never>?

  var connected: Bool { link == .online }
  var canInterrupt: Bool { connected && (dialogue.paused || dialogue.busy || speaking) }
  var caption: String { draft }
  var status: String {
    if configuring { return "设置密钥" }
    if link == .connecting { return "连接中" }
    if !connected { return "已断开" }
    if dialogue.approval != nil { return "待确认" }
    if let operation = dialogue.operation { return operation }
    if let pending = dialogue.pendingStatus { return pending }
    if dialogue.paused { return "已暂停" }
    if dialogue.active != nil { return dialogue.answering ? "正在回答" : "思考中" }
    if speaking { return "朗读中" }
    if micStarting { return "开启麦克风…" }
    if listening { return "聆听中" }
    return agentOptions.chatOnly ? "仅对话" : "就绪"
  }

  init(defaults: UserDefaults?) {
    self.defaults = defaults
    routes = Connection.local ? .load(defaults) : ModelRoutes()
    agentOptions = AgentOptions.load(from: defaults)
    let savedTransparency = defaults?.object(forKey: "panelTransparency") as? Double
    transparency = min(1, max(0, savedTransparency ?? Self.defaultTransparency))
    pinned = defaults?.object(forKey: "panelPinned") as? Bool ?? true
    sharedChrome = defaults?.object(forKey: "sharedChrome") as? Bool ?? Connection.extensionPrepared
    let saved = defaults?.string(forKey: "theme") ?? ""
    theme = Theme(rawValue: saved) ?? ["浅色": Theme.light, "深色": .dark][saved] ?? .system
    super.init()
    connection.agentOptions = agentOptions
    connection.sharedChrome = sharedChrome
    speaker.delegate = self
    voice.level = { [weak self] in self?.meter.push($0) }
    voice.status = { [weak self] value in
      guard let self else { return }
      self.listening = self.voice.active
      self.micStarting = self.voice.starting
      self.inputMode = self.voice.inputMode
      if !value.isEmpty { self.inform(value) }
    }
    voice.draft = { [weak self] in self?.draft = $0 }
    voice.final = { [weak self] value in self?.request("say", value) }
    connection.receive = { [weak self] in self?.receive($0) }
    connection.disconnected = { [weak self] in self?.offline() }
  }

  func connect() {
    guard Connection.local else { startAgent([:]); return }
    savedProviders = Set(ModelProvider.allCases.filter { AgentKey.exists($0) })
    guard let keys = credentials(for: routes) else {
      let reason = keyError
      beginSetup()
      if !savedProviders.isEmpty { keyError = reason }
      return
    }
    startAgent(keys)
  }

  private func credentials(for proposed: ModelRoutes) -> [ModelProvider: String]? {
    var keys: [ModelProvider: String] = [:]
    for provider in proposed.providers {
      do {
        guard let key = try AgentKey.load(provider) else {
          savedProviders.remove(provider)
          keyError = "请先配置 \(provider.name) API Key"
          return nil
        }
        savedProviders.insert(provider)
        keys[provider] = key
      } catch {
        keyError = "无法读取 \(provider.name) 密钥，请检查登录钥匙串权限。"
        return nil
      }
    }
    return keys
  }

  private func startAgent(_ keys: [ModelProvider: String]) {
    configuring = false
    link = .connecting
    notice = nil
    connection.open(keys: keys, routes: routes)
  }

  func beginSetup() {
    voice.stop()
    stopSpeaking()
    keyError = ""
    configuring = true
    if link == .connecting { link = .offline }
  }

  func choice(for provider: ModelProvider) -> ModelChoice {
    ModelChoice.load(defaults, for: provider)
  }

  @discardableResult func applyRoutes(_ proposed: ModelRoutes) -> Bool {
    guard Connection.local, !dialogue.busy, link != .connecting,
      proposed.vision?.model.vision != false, let keys = credentials(for: proposed)
    else { return false }
    resetConversation()
    routes = proposed
    routes.save(defaults)
    keyError = ""
    startAgent(keys)
    return true
  }

  func saveCredential(for choice: ModelChoice, text: String, setup: Bool) -> Bool {
    guard Connection.local, !dialogue.busy, link != .connecting else { return false }
    let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !key.isEmpty {
      guard key.utf8.count <= 512, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
        keyError = "请输入完整的 \(choice.provider.name) API Key"
        return false
      }
      do {
        try AgentKey.store(key, for: choice.provider)
        savedProviders.insert(choice.provider)
      } catch {
        keyError = "未能保存密钥，请检查登录钥匙串权限。"
        return false
      }
    }
    keyError = ""
    if setup { return applyRoutes(ModelRoutes(main: choice)) }
    if routes.providers.contains(choice.provider) { return applyRoutes(routes) }
    return true
  }

  private func resetConversation() {
    shutdown()
    dialogue = Dialogue()
    input = ""
    draft = ""
    link = .offline
  }

  func removeKey(_ provider: ModelProvider) {
    guard Connection.local, !dialogue.busy, link != .connecting else { return }
    do {
      try AgentKey.remove(provider)
      savedProviders.remove(provider)
      keyError = ""
      guard routes.providers.contains(provider) else { return }
      routes = ModelRoutes(main: modelChoice)
      routes.save(defaults)
      closeSettings()
      resetConversation()
      beginSetup()
    } catch {
      keyError = "未能移除密钥，请检查登录钥匙串权限。"
    }
  }

  func prepareExtension() {
    guard !installingExtension else { return }
    installingExtension = true
    Task {
      defer { installingExtension = false }
      do {
        try await connection.prepareExtension()
        extensionReady = Connection.extensionPrepared
        NSWorkspace.shared.activateFileViewerSelecting([Connection.extensionDirectory])
      } catch { inform("未能准备 Chrome 扩展，请先把应用移入「应用程序」") }
    }
  }

  private func offline() {
    link = .offline
    dialogue.disconnect()
    shutdown()
    notice = nil
  }

  func shutdown() {
    voice.stop()
    stopSpeaking()
    connection.close()
    noticeTimeout?.cancel()
  }

  func inform(_ message: String) {
    noticeTimeout?.cancel()
    notice = message
    noticeTimeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      if !Task.isCancelled { self?.notice = nil }
    }
  }

  func request(
    _ op: String, _ value: String = ""
  ) {
    guard connected else { return }
    var request = dialogue.request(op, text: value)
    request["reading"] = speaker.isSpeaking
    connection.send(request)
  }

  func receive(_ msg: Packet) {
    if msg["ready"] as? Bool == true {
      if let provider = msg["provider"] as? String, let model = msg["model"] as? String,
        let choice = ModelChoice.lookup(provider: provider, model: model) {
        if !Connection.local { routes = ModelRoutes(main: choice) }
      }
      dialogue = Dialogue()
      link = .online
      return
    }
    guard let seq = msg["seq"] as? Int, seq >= dialogue.floor else { return }
    if let info = msg["notice"] as? String { inform(info) }
    let firstText = dialogue.active == seq && !dialogue.answering && msg["delta"] != nil
    let previous = dialogue.active
    dialogue.receive(msg)
    if dialogue.approval != nil { closeSettings() }
    if let kind = msg["kind"] as? String {
      switch kind {
      case "hold": speaker.pauseSpeaking(at: .immediate)
      case "play": speaker.continueSpeaking()
      case "message", "silent": break
      default: stopSpeaking()
      }
    }
    // Keep audio playing while B considers an interjection. A new answer
    // replaces it only when text really arrives.
    if firstText || msg["tool"] != nil { stopSpeaking() }
    if previous == seq, reading,
      let sentence = narration.append(
        msg["delta"] as? String ?? "", done: msg["done"] as? Bool == true)
    {
      let utterance = AVSpeechUtterance(string: sentence)
      utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
      speaker.speak(utterance)
      speaking = true
    }
  }

  nonisolated func speechSynthesizer(
    _ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance
  ) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.speaking = self.speaker.isSpeaking
    }
  }

  private func stopSpeaking() {
    narration = ReplyNarration()
    speaker.stopSpeaking(at: .immediate)
    speaking = false
  }

  func toggleRead() {
    reading.toggle()
    if !reading { stopSpeaking() }
  }

  func toggleMic() {
    guard connected else { return }
    if voice.active {
      voice.stop()
      return
    }
    notice = nil
    Task { [weak self] in
      guard let self, self.connected else { return }
      await self.voice.start()
    }
  }

  func togglePause() {
    if dialogue.paused || speaker.isPaused {
      request("resume")
    } else {
      voice.discard()
      if !dialogue.busy && speaker.isSpeaking {
        speaker.pauseSpeaking(at: .immediate)
      } else {
        stopSpeaking()
      }
      request("pause")
    }
  }

  func cancel() {
    voice.discard()
    stopSpeaking()
    request("cancel")
  }

  func decide(_ id: Int, allow: Bool) {
    guard dialogue.approval?.id == id else { return }
    dialogue.dismissApproval()
    connection.decide(id, allow: allow)
  }

  var typedText: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }
  func submit() {
    if link == .offline {
      connect()
      return
    }
    guard connected, !typedText.isEmpty else { return }
    request("say", typedText)
    input = ""
  }

  func toggleSize() {
    expanded.toggle()
    resize(expanded)
  }
}

final class VoicePanel: NSPanel {
  var openSettings: () -> Void = {}
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  // This accessory app has no main menu to forward editing shortcuts.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if flags == .command, event.charactersIgnoringModifiers == "," {
      openSettings()
      return true
    }
    if let editor = firstResponder as? NSTextView, flags == .command {
      switch event.charactersIgnoringModifiers {
      case "a": editor.selectAll(nil)
      case "c": editor.copy(nil)
      case "v" where editor.isEditable: editor.pasteAsPlainText(nil)
      case "x" where editor.isEditable: editor.cut(nil)
      default: return super.performKeyEquivalent(with: event)
      }
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
}

@main @MainActor final class VoiceApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
  private let defaults: UserDefaults? =
    CommandLine.arguments.contains("--check-panel") ? nil : .standard
  private lazy var session = VoiceSession(defaults: defaults)
  private lazy var layout = PanelLayout.load(from: defaults)
  private var applyingFrame = false
  private var panel: VoicePanel!
  private var settingsPanel: SettingsPanel?
  static func main() {
    signal(SIGPIPE, SIG_IGN)
    let app = NSApplication.shared
    let delegate = VoiceApp()
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }

  private var screens: [NSRect] {
    if defaults == nil { return [NSRect(x: 0, y: 0, width: 1440, height: 900)] }
    let main = NSScreen.main
    return ([main].compactMap { $0 } + NSScreen.screens.filter { $0 != main }).map(\.visibleFrame)
  }

  private func applyLayout(animate: Bool = false) {
    applyingFrame = true
    defer { applyingFrame = false }
    let frame = layout.frame(in: screens)
    if layout.topLeft == nil { layout.moved(to: frame) }
    session.expanded = layout.expanded
    panel.minSize = NSSize(
      width: min(frame.width, PanelLayout.minimum.width),
      height: min(frame.height, PanelLayout.minimum.height))
    if panel.frame != frame {
      panel.setFrame(
        frame, display: true,
        animate: animate && panel.isVisible
          && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }
  }

  private func setPinned(_ pinned: Bool) {
    panel.level = pinned ? .floating : .normal
    settingsPanel?.level = panel.level
    panel.collectionBehavior =
      pinned ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.fullScreenAuxiliary]
  }

  private func showSettings() {
    guard session.dialogue.approval == nil, !session.configuring else {
      panel.makeKeyAndOrderFront(nil)
      return
    }
    if settingsPanel == nil { settingsPanel = SettingsPanel(session: session) }
    guard let settingsPanel else { return }
    settingsPanel.appearance = session.theme.appearance
    settingsPanel.level = panel.level
    if !settingsPanel.isVisible, let screen = panel.screen ?? NSScreen.main {
      let area = screen.visibleFrame
      let width = min(settingsPanel.frame.width, area.width)
      let height = min(settingsPanel.frame.height, area.height)
      settingsPanel.setFrame(
        NSRect(x: area.midX - width / 2, y: area.midY - height / 2,
               width: width, height: height), display: false)
    }
    settingsPanel.makeKeyAndOrderFront(nil)
  }

  func windowDidMove(_ notification: Notification) {
    guard !applyingFrame, !panel.inLiveResize, panel.isVisible else { return }
    layout.moved(to: panel.frame)
    layout.save(to: defaults)
  }

  func windowDidEndLiveResize(_ notification: Notification) {
    // AppKit also sends this callback inside animated setFrame. Persisting
    // that temporary frame would lose the user's position near the Dock.
    guard !applyingFrame else { return }
    layout.resized(to: panel.frame)
    applyLayout()
    layout.save(to: defaults)
  }

  func applicationDidChangeScreenParameters(_ notification: Notification) {
    if panel != nil { applyLayout() }
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    applyLayout()
    panel.makeKeyAndOrderFront(nil)
    return true
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let rect = NSRect(origin: .zero, size: PanelLayout.compact)
    panel = VoicePanel(
      contentRect: rect, styleMask: [.borderless, .nonactivatingPanel, .resizable],
      backing: .buffered,
      defer: false)
    panel.title = "AntAct Voice"
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hidesOnDeactivate = false
    // Drag only the header. Selecting text or scrolling a table must not move the panel.
    panel.isMovableByWindowBackground = false
    panel.hasShadow = true
    panel.isReleasedWhenClosed = false
    setPinned(session.pinned)
    session.setPinned = { [weak self] in self?.setPinned($0) }
    let glass = NSGlassEffectView(frame: rect)
    glass.style = .regular
    glass.cornerRadius = PanelLayout.cornerRadius
    let host = NSHostingView(rootView: VoiceView(session: session))
    host.sizingOptions = []
    host.frame = rect
    host.autoresizingMask = [.width, .height]
    glass.contentView = host
    panel.contentView = glass
    // The glass radius shapes the material, but the key window's shadow
    // also sees the backing layer. Clip that layer to the SwiftUI outline.
    glass.wantsLayer = true
    glass.layer?.cornerCurve = .continuous
    glass.layer?.cornerRadius = PanelLayout.cornerRadius
    glass.layer?.masksToBounds = true
    session.resize = { [weak self] expanded in
      guard let self else { return }
      layout.expanded = expanded
      applyLayout(animate: true)
      layout.save(to: defaults)
    }
    session.resetWindow = { [weak self] in
      guard let self else { return }
      layout = PanelLayout()
      applyLayout(animate: true)
      layout.save(to: defaults)
    }
    panel.appearance = session.theme.appearance
    session.setAppearance = { [weak self] in
      self?.panel.appearance = $0
      self?.settingsPanel?.appearance = $0
    }
    session.openSettings = { [weak self] in self?.showSettings() }
    session.closeSettings = { [weak self] in
      guard let self, settingsPanel?.isVisible == true else { return }
      settingsPanel?.close()
      panel.makeKeyAndOrderFront(nil)
    }
    panel.openSettings = session.openSettings
    applyLayout()
    panel.delegate = self
    if CommandLine.arguments.contains("--check-panel") {
      Task { @MainActor in
        await checkPanel(self.panel, host: host, session: self.session)
        NSApp.terminate(nil)
      }
      return
    }
    panel.orderFrontRegardless()
    session.connect()
  }
  func applicationWillTerminate(_ notification: Notification) { session.shutdown() }
}
