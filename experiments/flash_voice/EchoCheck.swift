import AVFoundation

// Only compiled for --check-echo. No speech recognizer, recording files or network.
// Open the inputs sequentially. A second engine can inherit the duplex device.
@main @MainActor struct EchoCheck {
  static func power(_ levels: ArraySlice<Double>) -> Double {
    let mean = levels.reduce(0) { $0 + $1 * $1 } / Double(levels.count)
    return 10 * log10(max(1e-10, mean))
  }

  static func measure(_ mode: VoiceInput.Mode) async throws -> Double? {
    let input = VoiceInput()
    var levels = [Double]()
    var starts = 0
    var failed = false
    input.onLevel = { levels.append($0) }
    input.onVoiceStart = { starts += 1 }
    input.onError = {
      failed = true
      print($0)
    }
    input.start(mode)
    defer { input.stop() }
    for _ in 0..<55 {
      if failed || levels.count >= 10 { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    guard input.mode == mode, levels.count >= 10 else {
      print("无法启动指定的收音模式")
      return nil
    }
    if mode == .standard && !levels.contains(where: { $0 > 0 }) {
      print("普通收音全零，未朗读。请检查系统输入。")
      return nil
    }
    let sample = Process()
    sample.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    sample.arguments = ["-v", "Tingting", "回声测试"]
    let begin = levels.count
    let priorStarts = starts
    try sample.run()
    defer { if sample.isRunning { sample.terminate() } }
    for _ in 0..<40 {
      if !sample.isRunning { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    try await Task.sleep(for: .milliseconds(400))
    guard !sample.isRunning, sample.terminationStatus == 0,
      input.mode == mode, levels.count >= begin + 10
    else {
      print("播放或采集未完整结束")
      return nil
    }
    let before = power(levels[..<begin].suffix(6))
    let during = power(levels[begin...])
    print(
      mode == .standard ? "普通收音" : "消回声",
      String(format: "环境 %.1f dBFS  朗读 %.1f dBFS", before, during),
      "触发 \(starts - priorStarts) 次")
    guard levels.contains(where: { $0 > 0 }) else {
      print("全程无信号，无法判断效果")
      return nil
    }
    if mode == .standard && during - before < 6 {
      print("普通收音未测到明显外放声，无法判断效果")
      return nil
    }
    return during
  }

  static func main() async throws {
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
      print("请先允许终端访问麦克风")
      exit(1)
    }
    guard let raw = try await measure(.standard),
      let processed = try await measure(.processed)
    else { exit(1) }
    print(String(format: "两次朗读期间的收音电平差（普通减消回声） %.1f dB", raw - processed))
  }
}
