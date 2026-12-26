import AVFoundation
import AppKit
import ApplicationServices
import Speech

/// Reading status is always silent. Only a click in Settings can request
/// desktop access. The desktop worker cannot operate System Settings.
enum SystemPermission: String, CaseIterable {
  case accessibility = "辅助功能"
  case screen = "屏幕录制"
  case microphone = "麦克风"
  case speech = "语音识别"

  static let desktop: [Self] = [.accessibility, .screen]

  enum Status {
    case granted, requestable, needsSettings
  }

  var status: Status {
    switch self {
    case .accessibility:
      return AXIsProcessTrusted() && CGPreflightPostEventAccess() ? .granted : .requestable
    case .screen:
      return CGPreflightScreenCaptureAccess() ? .granted : .requestable
    case .microphone:
      switch AVCaptureDevice.authorizationStatus(for: .audio) {
      case .authorized: return .granted
      case .notDetermined: return .requestable
      default: return .needsSettings
      }
    case .speech:
      switch SFSpeechRecognizer.authorizationStatus() {
      case .authorized: return .granted
      case .notDetermined: return .requestable
      default: return .needsSettings
      }
    }
  }

  var granted: Bool { status == .granted }

  var settingsURL: URL {
    let pane: String
    switch self {
    case .accessibility: pane = "Accessibility"
    case .screen: pane = "ScreenCapture"
    case .microphone: pane = "Microphone"
    case .speech: pane = "SpeechRecognition"
    }
    return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane)!
  }

  @MainActor func request() async {
    guard status == .requestable else { return }
    switch self {
    case .accessibility:
      if AXIsProcessTrusted() {
        _ = CGRequestPostEventAccess()
      } else {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
      }
    case .screen:
      _ = CGRequestScreenCaptureAccess()
    case .microphone:
      _ = await AVCaptureDevice.requestAccess(for: .audio)
    case .speech:
      await withCheckedContinuation { done in
        SFSpeechRecognizer.requestAuthorization { _ in done.resume() }
      }
    }
  }
}
