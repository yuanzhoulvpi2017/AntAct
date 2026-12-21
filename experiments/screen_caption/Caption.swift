import AVFoundation
import AppKit
import ScreenCaptureKit

// The panel is excluded from capture. Only send a frame when the worker is free.
final class Caption: NSObject, NSApplicationDelegate, SCStreamOutput, SCStreamDelegate {
  private let worker = Process(), input = Pipe(), output = Pipe()
  private let title = NSTextField(labelWithString: "AntAct    ·    准备就绪，尚未采集")
  private let text = NSTextField(wrappingLabelWithString: "等待 MiniCPM 加载…")
  private let stop = NSButton(title: "停止", target: nil, action: nil)
  private var panel: NSPanel!
  private var stream: SCStream?
  private var pending: CGImage?
  private var busy = false, ended = false
  private var sent = 0, received = 0, frames = 0, captions = 0
  private var line = "", last = ""
  private var begin = 0.0, submitted = 0.0
  private var now: Double { ProcessInfo.processInfo.systemUptime }
  private let micCheck = CommandLine.arguments.contains("--check-mic")
  private let useMic = !CommandLine.arguments.contains("--screen-only")
  private let calculatorMode = CommandLine.arguments.contains("--calculator")
  private let execute = CommandLine.arguments.contains("--execute")
  @MainActor private lazy var calculator = CalculatorAX()
  private var clipped = false
  private let mic = Microphone()
  private var latest: CGImage?
  private var phrases: [(pcm: Data, end: Double)] = []
  private var diagnostics: Diagnostics?
  private var firstDelta: Int?
  private var frameTime = 0.0
  private var replyUntil = 0.0
  private var audioRequest = false
  private let start = NSButton(title: "开始", target: nil, action: nil)
  private var source: String {
    if calculatorMode { return execute ? "计算器 · 执行" : "计算器 · 仅预览" }
    return useMic ? "主屏 + 麦克风" : "仅主屏"
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let area = NSScreen.screens[0].visibleFrame
    panel = NSPanel(
      contentRect: NSRect(x: area.midX - 270, y: area.minY + 32, width: 540, height: 128),
      styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered,
      defer: false)
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.isMovableByWindowBackground = true
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.backgroundColor = NSColor(calibratedRed: 0.055, green: 0.09, blue: 0.14, alpha: 0.97)
    title.textColor = NSColor(calibratedRed: 0.45, green: 0.9, blue: 0.82, alpha: 1)
    title.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
    title.frame = NSRect(x: 20, y: 88, width: 412, height: 22)
    text.textColor = .white
    text.font = .systemFont(ofSize: 19, weight: .medium)
    text.frame = NSRect(x: 20, y: 9, width: 500, height: 70)
    text.maximumNumberOfLines = 3
    stop.frame = NSRect(x: 438, y: 84, width: 86, height: 32)
    stop.target = self
    stop.action = #selector(cancel)
    for v in [title, text, stop] as [NSView] { panel.contentView!.addSubview(v) }
    panel.orderFrontRegardless()
    if micCheck || CommandLine.arguments.contains("--check") {
      Task { @MainActor in
        if micCheck {
          title.stringValue = "AntAct   ·   本机麦克风检查"
          text.stringValue = "只验证两秒采样数据，不发送、不保存。"
          guard await AVCaptureDevice.requestAccess(for: .audio) else {
            finish("未获麦克风权限")
            return
          }
        }
        do { try await startCapture() } catch {
          print(error.localizedDescription)
          NSApp.terminate(nil)
        }
      }
      return
    }
    title.stringValue = "AntAct    ·    " + source + "    ·    未采集"
    text.stringValue = "点击开始后通过 SSH 发送到 Ubuntu。截图、语音与回复保存在本机项目 temp，保留今天和昨天。"
    if calculatorMode {
      mic.discardClippedTail = true
      start.title = execute ? "开始执行" : "开始预览"
      text.stringValue = (execute ? "将打开并操作系统计算器，重置当前算式。" : "只展示模型指令，不操作计算器。")
        + "语音发到 Ubuntu，录音和结果存本机 temp 两天。"
      calculator.shouldStop = { [weak self] in
        guard let self else { return true }
        return self.ended || self.mic.speaking || !self.phrases.isEmpty
      }
    }
    stop.title = "退出"
    start.frame = NSRect(x: 350, y: 84, width: 86, height: 32)
    start.target = self
    start.action = #selector(connect)
    panel.contentView!.addSubview(start)
  }

  @objc private func connect() {
    start.isHidden = true
    stop.title = "停止"
    title.stringValue = "AntAct    ·    正在准备 " + source
    text.stringValue = "正在连接 Ubuntu 并加载 MiniCPM，暂未采集。"
    Task { @MainActor in
      if useMic {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        if !granted {
          finish("请在系统设置中允许麦克风访问")
          return
        }
      }
      if !ended { launchWorker() }
    }
  }

