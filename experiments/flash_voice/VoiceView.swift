import AppKit
import SwiftUI

// Keep microphone updates out of the conversation's render loop.
@MainActor final class VoiceMeter: ObservableObject {
  @Published private(set) var levels = Array(repeating: 0.0, count: 9)
  func push(_ rms: Double) {
    levels = Array(levels.dropFirst()) + [min(1, sqrt(max(0, rms - 0.002) * 12))]
  }
}

// VS Code Modern's neutral surfaces. Blue stays on small interactive details.
struct Ink {
  let dark: Bool
  let transparency: Double
  private func tone(_ light: UInt32, _ deep: UInt32) -> Color {
    let rgb = dark ? deep : light
    return Color(
      .sRGB, red: Double((rgb >> 16) & 255) / 255,
      green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
  }
  var primary: Color { tone(0x27282A, 0xE8E9EB) }
  var title: Color { tone(0x17181A, 0xF6F7F8) }
  var detail: Color { tone(0x484B50, 0xC2C6CC) }
  var accent: Color { tone(0x005FB8, 0x79B8EC) }
  var signal: Color { tone(0x497398, 0x89ABC7) }
  var faint: Color { primary.opacity(0.13) }
  var wash: Color { tone(0xF8F8F8, 0x1F1F1F) }
  var bubble: Color { tone(0xE9EDF1, 0x383F47).opacity(1 - 0.29 * transparency) }
  var field: Color { tone(0xFFFFFF, 0x313131) }
  var border: Color { tone(0xCECECE, 0x454545) }
  var focus: Color { tone(0x005FB8, 0x0078D4) }
  var listening: Color { tone(0xE5EBF1, 0x233E53) }
}

private struct Signal: View {
  let size: CGFloat
  var body: some View {
    let heights: [CGFloat] = [0.31, 0.63, 1.0, 0.53, 0.76]
    HStack(spacing: size * 0.075) {
      ForEach(heights.indices, id: \.self) { i in
        Capsule().frame(width: size * 0.14, height: size * heights[i])
      }
    }.frame(width: size, height: size)
  }
}

private struct ToolStyle: ButtonStyle {
  @State private var hover = false
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .frame(minWidth: 28, minHeight: 28)
      .background(
        .primary.opacity(configuration.isPressed ? 0.13 : hover ? 0.07 : 0),
        in: RoundedRectangle(cornerRadius: 9)
      )
      .contentShape(Rectangle())
      .onHover { hover = $0 }
  }
}

