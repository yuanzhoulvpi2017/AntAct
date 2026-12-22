import AVFoundation

// Feed synthetic clips through the same converter and endpointing as the panel.
@main
struct SyntheticSpeech {
  static func main() throws {
    let microphone = Microphone(maxSeconds: 10)
    microphone.onSegment = { _ in
      FileHandle.standardError.write(Data("Expected a single short phrase\n".utf8))
      exit(1)
    }
    for path in CommandLine.arguments.dropFirst() {
      let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
      let format = file.processingFormat
      let samples = AVAudioFrameCount(format.sampleRate / 100)
      let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: samples)!
      var clips = [Data]()
      func feed() throws { try microphone.convert(block) { clips.append($0) } }
      func silence(_ frames: Int) throws {
        block.frameLength = samples
        block.floatChannelData![0].update(repeating: 0, count: Int(samples))
        for _ in 0..<frames { try feed() }
      }
      try silence(40)
      while file.framePosition < file.length {
        try file.read(into: block, frameCount: samples)
        try feed()
      }
      try silence(100)
      guard clips.count == 1, clips[0].count <= microphone.maxBytes else {
        FileHandle.standardError.write(Data("Expected one complete phrase in \(path)\n".utf8))
        exit(1)
      }
      print(clips[0].base64EncodedString())
    }
  }
}
