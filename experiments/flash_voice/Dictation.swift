import AVFoundation
import Speech

// A recognizer may still be finalizing when the next utterance starts.
struct FinalQueue {
  private var issued = 0
  private var next = 1
  private var buffer = [Int: (String, Data)]()
  mutating func start() -> Int {
    issued += 1
    return issued
  }
  mutating func clear() {
    buffer.removeAll()
    next = issued + 1
  }
  mutating func finish(_ id: Int, text: String, audio: Data) -> [(String, Data)] {
    guard id >= next, id <= issued else { return [] }
    buffer[id] = (text, audio)
    var ready = [(String, Data)]()
    while let item = buffer.removeValue(forKey: next) {
      next += 1
      if !item.0.isEmpty || !item.1.isEmpty { ready.append(item) }
    }
    return ready
  }
}

@MainActor final class Dictation {
  private final class Phrase {
    let request = SFSpeechAudioBufferRecognitionRequest()
    var task: SFSpeechRecognitionTask?
    var timeout: Task<Void, Never>?
    var audio = Data()
    var overLimit = false
    var ended = false
    var early: String?
    var failed = false
  }
  private let recorder = AXRecorder()
  private var recognizer: SFSpeechRecognizer?
  private var phrases = [Int: Phrase]()
  private var current: Int?
  private var queue = FinalQueue()
  private var generation = 0
  private(set) var active = false
  private(set) var starting = false
  var review = false
  var draft: (String) -> Void = { _ in }
  var final: (String, Data) -> Void = { _, _ in }
  var status: (String) -> Void = { _ in }
  var level: (Double) -> Void = { _ in }

  func start() async {
    guard !active else { return }
    active = true
    let token = generation
    starting = true
    status("")
    let auth = await withCheckedContinuation { cont in
      SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
    }
    guard token == generation, active else { return }
    guard auth == .authorized,
      let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
      recognizer.supportsOnDeviceRecognition, recognizer.isAvailable
    else {
      stop("请允许语音识别并启用本机中文听写")
      return
    }
    self.recognizer = recognizer
    recorder.onVoiceStart = { [weak self] in self?.begin() }
    recorder.onLivePCM = { [weak self] in self?.append($0, voiced: $1) }
    recorder.onLevel = { [weak self] in self?.level($0) }
    recorder.onAudio = { [weak self] _, _, end in if end { self?.end() } }
    recorder.onError = { [weak self] in self?.stop($0) }
    recorder.onReady = { [weak self] in
      self?.starting = false
      self?.status("")
    }
    do { try await recorder.start(excluding: 0, withScreen: false) } catch {
      if active && token == generation { stop(error.localizedDescription) }
    }
  }

  func discard() {
    for p in phrases.values {
      p.task?.cancel()
      p.timeout?.cancel()
    }
    phrases.removeAll()
    queue.clear()
    current = nil
    draft("")
  }
  func stop(_ reason: String = "") {
    starting = false
    active = false
    generation += 1
    recorder.stop()
    discard()
    level(0)
    status(reason)
  }
  private func begin() {
    guard active, let recognizer else { return }
    let id = queue.start()
    let p = Phrase()
    phrases[id] = p
    current = id
    draft("正在听…")
    p.request.requiresOnDeviceRecognition = true
    p.request.shouldReportPartialResults = true
    p.task = recognizer.recognitionTask(with: p.request) { [weak self] result, error in
      let text = result?.bestTranscription.formattedString ?? ""
      let done = result?.isFinal == true
      DispatchQueue.main.async {
        guard let self, let p = self.phrases[id] else { return }
        if done {
          if p.ended { self.commit(id, text) } else { p.early = text }
        } else if error != nil {
          p.failed = true
          if p.ended { self.commit(id, "") }
          if !self.review { self.status("未听清，可继续说") }
        } else if id == self.current && !text.isEmpty {
          self.draft(text)
        }
      }
    }
  }
  private func append(_ data: Data, voiced: Bool) {
    guard let id = current, let p = phrases[id] else { return }
    if p.early != nil && voiced {
      // Never silently submit a clipped prefix.
      p.early = ""
    }
    if review && !p.overLimit {
      if p.audio.count + data.count <= 960000 {
        p.audio.append(data)
      } else {
        p.audio.removeAll()
        p.overLimit = true
      }
    }
    if p.failed || p.early != nil { return }
    let count = AVAudioFrameCount(data.count / 2)
    guard
      let format = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
      let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
      let channel = b.int16ChannelData
    else {
      stop("音频格式错误")
      return
    }
    b.frameLength = count
    data.copyBytes(to: UnsafeMutableRawBufferPointer(start: channel[0], count: data.count))
    p.request.append(b)
  }
  private func end() {
    guard let id = current, let p = phrases[id] else { return }
    p.ended = true
    if p.failed {
      commit(id, "")
      return
    }
    if let early = p.early {
      commit(id, early)
      if early.isEmpty && p.audio.isEmpty { status("本机听写提前结束，本句未提交") }
      return
    }
    p.request.endAudio()
    p.timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(4))
      guard !Task.isCancelled else { return }
      self?.commit(id, "")
      if self?.review == false { self?.status("听写超时，本句未提交") }
    }
  }
  private func commit(_ id: Int, _ text: String) {
    guard let p = phrases.removeValue(forKey: id) else { return }
    p.timeout?.cancel()
    p.task?.cancel()
    if current == id {
      current = nil
      draft("")
    }
    if p.overLimit { status("长句沿用本机听写") }
    for (value, audio) in queue.finish(
      id, text: text.trimmingCharacters(in: .whitespacesAndNewlines), audio: p.audio)
    {
      final(value, audio)
    }
  }
}