struct VoiceView: View {
  @ObservedObject var session: VoiceSession
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast
  @FocusState private var inputFocused: Bool
  @State private var preferences = false
  @State private var confirmRemoval = false
  private var solid: Bool { reduceTransparency || contrast == .increased }
  private var ink: Ink {
    Ink(dark: scheme == .dark, transparency: solid ? 0 : session.transparency)
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Rectangle().fill(ink.faint).frame(height: 0.5).padding(.horizontal, 19)
      if session.configuring {
        KeySetup(session: session, ink: ink)
      } else {
        if session.dialogue.turns.isEmpty {
          Welcome(
            ink: ink, listening: session.listening, meter: session.meter,
            offline: session.link == .offline)
        } else {
          ConversationView(dialogue: session.dialogue, ink: ink)
        }
        if let approval = session.dialogue.approval {
          HStack(spacing: 10) {
            Text(verbatim: approval.prompt).lineLimit(2).font(.system(size: 13, weight: .medium))
              .frame(maxWidth: .infinity, alignment: .leading).help(approval.prompt)
            Button("拒绝") { session.decide(approval.id, allow: false) }
            Button("确认执行") { session.decide(approval.id, allow: true) }.buttonStyle(
              .borderedProminent)
          }
          .padding(.horizontal, 18).padding(.bottom, 8)
        } else if session.link == .offline && !session.dialogue.turns.isEmpty {
          info("连接中断，重连会开始新对话", symbol: "wifi.slash")
        } else if let error = session.dialogue.lastError {
          info(error, symbol: "exclamationmark.circle")
        } else if let notice = session.notice {
          info(notice, symbol: "info.circle")
        }
        composer.padding(.horizontal, 13).padding(.bottom, 10)
      }
    }
    .font(.system(size: 14))
    .foregroundStyle(ink.primary)
    .tint(ink.accent)
    .background {
      // The NSGlassEffectView behind this layer samples the desktop. Only
      // vary the neutral backing, never fade the actual text and controls.
      let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
      shape.fill(ink.wash.opacity(1 - ink.transparency))
        .overlay {
          shape.strokeBorder(
            LinearGradient(
              colors: [
                .white.opacity(ink.dark ? 0.32 : 0.78), .white.opacity(0.08),
                .white.opacity(ink.dark ? 0.13 : 0.46),
              ], startPoint: .topLeading, endPoint: .bottomTrailing),
            lineWidth: 0.75)
        }
    }
    .onChange(of: session.link) { if session.link != .online { preferences = false } }
  }

  private func tool(
    _ name: String, _ title: String, highlighted: Bool = false, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: name).font(.system(size: 14, weight: .medium))
        .foregroundStyle(highlighted ? ink.accent : ink.detail)
        .frame(width: 28, height: 28)
    }.buttonStyle(ToolStyle()).help(title).accessibilityLabel(title)
  }

  private var header: some View {
    HStack(spacing: 3) {
      HStack(spacing: 9) {
        Signal(size: 18)
          .foregroundStyle(ink.title)
          .frame(width: 23, height: 25)
          .accessibilityHidden(true)
        Text("AntAct").font(.system(size: 15, weight: .semibold)).foregroundStyle(ink.title)
        HStack(spacing: 6) {
          Circle().fill(session.connected && !session.dialogue.paused ? ink.focus : ink.detail)
            .frame(width: 6, height: 6)
          Text(session.status).font(.system(size: 12, weight: .medium)).foregroundStyle(ink.detail)
            .lineLimit(1).help(session.status)
        }.padding(.leading, 4)
        Spacer(minLength: 2)
      }
      .frame(maxHeight: .infinity)
      .contentShape(Rectangle())
      .gesture(WindowDragGesture())
      if !session.configuring {
        if session.canInterrupt {
          let resume = session.dialogue.paused
          Button(action: session.togglePause) {
            Label(resume ? "继续" : "暂停", systemImage: resume ? "play.fill" : "pause.fill")
              .font(.system(size: 12, weight: .semibold)).foregroundStyle(ink.accent)
              .padding(.horizontal, 9).frame(height: 26)
              .background(ink.listening, in: RoundedRectangle(cornerRadius: 6))
          }.buttonStyle(ToolStyle()).help(resume ? "继续回答" : "暂停回答")
          tool("stop.fill", "取消本轮", action: session.cancel)
          divider
        }
        tool(
          session.reading ? "speaker.wave.2" : "speaker.slash", session.reading ? "关闭朗读" : "开启朗读",
          highlighted: session.reading, action: session.toggleRead)
        tool(
          session.pinned ? "pin.fill" : "pin", session.pinned ? "取消置顶" : "窗口置顶",
          highlighted: session.pinned
        ) { session.pinned.toggle() }
        tool("slider.horizontal.3", "设置", highlighted: preferences) {
          preferences.toggle()
        }
        .popover(isPresented: $preferences, arrowEdge: .bottom) { settings }
        tool(
          session.expanded
            ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
          session.expanded ? "收起对话" : "展开对话", action: session.toggleSize)
        divider
      }
      tool("xmark", "结束对话并退出") { NSApp.terminate(nil) }
    }.padding(.leading, 18).padding(.trailing, 13).frame(height: 44)
  }

  private var settings: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("窗口").font(.headline)
        Spacer()
        Button("还原大小与位置") {
          preferences = false
          session.resetWindow()
        }.buttonStyle(.link).font(.callout)
      }
      Picker("外观", selection: $session.theme) {
        ForEach(VoiceSession.Theme.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }.pickerStyle(.segmented)
      HStack(spacing: 9) {
        Text("背景透明度")
        Slider(value: $session.transparency, in: 0...1, step: 0.05)
          .accessibilityLabel("背景透明度")
        Text(ink.transparency.formatted(.percent.precision(.fractionLength(0))))
          .monospacedDigit().frame(width: 42, alignment: .trailing)
      }.disabled(solid)
      if solid {
        Text("系统已开启降低透明度或增强对比度，窗口使用实色背景。")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      if Connection.local {
        Divider()
        HStack {
          Text("DeepSeek Flash")
          Spacer()
          Button("更换 Key") {
            preferences = false
            session.beginSetup()
          }
          Button("移除", role: .destructive) { confirmRemoval = true }
            .confirmationDialog("从钥匙串移除密钥并结束本次对话？", isPresented: $confirmRemoval) {
              Button("移除密钥", role: .destructive) {
                preferences = false
                session.removeKey()
              }
              Button("取消", role: .cancel) {}
            }
        }.disabled(session.dialogue.busy || session.link == .connecting)
      }
      Divider()
      Picker("浏览器", selection: $session.sharedChrome) {
        Text("沿用登录").tag(true)
        Text("临时窗口").tag(false)
      }.pickerStyle(.segmented).disabled(session.dialogue.busy)
      if session.sharedChrome {
        Text("点击 Chrome 里的 AntAct 扩展新建专用窗口。网页内容会发给模型。")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if Connection.local {
          Text("先准备扩展，再到 chrome://extensions 打开开发者模式，加载所选文件夹。")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          Button(session.extensionReady ? "更新并显示扩展" : "准备并显示扩展", action: session.prepareExtension)
            .disabled(session.installingExtension || session.dialogue.busy)
        } else if session.extensionReady {
          Button("显示扩展文件夹") {
            NSWorkspace.shared.activateFileViewerSelecting([Connection.extensionDirectory])
          }
        }
      }
      Divider()
      Toggle(
        "朗读回答",
        isOn: Binding(
          get: { session.reading }, set: { if $0 != session.reading { session.toggleRead() } }))
      Text(microphoneHint).font(.callout).foregroundStyle(.secondary).fixedSize(
        horizontal: false, vertical: true)
    }.toggleStyle(.switch).frame(width: 302).padding(18)
  }

  private var microphoneHint: String {
    switch session.inputMode {
    case .processed: return "回声消除已开启，外放时也可以说话。"
    case .standard: return "普通收音，回声消除不可用。外放时建议戴耳机。"
    case nil: return "开启聆听时自动尝试消除外放回声。"
    }
  }

  private var divider: some View {
    Rectangle().fill(ink.faint).frame(width: 1, height: 15).padding(.horizontal, 4)
  }

  private func info(_ text: String, symbol: String) -> some View {
    Label(text, systemImage: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(
      ink.detail
    )
    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 21).padding(.bottom, 8)
  }

  private var composer: some View {
    let reconnect = session.link == .offline
    let sendable = session.connected && !session.typedText.isEmpty
    let showLive = !session.caption.isEmpty
    return VStack(alignment: .leading, spacing: 5) {
      if showLive && !session.input.isEmpty {
        Text(session.caption).lineLimit(2).truncationMode(.head)
          .font(.system(size: 13)).foregroundStyle(ink.accent)
          .padding(.horizontal, 10).padding(.top, 4)
      }
      HStack(spacing: 11) {
        Button(action: session.toggleMic) {
          HStack(spacing: 6) {
            Image(systemName: session.listening ? "mic.fill" : "mic")
              .font(.system(size: 16, weight: .medium))
            if session.listening { LevelBars(meter: session.meter) }
          }
          .padding(.horizontal, 9).frame(minWidth: 34, minHeight: 34)
          .foregroundStyle(session.listening ? ink.accent : ink.detail)
          .background(
            session.listening ? ink.listening : Color.clear, in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain).disabled(!session.connected)
        .accessibilityLabel(session.listening ? "停止聆听" : "开启连续聆听")
        .help(session.listening ? "停止聆听" : "开启连续聆听")
        ZStack(alignment: .leading) {
          if session.input.isEmpty {
            Text(showLive ? session.caption : (session.listening ? "正在听，随时可以打字…" : "输入消息，按回车发送…"))
              .foregroundStyle(showLive ? ink.primary : ink.detail)
              .lineLimit(1).truncationMode(.head)
              .allowsHitTesting(false)
          }
          TextField("", text: $session.input)
            .textFieldStyle(.plain)
            .accessibilityLabel("输入消息")
            .focused($inputFocused).onSubmit(session.submit)
        }.font(.system(size: 14)).frame(maxWidth: .infinity, alignment: .leading)
        Button(action: session.submit) {
          Image(systemName: reconnect ? "arrow.clockwise" : "arrow.up")
            .font(.system(size: 16, weight: .semibold)).frame(width: 33, height: 33)
            .foregroundStyle(sendable || reconnect ? Color.white : ink.detail)
            .background(
              sendable || reconnect ? ink.focus : Color.clear, in: RoundedRectangle(cornerRadius: 7)
            )
        }
        .buttonStyle(.plain)
        .disabled(!sendable && !reconnect)
        .help(reconnect ? "重新连接" : "发送").accessibilityLabel(reconnect ? "重新连接" : "发送")
      }
    }
    .padding(6)
    .background(
      ink.field.opacity(1 - 0.36 * ink.transparency), in: RoundedRectangle(cornerRadius: 13)
    )
    .overlay {
      RoundedRectangle(cornerRadius: 13).strokeBorder(
        inputFocused ? ink.focus.opacity(0.8) : ink.faint, lineWidth: 1
      ).allowsHitTesting(false)
    }

  }

}

