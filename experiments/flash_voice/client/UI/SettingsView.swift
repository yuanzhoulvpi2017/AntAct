import AppKit
import SwiftUI

enum SettingsPage: String, CaseIterable, Identifiable {
  case tools = "工具"
  case agents = "子 Agent"
  case browser = "浏览器"
  case permissions = "权限"
  case appearance = "窗口与语音"
  case model = "模型与密钥"

  var id: Self { self }
  var symbol: String {
    switch self {
    case .tools: return "wrench.and.screwdriver"
    case .agents: return "person.2"
    case .browser: return "globe"
    case .permissions: return "hand.raised"
    case .appearance: return "macwindow"
    case .model: return "key"
    }
  }
}

extension AgentTool {
  fileprivate var label: String {
    switch self {
    case .calculate: "计算器"
    case .time: "世界时钟"
    case .open: "打开网页"
    case .read: "读取当前页"
    case .click: "点击控件"
    case .fill: "填写输入框"
    case .press: "网页按键"
    case .scroll: "滚动页面"
    case .history: "前进与后退"
    case .tabs: "管理标签页"
    case .computer: "Mac 桌面助手"
    }
  }
}

private struct PermissionButtonStyle: ButtonStyle {
  let ink: Ink
  var primary = false

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .fontWeight(.medium)
      .foregroundStyle(primary ? Color.white : ink.accent)
      .padding(.horizontal, 10).frame(height: 27)
      .background(primary ? ink.focus : ink.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
      .opacity(configuration.isPressed ? 0.65 : 1)
      .contentShape(Rectangle())
  }
}

final class SettingsPanel: NSPanel {
  static let initialSize = NSSize(width: 706, height: 524)
  override var canBecomeKey: Bool { true }

  init(
    session: VoiceSession,
    permissionStatus: @escaping (SystemPermission) -> SystemPermission.Status = { $0.status }
  ) {
    let frame = NSRect(origin: .zero, size: Self.initialSize)
    super.init(
      contentRect: frame,
      styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
      backing: .buffered, defer: false)
    title = "AntAct 设置"
    titlebarAppearsTransparent = true
    titleVisibility = .hidden
    minSize = NSSize(width: 646, height: 428)
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    isOpaque = false
    backgroundColor = .clear
    let glass = NSGlassEffectView(frame: frame)
    glass.style = .regular
    glass.cornerRadius = 22
    let host = NSHostingView(rootView: SettingsView(session: session, permissionStatus: permissionStatus))
    host.sizingOptions = []
    host.frame = frame
    host.autoresizingMask = [.height, .width]
    glass.contentView = host
    contentView = glass
  }

  override func cancelOperation(_ sender: Any?) { close() }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    // An accessory app has no Edit menu. Forward paste to the secure field.
    if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command {
      if event.charactersIgnoringModifiers == "w" { close(); return true }
      if let editor = firstResponder as? NSTextView, editor.isEditable {
        switch event.charactersIgnoringModifiers {
        case "a": editor.selectAll(nil); return true
        case "v": editor.pasteAsPlainText(nil); return true
        default: break
        }
      }
    }
    return super.performKeyEquivalent(with: event)
  }
}

struct SettingsView: View {
  @ObservedObject var session: VoiceSession
  let permissionStatus: (SystemPermission) -> SystemPermission.Status
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast
  @State private var permissions: [SystemPermission: SystemPermission.Status] = [:]
  @State private var requested = Set<SystemPermission>()
  @State private var requesting: SystemPermission?
  @State private var settingsError = ""

  private var page: SettingsPage { session.settingsPage }
  private var options: AgentOptions { session.agentOptions }
  private var busy: Bool { session.dialogue.busy }
  private var solid: Bool { reduceTransparency || contrast == .increased }
  private var ink: Ink {
    Ink(dark: scheme == .dark, transparency: solid ? 0 : session.transparency)
  }
  private var muted: Color { ink.detail.opacity(0.92) }
  private var agentPage: Bool { page == .tools || page == .agents }

