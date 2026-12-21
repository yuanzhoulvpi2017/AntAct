import AVFoundation
import Foundation

@main
struct DiagnosticsTest {
  static func main() throws {
    let fm = FileManager.default
    let project = URL(fileURLWithPath: fm.currentDirectoryPath).deletingLastPathComponent()
      .deletingLastPathComponent()
    precondition(Diagnostics.root.path == project.appendingPathComponent("temp").path)
    let base = Diagnostics.root.appendingPathComponent("test-" + UUID().uuidString)
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let now = Date()
    func date(_ diff: Int) -> Date { Calendar.current.date(byAdding: .day, value: diff, to: now)! }
    func day(_ diff: Int) -> URL { base.appendingPathComponent(Diagnostics.dateKey(date(diff))) }
    let logs = Diagnostics(base: base)
    for offset in [-2, -1, 0] { try logs.log("test", [:], date: date(offset)) }
    let foreign = day(-2).appendingPathComponent("unrelated.txt")
    try Data().write(to: foreign)
    let link = day(-2).appendingPathComponent("antact-symlink")
    let dir = try fm.contentsOfDirectory(at: day(0), includingPropertiesForKeys: nil)[0]
    try fm.createSymbolicLink(at: link, withDestinationURL: dir)
    try Diagnostics.prune(in: base, now: now)
    let old = try fm.contentsOfDirectory(atPath: day(-2).path)
    precondition(Set(old) == Set(["antact-symlink", "unrelated.txt"]))
    precondition(fm.fileExists(atPath: dir.path) && fm.fileExists(atPath: day(-1).path))
    let image = Data([1, 2, 3])
    try logs.request(1, image: image, pcm: Data(count: 16000 * 2), metadata: ["split": "pause"])
    try logs.response(["done": 1, "speech_ms": 650], text: "测试", rtt: 220, first: 120)
    try logs.request(2, image: image, pcm: nil, metadata: [:])
    try logs.request(3, image: nil, pcm: Data(count: 3200), metadata: [:])
    let wav = try AVAudioFile(forReading: dir.appendingPathComponent("000001.wav"))
    precondition(wav.length == 16000 && wav.fileFormat.sampleRate == 16000)
    let rows = try String(contentsOf: dir.appendingPathComponent("events.jsonl"), encoding: .utf8)
      .split(separator: "\n").map {
        try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
      }
    precondition(rows.count == 5 && rows[2]["text"] as? String == "测试")
    precondition(rows[1]["audio_ms"] as? Int == 1000 && rows[3]["image"] as? String == "000001.jpg")
    precondition(rows[4]["image"] == nil && rows[4]["audio"] as? String == "000003.wav")
    precondition(!fm.fileExists(atPath: dir.appendingPathComponent("000003.jpg").path))
    print("PASS: WAV, per-request media and reply, two local dates, symlinks, unrelated files")
  }
}
