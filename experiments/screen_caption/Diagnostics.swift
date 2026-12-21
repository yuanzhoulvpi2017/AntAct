import Foundation

/// Local-only files. Use a separate session directory so two runs never overwrite each other.
final class Diagnostics {
  static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("temp")
  private let base: URL
  private static let files = FileManager.default
  private static let marker = ".antact-session"
  private let session = "antact-" + UUID().uuidString
  private var day = ""
  private var folder: URL?
  private var lastImage: Data?
  private var lastName: String?
  private var previousAnalyzed: String?
  private var pendingImage: String?
  private let timestamp = ISO8601DateFormatter()

  init(base: URL = Diagnostics.root) {
    self.base = base
    timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    timestamp.timeZone = .current
  }

  static func dateKey(_ date: Date) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let ymd = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", ymd.year!, ymd.month!, ymd.day!)
  }

  private static func directory(_ path: URL, create: Bool = false) throws {
    if create && !files.fileExists(atPath: path.path) {
      try files.createDirectory(
        at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    let attr = try files.attributesOfItem(atPath: path.path)
    guard (attr[.type] as? FileAttributeType) == .typeDirectory else {
      throw CocoaError(.fileWriteNoPermission)
    }
  }

  // Only remove our marked session directories, never unrelated files or symlinks.
  @discardableResult
  static func prune(in root: URL, now: Date = Date()) throws -> Bool {
    try directory(root)
    let cutoff = dateKey(Calendar.current.date(byAdding: .day, value: -1, to: now)!)
    var retained = false
    for day in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
      let key = day.lastPathComponent
      guard key.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil,
        (try? directory(day)) != nil
      else { continue }
      for dir in try files.contentsOfDirectory(at: day, includingPropertiesForKeys: nil) {
        guard dir.lastPathComponent.hasPrefix("antact-"), (try? directory(dir)) != nil,
          files.fileExists(atPath: dir.appendingPathComponent(marker).path)
        else { continue }
        if key < cutoff {
          try files.removeItem(at: dir)
        } else {
          retained = true
        }
      }
      if key < cutoff { _ = rmdir(day.path) }  // succeeds only when empty
    }
    return retained
  }

  // One local janitor, no sockets, media or login item. It exits once the last
  // session expires. After reboot the next launch catches up.
  static func expire() throws {
    try directory(root)
    let fd = open(
      root.appendingPathComponent(".expiry.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
    while try prune(in: root) {
      let midnight = Calendar.current.dateInterval(of: .day, for: Date())!.end
      Thread.sleep(forTimeInterval: max(1, min(60, midnight.timeIntervalSinceNow)))
    }
  }

  func start() throws {
    try Self.directory(base, create: true)
    try Self.prune(in: base)
    try log("start", [:])
    let job = Process()
    job.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    job.arguments = ["--expire"]
    job.standardInput = FileHandle.nullDevice
    job.standardOutput = FileHandle.nullDevice
    job.standardError = FileHandle.nullDevice
    try job.run()
  }

  private func location(_ date: Date) throws -> URL {
    let key = Self.dateKey(date)
    if day == key, let folder { return folder }
    let daily = base.appendingPathComponent(key)
    try Self.directory(daily, create: true)
    let dir = daily.appendingPathComponent(session)
    try Self.directory(dir, create: true)
    try Data().write(to: dir.appendingPathComponent(Self.marker))
    folder = dir
    day = key
    lastImage = nil
    lastName = nil
    return dir
  }

  static func wav(_ pcm: Data) -> Data {
    var data = Data()
    func append(_ value: Int, _ bytes: Int) {
      for i in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
    }
    data.append(contentsOf: "RIFF".utf8)
    append(36 + pcm.count, 4)
    data.append(contentsOf: "WAVEfmt ".utf8)
    for (n, size) in [(16, 4), (1, 2), (1, 2), (16000, 4), (32000, 4), (2, 2), (16, 2)] {
      append(n, size)
    }
    data.append(contentsOf: "data".utf8)
    append(pcm.count, 4)
    data.append(pcm)
    return data
  }

  func request(_ id: Int, image: Data?, pcm: Data?, metadata: [String: Any]) throws {
    let date = Date()
    let dir = try location(date)
    let name = String(format: "%06d", id)
    var row = metadata
    row["id"] = id
    pendingImage = nil
    if let image {
      if image != lastImage {
        try image.write(to: dir.appendingPathComponent(name + ".jpg"), options: .withoutOverwriting)
        lastName = name + ".jpg"
        lastImage = image
      }
      row["image"] = lastName
      pendingImage = day + "/" + session + "/" + lastName!
    }
    if let pcm {
      let audioName = name + ".wav"
      try Self.wav(pcm).write(
        to: dir.appendingPathComponent(audioName), options: .withoutOverwriting)
      row["audio"] = audioName
      row["audio_ms"] = pcm.count / 32
      let energy = pcm.withUnsafeBytes { buf in
        buf.bindMemory(to: Int16.self).reduce(0.0) { sum, v in sum + pow(Double(v) / 32768, 2) }
      }
      row["rms"] = sqrt(energy / Double(pcm.count / 2))
    } else {
      row["previous"] = previousAnalyzed
    }
    try log("send", row, date: date)
  }

  func response(_ event: [String: Any], text: String, rtt: Int, first: Int?) throws {
    var row = event
    row["id"] = event["done"]
    row["text"] = text
    row["rtt_ms"] = rtt
    row["first_ms"] = first
    if event["unchanged"] == nil && event["skipped"] == nil { previousAnalyzed = pendingImage }
    try log("reply", row)
  }

  func log(_ kind: String, _ payload: [String: Any], date: Date = Date()) throws {
    var row = payload
    row["time"] = timestamp.string(from: date)
    row["event"] = kind
    var bytes = try JSONSerialization.data(
      withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
    bytes.append(10)
    let path = try location(date).appendingPathComponent("events.jsonl")
    let fd = open(path.path, O_CREAT | O_APPEND | O_WRONLY | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try file.write(contentsOf: bytes)
    try file.close()
  }
}
