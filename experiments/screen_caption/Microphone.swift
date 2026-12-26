import AVFoundation
import CoreMedia

// Called serially by the screen stream on the main queue.
final class Microphone {
  private let target = AVAudioFormat(
    commonFormat: .pcmFormatInt16, sampleRate: 16000,
    channels: 1, interleaved: true)!
  private var converter: AVAudioConverter?
  private let inputChannel: Int?
  private var samples = Data()
  private var preRoll = Data()
  private var speech = Data()
  private var loud = 0
  private var quiet = 0
  private var noiseLevel = 0.003
  private var speechLevel = 0.0
  private var pauseSum = 0.0
  private let pauseFrames = 8
  var onVoiceStart: () -> Void = {}
  var onLevel: ((Double) -> Void)?
  var onLivePCM: ((Data, Bool) -> Void)?
  // Opt in to streaming one utterance. Only onPhrase closes it after silence.
  var onSegment: ((Data) -> Void)?
  let maxBytes: Int

  init(maxSeconds: Int = 6, inputChannel: Int? = nil) {
    precondition(maxSeconds > 0)
    maxBytes = 32_000 * maxSeconds
    self.inputChannel = inputChannel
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

  // Use separate onset and release levels for continuous commands. Estimate
  // background from idle frames only, so a sustained vowel cannot raise it.
  private func isVoiced(_ volume: Double) -> Bool {
    guard onSegment != nil else { return volume >= 0.003 }
    if !speaking {
      let onset = max(0.003, noiseLevel * 2.2)
      if volume < onset {
        noiseLevel += 0.2 * (min(volume, 0.008) - noiseLevel)
        return false
      }
      return true
    }
    // A user may start speaking before we have sampled any room tone.
    // Keep a bounded margin relative to recent speech during the pause.
    let release = max(0.003, 1.7 * noiseLevel, min(0.012, 0.14 * speechLevel))
    guard volume >= release else {
      // Use a completed pause to seed the next onset if the room got louder.
      pauseSum += volume
      if quiet + 1 == pauseFrames { noiseLevel = min(0.008, pauseSum / Double(pauseFrames)) }
      return false
    }
    pauseSum = 0
    speechLevel += 0.2 * (volume - speechLevel)
    return true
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
      let next = AVAudioConverter(from: src.format, to: target)
      if let inputChannel {
        guard (0..<Int(src.format.channelCount)).contains(inputChannel) else {
          throw Failure.invalidFormat
        }
        next?.channelMap = [NSNumber(value: inputChannel)]
      }
      converter = next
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
      onLevel?(rms)
      let voiced = isVoiced(rms)
      if discarding {
        quiet = voiced ? 0 : quiet + 1
        if quiet >= pauseFrames {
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
        speechLevel = rms
        pauseSum = 0
        preRoll = Data()
        onVoiceStart()
        onLivePCM?(speech, voiced)
      } else {
        speech.append(block)
        onLivePCM?(block, voiced)
      }
      quiet = voiced ? 0 : quiet + 1
      if quiet < pauseFrames, speech.count >= maxBytes, let onSegment {
        onSegment(split())
      } else if quiet >= pauseFrames || speech.count >= maxBytes {
        discarding = discardClippedTail && quiet < pauseFrames
        onPhrase(speech)
        speech = Data()
        if !discarding { quiet = 0 }
        loud = 0
      }
    }
  }
}