private struct KeySetup: View {
  @ObservedObject var session: VoiceSession
  let ink: Ink
  @State private var key = ""
  @FocusState private var focused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Image(systemName: "key").foregroundStyle(ink.accent)
        Text("连接 DeepSeek Flash").font(.system(size: 16, weight: .semibold))
        Spacer()
        if session.connected {
          Button("取消") { session.configuring = false }.buttonStyle(.link)
        }
      }
      Text("听写和助手在本机运行，密钥保存在 Mac 钥匙串。\n对话和工具结果会发给 DeepSeek，按你的账户计费。")
        .font(.system(size: 13)).foregroundStyle(ink.detail).fixedSize(
          horizontal: false, vertical: true)
      HStack(spacing: 10) {
        SecureField("输入 DeepSeek API Key", text: $key)
          .textFieldStyle(.plain).padding(.horizontal, 11).frame(height: 36)
          .background(ink.field, in: RoundedRectangle(cornerRadius: 8))
          .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? ink.focus : ink.border))
          .focused($focused).onSubmit { session.saveKey(key) }
        Button(session.connected ? "保存并重新连接" : "保存并开始") { session.saveKey(key) }
          .buttonStyle(.borderedProminent).controlSize(.large).disabled(key.isEmpty)
      }
      if !session.keyError.isEmpty {
        Text(session.keyError).font(.callout).foregroundStyle(.red)
      }
    }.padding(.horizontal, 23).frame(maxHeight: .infinity)
      .onAppear { focused = true }
      .onDisappear { key = "" }
  }
}

