import Vision

/// Keep private selectors out of remote screenshots. Identify UI labels on
/// the Mac only. No OCR output, identifiers or text enter the model or trace.
enum SurfacePrivacy {
  static func protected(_ label: String) -> Bool {
    let text = label.lowercased().filter { !$0.isWhitespace }
    return ["签名", "簽名", "signature", "密码", "密碼", "password", "passcode",
            "验证码", "驗證碼", "verificationcode", "apikey", "私钥", "privatekey"]
      .contains(where: text.contains)
  }

  static func permitsPopup(_ image: CGImage) -> Bool {
    let read = VNRecognizeTextRequest()
    read.recognitionLevel = .accurate
    read.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    read.usesLanguageCorrection = false
    do {
      try VNImageRequestHandler(cgImage: image, options: [:]).perform([read])
    } catch {
      return false
    }
    guard let results = read.results else { return false }
    return !results.contains { observation in
      observation.topCandidates(2).contains { protected($0.string) }
    }
  }
}
