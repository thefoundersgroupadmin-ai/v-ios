import XCTest
@testable import VCore

final class SetupTests: XCTestCase {
    func testAValidCode() {
        let s = Setup.parse(URL(string: "vapp://setup?base=https%3A%2F%2Fmac.example%3A8001%2Fx%2Fpublic%2Fv1&key=k_1%2B2")!)
        XCTAssertEqual(s, Setup(base: "https://mac.example:8001/x/public/v1", key: "k_1+2"))
        XCTAssertEqual(s?.host, "mac.example")
    }

    func testAnythingElseIsRefused() {
        for link in ["vapp://mode/choose", "https://setup?base=https://a.example&key=k", "vapp://setup?base=https://a.example",
                     "vapp://setup?base=https://a.example&key=", "vapp://setup?base=javascript:alert(1)&key=k",
                     "vapp://setup?base=file:///etc&key=k", "vapp://setup?key=k"] {
            XCTAssertNil(Setup.parse(URL(string: link)!), link)
        }
    }
}

final class AnswerStreamTests: XCTestCase {
    func run(_ lines: [String]) -> [AnswerStream.Event] {
        var p = AnswerStream()
        return lines.compactMap { p.feed($0) }
    }

    func testSentencesThenDone() {
        XCTAssertEqual(run([": ping", "event: sentence", #"data: {"text":"Hi there."}"#, "", "event: sentence",
                            #"data: {"text":"Two replies wait."}"#, "event: done", #"data: {"turnId":"t1"}"#]),
                       [.sentence("Hi there."), .sentence("Two replies wait."), .done("t1")])
    }

    func testUnknownEventsAndBadDataAreSkipped() {
        XCTAssertEqual(run(["event: tool", #"data: {"name":"x","spoken":"Checking."}"#, "event: confirm", #"data: {"id":"c"}"#,
                            "event: sentence", "data: not json", "data: {\"text\":\"orphan\"}", "event: sentence", #"data: {"text":"Ok."}"#]),
                       [.sentence("Ok.")])
    }

    func testAnErrorEndsTheStream() {
        XCTAssertEqual(run(["event: error", #"data: {"text":"The assistant is busy."}"#]), [.error("The assistant is busy.")])
    }
}
