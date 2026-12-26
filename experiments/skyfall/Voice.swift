import AVFoundation
import Speech

/// Local voice onset invalidates pending actions before dictation finishes.
/// Captured audio is never written to disk or sent to a remote recognizer.
@MainActor final class PilotVoice {
    private let recorder = AXRecorder()
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var generation = 0
    private var finishedInput = false
    private var timeout: Task<Void, Never>?
    private var turn: Int?
    private(set) var active = false
    var onset: () -> Int = { 0 }
    var final: (String?, Int) -> Void = { _, _ in }
    var status: (String) -> Void = { _ in }

    func start() async {
        guard !active else { return }
        active = true
        let token = generation
        status("等待语音权限")
        let auth = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
        guard token == generation, active else { return }
        guard auth == .authorized, let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.supportsOnDeviceRecognition else {
            stop("需要启用本机中文听写并允许语音识别")
            return
        }
        self.recognizer = recognizer
        recorder.onVoiceStart = { [weak self] in self?.begin() }
        recorder.onAudio = { [weak self] data, _, end in self?.append(data, end: end) }
        recorder.onError = { [weak self] reason in self?.stop(reason) }
        recorder.onReady = { [weak self] in self?.status("聆听中") }
        do { try await recorder.start(excluding: 0, withScreen: false) }
        catch { if active { stop(error.localizedDescription) } }
    }

    private func clear() {
        generation += 1
        timeout?.cancel()
        task?.cancel()
        task = nil
        request = nil
        turn = nil
        finishedInput = false
    }

    func stop(_ reason: String = "") {
        active = false
        recorder.stop()
        clear()
        status(reason)
    }

    func discard() { clear() }

    private func begin() {
        guard active, let recognizer else { return }
        clear()
        turn = onset()
        let token = generation
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = false
        request = req
        status("正在听")
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let done = result?.isFinal == true
            DispatchQueue.main.async {
                guard let self, self.generation == token, let id = self.turn else { return }
                if error != nil || (done && !self.finishedInput) {
                    self.stop("听写中断，任务已暂停")
                } else if done {
                    self.clear()
                    self.status("聆听中")
                    self.final(text, id)
                }
            }
        }
    }

    private func append(_ pcm: Data, end: Bool) {
        guard let request else { return }
        let count = AVAudioFrameCount(pcm.count / 2)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                         channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let channel = buffer.int16ChannelData else { stop("音频格式错误"); return }
        buffer.frameLength = count
        pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: channel[0], count: pcm.count))
        request.append(buffer)
        if end {
            finishedInput = true
            request.endAudio()
            status("转写中")
            let token = generation
            timeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard let self, token == self.generation else { return }
                self.stop("转写超时，任务已暂停")
            }
        }
    }
}
