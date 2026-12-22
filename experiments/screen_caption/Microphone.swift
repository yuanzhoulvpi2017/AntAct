import AVFoundation
import CoreMedia

// Called serially by the screen stream on the main queue.
final class Microphone {
  private let target = AVAudioFormat(
    commonFormat: .pcmFormatInt16, sampleRate: 16000,
    channels: 1, interleaved: true)!
  private var converter: AVAudioConverter?
  private var samples = Data()
  private var preRoll = Data()
  private var speech = Data()
  private var loud = 0
  private var quiet = 0
  var onVoiceStart: () -> Void = {}
  // Opt in to streaming one utterance. Only onPhrase closes it after silence.
  var onSegment: ((Data) -> Void)?
  let maxBytes: Int

  init(maxSeconds: Int = 6) {
    precondition(maxSeconds > 0)
    maxBytes = 32_000 * maxSeconds
  }
  // A suffix of a clipped voice command must not become a new command.
  var discardClippedTail = false
  private var discarding = false
  private let bytes = 3200
  private(set) var chunks = 0
  private(set) var rms = 0.0
  var speaking: Bool { !speech.isEmpty }

  enum Failure: Error { case invalidFormat, conversion }

  private func level(_ block: Data) -> Double {
    block.withUnsafeBytes { raw in
      let energy = raw.bindMemory(to: Int16.self).reduce(0.0) { sum, v in
        let x = Double(v) / 32768
        return sum + x * x
      }
      return sqrt(energy / 1600)
    }
  }

  // Prefer a quiet boundary. Retain enough audio for a meaningful final
  // segment even if the end-of-speech pause has already started.
  private func split() -> Data {
    let frames = speech.count / bytes
    var cut = frames * 4 / 5
    var lowest = Double.infinity
    for i in (frames * 7 / 10)..<(frames * 85 / 100) {
      let start = speech.startIndex + i * bytes
      let volume = level(speech[start..<(start + bytes)])
      if volume <= lowest { lowest = volume; cut = i + 1 }
    }
    let part = Data(speech.prefix(cut * bytes))
    speech = Data(speech.dropFirst(part.count))
    return part
  }

  func accept(_ sample: CMSampleBuffer, onPhrase: (Data) -> Void) throws {
    guard let desc = sample.formatDescription,
      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc),
      let format = AVAudioFormat(streamDescription: asbd),
      sample.numSamples > 0, format.sampleRate > 0,
      let src = AVAudioPCMBuffer(
        pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples))
    else { throw Failure.invalidFormat }
    src.frameLength = src.frameCapacity
    guard
      CMSampleBufferCopyPCMDataIntoAudioBufferList(
        sample, at: 0, frameCount: Int32(sample.numSamples), into: src.mutableAudioBufferList
      ) == noErr
    else { throw Failure.conversion }
    try convert(src, onPhrase: onPhrase)
  }

  func convert(_ src: AVAudioPCMBuffer, onPhrase: (Data) -> Void) throws {
    if converter?.inputFormat != src.format {
      converter = AVAudioConverter(from: src.format, to: target)
    }
    let count = ceil(Double(src.frameLength) * target.sampleRate / src.format.sampleRate)
    guard let converter,
      let dst = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(count) + 128)
    else { throw Failure.invalidFormat }
    var supplied = false
    var error: NSError?
    let result = converter.convert(to: dst, error: &error) { _, status in
      if supplied {
        status.pointee = .noDataNow
        return nil
      }
      supplied = true
      status.pointee = .haveData
      return src
    }
    guard result != .error, let pcm = dst.int16ChannelData else { throw Failure.conversion }
    samples.append(Data(bytes: pcm[0], count: Int(dst.frameLength) * 2))
    while samples.count >= bytes {
      let block = Data(samples.prefix(bytes))
      samples.removeFirst(bytes)
      chunks += 1
      rms = level(block)
      let voiced = rms >= 0.003
      if discarding {
        quiet = voiced ? 0 : quiet + 1
        if quiet >= 8 {
          quiet = 0
          discarding = false
        }
        continue
      }
      if !speaking {
        preRoll.append(block)
        if preRoll.count > 5 * bytes { preRoll.removeFirst(bytes) }
        loud = voiced ? loud + 1 : 0
        guard loud >= 2 else { continue }
        speech = preRoll
        preRoll = Data()
        onVoiceStart()
      } else {
        speech.append(block)
      }
      quiet = voiced ? 0 : quiet + 1
      if quiet < 8, speech.count >= maxBytes, let onSegment {
        onSegment(split())
      } else if quiet >= 8 || speech.count >= maxBytes {
        discarding = discardClippedTail && quiet < 8
        onPhrase(speech)
        speech = Data()
        if !discarding { quiet = 0 }
        loud = 0
      }
    }
  }
}