  private func launchWorker() {
    signal(SIGPIPE, SIG_IGN)
    worker.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    worker.arguments = [
      "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=10", "ubuntu",
      "cd ~/project/AntAct && bash experiments/screen_caption/worker.sh"
        + (calculatorMode ? " --calculator" : (useMic ? " --mic" : "")),
    ]
    worker.standardInput = input
    worker.standardOutput = output
    worker.standardError = FileHandle.nullDevice
    do { try worker.run() } catch {
      finish("无法启动 SSH")
      return
    }
    Task { @MainActor in
      do {
        for try await row in output.fileHandleForReading.bytes.lines {
          guard row.hasPrefix("ANTACT "), !ended else { continue }
          let data = Data(row.dropFirst(7).utf8)
          if let event = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if event["ready"] != nil {
              guard !calculatorMode || event["mode"] as? String == "calculator" else {
                finish("请同步 Ubuntu 的计算器模式")
                return
              }
              try await startCapture()
            }
            if let delta = event["delta"] as? String {
              if calculatorMode && (!busy || event["seq"] as? Int != sent) { continue }
              if firstDelta == nil { firstDelta = Int(1000 * (now - submitted)) }
              line += delta
              text.stringValue = line
            }
            if let num = event["done"] as? Int {
              guard busy, num == sent, num > received else { continue }
              received = num
              do {
                try diagnostics?.response(
                  event, text: line, rtt: Int(1000 * (now - submitted)), first: firstDelta)
              } catch {
                finish("诊断日志写入失败")
                return
              }
              if calculatorMode {
                await completeCommand(event)
                if ended { return }
              } else if !line.isEmpty {
                if audioRequest { replyUntil = now + 2 }
                last = line
                captions += 1
              }
              print(
                "reply=\(num) rtt_ms=\(Int(1000*(now-submitted))) infer_ms=\(event["ms"] ?? 0) chars=\(line.count)"
              )
              fflush(stdout)
              busy = false
              sendLatest()
            }
          }
        }
        if !ended { finish("推理连接已关闭") }
      } catch {
        finish("无法读取屏幕或推理结果")
        print(error.localizedDescription)
      }
    }
  }

  @MainActor private func completeCommand(_ event: [String: Any]) async {
    let command = CalculatorCommand(event: event, delta: line, request: sent)
    var message = "等待清晰的计算指令"
    if clipped || mic.speaking || !phrases.isEmpty {
      message = "语音截断或有新输入，已跳过本条"
    } else if let command {
      do {
        message = try await command.perform(on: calculator, execute: execute)
        captions += 1
      } catch { message = error.localizedDescription }
    }
    guard !ended else { return }
    last = line.isEmpty ? message : line + "\n" + message
    text.stringValue = last
    do {
      try diagnostics?.log("calculator", ["id": sent, "execute": execute, "outcome": message])
    } catch { finish("诊断日志写入失败") }
  }

  @MainActor func startCapture() async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(
      false, onScreenWindowsOnly: true)
    guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
      finish("未找到主显示器")
      return
    }
    let own = content.windows.filter { $0.windowID == CGWindowID(panel.windowNumber) }
    guard !own.isEmpty else {
      finish("无法排除字幕窗口")
      return
    }
    if CommandLine.arguments.contains("--check") {
      print("Main display \(display.width)×\(display.height), overlay excluded. No capture.")
      NSApp.terminate(nil)
      return
    }
    let filter = SCContentFilter(display: display, excludingWindows: own)
    let cfg = SCStreamConfiguration()
    let scale = 960.0 / Double(max(display.width, display.height))
    cfg.width = Int(Double(display.width) * scale)
    cfg.height = Int(Double(display.height) * scale)
    cfg.pixelFormat = kCVPixelFormatType_32BGRA
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: 10)
    cfg.queueDepth = 3
    cfg.showsCursor = false
    cfg.capturesAudio = false
    cfg.captureMicrophone = useMic
    let s = SCStream(filter: filter, configuration: cfg, delegate: self)
    if !micCheck && !calculatorMode {
      try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
    }
    if useMic { try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: .main) }
    stream = s
    if micCheck {
      guard !ended else { return }
      begin = now
      try await s.startCapture()
      try await Task.sleep(nanoseconds: 2_000_000_000)
      finish(mic.chunks > 0 ? "麦克风检查通过" : "没有音频数据")
      return
    }
    for seconds in (1...5).reversed() {
      if ended { return }
      title.stringValue = "AntAct    ·    \(seconds) 秒后开始    ·    \(source)"
      text.stringValue = "内容通过 SSH 发送至 Ubuntu。点击停止结束，不限时。"
      try await Task.sleep(nanoseconds: 1_000_000_000)
    }
    if ended { return }
    do {
      let recorder = Diagnostics()
      try recorder.start()
      diagnostics = recorder
      try recorder.log("capture", ["mic": useMic, "source": source,
        "width": calculatorMode ? 0 : cfg.width, "height": calculatorMode ? 0 : cfg.height])
    } catch {
      finish("无法创建本机诊断日志")
      return
    }
    begin = now
    text.stringValue = calculatorMode ? "请说「打开计算器，然后计算八十九乘七十八等于多少」" : "正在观察主屏幕…"
    Task { @MainActor in
      while !ended {
        let seconds = Int(now - begin)
        var state = audioRequest && busy ? "回答中" : (mic.speaking ? "正在听" : source)
        if useMic && seconds > 3 && mic.chunks == 0 { state = "麦克风无数据" }
        title.stringValue =
          "AntAct  ·  " + state + "  ·  " + String(format: "%02d:%02d", seconds / 60, seconds % 60)
          + "  ·  \(captions) 条"
        sendLatest()
        try? await Task.sleep(nanoseconds: 200_000_000)
      }
    }
    try await s.startCapture()
    if ended { try? await s.stopCapture() }
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    DispatchQueue.main.async { self.finish("屏幕采集已停止") }
  }

  func stream(
    _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    guard !ended, begin > 0 else { return }
    if type == .microphone {
      do {
        try mic.accept(sample) { pcm in
          if micCheck { return }
          guard phrases.count < 4 else {
            finish("语音队列已满，已停止")
            return
          }
          phrases.append((pcm, now))
          sendLatest()
        }
      } catch { finish("麦克风音频转换失败") }
      return
    }
    guard type == .screen,
      let metadata = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]],
      metadata.first?[.status] as? Int == SCFrameStatus.complete.rawValue,
      let buffer = sample.imageBuffer
    else { return }
    // Copy out of ScreenCaptureKit's tiny surface pool.
    let ci = CIImage(cvPixelBuffer: buffer)
    pending = context.createCGImage(ci, from: ci.extent)
    latest = pending
    frameTime = now
    frames += 1
    sendLatest()
  }

  private let context = CIContext(options: [.cacheIntermediates: false])
  private func sendLatest() {
    guard !ended, !busy else { return }
    audioRequest = !phrases.isEmpty
    if !audioRequest && (mic.speaking || now < replyUntil) { return }
    var jpeg: Data?
    if calculatorMode {
      guard audioRequest else { return }
    } else {
      guard let image = audioRequest ? latest : pending else { return }
      pending = nil
      jpeg = NSBitmapImageRep(cgImage: image).representation(
        using: .jpeg, properties: [.compressionFactor: 0.74])
      guard jpeg != nil else { return }
    }
    line = ""
    firstDelta = nil
    busy = true
    submitted = now
    sent += 1
    var data = jpeg?.base64EncodedData() ?? Data()
    let phrase = audioRequest ? phrases.removeFirst() : nil
    var metadata: [String: Any] = ["mic_chunks": mic.chunks]
    if jpeg != nil { metadata["frame_age_ms"] = Int(1000 * (submitted - frameTime)) }
    if let phrase {
      if jpeg != nil { data.append(32) }
      data.append(phrase.pcm.base64EncodedData())
      clipped = phrase.pcm.count == 192000
      metadata["split"] = clipped ? "6s_limit" : "pause"
      metadata["queue_ms"] = Int(1000 * (submitted - phrase.end))
    }
    do {
      try diagnostics?.request(sent, image: jpeg, pcm: phrase?.pcm, metadata: metadata)
    } catch {
      finish("无法保存请求，已停止")
      return
    }
    data.append(10)
    let handle = input.fileHandleForWriting
    DispatchQueue.global().async { [data] in
      do { try handle.write(contentsOf: data) } catch {
        DispatchQueue.main.async { self.finish("SSH 发送失败") }
      }
    }
  }

  @objc private func cancel() {
    if ended || (!start.isHidden && !micCheck) { NSApp.terminate(nil) } else { finish("手动停止") }
  }

  private func finish(_ message: String) {
    guard !ended else { return }
    ended = true
    try? diagnostics?.log(
      "stop",
      [
        "reason": message, "mic_chunks": mic.chunks, "sent": sent,
        "received": received, "frames": frames, "partial_text": busy ? line : "",
      ])
    diagnostics = nil
    pending = nil
    latest = nil
    phrases.removeAll()
    stream?.stopCapture { _ in }
    try? input.fileHandleForWriting.close()
    title.stringValue = "AntAct    ·    \(message)    ·    已完成 \(captions) 次"
    text.stringValue = last.isEmpty ? message : last
    stop.title = "关闭"
    print(
      "status=\(message) frames=\(frames) mic_chunks=\(mic.chunks) sent=\(sent) replies=\(received) captions=\(captions)"
    )
    fflush(stdout)
    DispatchQueue.main.asyncAfter(deadline: .now() + 6) { NSApp.terminate(nil) }
  }
}
@main
struct CaptionApp {
  @MainActor static func main() {
    if CommandLine.arguments.contains("--expire") {
      try? Diagnostics.expire()
      return
    }
    let flags = Set(CommandLine.arguments)
    if (flags.contains("--execute") && !flags.contains("--calculator"))
      || (flags.contains("--calculator") && !flags.isDisjoint(with: ["--screen-only", "--check-mic"])) {
      print("Use --calculator [--execute] without --screen-only or --check-mic")
      exit(2)
    }
    let app = NSApplication.shared
    let delegate = Caption()
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}
