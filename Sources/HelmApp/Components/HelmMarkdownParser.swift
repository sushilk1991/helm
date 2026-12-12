import Foundation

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