private struct LevelBars: View {
  @ObservedObject var meter: VoiceMeter
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    HStack(spacing: 2) {
      ForEach(meter.levels.indices, id: \.self) { i in
        Capsule().frame(width: 2, height: 3 + 15 * (reduceMotion ? 0.4 : meter.levels[i]))
      }
    }.frame(height: 18).animation(
      reduceMotion ? nil : .easeOut(duration: 0.12), value: meter.levels
    )
    .accessibilityHidden(true)
  }
}

private struct Welcome: View {
  let ink: Ink
  let listening: Bool
  @ObservedObject var meter: VoiceMeter
  let offline: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    VStack(spacing: 6) {
      Canvas { context, size in
        let center = size.width / 2
        let middle = size.height / 2
        for index in -24...24 {
          let p = Double(index)
          let x = center + p * 4.8
          let peak =
            exp(-pow((p + 4) / 4.8, 2)) + 0.66 * exp(-pow((p - 6) / 3.8, 2)) + 0.25
            * exp(-pow((p + 14) / 3, 2))
          let ripple = 0.72 + 0.28 * cos(p * 1.68)
          let voice = listening && !reduceMotion ? meter.levels[abs(index) % meter.levels.count] : 0
          let h = min(size.height, 2.4 + (33 + voice * 15) * peak * ripple)
          let rect = CGRect(x: x - 1.3, y: middle - h / 2, width: 2.6, height: h)
          let color = ink.signal.opacity(
            (1 - pow(abs(p / 26), 1.4)) * (offline ? 0.3 : 0.92))
          context.fill(Path(roundedRect: rect, cornerRadius: 1.3), with: .color(color))
        }
      }.frame(width: 240, height: 38).accessibilityHidden(true)
      Text(offline ? "等待重新连接" : (listening ? "正在听你说" : "想聊点什么？"))
        .font(.system(size: 17, weight: .semibold))
      Text(offline ? "点击右下角重新连接" : (listening ? "说完稍停，就会自动发送" : "轻点麦克风开始说话，或直接打字"))
        .foregroundStyle(ink.detail).font(.system(size: 13))
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

private struct ConversationView: View {
  let dialogue: Dialogue
  let ink: Ink
  @State private var position = ScrollPosition(edge: .bottom)
  @State private var following = true
  @State private var scrolled = false
  @State private var away = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        ForEach(dialogue.turns) { turn in
          VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: turn.question)
              .font(.system(size: 14, weight: .medium)).lineSpacing(4)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
              .padding(.horizontal, 13).padding(.vertical, 6)
              .background(ink.bubble, in: RoundedRectangle(cornerRadius: 10))
              .opacity(turn.pending ? 0.76 : 1)
              .frame(maxWidth: 400, alignment: .trailing)
              .frame(maxWidth: .infinity, alignment: .trailing)
              .accessibilityLabel("你，" + turn.question)
            if !turn.answer.isEmpty || turn.id == dialogue.active {
              HStack(alignment: .top, spacing: 10) {
                Signal(size: 16).foregroundStyle(ink.signal).padding(
                  .top, 2
                ).accessibilityHidden(true)
                if turn.answer.isEmpty {
                  ProgressView().controlSize(.small).padding(.top, 1).accessibilityLabel("正在思考")
                } else {
                  ReplyView(source: turn.answer, ink: ink).equatable()
                }
              }.padding(.trailing, 8)
            }
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 20).padding(.vertical, 11)
    }
    .defaultScrollAnchor(.bottom, for: .initialOffset)
    .defaultScrollAnchor(.top, for: .alignment)
    .scrollIndicators(.never)
    .scrollPosition($position)
    .onScrollGeometryChange(for: ScrollGeometry.self, of: { $0 }) { old, new in
      scrolled = new.contentOffset.y > 2
      away = new.contentSize.height - new.visibleRect.maxY > 10
      if old.contentSize != new.contentSize || old.containerSize != new.containerSize {
        if following { position.scrollTo(edge: .bottom) }
      } else if position.isPositionedByUser {
        following = !away
      }
      if new.contentSize.height <= new.containerSize.height { following = true }
    }
    .mask {
      VStack(spacing: 0) {
        LinearGradient(
          colors: [scrolled ? .clear : .black, .black], startPoint: .top, endPoint: .bottom
        ).frame(height: 14)
        Color.black
        LinearGradient(
          colors: [.black, away ? .clear : .black], startPoint: .top, endPoint: .bottom
        ).frame(height: 14)
      }
    }
    .overlay(alignment: .bottom) {
      if !following && away {
        Button {
          following = true
          withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            position.scrollTo(edge: .bottom)
          }
        } label: {
          Image(systemName: "arrow.down").font(.system(size: 13, weight: .semibold))
            .frame(width: 30, height: 30).background(.regularMaterial, in: Circle())
            .overlay(Circle().strokeBorder(ink.faint)).shadow(
              color: .black.opacity(0.12), radius: 4, y: 1)
        }.buttonStyle(.plain).help("回到最新消息").accessibilityLabel("回到最新消息").padding(.bottom, 6)
      }
    }
  }
}
