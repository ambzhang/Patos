import AppKit
import SwiftUI

/// Keep all blocks in one selectable document so links and text selection work across paragraphs.
struct InlineMessageText: NSViewRepresentable {
    let source: String
    let ink: Color
    let accent: Color
    let onIssue: (String) -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    func makeNSView(context: Context) -> MessageTextView {
        let view = MessageTextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.delegate = view
        return view
    }

    func updateNSView(_ view: MessageTextView, context: Context) {
        view.onIssue = onIssue
        let key = RenderKey(source: source, ink: ink, accent: accent, highContrast: contrast == .increased)
        guard view.renderKey != key else { return }
        view.measurement = nil
        view.renderKey = key
        let color = NSColor(accent)
        view.linkTextAttributes = [.foregroundColor: color, .underlineStyle: NSUnderlineStyle.single.rawValue]
        let rendered = MarkdownTypesetter.render(MessageMarkdown.render(source), ink: NSColor(ink), accent: color, highContrast: key.highContrast)
        view.hasTable = rendered.hasTable
        view.textStorage?.setAttributedString(rendered.text)
        view.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MessageTextView, context: Context) -> CGSize? {
        guard let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        let width = max(1, proposal.width ?? 680)
        if let measurement = nsView.measurement, measurement.width == width, container.containerSize.width == width {
            return measurement.size
        }
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        // A table uses the full container width even when its cell text is short.
        let contentWidth = nsView.hasTable ? width : min(width, ceil(used.maxX))
        let size = CGSize(width: contentWidth, height: ceil(used.maxY))
        nsView.measurement = (width, size)
        return size
    }

    struct RenderKey: Equatable {
        let source: String
        let ink: Color
        let accent: Color
        let highContrast: Bool
    }
}

