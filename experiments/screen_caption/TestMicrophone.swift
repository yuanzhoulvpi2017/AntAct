import AVFoundation

@main
struct AudioTest {
  static func main() throws {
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
