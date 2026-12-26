import AVFoundation

@main
struct AudioTest {
  static func testRoomTone() throws {
    let mic = Microphone(maxSeconds: 10)
    let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    let frame = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
    frame.frameLength = 1600
    var starts = 0, ends = [Int]()
    mic.onVoiceStart = { starts += 1 }
    mic.onSegment = { _ in preconditionFailure("Room noise prolonged a short command") }
    func feed(_ frames: Int, _ level: Float) throws {
      for _ in 0..<frames {
        frame.floatChannelData![0].update(repeating: level, count: 1600)
        try mic.convert(frame) { ends.append($0.count / 3200) }
      }
    }
    // Speech can start immediately. The background level exceeds the old
    // fixed threshold, including after the command has ended.
    try feed(35, 0.04)
    try feed(7, 0.004)
    precondition(mic.speaking && ends.isEmpty)
    try feed(1, 0.004)
    precondition(!mic.speaking && ends == [43])
    for _ in 0..<40 {
      try feed(1, 0.0032)
      try feed(1, 0.0046)
    }
    precondition(starts == 1 && !mic.speaking)
    try feed(10, 0.05)
    try feed(6, 0.0036)
    try feed(11, 0.04)
    try feed(40, 0.004)
    precondition(starts == 2 && ends == [43, 38] && !mic.speaking)
    // A quieter room should still allow quiet speech. A louder background
    // after the next phrase must not immediately start a phantom phrase.
    try feed(20, 0.0004)
    try feed(12, 0.004)
    try feed(10, 0.0004)
    try feed(20, 0.06)
    try feed(100, 0.005)
    precondition(starts == 4 && ends.count == 4 && !mic.speaking)
    print("PASS background above 0.003, pauses, soft speech, changing room tone")
  }

  static func testSegments() throws {
    let mic = Microphone(maxSeconds: 10)
    let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    let frame = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
    frame.frameLength = 1600
    var starts = 0, parts = [Data](), ends = [Data]()
    var live = Data(), levels = 0
    mic.onLevel = { _ in levels += 1 }
    mic.onLivePCM = { pcm, _ in live.append(pcm) }
    mic.onVoiceStart = { starts += 1 }
    mic.onSegment = { parts.append($0) }
    func feed(_ n: Int, _ amplitude: Float) throws {
      for i in 0..<1600 { frame.floatChannelData![0][i] = amplitude }
      for _ in 0..<n { try mic.convert(frame) { ends.append($0) } }
    }
    // The eighth quiet frame lands exactly on the former rejection boundary.
    try feed(92, 0.1)
    precondition(live.count == 92 * 3200 && levels == 92 && ends.isEmpty)
    try feed(8, 0)
    precondition(parts.isEmpty && ends.map(\.count) == [320000])
    try feed(75, 0.1)
    try feed(1, 0)
    try feed(24, 0.2)
    precondition(parts.map(\.count) == [76 * 3200] && mic.speaking && ends.count == 1)
    try feed(178, 0.3)
    try feed(7, 0)
    precondition(parts.count == 3 && ends.count == 1 && starts == 2)
    try feed(1, 0)
    precondition(!mic.speaking && ends.count == 2)
    precondition(parts.allSatisfy { $0.count <= 320000 && $0.count % 3200 == 0 })
    precondition(parts.reduce(ends[1].count) { $0 + $1.count } == 286 * 3200)
    precondition(live == ends[0] + parts.reduce(Data(), +) + ends[1])
    // Speech stops just before the cap, with only one quiet frame still due.
    try feed(93, 0.1)
    try feed(7, 0)
    precondition(mic.speaking && parts.count == 4)
    try feed(1, 0)
    precondition(ends.count == 3 && parts[3].count + ends[2].count == 101 * 3200)
    try feed(10, 0.1)
    try feed(8, 0)
    precondition(ends.count == 4 && starts == 4 && ends[3].count == 18 * 3200)
    print("PASS long speech, exact boundary, silence across split, next utterance")
  }

  static func main() throws {
    try testRoomTone()
    try testSegments()
    for hz in [16000.0, 44100.0, 48000.0] {
      let mic = Microphone()
      let format = AVAudioFormat(standardFormatWithSampleRate: hz, channels: 1)!
      let size = AVAudioFrameCount(hz / 100)
      let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: size)!
      buf.frameLength = size
      var lengths = [Int]()
      func feed(_ frames: Int, tone: Bool) throws {
        let data = buf.floatChannelData![0]
        for i in 0..<Int(size) {
          data[i] = tone ? Float(0.12 * sin(2 * .pi * 400 * Double(i) / hz)) : 0
        }
        for _ in 0..<frames {
          try mic.convert(buf) { pcm in
            precondition(pcm.count.isMultiple(of: 3200))
            lengths.append(pcm.count / 3200)
          }
        }
      }
      try feed(100, tone: false)
      precondition(lengths.isEmpty)
      try feed(120, tone: true)
      try feed(60, tone: false)
      precondition(lengths.isEmpty && mic.speaking)
      try feed(40, tone: false)
      precondition(lengths.count == 1 && !mic.speaking)
      try feed(2800, tone: true)
      try feed(100, tone: false)
      precondition(lengths.count == 6 && lengths.max() == 60 && !mic.speaking)
      precondition((321...322).contains(mic.chunks))
      mic.discardClippedTail = true
      try feed(750, tone: true)
      try feed(110, tone: false)
      precondition(lengths.count == 7 && lengths.last == 60)
      try feed(80, tone: true)
      try feed(110, tone: false)
      precondition(lengths.count == 8 && lengths.last! < 60)
      print("PASS", hz, mic.chunks, lengths)
    }
  }
}
