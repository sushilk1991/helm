import SwiftUI

/// Use the same block boundaries as the Mac, with text and tables sized for a phone.
struct RemoteMarkdown: View, Equatable {
    let source: String
    @Environment(\.openURL) private var openURL
    @State private var destination: URL?
    @State private var pages = 1
    @ScaledMetric(relativeTo: .subheadline) private var columnWidth = 124

    init(_ source: String) { self.source = source }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source
    }

    static func inline(_ text: String, links: Bool = true) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        guard var value = try? AttributedString(markdown: text, options: options) else { return Text(verbatim: text) }
        for run in value.runs {
            if let url = run.link, !links || url.scheme?.lowercased() != "https" || url.host == nil || url.user != nil {
                value[run.range].link = nil
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                value[run.range].backgroundColor = .secondary.opacity(0.12)
            }
        }
        return Text(value)
    }

    var body: some View {
        // Bound the initial layout of long reports, including a single giant list or table.
        let prefix = source.prefix(16_000 * pages)
        let lines = prefix.split(separator: "\n", maxSplits: 80 * pages, omittingEmptySubsequences: false)
        let end = lines.count > 80 * pages ? lines[80 * pages].startIndex : prefix.endIndex
        let blocks = HelmMarkdownParser.parse(String(source[..<end]))
        VStack(alignment: .leading, spacing: 12) {
            ForEach(blocks.indices, id: \.self) { index in
                block(blocks[index])
                    .fixedSize(horizontal: false, vertical: true)
            }
            if end < source.endIndex {
                Button("Show more", systemImage: "chevron.down") { pages += 1 }
                    .buttonStyle(.borderless)
            }
        }
        .lineLimit(nil)
        .lineSpacing(3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .padding(.vertical, 5)
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme?.lowercased() == "https", url.host != nil, url.user == nil else { return .discarded }
            destination = url
            return .handled
        })
        .alert("Open external link?", isPresented: Binding(
            get: { destination != nil }, set: { if !$0 { destination = nil } }
        ), presenting: destination) { url in
            Button("Open") { openURL(url) }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text(verbatim: url.absoluteString)
        }
    }

    @ViewBuilder private func block(_ block: HelmMarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Self.inline(text)
                .font(level < 3 ? .title3.bold() : .headline)
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            Self.inline(text)
        case .orderedList(let lines):
            list(lines, numbered: true)
        case .unorderedList(let lines):
            list(lines, numbered: false)
        case .blockquote(let text):
            Self.inline(text)
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Capsule().fill(.teal).frame(width: 3) }
        case .code(let language, let code):
            VStack(alignment: .leading, spacing: 6) {
                if let language { Text(verbatim: language).font(.caption).foregroundStyle(.secondary) }
                ScrollView(.horizontal) {
                    Text(verbatim: code).font(.system(.footnote, design: .monospaced)).fixedSize()
                }
            }
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        case .table(let headers, let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(0...rows.count, id: \.self) { index in
                        let cells = index == 0 ? headers : rows[index - 1]
                        GridRow {
                            ForEach(cells.indices, id: \.self) { column in
                                Self.inline(cells[column])
                                    .font(index == 0 ? .subheadline.bold() : .subheadline)
                                    .frame(maxWidth: columnWidth, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(8)
                            }
                        }
                        .background(index == 0 ? Color.teal.opacity(0.12) : Color.clear)
                        if index < rows.count { Divider().gridCellUnsizedAxes(.horizontal) }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
            }
        case .horizontalRule:
            Divider()
        }
    }

    private func list(_ lines: [String], numbered: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(lines.indices, id: \.self) { index in
                let item = lines[index].trimmingCharacters(in: .whitespaces)
                let checked = item.lowercased().hasPrefix("[x] ")
                let check = checked || item.hasPrefix("[ ] ")
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if check {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(checked ? Color.teal : .secondary)
                            .accessibilityLabel(checked ? "Checked" : "Unchecked")
                    } else {
                        Text(numbered ? "\(index + 1)." : "•").foregroundStyle(.secondary).monospacedDigit()
                    }
                    Self.inline(check ? String(item.dropFirst(4)) : item)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, lines[index].hasPrefix("  ") ? 18 : 0)
            }
        }
    }
}
