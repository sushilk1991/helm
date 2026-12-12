import Foundation
import HelmCore

/// One step of a multi-step browser run. Wraps the core `BrowserAction`s and adds the DOM-first
/// primitives an agent needs to drive forms: click by selector/text and wait for text/selector.
public enum BrowserStep: Sendable, Equatable {
    case action(BrowserAction)
    /// CSS selector or `@eN` ref from a previous observation's `domElements`.
    case clickSelector(String)
    /// Visible text of an interactive element; falls back to OCR when the DOM has no match.
    case clickText(String)
    case waitFor(text: String?, selector: String?, timeoutSeconds: TimeInterval)

    public static let defaultWaitSeconds: TimeInterval = 10

    /// Short label used in step outcomes and error messages.
    public var summary: String {
        switch self {
        case .action(.navigate(let url)): return "navigate \(url)"
        case .action(.clickCSS(let x, let y)): return "click at \(x),\(y)"
        case .action(.clickOCRText(let query)): return "click ocr '\(query)'"
        case .action(.typeText(let target, _, let submit)): return "type into '\(target)'\(submit ? " + submit" : "")"
        case .action(.evaluateJS): return "eval"
        case .clickSelector(let selector): return "click '\(selector)'"
        case .clickText(let text): return "click text '\(text)'"
        case .waitFor(let text, let selector, _):
            return "wait for " + [text.map { "text '\($0)'" }, selector.map { "selector '\($0)'" }]
                .compactMap { $0 }.joined(separator: " and ")
        }
    }

    private static let allowedKeys: Set<String> = [
        "action", "url", "selector", "target", "text", "value", "submit", "ocr", "x", "y", "script", "timeout",
    ]

    /// Parses one `--step` JSON object, e.g.
    /// `{"action":"type","selector":"#email","text":"a@b.co"}`,
    /// `{"action":"click","text":"Continue"}`, `{"action":"wait","text":"Thanks"}`.
    public static func parse(json: String) throws -> BrowserStep {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let dict = object as? [String: Any]
        else {
            throw HelmBrowserError.invalidArgument("--step must be a JSON object, got '\(json)'.")
        }
        let unknown = Set(dict.keys).subtracting(allowedKeys)
        guard unknown.isEmpty else {
            throw HelmBrowserError.invalidArgument("Unknown --step key(s) \(unknown.sorted()) in '\(json)'.")
        }
        func string(_ key: String) throws -> String? {
            guard let raw = dict[key] else { return nil }
            guard let value = raw as? String else {
                throw HelmBrowserError.invalidArgument("--step '\(key)' must be a string in '\(json)'.")
            }
            return value
        }
        func nonEmpty(_ key: String) throws -> String? {
            guard let value = try string(key) else { return nil }
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw HelmBrowserError.invalidArgument("--step '\(key)' cannot be empty in '\(json)'.")
            }
            return value
        }
        func number(_ key: String) throws -> Double? {
            guard let raw = dict[key] else { return nil }
            guard let value = (raw as? NSNumber)?.doubleValue, value.isFinite else {
                throw HelmBrowserError.invalidArgument("--step '\(key)' must be a number in '\(json)'.")
            }
            return value
        }

        let action = try string("action")?.lowercased() ?? ""
        switch action {
        case "navigate", "goto":
            guard let url = try nonEmpty("url") else {
                throw HelmBrowserError.invalidArgument("navigate step needs 'url' in '\(json)'.")
            }
            return .action(.navigate(url: url))

        case "click":
            if let selector = try nonEmpty("selector") { return .clickSelector(selector) }
            if let text = try nonEmpty("text") { return .clickText(text) }
            if let query = try nonEmpty("ocr") { return .action(.clickOCRText(query: query)) }
            if let x = try number("x"), let y = try number("y") { return .action(.clickCSS(x: x, y: y)) }
            throw HelmBrowserError.invalidArgument("click step needs 'selector', 'text', 'ocr' or 'x'+'y' in '\(json)'.")

        case "type", "fill":
            guard let target = try nonEmpty("selector") ?? nonEmpty("target") else {
                throw HelmBrowserError.invalidArgument("type step needs 'selector' (CSS, id, name, label or placeholder) in '\(json)'.")
            }
            guard let text = try string("text") ?? string("value") else {
                throw HelmBrowserError.invalidArgument("type step needs 'text' in '\(json)'.")
            }
            var submit = false
            if let raw = dict["submit"] {
                guard let flag = raw as? Bool else {
                    throw HelmBrowserError.invalidArgument("--step 'submit' must be true or false in '\(json)'.")
                }
                submit = flag
            }
            return .action(.typeText(selectorOrOCR: target, text: text, submit: submit))

        case "wait":
            let text = try nonEmpty("text")
            let selector = try nonEmpty("selector")
            guard text != nil || selector != nil else {
                throw HelmBrowserError.invalidArgument("wait step needs 'text' and/or 'selector' in '\(json)'.")
            }
            let timeout = try number("timeout") ?? defaultWaitSeconds
            guard timeout > 0 else {
                throw HelmBrowserError.invalidArgument("wait 'timeout' must be positive seconds in '\(json)'.")
            }
            return .waitFor(text: text, selector: selector, timeoutSeconds: timeout)

        case "eval", "js":
            guard let script = try nonEmpty("script") else {
                throw HelmBrowserError.invalidArgument("eval step needs 'script' in '\(json)'.")
            }
            return .action(.evaluateJS(script: script))

        default:
            throw HelmBrowserError.invalidArgument(
                "--step 'action' must be one of navigate, click, type, wait, eval in '\(json)'."
            )
        }
    }
}

public struct BrowserStepResult: Sendable {
    public let evalResult: String?
    /// Nil when the step ran with `observe: false`.
    public let report: BrowserActionReport?

    public init(evalResult: String?, report: BrowserActionReport?) {
        self.evalResult = evalResult
        self.report = report
    }
}

/// Per-step record in `helmctl browser act` output.
public struct BrowserStepOutcome: Codable, Sendable, Equatable {
    public let step: String
    public let evalResult: String?

    public init(step: String, evalResult: String?) {
        self.step = step
        self.evalResult = evalResult
    }
}
