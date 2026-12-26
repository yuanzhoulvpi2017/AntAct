import AppKit
import SwiftUI

private func copyReply(_ value: String) {
  NSPasteboard.general.clearContents()
  NSPasteboard.general.setString(value, forType: .string)
}

/// Equatable keeps microphone ticks and new turns from reparsing older answers.
struct ReplyView: View, Equatable {
  let source: String
  let ink: Ink

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.ink.dark == rhs.ink.dark && lhs.ink.transparency == rhs.ink.transparency
      && lhs.source == rhs.source
  }

  var body: some View {
    let reply = ReplyMarkdown(source)
    VStack(alignment: .leading, spacing: 7) {
      ForEach(reply.blocks) { block in
        HStack(alignment: .firstTextBaseline, spacing: 7) {
          if let marker = block.marker {
            Text(verbatim: marker).font(.system(size: 14, weight: .medium).monospacedDigit())
              .foregroundStyle(ink.signal).textSelection(.disabled)
          }
          contents(block)
        }
        .padding(.leading, CGFloat(min(block.indent, 6)) * 17 + (block.quoted ? 11 : 0))
        .foregroundStyle(block.quoted ? ink.detail : ink.primary)
        .overlay(alignment: .leading) {
          if block.quoted { Capsule().fill(ink.signal.opacity(0.7)).frame(width: 3) }
        }
      }
    }
    .font(.system(size: 15)).lineSpacing(4)
    .frame(maxWidth: .infinity, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true)
    .textSelection(.enabled)
    .contextMenu {
      Button("复制 Markdown") { copyReply(source) }
      Button("复制纯文本") { copyReply(reply.plainText) }
    }
  }

  private func inline(_ text: AttributedString) -> Text {
    var styled = text
    for run in text.runs where run.inlinePresentationIntent?.contains(.code) == true {
      styled[run.range].font = .system(size: 13, design: .monospaced)
      styled[run.range].backgroundColor = ink.bubble
      styled[run.range].foregroundColor = ink.accent
    }
    return Text(styled)
  }

  @ViewBuilder private func contents(_ block: ReplyMarkdown.Block) -> some View {
    switch block.kind {
    case .paragraph: inline(block.text)
    case .heading(let level):
      inline(block.text)
        .font(.system(size: level == 1 ? 20 : (level == 2 ? 18 : 16), weight: .semibold))
        .foregroundStyle(ink.title).accessibilityAddTraits(.isHeader)
    case .code(let language):
      CodeBox(language: language, code: block.plain, ink: ink)
    case .divider: Rectangle().fill(ink.border).frame(height: 1).padding(.vertical, 3)
    case .table:
      ScrollView(.horizontal) {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
          ForEach(block.rows.indices, id: \.self) { row in
            GridRow {
              ForEach(block.columns.indices, id: \.self) { column in
                let align = block.columns[column].alignment
                inline(block.rows[row][column])
                  .font(.system(size: 13, weight: row == 0 ? .semibold : .regular))
                  .padding(.horizontal, 10).padding(.vertical, 6)
                  .frame(
                    maxWidth: .infinity, maxHeight: .infinity,
                    alignment: align == .right ? .trailing : (align == .center ? .center : .leading)
                  )
              }
            }
            .background(row == 0 ? ink.bubble : Color.clear)
            if row != block.rows.count - 1 {
              Rectangle().fill(ink.border.opacity(0.65)).frame(height: 1)
                .gridCellUnsizedAxes(.horizontal)
            }
          }
        }
        .fixedSize()
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(ink.border.opacity(0.8)))
      }.scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }
  }
}

private struct CodeBox: View {
  let language: String
  let code: String
  let ink: Ink
  @State private var copied = false

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text(verbatim: language.isEmpty ? "代码" : language).lineLimit(1)
        Spacer()
        Button {
          copyReply(code)
          copied = true
        } label: {
          Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
        }.buttonStyle(.plain).help("复制代码")
          .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
          }
      }
      .textSelection(.disabled).font(.system(size: 12, weight: .medium)).foregroundStyle(ink.detail)
      .padding(.horizontal, 10).frame(height: 29).background(ink.bubble)
      ScrollView(.horizontal) {
        Text(verbatim: code.hasSuffix("\n") ? String(code.dropLast()) : code)
          .font(.system(size: 13, design: .monospaced)).lineSpacing(3)
          .fixedSize().padding(.vertical, 8).padding(.horizontal, 10)
      }.scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }
    .background(ink.field.opacity(0.65))
    .clipShape(RoundedRectangle(cornerRadius: 8))
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ink.border.opacity(0.8)))
  }
}
