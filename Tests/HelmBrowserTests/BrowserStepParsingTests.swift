import HelmBrowser
import HelmCore
import Testing

@Test("--step JSON parses each action and rejects malformed steps")
func browserStepParsing() throws {
    #expect(try BrowserStep.parse(json: ##"{"action":"click","selector":"#go"}"##) == .clickSelector("#go"))
    #expect(try BrowserStep.parse(json: ##"{"action":"click","text":"Next"}"##) == .clickText("Next"))
    #expect(try BrowserStep.parse(json: ##"{"action":"click","x":10,"y":20.5}"##) == .action(.clickCSS(x: 10, y: 20.5)))
    #expect(
        try BrowserStep.parse(json: ##"{"action":"type","selector":"#email","text":"a@b.co","submit":true}"##)
            == .action(.typeText(selectorOrOCR: "#email", text: "a@b.co", submit: true))
    )
    #expect(try BrowserStep.parse(json: ##"{"action":"wait","text":"Thanks"}"##)
        == .waitFor(text: "Thanks", selector: nil, timeoutSeconds: BrowserStep.defaultWaitSeconds))
    #expect(try BrowserStep.parse(json: ##"{"action":"eval","script":"1+1"}"##) == .action(.evaluateJS(script: "1+1")))
    #expect(try BrowserStep.parse(json: ##"{"action":"navigate","url":"http://127.0.0.1:1/"}"##)
        == .action(.navigate(url: "http://127.0.0.1:1/")))

    for bad in [
        "not json",
        ##"{"action":"clik"}"##,
        ##"{"action":"click"}"##,
        ##"{"action":"type","selector":"#a"}"##,
        ##"{"action":"wait"}"##,
        ##"{"action":"wait","text":"x","timeout":0}"##,
        ##"{"action":"click","selector":"#a","sel":"typo"}"##,
    ] {
        #expect(throws: HelmBrowserError.self) { try BrowserStep.parse(json: bad) }
    }
}
