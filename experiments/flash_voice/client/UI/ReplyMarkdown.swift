import Foundation

/// Parse only assistant output. The original Markdown stays in Dialogue for
/// streaming, continuation and copying. No HTML rendering or remote image loads.
struct ReplyMarkdown {
  struct Block: Identifiable {
    enum Kind: Equatable {
      case paragraph
      case heading(Int)
      case code(String)
      case divider, table
    }
    let id: Int
    var kind: Kind = .paragraph
    var text = AttributedString()
    var marker: String?
    var indent = 0
    var quoted = false
    var columns = [PresentationIntent.TableColumn]()
    var rows = [[AttributedString]]()

    var plain: String {
      switch kind {
      case .divider: return ""
      case .table:
        return rows.map { $0.map { String($0.characters) }.joined(separator: "\t") }
          .joined(separator: "\n")
      default: return String(text.characters)
      }
    }
  }

  private(set) var blocks = [Block]()

  init(_ source: String) {
    guard !source.isEmpty else { return }
    let options = AttributedString.MarkdownParsingOptions(
      allowsExtendedAttributes: false, interpretedSyntax: .full,
      failurePolicy: .returnPartiallyParsedIfPossible)
    guard let parsed = try? AttributedString(markdown: source, options: options) else {
      blocks = [Block(id: 0, text: AttributedString(source))]
      return
    }
    // A fence may arrive on its own, before the first line of code.
    if parsed.characters.isEmpty {
      let start = source.trimmingCharacters(in: .whitespacesAndNewlines)
      if start.hasPrefix("```") || start.hasPrefix("~~~") {
        blocks = [Block(id: 0, kind: .code(""))]
      } else {
        blocks = [Block(id: 0, text: AttributedString(source))]
      }
      return
    }
    var markedItems = Set<Int>()
    for run in parsed.runs {
      let components = run.presentationIntent?.components ?? []
      var block = Block(id: components.first?.identity ?? 0)
      var item: (id: Int, number: Int)?
      var numbered = false
      var row = 0
      var column = 0
      // Foundation lists the innermost intent first, e.g. paragraph, list
      // item, ordered list. Keep a table together instead of flattening cells.
      for intent in components {
        switch intent.kind {
        case .header(let level): block.kind = .heading(level)
        case .blockQuote: block.quoted = true
        case .listItem(let ordinal):
          if item == nil { item = (intent.identity, ordinal) } else { block.indent += 1 }
        case .orderedList: if block.indent == 0 { numbered = true }
        case .codeBlock(let language): block.kind = .code(language ?? "")
        case .thematicBreak: block.kind = .divider
        case .tableCell(let index): column = index
        case .tableRow(let index): row = index
        case .table(let columns):
          block = Block(id: intent.identity, kind: .table, columns: columns)
        default: break
        }
      }
      if blocks.last?.id != block.id {
        if let item, markedItems.insert(item.id).inserted {
          block.marker = numbered ? "\(item.number)." : "•"
        }
        blocks.append(block)
      }

      var piece = AttributedString(String(parsed[run.range].characters))
      if run.imageURL != nil && piece.characters.elementsEqual("\u{fffc}") {
        piece = AttributedString("图片")
      } else if run.inlinePresentationIntent?.contains(.softBreak) == true {
        piece = AttributedString("\n")
      } else {
        piece.inlinePresentationIntent = run.inlinePresentationIntent
      }
      if let url = run.link, let scheme = url.scheme?.lowercased(),
        ["http", "https"].contains(scheme), url.host?.isEmpty == false
      {
        piece.link = url
      }
      let last = blocks.count - 1
      if block.kind == .table {
        guard block.columns.indices.contains(column), row >= 0 else { continue }
        while blocks[last].rows.count <= row {
          blocks[last].rows.append(Array(repeating: AttributedString(), count: block.columns.count))
        }
        blocks[last].rows[row][column].append(piece)
      } else {
        blocks[last].text.append(piece)
      }
    }
  }

  var plainText: String {
    blocks.map { block in
      (block.marker.map { $0 + " " } ?? "") + block.plain
    }.joined(separator: "\n")
  }

  var spokenText: String {
    blocks.compactMap { block in
      if case .code = block.kind { return nil }
      if block.kind == .divider { return nil }
      return block.plain.replacingOccurrences(of: "\t", with: "，")
    }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

// Reparse at speech boundaries with the entire prefix so that code fences
// and multi-line syntax survive arbitrary splits in the model stream.
struct ReplyNarration {
  private var source = ""
  private var spokenCount = 0

  mutating func append(_ delta: String, done: Bool) -> String? {
    source += delta
    guard done || delta.last.map({ "。？！!?\n".contains($0) }) == true else { return nil }
    defer { if done { self = ReplyNarration() } }
    // Wait for the delimiter row before treating a possible table header as speech.
    if !done && source.split(separator: "\n").last?.contains("|") == true { return nil }
    let plain = ReplyMarkdown(source).spokenText
    // An emphasis or link can close *after* the punctuation in a later delta.
    if !done && !source.hasSuffix("\n"),
      let tail = plain.split(separator: "\n").last,
      tail.contains(where: { "*[`_".contains($0) })
    {
      return nil
    }
    let fresh = plain.dropFirst(spokenCount).trimmingCharacters(in: .whitespacesAndNewlines)
    spokenCount = plain.count
    return fresh.isEmpty ? nil : fresh
  }
}