  var body: some View {
    HStack(spacing: 0) {
      sidebar
      Divider()
      VStack(alignment: .leading, spacing: 0) {
        HStack {
          Text(page.rawValue).font(.system(size: 21, weight: .semibold)).foregroundStyle(ink.title)
          Spacer()
          if agentPage {
            Toggle("仅对话", isOn: $session.agentOptions.chatOnly)
              .toggleStyle(.switch).disabled(busy)
              .help("临时停用工具和子 Agent，保留各项选择")
          } else if page == .permissions {
            Button(action: refreshPermissions) {
              Label("重新检查", systemImage: "arrow.clockwise")
            }.buttonStyle(PermissionButtonStyle(ink: ink))
          }
        }.frame(height: 30).padding(.horizontal, 24).padding(.top, 34)
        if agentPage {
          Text(
            busy
              ? "本轮正在进行，暂停或结束后可调整。"
              : options.chatOnly ? "工具与子 Agent 已暂停。关闭「仅对话」即可恢复原有选择。" : "自动保存，下条消息生效。暂停、继续和取消始终可用。"
          )
          .font(.callout).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
          .padding(.top, 4).padding(.horizontal, 24)
        }
        ScrollView {
          VStack(alignment: .leading, spacing: 18) {
            switch page {
            case .tools: tools
            case .agents: agents
            case .browser: browser
            case .permissions: permissionPage
            case .appearance: appearance
            case .model: model
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 22)
        }
      }
      .background(ink.wash.opacity(solid ? 1 : 0.88))
    }
    .foregroundStyle(ink.primary).font(.system(size: 13))
    .tint(ink.accent)
    .background(ink.wash.opacity(solid ? 1 : 0.36))
    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    .ignoresSafeArea()
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("AntAct 设置").font(.system(size: 15, weight: .semibold))
        .foregroundStyle(ink.title).padding(.leading, 10).padding(.bottom, 15)
      ForEach(SettingsPage.allCases) { item in
        if item == .permissions { Divider().padding(.vertical, 8).padding(.horizontal, 8) }
        Button {
          session.settingsPage = item
        } label: {
          HStack(spacing: 9) {
            Image(systemName: item.symbol).frame(width: 19)
            Text(item.rawValue).fontWeight(page == item ? .semibold : .regular)
            Spacer()
          }
          .foregroundStyle(page == item ? ink.accent : ink.primary)
          .frame(height: 33).padding(.horizontal, 10)
          .background(
            ink.accent.opacity(page == item ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 8)
          )
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(page == item ? .isSelected : [])
      }
      Spacer(minLength: 20)
      HStack(spacing: 7) {
        Circle().fill(session.connected ? ink.accent : muted).frame(width: 6, height: 6)
        Text(session.modelChoice.model.name).font(.system(size: 12, weight: .medium))
          .lineLimit(1).help(session.modelChoice.model.name)
      }.foregroundStyle(muted).padding(.horizontal, 10)
    }
    .padding(.top, 44).padding(.bottom, 20).padding(.horizontal, 12).frame(width: 169)
  }

  private func group<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 0, content: content)
      .padding(.horizontal, 14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(ink.field.opacity(ink.dark ? 0.64 : 0.85), in: RoundedRectangle(cornerRadius: 12))
      .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(ink.faint, lineWidth: 0.75))
  }

  private func row<Content: View>(
    _ title: String, icon: String? = nil, detail: String = "",
    @ViewBuilder control: () -> Content
  ) -> some View {
    HStack(spacing: 11) {
      if let icon {
        Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(ink.signal)
          .frame(width: 28, height: 28).background(
            ink.signal.opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
      }
      VStack(alignment: .leading, spacing: 3) {
        Text(title).fontWeight(.medium)
        if !detail.isEmpty {
          Text(detail).font(.caption).foregroundStyle(muted).fixedSize(
            horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 4)
      control()
    }.padding(.vertical, 11)
  }

  private func hint(_ text: String) -> some View {
    Text(text).font(.callout).foregroundStyle(muted)
      .fixedSize(horizontal: false, vertical: true).lineSpacing(3)
  }

  private func selected(_ tool: AgentTool) -> Binding<Bool> {
    Binding(
      get: { session.agentOptions.selection.contains(tool) },
      set: { value in
        if value {
          session.agentOptions.selection.insert(tool)
        } else {
          session.agentOptions.selection.remove(tool)
        }
      })
  }

  private func switchFor(_ label: String, value: Binding<Bool>) -> some View {
    Toggle(label, isOn: value).toggleStyle(.switch).labelsHidden().accessibilityLabel(label)
  }

  private var tools: some View {
    let count = options.selection.intersection(AgentTool.browser).count
    return VStack(alignment: .leading, spacing: 14) {
      group {
        row("计算器", icon: "plus.forwardslash.minus", detail: "四则运算、括号和取余") {
          switchFor("计算器", value: selected(.calculate))
        }
        Divider()
        row("世界时钟", icon: "clock", detail: "查询城市所在时区的日期和时间") {
          switchFor("世界时钟", value: selected(.time))
        }
      }
      group {
        row(
          "Chrome 浏览器", icon: "globe",
          detail: options.browserEnabled
            ? "已选 \(count) / \(AgentTool.browser.count) 项" : "已关闭，保留原有选择"
        ) {
          switchFor("Chrome 浏览器", value: $session.agentOptions.browserEnabled)
        }
        Divider()
        LazyVGrid(
          columns: [
            .init(.flexible(), alignment: .leading), .init(.flexible(), alignment: .leading),
          ],
          alignment: .leading, spacing: 13
        ) {
          ForEach(AgentTool.browser) { item in
            Toggle(item.label, isOn: selected(item)).toggleStyle(.checkbox).help(item.rawValue)
          }
        }.padding(.vertical, 16).disabled(!options.browserEnabled)
      }
      hint("网页操作可能返回当前页面内容。关闭「网页按键」也会禁止填写后自动回车。")
    }.disabled(busy || options.chatOnly)
  }

  private var agents: some View {
    VStack(alignment: .leading, spacing: 14) {
      group {
        row(AgentTool.computer.label, icon: "macwindow", detail: "由主助手分派单个窗口内的任务") {
          if session.routes.observer != nil {
            switchFor("Mac 桌面助手", value: selected(.computer))
          } else {
            Button("切换模型") { session.settingsPage = .model }
              .buttonStyle(PermissionButtonStyle(ink: ink))
          }
        }.disabled(busy || options.chatOnly)
        Divider()
        row("可用操作") { Text("截图、放大、点击、滚动、绘画、输入和回车").foregroundStyle(muted) }
        Divider()
        row("执行范围") { Text("每次任务限一个应用窗口").foregroundStyle(muted) }
        Divider()
        row("桌面权限", detail: "辅助功能和屏幕录制") {
          Button("管理权限") { session.settingsPage = .permissions }
            .buttonStyle(PermissionButtonStyle(ink: ink))
        }
      }
      hint(captureNotice)
      hint("普通点击和搜索直接执行。识别到发送消息、发邮件或修改文件时会请你确认。")
      hint("关闭后，主助手将无法派发桌面操作。Chrome 工具可在「工具」中单独设置。")
    }
  }

  private var captureNotice: String {
    guard let observer = session.routes.observer else {
      return "请在「模型与密钥」为看图助手指定支持图片输入的模型，桌面助手会恢复原设置。"
    }
    let route = Connection.local ? "自动发给" : "经 Ubuntu 自动发给"
    return "执行桌面任务时，目标窗口截图和局部放大图会\(route) \(observer.provider.name) 的 \(observer.model.name)。请避开敏感窗口。"
  }

  private func refreshPermissions() {
    permissions = Dictionary(uniqueKeysWithValues: SystemPermission.allCases.map {
      ($0, permissionStatus($0))
    })
  }

  private func permissionRow(_ item: SystemPermission, icon: String, detail: String) -> some View {
    let state = permissions[item]
    let granted = state == .granted
    // macOS can suppress a second prompt. Always offer the corresponding
    // Privacy & Security pane after a request, even when access was denied.
    let request = state == .requestable && !requested.contains(item)
    return row(item.rawValue, icon: icon, detail: detail) {
      Text(granted ? "已允许" : state == nil ? "检查中" : "未允许")
        .foregroundStyle(granted ? ink.accent : muted).font(.callout)
      Button {
        settingsError = ""
        if request {
          requesting = item
          requested.insert(item)
          Task {
            await item.request()
            requesting = nil
            refreshPermissions()
          }
        } else if !NSWorkspace.shared.open(item.settingsURL) {
          settingsError = "请在系统设置 → 隐私与安全性中手动打开「\(item.rawValue)」。"
        }
      } label: {
        Text(requesting == item ? "申请中…" : request ? "申请权限" : granted ? "管理" : "前往设置")
          .frame(width: 62)
      }
      .buttonStyle(PermissionButtonStyle(ink: ink, primary: !granted))
      .disabled(state == nil || requesting != nil)
      .accessibilityHint(item.rawValue)
    }
  }

  private var permissionPage: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Mac 桌面助手").fontWeight(.semibold)
      group {
        permissionRow(.accessibility, icon: "cursorarrow.click.2", detail: "移动鼠标、点击和键盘输入")
        Divider()
        permissionRow(.screen, icon: "viewfinder", detail: "查看并放大目标窗口，不录制声音")
      }
      hint(captureNotice)
      hint("如果系统没有弹出提示，点「前往设置」为 AntAct 开启权限。录屏未生效时请重启应用。")
      Text("语音输入").fontWeight(.semibold).padding(.top, 4)
      group {
        permissionRow(.microphone, icon: "mic", detail: "开启聆听时采集语音")
        Divider()
        permissionRow(.speech, icon: "waveform", detail: "在本机将语音转成文字")
      }
      if !settingsError.isEmpty { hint(settingsError) }
    }
    .onAppear(perform: refreshPermissions)
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
      if $0.object is SettingsPanel { refreshPermissions() }
    }
  }

  @ViewBuilder private var browser: some View {
    group {
      row("Chrome 窗口") {
        Picker("Chrome 窗口", selection: $session.sharedChrome) {
          Text("沿用登录").tag(true)
          Text("临时窗口").tag(false)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 194)
          .disabled(busy || session.installingExtension)
      }
      Divider()
      row("看图补点", detail: "由桌面子助手在当前网页查看、点击和滚动") {
        switchFor("看图补点", value: $session.agentOptions.visualClick)
          .disabled(busy || session.installingExtension)
      }
      if session.sharedChrome {
        Divider()
        row("浏览器扩展", detail: session.extensionReady ? "已准备扩展文件" : "尚未准备扩展文件") {
          if Connection.local {
            Button(session.extensionReady ? "更新并显示扩展" : "准备并显示扩展", action: session.prepareExtension)
              .disabled(session.installingExtension || busy)
          } else if session.extensionReady {
            Button("显示扩展文件夹") {
              NSWorkspace.shared.activateFileViewerSelecting([Connection.extensionDirectory])
            }
          }
        }
      }
    }
    if options.visualClick {
      hint("子助手操作网页时，会将操作前后可见区域的截图发给看图模型。请避开敏感页面。")
      if !options.canLocateWebTarget {
        hint("请启用「读取当前页」「点击控件」和「Mac 桌面助手」，并关闭「仅对话」。")
      }
    }
    if session.sharedChrome {
      hint(options.visualClick
        ? "需更新扩展并授予 Chrome 调试权限。请在 chrome://extensions 重新加载，再点 AntAct 图标连接。仅调试专用标签。"
        : "在 chrome://extensions 加载已解压的扩展程序，再点 AntAct 图标连接。关闭补点后，更新并重新加载扩展可移除调试权限。")
    } else {
      hint("首次使用浏览器工具时，新开独立的 Chrome 窗口。日常窗口的登录信息不会带入。")
    }
    if options.enabled.isDisjoint(with: AgentTool.browser) {
      hint("当前未启用浏览器工具，可在「工具」中调整。")
    }
  }

  private var microphoneHint: String {
    switch session.inputMode {
    case .processed: return "回声消除已开启，外放时也可以说话。"
    case .standard: return "普通收音，回声消除不可用。"
    case nil: return "开启聆听时自动尝试消除外放回声。"
    }
  }

  @ViewBuilder private var appearance: some View {
    group {
      row("外观") {
        Picker("外观", selection: $session.theme) {
          ForEach(VoiceSession.Theme.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.labelsHidden().pickerStyle(.segmented).frame(width: 268)
      }
      Divider()
      row("背景透明度") {
        Slider(value: $session.transparency, in: 0...1, step: 0.05).frame(width: 175)
          .disabled(solid).accessibilityLabel("背景透明度")
        Text(ink.transparency.formatted(.percent.precision(.fractionLength(0))))
          .monospacedDigit().frame(width: 42, alignment: .trailing)
      }
      if solid { hint("系统已开启降低透明度或增强对比度，窗口使用实色背景。").padding(.bottom, 10) }
      Divider()
      row("窗口置顶") { switchFor("窗口置顶", value: $session.pinned) }
      Divider()
      row("窗口位置") {
        Button("还原大小与位置") {
          session.closeSettings()
          session.resetWindow()
        }
      }
    }
    group {
      row("朗读回答", icon: "speaker.wave.2", detail: microphoneHint) {
        switchFor(
          "朗读回答",
          value: Binding(
            get: { session.reading },
            set: { if $0 != session.reading { session.toggleRead() } }))
      }
    }
  }

  @ViewBuilder private var model: some View {
    if Connection.local {
      ModelEditor(session: session, ink: ink, compact: false)
      hint("每家服务商的密钥独立保存在 Mac 钥匙串。更换正在使用的密钥或应用模型设置会开始新对话，旧对话不会转发。")
    } else {
      group {
        row(session.modelChoice.model.name, icon: "sparkles", detail: session.modelChoice.provider.host) {
          Text(session.connected ? "当前使用" : session.status).foregroundStyle(muted)
        }
      }
      hint("开发版通过 SSH 连接助手。服务商、模型和密钥由远端管理。")
    }
  }
}

/// A draft is local to this editor. Browsing providers never reads a key or restarts the agent.
struct ModelEditor: View {
  @ObservedObject var session: VoiceSession
  let ink: Ink
  let compact: Bool
  @State private var choice = ModelChoice.original
  @State private var routes = ModelRoutes()
  @State private var savedNotice = ""
  @State private var key = ""
  @State private var confirmRemoval = false
  @FocusState private var focused: Bool

  private var provider: ModelProvider { choice.provider }
  private var saved: Bool { session.savedProviders.contains(provider) }
  private var locked: Bool { session.dialogue.busy || session.link == .connecting }
  private var canApply: Bool {
    !locked && ((compact && saved) || !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }
  private var action: String {
    if !compact { return saved ? "更新密钥" : "保存密钥" }
    return key.isEmpty && saved ? "使用已存密钥" : "保存并开始"
  }
  private var capability: String {
    if !choice.model.vision { return "仅支持文本，桌面助手将停用" }
    if provider == .moonshot { return "支持桌面助手，Kimi 思考强度最低，无法关闭" }
    return "支持桌面助手，已关闭思考"
  }

  private func select(_ selected: ModelProvider) {
    guard selected != provider else { return }
    key = ""
    session.keyError = ""
    savedNotice = ""
    choice = session.choice(for: selected)
  }

  private var providers: some View {
    Picker("服务商", selection: Binding(get: { provider }, set: select)) {
      ForEach(ModelProvider.allCases) { item in Text(item.name).tag(item) }
    }.labelsHidden().pickerStyle(.segmented)
  }

  private func menu<Items: View>(_ title: String, @ViewBuilder items: () -> Items) -> some View {
    Menu(content: items) {
      Label(title, systemImage: "chevron.up.chevron.down")
    }.menuStyle(.borderlessButton).menuIndicator(.hidden).frame(minHeight: 28)
  }

  private var models: some View {
    menu(choice.model.name) {
      ForEach(provider.models) { item in
        Button(item.name) { choice = ModelChoice(provider: provider, model: item) }
      }
    }.accessibilityLabel("模型，\(choice.model.name)")
  }

  private func apply() {
    guard canApply else { return }
    if session.saveCredential(for: choice, text: key, setup: compact) {
      key = ""
      savedNotice = "\(provider.name) 密钥已保存"
    }
  }

  private var keyField: some View {
    SecureField(saved ? "已保存，输入新 Key 可替换" : "输入 \(provider.name) API Key", text: $key)
      .textFieldStyle(.plain).padding(.horizontal, 11).frame(height: 34)
      .background(ink.field, in: RoundedRectangle(cornerRadius: 8))
      .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? ink.focus : ink.border))
      .focused($focused).onSubmit(apply)
      .onChange(of: key) { if !key.isEmpty { session.keyError = ""; savedNotice = "" } }
  }

  private var submit: some View {
    Button(action, action: apply)
      .buttonStyle(PermissionButtonStyle(ink: ink, primary: true))
      .disabled(!canApply).opacity(canApply ? 1 : 0.55)
  }

  private var setup: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        Image(systemName: "key").foregroundStyle(ink.accent)
        menu(provider.name) {
          ForEach(ModelProvider.allCases) { item in
            Button(item.name + (session.savedProviders.contains(item) ? " · 已保存" : "")) {
              select(item)
            }
          }
        }.frame(width: 132).accessibilityLabel("服务商，\(provider.name)")
        models
      }
      Text("密钥保存在 Mac 钥匙串，按你的 API 账户计费。\n对话、工具结果\(choice.model.vision ? "和桌面任务截图" : "")将发给 \(provider.name)。")
        .foregroundStyle(ink.detail).fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 10) { keyField; submit }
      Text(session.keyError.isEmpty ? capability : session.keyError)
        .font(.callout).foregroundStyle(session.keyError.isEmpty ? ink.detail : Color.red)
    }.padding(.horizontal, 23).frame(maxHeight: .infinity)
  }

  private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 10, content: content)
      .padding(14).frame(maxWidth: .infinity, alignment: .leading)
      .background(ink.field.opacity(ink.dark ? 0.64 : 0.85), in: RoundedRectangle(cornerRadius: 12))
      .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(ink.faint, lineWidth: 0.75))
  }

  private func role(_ title: String, detail: String, selection: ModelChoice?, follow: String? = nil,
                    images: Bool = false, choose: @escaping (ModelChoice?) -> Void) -> some View {
    HStack(spacing: 8) {
      VStack(alignment: .leading, spacing: 3) {
        Text(title).fontWeight(.medium)
        Text(detail).font(.caption).foregroundStyle(ink.detail)
      }
      Spacer(minLength: 4)
      menu(selection?.model.name ?? follow ?? "请选择") {
        if let follow {
          Button(follow) { choose(nil) }
          Divider()
        }
        ForEach(ModelProvider.allCases.filter { session.savedProviders.contains($0) }) { item in
          Section(item.name) {
            ForEach(item.models.filter { !images || $0.vision }) { spec in
              Button {
                choose(ModelChoice(provider: item, model: spec))
              } label: {
                if selection?.model == spec {
                  Label(spec.name, systemImage: "checkmark")
                } else {
                  Text(spec.name + (spec.vision ? "" : " · 仅文本"))
                }
              }
            }
          }
        }
      }.accessibilityLabel("\(title)，\(selection?.model.name ?? follow ?? "")")
    }
  }

  private var routeHint: String {
    guard let observer = routes.observer else {
      return "子 Agent 仅支持文本，请另选看图模型以启用桌面操作。"
    }
    if observer == routes.desktop {
      return "\(observer.model.name) 直接看图并操作。截图仅发送给 \(observer.provider.name)。"
    }
    return "仅 \(observer.model.name) 接收截图，\(routes.desktop.model.name) 根据文字和坐标操作。每步多一次模型请求。"
  }

  private var editor: some View {
    VStack(alignment: .leading, spacing: 14) {
      card {
        role("主 Agent", detail: "对话、分派任务和浏览器操作", selection: routes.main) {
          if let value = $0 { routes.main = value }
        }
        Divider()
        role("子 Agent", detail: "决定鼠标和键盘操作", selection: routes.child, follow: "跟随主 Agent") {
          routes.child = $0
        }
        Divider()
        role("看图模型", detail: "识别截图、定位目标和画布", selection: routes.vision,
             follow: "跟随子 Agent", images: true) { routes.vision = $0 }
        HStack {
          Text(locked ? "连接或任务结束后可更改模型。" : routeHint)
            .font(.callout).foregroundStyle(ink.detail).fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 4)
          Button(routes == session.routes ? "使用中" : "应用模型") {
            session.applyRoutes(routes)
          }
          .buttonStyle(PermissionButtonStyle(ink: ink, primary: true))
          .disabled(locked || routes == session.routes)
          .opacity(locked || routes == session.routes ? 0.55 : 1)
        }
        if routes.providers.contains(.moonshot) {
          Text("Kimi 使用最低思考强度，无法关闭。").font(.caption).foregroundStyle(ink.detail)
        }
      }
      card {
        providers
        VStack(alignment: .leading, spacing: 7) {
          HStack {
            Text("API Key").fontWeight(.medium)
            Text(provider.host).font(.callout).foregroundStyle(ink.detail)
            Spacer()
            if saved {
              Button("移除密钥", role: .destructive) { confirmRemoval = true }
                .buttonStyle(.plain).foregroundStyle(ink.accent).disabled(locked)
                .confirmationDialog("移除 \(provider.name) 的密钥？", isPresented: $confirmRemoval,
                                    titleVisibility: .visible) {
                  Button("移除密钥", role: .destructive) {
                    key = ""
                    savedNotice = ""
                    session.removeKey(provider)
                    routes = session.routes
                  }
                  Button("取消", role: .cancel) {}
                } message: {
                  Text(session.routes.providers.contains(provider) ? "当前对话将结束，需重新选择模型。" : "不影响正在使用的模型。")
                }
            }
          }
          HStack(spacing: 10) { keyField; submit }
        }
        Text(savedNotice.isEmpty ? "保存密钥后，即可在上方选择该服务商的模型。" : savedNotice)
          .font(.caption).foregroundStyle(ink.detail)
      }
      if !session.keyError.isEmpty { Text(session.keyError).font(.callout).foregroundStyle(.red) }
    }
  }

  var body: some View {
    Group {
      if compact { setup } else { editor }
    }
    .font(.system(size: 13))
    .onAppear {
      choice = session.modelChoice
      routes = session.routes
      savedNotice = ""
      focused = compact
    }
    .onDisappear { key = "" }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
      guard !compact, note.object is SettingsPanel else { return }
      key = ""
      choice = session.modelChoice
      routes = session.routes
      savedNotice = ""
      session.keyError = ""
    }
  }
}
