import AppKit
import ScreenCaptureKit

// The panel is excluded from capture. Only send a frame when the worker is free.
final class Caption: NSObject, NSApplicationDelegate, SCStreamOutput, SCStreamDelegate {
  private let worker = Process(), input = Pipe(), output = Pipe()
  private let title = NSTextField(labelWithString: "AntAct    ·    正在连接 Ubuntu，尚未采集")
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
  private let duration = 20.0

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
    if CommandLine.arguments.contains("--check") {
      Task { @MainActor in
        do { try await startCapture() } catch {
          print(error.localizedDescription)
          NSApp.terminate(nil)
        }
      }
      return
    }
    signal(SIGPIPE, SIG_IGN)
    worker.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    worker.arguments = [
      "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=10", "ubuntu",
      "cd ~/project/AntAct && bash experiments/screen_caption/worker.sh",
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
            if event["ready"] != nil { try await startCapture() }
            if let delta = event["delta"] as? String {
              line += delta
              text.stringValue = line
            }
            if let num = event["done"] as? Int {
              received = num
              if !line.isEmpty {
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
    let s = SCStream(filter: filter, configuration: cfg, delegate: self)
    try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
    stream = s
    for seconds in (1...5).reversed() {
      if ended { return }
      title.stringValue = "AntAct    ·    \(seconds) 秒后采集主屏    ·    仅画面"
      text.stringValue = "可以切换应用或滚动页面。画面通过 SSH 发往 Ubuntu，20 秒后自动停止。"
      try await Task.sleep(nanoseconds: 1_000_000_000)
    }
    if ended { return }
    begin = now
    text.stringValue = "正在观察主屏幕…"
    DispatchQueue.main.asyncAfter(deadline: .now() + duration) { self.finish("采集结束") }
    Task { @MainActor in
      while !self.ended {
        let remaining = Int(ceil(max(0, self.duration - self.now + self.begin)))
        self.title.stringValue =
          "AntAct    ·    主屏 → Ubuntu    \(remaining)s    ·    已描述 \(self.captions) 次"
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
    guard !ended, begin > 0, now - begin < duration,
      let metadata = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]],
      metadata.first?[.status] as? Int == SCFrameStatus.complete.rawValue,
      let buffer = sample.imageBuffer
    else { return }
    // Copy out of ScreenCaptureKit's tiny surface pool.
    let ci = CIImage(cvPixelBuffer: buffer)
    pending = context.createCGImage(ci, from: ci.extent)
    frames += 1
    sendLatest()
  }

  private let context = CIContext(options: [.cacheIntermediates: false])
  private func sendLatest() {
    guard !ended, !busy, let image = pending, now - begin < duration else { return }
    pending = nil
    guard
      let jpeg = NSBitmapImageRep(cgImage: image).representation(
        using: .jpeg, properties: [.compressionFactor: 0.74])
    else { return }
    line = ""
    busy = true
    submitted = now
    sent += 1
    var data = jpeg.base64EncodedData()
    data.append(10)
    let handle = input.fileHandleForWriting
    DispatchQueue.global().async { [data] in
      do { try handle.write(contentsOf: data) } catch {
        DispatchQueue.main.async { self.finish("SSH 发送失败") }
      }
    }
  }

  @objc private func cancel() {
    if ended { NSApp.terminate(nil) } else { finish("手动停止") }
  }

  private func finish(_ message: String) {
    guard !ended else { return }
    ended = true
    pending = nil
    stream?.stopCapture { _ in }
    try? input.fileHandleForWriting.close()
    title.stringValue = "AntAct    ·    \(message)    ·    已描述 \(captions) 次"
    text.stringValue = last.isEmpty ? message : last
    stop.title = "关闭"
    print(
      "status=\(message) frames=\(frames) sent=\(sent) replies=\(received) captions=\(captions)")
    fflush(stdout)
    DispatchQueue.main.asyncAfter(deadline: .now() + 6) { NSApp.terminate(nil) }
  }
}
let app = NSApplication.shared
let delegate = Caption()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
