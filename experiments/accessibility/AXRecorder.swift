import AppKit
@preconcurrency import AVFoundation
@preconcurrency import ScreenCaptureKit

/// One microphone stream, optionally paired with the latest main-display frame.
/// The audio-only path never enumerates windows or requests screen access.
@MainActor
final class AXRecorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate,
  SCStreamOutput, SCStreamDelegate
{
  var onReady: () -> Void = {}
  var onVoiceStart: () -> Void = {}
  var onLevel: ((Double) -> Void)?
  var onLivePCM: ((Data, Bool) -> Void)?
  var onAudio: (Data, Data?, Bool) -> Void = { _, _, _ in }
  var onError: (String) -> Void = { _ in }

  private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  private let audioQueue = DispatchQueue(label: "dev.antact.ax.audio")
  private var session: AVCaptureSession?
  private var output: AVCaptureAudioDataOutput?
  private var mic: Microphone?
  private var awaitingSamples = false
  private var screen: SCStream?
  private var latestJPEG: Data?
  private lazy var context = CIContext(options: [.cacheIntermediates: false])
  private var generation = 0

  func start(excluding windowID: CGWindowID, withScreen: Bool) async throws {
    stop()
    let id = generation
    do {
      guard await AVCaptureDevice.requestAccess(for: .audio) else {
        throw Failure("请允许麦克风访问")
      }
      guard generation == id, !Task.isCancelled else { throw CancellationError() }
      if withScreen { try await startScreen(excluding: windowID, id: id) }
      guard generation == id, !Task.isCancelled else { throw CancellationError() }

      guard let device = AVCaptureDevice.default(for: .audio) else {
        throw Failure("未找到可用麦克风")
      }
      let input = try AVCaptureDeviceInput(device: device)
      let output = AVCaptureAudioDataOutput()
      let session = AVCaptureSession()
      guard session.canAddInput(input) else { throw Failure("无法使用当前麦克风") }
      session.addInput(input)
      guard session.canAddOutput(output) else { throw Failure("无法读取麦克风采样") }
      session.addOutput(output)
      output.setSampleBufferDelegate(self, queue: .main)
      let mic = Microphone(maxSeconds: 10)
      mic.onLevel = onLevel
      mic.onLivePCM = onLivePCM
      mic.onVoiceStart = { [weak self] in self?.onVoiceStart() }
      mic.onSegment = { [weak self] pcm in self?.onAudio(pcm, nil, false) }
      self.mic = mic
      awaitingSamples = true
      self.output = output
      self.session = session
      // startRunning and stopRunning can block. Serialize them off the UI queue.
      let running = await withCheckedContinuation { continuation in
        audioQueue.async {
          session.startRunning()
          continuation.resume(returning: session.isRunning)
        }
      }
      guard generation == id, !Task.isCancelled else { throw CancellationError() }
      guard running else { throw Failure("麦克风启动失败") }
    } catch {
      if generation == id { stop() }
      throw error
    }
  }

  private func startScreen(excluding windowID: CGWindowID, id: Int) async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    guard generation == id, !Task.isCancelled else { throw CancellationError() }
    guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }),
      let panel = content.windows.first(where: { $0.windowID == windowID })
    else { throw Failure("无法找到主屏或排除浮窗，请关闭「带屏幕」后重试") }
    let filter = SCContentFilter(display: display, excludingWindows: [panel])
    let config = SCStreamConfiguration()
    let scale = min(1, 960 / Double(max(display.width, display.height)))
    config.width = Int(Double(display.width) * scale)
    config.height = Int(Double(display.height) * scale)
    config.minimumFrameInterval = CMTime(value: 1, timescale: 10)
    config.queueDepth = 3
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.capturesAudio = false
    config.captureMicrophone = false
    config.showsCursor = false
    let stream = SCStream(filter: filter, configuration: config, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
    screen = stream
    try await stream.startCapture()
    if generation != id {
      try? await stream.stopCapture()
      throw CancellationError()
    }
  }

  func stop() {
    generation += 1
    output?.setSampleBufferDelegate(nil, queue: nil)
    output = nil
    mic = nil
    if let session { audioQueue.async { session.stopRunning() } }
    session = nil
    if let screen {
      try? screen.removeStreamOutput(self, type: .screen)
      screen.stopCapture { _ in }
    }
    screen = nil
    latestJPEG = nil
  }

  private func fail(_ reason: String) {
    stop()
    onError(reason)
  }

  // Both output delegates are registered on the main queue above.
  nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                                 from connection: AVCaptureConnection) {
    MainActor.assumeIsolated {
      guard output === self.output, let mic else { return }
      if awaitingSamples && sample.numSamples > 0 {
        awaitingSamples = false
        onReady()
      }
      do {
        try mic.accept(sample) { pcm in
          guard output === self.output else { return }
          guard screen == nil || latestJPEG != nil else {
            fail("未能取得主屏画面，本句未发送。")
            return
          }
          onAudio(pcm, latestJPEG, true)
        }
      } catch { fail("麦克风音频转换失败") }
    }
  }

  nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                          of type: SCStreamOutputType) {
    MainActor.assumeIsolated {
      guard type == .screen, stream === screen,
        let frames = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
          as? [[SCStreamFrameInfo: Any]],
        let status = frames.first?[.status] as? Int else { return }
      if status == SCFrameStatus.idle.rawValue { return }
      guard status == SCFrameStatus.complete.rawValue, let buffer = sample.imageBuffer else {
        latestJPEG = nil
        return
      }
      latestJPEG = context.jpegRepresentation(
        of: CIImage(cvPixelBuffer: buffer), colorSpace: CGColorSpaceCreateDeviceRGB(),
        options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.74])
    }
  }

  nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
    DispatchQueue.main.async { [weak self] in
      guard let self, stream === self.screen else { return }
      self.fail("屏幕采集已停止")
    }
  }
}
