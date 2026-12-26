import Foundation

/// AppKit screen coordinates, in points. Keep the requested top left even when
/// expanding near the Dock temporarily pushes the window up.
struct PanelLayout: Codable, Equatable {
  static let cornerRadius: CGFloat = 22
  static let compact = CGSize(width: 548, height: 230)
  static let minimum = CGSize(width: 456, height: 230)
  static let tall: CGFloat = 514
  private(set) var topLeft: CGPoint?
  private var width = compact.width
  private var shortHeight = compact.height
  private var longHeight = tall
  var expanded = false

  init() {}

  static func load(from defaults: UserDefaults?) -> Self {
    guard let data = defaults?.data(forKey: "panelLayout"),
      let saved = try? JSONDecoder().decode(Self.self, from: data)
    else { return Self() }
    return saved
  }

  func save(to defaults: UserDefaults?) {
    defaults?.set(try? JSONEncoder().encode(self), forKey: "panelLayout")
  }

  mutating func moved(to frame: CGRect) {
    topLeft = CGPoint(x: frame.minX, y: frame.maxY)
  }

  mutating func resized(to frame: CGRect) {
    moved(to: frame)
    width = frame.width
    expanded = frame.height >= (Self.compact.height + Self.tall) / 2
    if expanded { longHeight = frame.height } else { shortHeight = frame.height }
  }

  /// The first visible frame is the fallback if a monitor was unplugged.
  func frame(in screens: [CGRect]) -> CGRect {
    let height = expanded ? longHeight : shortHeight
    let fallback = screens.first ?? CGRect(origin: .zero, size: Self.compact)
    let desired = CGRect(
      x: topLeft?.x ?? fallback.midX - width / 2,
      y: topLeft.map { $0.y - height } ?? fallback.midY - height / 2,
      width: width, height: height)
    var screen = fallback
    var overlap: CGFloat = 0
    // The title bar stays on the same monitor when growing toward a display
    // below this one, even if most of the expanded panel would land there.
    let header = CGRect(x: desired.minX, y: desired.maxY - 44, width: width, height: 44)
    for candidate in screens {
      let shared = candidate.intersection(header)
      guard !shared.isNull else { continue }
      let area = shared.width * shared.height
      if area > overlap {
        screen = candidate
        overlap = area
      }
    }
    let w = min(screen.width, max(width, Self.minimum.width))
    let h = min(screen.height, max(height, Self.minimum.height))
    let x = overlap > 0 ? desired.minX : screen.midX - w / 2
    let y = overlap > 0 ? desired.maxY - h : screen.midY - h / 2
    return CGRect(
      x: max(screen.minX, min(x, screen.maxX - w)),
      y: max(screen.minY, min(y, screen.maxY - h)), width: w, height: h)
  }
}
