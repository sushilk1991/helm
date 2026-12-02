import AppKit
import SwiftUI

// MARK: - Block Model

public enum HelmMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case unorderedList([String])
    case orderedList([String])
    case code(language: String?, code: String)
    case blockquote(String)
    case table(headers: [String], rows: [[String]])
    case horizontalRule
}

// MARK: - Block Parser (line-oriented, supports GFM tables, H1-H6, nested bullets, tolerant of partial streaming text)

public enum HelmMarkdownParser {
    public static func parse(_ markdown: String) -> [HelmMarkdownBlock] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [HelmMarkdownBlock] = []
        var paragraph: [String] = []
        var unordered: [String] = []
        var ordered: [String] = []
        var quote: [String] = []
        var inCode = false
        var codeLanguage: String?
        var codeLines: [String] = []

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            paragraph.removeAll()
        }
        func flushLists() {
            if !unordered.isEmpty { blocks.append(.unorderedList(unordered)); unordered.removeAll() }
            if !ordered.isEmpty { blocks.append(.orderedList(ordered)); ordered.removeAll() }
        }
        func flushQuote() {
            guard !quote.isEmpty else { return }
            blocks.append(.blockquote(quote.joined(separator: "\n")))
            quote.removeAll()
        }
        func flushAll() { flushParagraph(); flushLists(); flushQuote() }

        var i = 0
        while i < lines.count {
            let rawLine = lines[i]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if inCode {
                if trimmed.hasPrefix("```") {
                    blocks.append(.code(language: codeLanguage, code: codeLines.joined(separator: "\n")))
                    inCode = false
                    codeLanguage = nil
                    codeLines.removeAll()
                } else {
                    codeLines.append(rawLine)
                }
                i += 1
                continue
            }

            if trimmed.hasPrefix("```") {
                flushAll()
                inCode = true
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                codeLanguage = lang.isEmpty ? nil : lang
                i += 1
                continue
            }

            if trimmed.isEmpty {
                flushAll()
                i += 1
                continue
            }

            // GFM Pipe Table: header line + delimiter line (`| --- | --- |`) + 0+ body rows
            if i + 1 < lines.count,
               trimmed.contains("|"),
               isTableDelimiterLine(lines[i + 1].trimmingCharacters(in: .whitespaces)) {
                let headers = splitTableRow(trimmed)
                if headers.count >= 2 {
                    flushAll()
                    var rows: [[String]] = []
                    var j = i + 2
                    while j < lines.count {
                        let rowTrimmed = lines[j].trimmingCharacters(in: .whitespaces)
                        guard !rowTrimmed.isEmpty, rowTrimmed.contains("|"), !rowTrimmed.hasPrefix("```") else {
                            break
                        }
                        var cells = splitTableRow(rowTrimmed)
                        if cells.count < headers.count {
                            cells.append(contentsOf: Array(repeating: "", count: headers.count - cells.count))
                        } else if cells.count > headers.count {
                            cells = Array(cells.prefix(headers.count))
                        }
                        rows.append(cells)
                        j += 1
                    }
                    blocks.append(.table(headers: headers, rows: rows))
                    i = j
                    continue
                }
            }

            if isHorizontalRule(trimmed) {
                flushAll()
                blocks.append(.horizontalRule)
                i += 1
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushAll()
                blocks.append(.heading(level: heading.level, text: heading.text))
                i += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph(); flushLists()
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                i += 1
                continue
            }

            if let item = unorderedItem(rawLine: rawLine, trimmed: trimmed) {
                flushParagraph(); flushQuote()
                if !ordered.isEmpty { blocks.append(.orderedList(ordered)); ordered.removeAll() }
                unordered.append(item)
                i += 1
                continue
            }

            if let item = orderedItem(trimmed) {
                flushParagraph(); flushQuote()
                if !unordered.isEmpty { blocks.append(.unorderedList(unordered)); unordered.removeAll() }
                ordered.append(item)
                i += 1
                continue
            }

            flushLists(); flushQuote()
            paragraph.append(trimmed)
            i += 1
        }

        if inCode {
            blocks.append(.code(language: codeLanguage, code: codeLines.joined(separator: "\n")))
        }
        flushAll()
        return blocks
    }

    private static func isTableDelimiterLine(_ trimmed: String) -> Bool {
        guard trimmed.contains("-") && trimmed.contains("|") else { return false }
        let stripped = trimmed
            .trimmingCharacters(in: CharacterSet(charactersIn: "| "))
        guard !stripped.isEmpty else { return false }
        let cells = stripped.split(separator: "|", omittingEmptySubsequences: false)
        guard cells.count >= 2 else { return false }
        for cell in cells {
            let c = cell.trimmingCharacters(in: .whitespaces)
            guard !c.isEmpty else { return false }
            let core = c.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard core.count >= 2, core.allSatisfy({ $0 == "-" }) else { return false }
        }
        return true
    }

    private static func splitTableRow(_ trimmed: String) -> [String] {
        var line = trimmed
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|") && !line.hasSuffix("\\|") { line.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in line {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3 else { return false }
        return Set(compact) == ["-"] || Set(compact) == ["*"] || Set(compact) == ["_"]
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var level = 0
        for ch in trimmed {
            if ch == "#" { level += 1 } else { break }
        }
        guard (1...6).contains(level) else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        return (level, rest.trimmingCharacters(in: .whitespaces))
    }

    private static func unorderedItem(rawLine: String, trimmed: String) -> String? {
        let leadingSpaces = rawLine.prefix(while: { $0 == " " || $0 == "\t" }).count
        let indentPrefix = leadingSpaces >= 2 ? "  " : ""
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            return indentPrefix + String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        if trimmed == "-" || trimmed == "*" { return "" }
        return nil
    }

    private static func orderedItem(_ trimmed: String) -> String? {
        var digits = ""
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex, trimmed[idx].isNumber {
            digits.append(trimmed[idx])
            idx = trimmed.index(after: idx)
        }
        guard !digits.isEmpty, idx < trimmed.endIndex else { return nil }
        guard trimmed[idx] == "." || trimmed[idx] == ")" else { return nil }
        let after = trimmed.index(after: idx)
        guard after < trimmed.endIndex, trimmed[after] == " " else { return nil }
        return String(trimmed[trimmed.index(after: after)...]).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - View

public struct HelmMarkdownView: View {
    public let markdown: String
    /// Agent names whose `@Name` mentions render with an accent tint.
    public let highlightedMentions: [String]

    @Environment(\.helmTextScale) private var textScale
    @State private var copiedCodeID: Int?

    public init(_ markdown: String, highlightedMentions: [String] = []) {
        self.markdown = markdown
        self.highlightedMentions = highlightedMentions
    }

    public var body: some View {
        let blocks = HelmMarkdownParser.parse(markdown)
        VStack(alignment: .leading, spacing: 11) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                blockView(block, index: index)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockView(_ block: HelmMarkdownBlock, index: Int) -> some View {
        switch block {
        case .heading(let level, let text):
            inlineText(text, baseSize: headingSize(level), baseWeight: headingWeight(level), color: HelmInk.primary)
                .padding(.top, index == 0 ? 0 : (level <= 2 ? 10 : 6))
        case .paragraph(let text):
            inlineText(text, baseSize: 14.0 * textScale, baseWeight: .regular, color: HelmInk.primary)
                .lineSpacing(HelmType.bodyLineSpacing)
        case .unorderedList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, rawItem in
                    let isNested = rawItem.hasPrefix("  ")
                    let item = isNested ? String(rawItem.dropFirst(2)) : rawItem
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(isNested ? "◦" : "•")
                            .font(HelmType.body(textScale))
                            .foregroundStyle(isNested ? HelmInk.secondary : HelmAccent.primary)
                        inlineText(item, baseSize: 14.0 * textScale, baseWeight: .regular, color: HelmInk.primary)
                            .lineSpacing(HelmType.bodyLineSpacing)
                    }
                    .padding(.leading, isNested ? 18 : 2)
                }
            }
        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { itemIndex, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(itemIndex + 1).")
                            .font(HelmType.body(textScale))
                            .monospacedDigit()
                            .foregroundStyle(HelmInk.secondary)
                            .frame(minWidth: 22, alignment: .trailing)
                        inlineText(item, baseSize: 14.0 * textScale, baseWeight: .regular, color: HelmInk.primary)
                            .lineSpacing(HelmType.bodyLineSpacing)
                    }
                }
            }
        case .code(let language, let code):
            codeBlock(language: language, code: code, id: index)
        case .blockquote(let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(HelmAccent.primary.opacity(0.55))
                    .frame(width: 3)
                inlineText(text, baseSize: 14.0 * textScale, baseWeight: .regular, color: HelmInk.secondary)
                    .lineSpacing(HelmType.bodyLineSpacing)
            }
            .padding(.vertical, 2)
        case .table(let headers, let rows):
            tableBlock(headers: headers, rows: rows)
        case .horizontalRule:
            Rectangle()
                .fill(HelmSurface.lineStrong)
                .frame(height: 1)
                .padding(.vertical, 6)
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return 20.0 * textScale
        case 2: return 17.0 * textScale
        case 3: return 15.2 * textScale
        default: return 14.0 * textScale
        }
    }

    private func headingWeight(_ level: Int) -> Font.Weight {
        switch level {
        case 1, 2: return .bold
        default: return .semibold
        }
    }

    private func tableBlock(headers: [String], rows: [[String]]) -> some View {
        let colCount = max(1, headers.count)
        let colWidth: CGFloat = colCount <= 3 ? 210 : (colCount == 4 ? 175 : 155)

        return ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                // Header Row
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { colIdx, header in
                        inlineText(header, baseSize: 12.5 * textScale, baseWeight: .semibold, color: HelmInk.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .frame(minWidth: colWidth, maxWidth: colWidth + 90, alignment: .leading)
                        if colIdx < headers.count - 1 {
                            Rectangle().fill(HelmSurface.line).frame(width: 1)
                        }
                    }
                }
                .background(HelmSurface.well)

                Rectangle().fill(HelmSurface.lineStrong).frame(height: 1)

                // Body Rows
                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.offset) { colIdx, cell in
                            inlineText(cell, baseSize: 12.8 * textScale, baseWeight: .regular, color: HelmInk.primary)
                                .lineSpacing(3)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(minWidth: colWidth, maxWidth: colWidth + 90, alignment: .leading)
                            if colIdx < row.count - 1 {
                                Rectangle().fill(HelmSurface.line.opacity(0.6)).frame(width: 1)
                            }
                        }
                    }
                    .background(rowIdx.isMultiple(of: 2) ? HelmSurface.elevated : HelmSurface.well.opacity(0.42))

                    if rowIdx < rows.count - 1 {
                        Rectangle().fill(HelmSurface.line).frame(height: 1)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous)
                    .strokeBorder(HelmSurface.lineStrong, lineWidth: 1)
            )
        }
        .padding(.vertical, 2)
    }

    private func codeBlock(language: String?, code: String, id: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language?.isEmpty == false ? language! : "code")
                    .font(HelmType.meta(textScale, weight: .medium))
                    .foregroundStyle(HelmInk.secondary)
                Spacer(minLength: 8)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copiedCodeID = id
                } label: {
                    Label(copiedCodeID == id ? "Copied" : "Copy", systemImage: copiedCodeID == id ? "checkmark" : "doc.on.doc")
                        .font(HelmType.meta(textScale, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(copiedCodeID == id ? HelmSemantic.steady : HelmInk.secondary)
                .accessibilityLabel("Copy code")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            Rectangle().fill(HelmSurface.line).frame(height: 1)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code.isEmpty ? " " : code)
                    .font(HelmType.code(textScale))
                    .foregroundStyle(HelmInk.primary)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous)
                .strokeBorder(HelmSurface.line, lineWidth: 1)
        )
    }

    private func inlineText(_ raw: String, baseSize: CGFloat, baseWeight: Font.Weight, color: Color) -> some View {
        Text(styledInline(raw, baseSize: baseSize, baseWeight: baseWeight, color: color))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Inline Markdown via Foundation, preserving **bold**, *italic*, and `code` intents cleanly,
    /// while keeping links styled but inert so agent output can never navigate the app away.
    private func styledInline(_ raw: String, baseSize: CGFloat, baseWeight: Font.Weight, color: Color) -> AttributedString {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        options.failurePolicy = .returnPartiallyParsedIfPossible
        var result = (try? AttributedString(markdown: raw, options: options)) ?? AttributedString(raw)
        result.foregroundColor = color

        for run in result.runs {
            let range = run.range
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                result[range].font = .system(size: max(11, baseSize - 1.2), weight: .medium, design: .monospaced)
                result[range].backgroundColor = HelmSurface.inlineCodeBackground
                result[range].foregroundColor = HelmInk.primary
            } else {
                let isBold = intent.contains(.stronglyEmphasized) || baseWeight == .bold || baseWeight == .semibold
                let isItalic = intent.contains(.emphasized)
                var f = Font.system(size: baseSize, weight: isBold ? .semibold : baseWeight)
                if isItalic { f = f.italic() }
                result[range].font = f
            }
            if run.link != nil {
                result[range].link = nil
                result[range].foregroundColor = HelmAccent.primary
                result[range].underlineStyle = .single
            }
        }
        if !highlightedMentions.isEmpty {
            let plain = String(result.characters)
            for name in highlightedMentions {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let firstWord = trimmed.split(separator: " ").first.map(String.init) ?? trimmed
                for needle in Array(Set(["@" + trimmed, "@" + firstWord])) {
                    var searchStart = plain.startIndex
                    while let r = plain.range(of: needle, options: .caseInsensitive, range: searchStart..<plain.endIndex) {
                        if let attrRange = Range(r, in: result) {
                            result[attrRange].foregroundColor = HelmAccent.primary
                            result[attrRange].backgroundColor = HelmAccent.primarySoft
                        }
                        searchStart = r.upperBound
                    }
                }
            }
        }
        return result
    }
}
