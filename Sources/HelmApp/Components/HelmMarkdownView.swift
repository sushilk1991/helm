import AppKit
import SwiftUI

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
