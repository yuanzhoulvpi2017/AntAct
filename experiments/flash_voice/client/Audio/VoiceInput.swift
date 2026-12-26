@preconcurrency import AVFoundation

// Engine setup and teardown can block, especially when the system changes I/O devices.
// Serialize them away from the UI. Never route the microphone back into the mixer.
private final class InputEngine {
  private static let queue = DispatchQueue(label: "com.antact.voice.io")
  private var engine: AVAudioEngine?
  private var observer: NSObjectProtocol?

  static func capture(_ mode: VoiceInput.Mode, receive: @escaping VoiceInput.Receiver) -> () -> Void
  {
    let source = InputEngine()
    queue.async {
      do {
        try source.start(mode, receive: receive)
      } catch {
        source.stop()
        DispatchQueue.main.async { receive(.failure(.unavailable)) }
      }
    }
    return { queue.async { source.stop() } }
  }

  private func start(_ mode: VoiceInput.Mode, receive: @escaping VoiceInput.Receiver) throws {
    let engine = AVAudioEngine()
    let input = engine.inputNode
    if mode == .processed {
      // Enabling either I/O node puts both into Apple's duplex voice processing mode.
      try input.setVoiceProcessingEnabled(true)
      input.isVoiceProcessingBypassed = false
      input.isVoiceProcessingAGCEnabled = true
      input.voiceProcessingOtherAudioDuckingConfiguration = .init(
        enableAdvancedDucking: false, duckingLevel: .min)
    }
    // Enabling voice processing can change the sample rate and channel count.
    let hardware = input.inputFormat(forBus: 0)
    guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
      throw VoiceInput.Failure.unavailable
    }
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else {
      throw VoiceInput.Failure.unavailable
    }
    let frames = AVAudioFrameCount(format.sampleRate / 10)
    input.installTap(onBus: 0, bufferSize: frames, format: nil) { buffer, _ in
      guard buffer.frameLength > 0 else { return }
      DispatchQueue.main.async { receive(.success(buffer)) }
    }
    self.engine = engine
    try engine.start()
    guard engine.isRunning,
      mode == .standard || (input.isVoiceProcessingEnabled && !input.isVoiceProcessingBypassed)
    else { throw VoiceInput.Failure.unavailable }
    observer = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
    ) { [weak self] _ in
      Self.queue.async { [weak self] in
        guard let engine = self?.engine, !engine.isRunning else { return }
        DispatchQueue.main.async { receive(.failure(.deviceChanged)) }
      }
    }
  }

  private func stop() {
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    engine?.inputNode.removeTap(onBus: 0)
    engine?.stop()
    engine = nil
  }
}

@MainActor final class VoiceInput {
  enum Mode { case processed, standard }
  enum Failure: Error { case unavailable, deviceChanged }
  typealias Receiver = @MainActor (Result<AVAudioPCMBuffer, Failure>) -> Void
  typealias Capture = (Mode, @escaping Receiver) -> () -> Void

  var onVoiceStart: () -> Void = {}
  var onLivePCM: (Data, Bool) -> Void = { _, _ in }
  var onLevel: (Double) -> Void = { _ in }
  var onEnd: () -> Void = {}
  var onError: (String) -> Void = { _ in }
  var onReady: (Mode) -> Void = { _ in }

  private let capture: Capture
  private var stopCapture: (() -> Void)?
  private var startupTimeout: Task<Void, Never>?
  private var mic: Microphone?
  private(set) var mode: Mode?

  init(capture: @escaping Capture = InputEngine.capture) {
    self.capture = capture
  }

  // The caller requests microphone permission before starting either mode.
  func start(_ requested: Mode = .processed) {
    stop()
    // VoiceProcessingIO on a Mac can report nine channels. Channel 0 contains
    // the processed microphone. Do not downmix the other channels into speech.
    let mic = Microphone(maxSeconds: 10, inputChannel: requested == .processed ? 0 : nil)
    self.mic = mic
    mic.onVoiceStart = onVoiceStart
    mic.onLevel = onLevel
    mic.onLivePCM = onLivePCM
    // All samples are already streamed above. Split storage, not recognition.
    mic.onSegment = { _ in }
    startupTimeout = Task { [weak self, weak mic] in
      try? await Task.sleep(for: .seconds(5))
      guard !Task.isCancelled, let self, let mic, self.mic === mic, self.mode == nil else { return }
      self.failed(.unavailable, requested)
    }
    stopCapture = capture(requested) { [weak self, weak mic] event in
      guard let self, let mic, self.mic === mic else { return }
      switch event {
      case .failure(let reason):
        self.failed(reason, requested)
      case .success(let buffer):
        do {
          try mic.convert(buffer) { _ in
            if self.mic === mic { self.onEnd() }
          }
          if self.mic === mic && self.mode == nil {
            self.startupTimeout?.cancel()
            self.mode = requested
            self.onReady(requested)
          }
        } catch {
          self.failed(.unavailable, requested)
        }
      }
    }
  }

  private func failed(_ reason: Failure, _ requested: Mode) {
    // Never splice a different device or unprocessed samples into a live utterance.
    if reason == .unavailable, mode == nil, requested == .processed {
      start(.standard)
      return
    }
    stop()
    onError(reason == .deviceChanged ? "音频设备已切换，请重新开启聆听" : "无法读取麦克风，请检查输入设备")
  }

  func stop() {
    startupTimeout?.cancel()
    startupTimeout = nil
    mic = nil
    mode = nil
    stopCapture?()
    stopCapture = nil
  }
}