enum MarkdownTypesetter {
    static func render(_ body: AttributedString, ink: NSColor, accent: NSColor, highContrast: Bool)
        -> (text: NSAttributedString, hasTable: Bool) {
        let result = NSMutableAttributedString()
        var tables = [Int: NSTextTable]()
        var seenItems = Set<Int>()
        for (intent, range) in body.runs[\.presentationIntent] {
            let parts = intent?.components ?? []
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            style.paragraphSpacing = 5
            var size: CGFloat = 14
            var bold = false
            var code = false
            var prefix = ""
            var item: (id: Int, ordinal: Int)?
            var cellColumn = 0
            var cellRow = 0
            var endedTableCell = false
            for part in parts {
                switch part.kind {
                case .header(let level):
                    size = [24, 21, 18, 16, 15, 14][min(5, max(0, level - 1))]
                    bold = true
                    style.paragraphSpacingBefore = 6
                case .listItem(let ordinal):
                    if item == nil { item = (part.identity, ordinal) }
                    style.headIndent += 20
                case .orderedList, .unorderedList:
                    if let listItem = item, prefix.isEmpty, seenItems.insert(listItem.id).inserted {
                        prefix = part.kind == .orderedList ? "\(listItem.ordinal). " : "• "
                    }
                case .blockQuote:
                    style.headIndent += 14
                    if !prefix.hasPrefix("▏") { prefix = "▏ " + prefix }
                case .codeBlock:
                    code = true
                    style.headIndent += 8
                    style.lineSpacing = 1
                case .tableCell(let column): cellColumn = column
                case .tableHeaderRow: bold = true
                case .tableRow(let row): cellRow = row
                case .table(let columns):
                    guard columns.indices.contains(cellColumn) else { continue }
                    let table = tables[part.identity] ?? NSTextTable()
                    table.numberOfColumns = columns.count
                    table.collapsesBorders = true
                    table.layoutAlgorithm = .fixedLayoutAlgorithm
                    table.setContentWidth(100, type: .percentageValueType)
                    tables[part.identity] = table
                    let cell = NSTextTableBlock(table: table, startingRow: cellRow, rowSpan: 1,
                                                startingColumn: cellColumn, columnSpan: 1)
                    cell.setContentWidth(100 / CGFloat(columns.count), type: .percentageValueType)
                    cell.setWidth(5, type: .absoluteValueType, for: .padding)
                    cell.setWidth(0.5, type: .absoluteValueType, for: .border)
                    cell.setBorderColor(ink.withAlphaComponent(highContrast ? 0.52 : 0.20))
                    if bold { cell.backgroundColor = accent.withAlphaComponent(highContrast ? 0.16 : 0.055) }
                    switch columns[cellColumn].alignment {
                    case .right: style.alignment = .right
                    case .center: style.alignment = .center
                    default: style.alignment = .left
                    }
                    style.textBlocks = [cell]
                    style.paragraphSpacing = 0
                    endedTableCell = true
                default: break
                }
            }
            style.firstLineHeadIndent = max(0, style.headIndent - (prefix.isEmpty ? 0 : 14))
            let paragraphStart = result.length
            let base: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size), .foregroundColor: ink, .paragraphStyle: style
            ]
            if !prefix.isEmpty { result.append(NSAttributedString(string: prefix, attributes: base)) }
            for run in body[range].runs {
                let inline = run.inlinePresentationIntent ?? []
                let mono = code || inline.contains(.code)
                let weight: NSFont.Weight = bold || inline.contains(.stronglyEmphasized) ? .bold : .regular
                var font = mono ? NSFont.monospacedSystemFont(ofSize: size - 1, weight: weight)
                                : NSFont.systemFont(ofSize: size, weight: weight)
                if inline.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                var attributes = base
                attributes[.font] = font
                if mono { attributes[.backgroundColor] = ink.withAlphaComponent(0.08) }
                if inline.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if let link = run.link {
                    attributes[.link] = link
                    if let file = MessageLocalFile.localURL(link) { attributes[.toolTip] = file.path }
                }
                let text = inline.contains(.softBreak) || inline.contains(.lineBreak) ? "\u{2028}" : String(body[run.range].characters)
                result.append(NSAttributedString(string: text, attributes: attributes))
            }
            // Each text table cell owns its paragraph terminator, including the last cell.
            if endedTableCell || (range.upperBound != body.endIndex &&
                !(code && (result.string as NSString).hasSuffix("\n") && result.length > paragraphStart)) {
                result.append(NSAttributedString(string: "\n", attributes: base))
            }
        }
        return (result, !tables.isEmpty)
    }
}

final class MessageTextView: NSTextView, NSTextViewDelegate {
    var measurement: (width: CGFloat, size: CGSize)?
    var renderKey: InlineMessageText.RenderKey?
    var hasTable = false
    var onIssue: (String) -> Void = { _ in }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL, url.isFileURL else { return false }
        LocalFileAction.open(url, onIssue: onIssue)
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        var point = convert(event.locationInWindow, from: nil)
        point.x -= textContainerOrigin.x
        point.y -= textContainerOrigin.y
        guard let layout = layoutManager, let container = textContainer, let storage = textStorage else { return menu }
        let glyph = layout.glyphIndex(for: point, in: container)
        guard glyph < layout.numberOfGlyphs,
              layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(point),
              let link = storage.attribute(.link, at: layout.characterIndexForGlyph(at: glyph), effectiveRange: nil) as? URL,
              let file = MessageLocalFile.localURL(link) else { return menu }

        let result = menu ?? NSMenu()
        let reveal = NSMenuItem(title: "在 Finder 中显示", action: #selector(revealFile(_:)), keyEquivalent: "")
        reveal.target = self
        reveal.representedObject = file
        if result.numberOfItems > 0 { result.insertItem(.separator(), at: 0) }
        result.insertItem(reveal, at: 0)
        return result
    }

    @objc private func revealFile(_ sender: NSMenuItem) {
        if let file = sender.representedObject as? URL { LocalFileAction.reveal(file, onIssue: onIssue) }
    }
}
