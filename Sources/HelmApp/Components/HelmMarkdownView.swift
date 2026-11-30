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
    case horizontalRule
}

// MARK: - Block Parser (line-oriented, tolerant of partial streaming text)

public enum HelmMarkdownParser {
    public static func parse(_ markdown: String) -> [HelmMarkdownBlock] {
        let lines = markdown.components(separatedBy: "\n")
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

        for rawLine in lines {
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
                continue
            }

            if trimmed.hasPrefix("```") {
                flushAll()
                inCode = true
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                codeLanguage = lang.isEmpty ? nil : lang
                continue
            }

            if trimmed.isEmpty {
                flushAll()
                continue
            }

            if isHorizontalRule(trimmed) {
                flushAll()
                blocks.append(.horizontalRule)
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushAll()
                blocks.append(.heading(level: heading.level, text: heading.text))
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph(); flushLists()
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                continue
            }

            if let item = unorderedItem(trimmed) {
                flushParagraph(); flushQuote()
                if !ordered.isEmpty { blocks.append(.orderedList(ordered)); ordered.removeAll() }
                unordered.append(item)
                continue
            }

            if let item = orderedItem(trimmed) {
                flushParagraph(); flushQuote()
                if !unordered.isEmpty { blocks.append(.unorderedList(unordered)); unordered.removeAll() }
                ordered.append(item)
                continue
            }

            flushLists(); flushQuote()
            paragraph.append(trimmed)
        }

        if inCode {
            blocks.append(.code(language: codeLanguage, code: codeLines.joined(separator: "\n")))
        }
        flushAll()
        return blocks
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
        guard (1...3).contains(level) else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        return (level, rest.trimmingCharacters(in: .whitespaces))
    }

    private static func unorderedItem(_ trimmed: String) -> String? {
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            return String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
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
        VStack(alignment: .leading, spacing: 10) {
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
            inlineText(text, font: headingFont(level), color: HelmInk.primary)
                .padding(.top, index == 0 ? 0 : 6)
        case .paragraph(let text):
            inlineText(text, font: HelmType.body(textScale), color: HelmInk.primary)
                .lineSpacing(HelmType.bodyLineSpacing)
        case .unorderedList(let items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .font(HelmType.body(textScale))
                            .foregroundStyle(HelmAccent.primary)
                        inlineText(item, font: HelmType.body(textScale), color: HelmInk.primary)
                            .lineSpacing(HelmType.bodyLineSpacing)
                    }
                }
            }
        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { itemIndex, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(itemIndex + 1).")
                            .font(HelmType.body(textScale))
                            .monospacedDigit()
                            .foregroundStyle(HelmInk.secondary)
                            .frame(minWidth: 22, alignment: .trailing)
                        inlineText(item, font: HelmType.body(textScale), color: HelmInk.primary)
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
                inlineText(text, font: HelmType.body(textScale), color: HelmInk.secondary)
                    .lineSpacing(HelmType.bodyLineSpacing)
            }
        case .horizontalRule:
            Rectangle()
                .fill(HelmSurface.lineStrong)
                .frame(height: 1)
                .padding(.vertical, 4)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return HelmType.display(textScale)
        case 2: return .system(size: 17.5 * textScale, weight: .bold)
        default: return HelmType.heading(textScale)
        }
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

    private func inlineText(_ raw: String, font: Font, color: Color) -> some View {
        Text(styledInline(raw, font: font, color: color))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Inline Markdown via Foundation, then normalized: base font/color, tinted code chips,
    /// and links kept styled but inert so agent output can never navigate the app away.
    private func styledInline(_ raw: String, font: Font, color: Color) -> AttributedString {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        options.failurePolicy = .returnPartiallyParsedIfPossible
        var result = (try? AttributedString(markdown: raw, options: options)) ?? AttributedString(raw)
        result.font = font
        result.foregroundColor = color

        // Inline-code chips only ever apply here (paragraph/heading/list runs).
        // Fenced blocks render through `codeBlock` and never pass through `styledInline`.
        for run in result.runs {
            let range = run.range
            if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                result[range].font = HelmType.code(textScale, weight: .semibold)
                result[range].backgroundColor = HelmSurface.inlineCodeBackground
                result[range].foregroundColor = HelmInk.primary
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
