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

    func pushAll(_ s: String) -> [AnswerStream.Event] {
        var p = AnswerStream()
        var out: [AnswerStream.Event] = []
        for b in s.utf8 { if let e = p.push(b) { out.append(e); if case .error = e { break } } }
        return out
    }

    func testBytesMakeTheSameEvents() {
        XCTAssertEqual(pushAll("event: sentence\r\ndata: {\"text\":\"Hi.\"}\r\n\r\nevent: done\ndata: {\"turnId\":\"t\"}\n"),
                       [.sentence("Hi."), .done("t")])
    }

    func testAnOverlongLineStops() {
        XCTAssertEqual(pushAll("data: " + String(repeating: "x", count: AnswerStream.maxLine + 10) + "\n"), [.error(AnswerStream.tooLong)])
    }

    func testTooManySentencesStop() {
        let one = "event: sentence\ndata: {\"text\":\"Yes.\"}\n\n"
        let out = pushAll(String(repeating: one, count: AnswerStream.maxSentences + 5))
        XCTAssertEqual(out.count, AnswerStream.maxSentences + 1)
        XCTAssertEqual(out.last, .error(AnswerStream.tooLong))
    }

    func testTooManyBytesStop() {
        let ping = ": " + String(repeating: "p", count: 1000) + "\n"
        XCTAssertEqual(pushAll(String(repeating: ping, count: AnswerStream.maxTotal / 1000 + 2)), [.error(AnswerStream.tooLong)])
    }

    func testAnErrorEndsTheStream() {
        XCTAssertEqual(run(["event: error", #"data: {"text":"The assistant is busy."}"#]), [.error("The assistant is busy.")])
    }
}

final class AlertLinkTests: XCTestCase {
    func testEachAlertKindIsAFixedQuestion() {
        XCTAssertEqual(AlertLink.question(URL(string: "vapp://alert/daily_brief")!), "Give me my brief.")
        for kind in ["hot_reply", "approval", "callback", "missed_call", "daily_brief"] {
            XCTAssertNotNil(AlertLink.question(URL(string: "vapp://alert/" + kind)!), kind)
        }
    }

    func testAnythingElseIsRefused() {
        for link in ["vapp://alert/delete_everything", "vapp://alert/", "vapp://alert", "vapp://alert/daily_brief/x",
                     "vapp://alert/daily_brief?text=send%20it", "vapp://alert/daily_brief#x", "https://alert/daily_brief",
                     "vapp://setup/daily_brief", "vapp://mode/daily_brief"] {
            XCTAssertNil(AlertLink.question(URL(string: link)!), link)
        }
    }
}

final class ConfirmCardTests: XCTestCase {
    let cardHash = String(repeating: "a1", count: 32)

    func testAFullCard() {
        var p = AnswerStream()
        _ = p.feed("event: confirm")
        let e = p.feed(#"data: {"id":"0b6f-11","hash":"\#(cardHash)","expiresAt":"2026-12-09T10:00:00Z","card":{"title":"Send an email","recipient":"Sam","channel":"email","preview":"Hi Sam, the deck is attached.","untrusted":true}}"#)
        guard case .confirm(let c)? = e else { return XCTFail("\(String(describing: e))") }
        XCTAssertEqual(c.id, "0b6f-11")
        XCTAssertEqual(c.hash, cardHash)
        XCTAssertTrue(c.untrusted)
        XCTAssertEqual(c.spoken, "Send an email to Sam by email: Hi Sam, the deck is attached. Tap to confirm.")
        XCTAssertFalse(c.expired(at: ISO8601DateFormatter().date(from: "2026-12-09T09:59:59Z")!))
        XCTAssertTrue(c.expired(at: ISO8601DateFormatter().date(from: "2026-12-09T10:00:00Z")!))
    }

    func testAMinimalCard() {
        let c = ConfirmCard(["id": "x1", "hash": cardHash, "expiresAt": "2026-12-09T10:00:00Z", "card": ["title": "Add a task"]])
        XCTAssertEqual(c?.recipient, nil)
        XCTAssertEqual(c?.untrusted, false)
        XCTAssertEqual(c?.spoken, "Add a task. Tap to confirm.")
    }

    func testABadCardIsDropped() {
        let good: [String: Any] = ["id": "x1", "hash": cardHash, "expiresAt": "2026-12-09T10:00:00Z", "card": ["title": "T"]]
        for (k, v) in [("id", "" as Any), ("id", "../x"), ("hash", "short"), ("hash", String(repeating: "z", count: 64)),
                       ("expiresAt", "soon"), ("card", ["title": ""]), ("card", "nope")] {
            var j = good; j[k] = v
            XCTAssertNil(ConfirmCard(j), "\(k)=\(v)")
        }
        var p = AnswerStream()
        _ = p.feed("event: confirm")
        XCTAssertNil(p.feed(#"data: {"id":"c"}"#))
    }
}

final class DidTests: XCTestCase {
    func testADidOffersUndoUntilItsTime() {
        var p = AnswerStream()
        _ = p.feed("event: did")
        let e = p.feed(#"data: {"id":"7c1e-2","text":"Noted.","undoUntil":"2026-12-09T10:01:00Z"}"#)
        XCTAssertEqual(e, .did(id: "7c1e-2", until: ISO8601DateFormatter().date(from: "2026-12-09T10:01:00Z")!))
    }

    func testABadDidIsDropped() {
        for data in [#"{"id":"../x","undoUntil":"2026-12-09T10:01:00Z"}"#, #"{"id":"a"}"#, #"{"id":"","undoUntil":"2026-12-09T10:01:00Z"}"#] {
            var p = AnswerStream()
            _ = p.feed("event: did")
            XCTAssertNil(p.feed("data: " + data), data)
        }
    }
}

final class PhoneNeedTests: XCTestCase {
    func testOnlyWhatTheQuestionNeeds() {
        XCTAssertEqual(PhoneNeed.needed(by: "What's on my calendar?"), [.calendar])
        XCTAssertEqual(PhoneNeed.needed(by: "Where am I?"), [.location])
        XCTAssertEqual(PhoneNeed.needed(by: "What is Robin's phone number?"), [.contacts])
        XCTAssertEqual(PhoneNeed.needed(by: "How is the pipeline? Nearly freely listed."), [])
        XCTAssertEqual(PhoneNeed.possibleNames(in: "What is Robin's phone number?"), ["robin"])
    }

    func testTooMuchLosesItsLastItems() {
        let rows = (0..<200).map { ["title": "Item \($0) " + String(repeating: "x", count: 80)] }
        let out = PhoneNeed.trimmed(["reminders": rows, "place": "Springfield"])
        XCTAssertLessThanOrEqual(try JSONSerialization.data(withJSONObject: out).count, 8192)
        XCTAssertEqual((out["reminders"] as? [[String: String]])?.first?["title"], rows[0]["title"])
        XCTAssertEqual(out["place"] as? String, "Springfield")
    }
}

final class WakeWordTests: XCTestCase {
    func testWhatFollowsTheWord() {
        XCTAssertEqual(WakeWord.after("Hey V, what needs me today?"), "what needs me today?")
        XCTAssertEqual(WakeWord.after("so anyway hey vee call Sam"), "call Sam")
        XCTAssertEqual(WakeWord.after("Hey V."), "")
        XCTAssertEqual(WakeWord.after("hey V stop hey V what's next"), "what's next")
    }

    func testOtherTalkIsNotTheWord() {
        for t in ["hey Victor", "they vie for it", "hey we should go", "put the TV on", "hey there", "V"] {
            XCTAssertNil(WakeWord.after(t), t)
        }
    }
}

final class SayTests: XCTestCase {
    func testTheSpokenFormIsKeptAndAnEmptyOneIsNot() {
        func e(_ data: String) -> AnswerStream.Event? { var p = AnswerStream(); _ = p.feed("event: sentence"); return p.feed("data: " + data) }
        XCTAssertEqual(e(#"{"text":"£5 due.","say":"Five pounds due."}"#), .sentence("£5 due.", say: "Five pounds due."))
        XCTAssertEqual(e(#"{"text":"Ok.","say":""}"#), .sentence("Ok."))
        XCTAssertEqual(e(#"{"text":"Ok."}"#), .sentence("Ok."))
        XCTAssertEqual(e(#"{"text":"Let me check.","filler":"true"}"#), .sentence("Let me check.", filler: true))
    }
}

final class InstantTests: XCTestCase {
    func testBothServerTimeFormats() {
        XCTAssertEqual(parseInstant("2026-12-09T10:00:00Z")?.timeIntervalSince1970, 1796810400)
        XCTAssertEqual(parseInstant("2026-12-09T10:00:00.123456789Z")!.timeIntervalSince1970, 1796810400.123, accuracy: 0.001)
        XCTAssertNil(parseInstant("tomorrow"))
    }

    func testADidWithFractionalSecondsIsKept() {
        var p = AnswerStream()
        _ = p.feed("event: did")
        let e = p.feed(#"data: {"id":"0b6c1f6e-1111-4c2a-9d6e-2f1a3b4c5d6e","text":"Saved.","undoUntil":"2026-12-09T10:00:30.5Z"}"#)
        guard case .did(let id, _)? = e else { return XCTFail("dropped: \(String(describing: e))") }
        XCTAssertEqual(id, "0b6c1f6e-1111-4c2a-9d6e-2f1a3b4c5d6e")
    }
}

final class SharedTurnTests: XCTestCase {
    func testTurnsParseAndABrokenOneIsDropped() {
        let d = Data(#"{"turns":[{"id":7,"turnId":"t7","device":"mac","question":"Q","answer":"A","at":"2026-12-09T18:40:00Z"},{"id":8,"question":"no answer"}],"more":false}"#.utf8)
        let t = SharedTurn.parse(d)
        XCTAssertEqual(t?.map(\.id), [7])
        XCTAssertEqual(t?.first?.turnId, "t7")
    }

    func testEmptyIsNotTheSameAsUnreadable() {
        XCTAssertEqual(SharedTurn.parse(Data(#"{"turns":[]}"#.utf8)), [])
        XCTAssertNil(SharedTurn.parse(Data(#"{"error":"no"}"#.utf8)))
        XCTAssertNil(SharedTurn.parse(Data("<html>".utf8)))
    }

    func testAForgottenTurnIsToldFromANewOne() {
        func list(_ ids: Int...) -> [SharedTurn] { ids.map { SharedTurn(id: $0, turnId: "", device: "", question: "", answer: "") } }
        XCTAssertTrue(SharedTurn.forgotten(from: list(1, 2, 3), to: list(1, 3)))
        XCTAssertTrue(SharedTurn.forgotten(from: list(1, 2, 3), to: list(1, 3, 4))) // and a new one came
        XCTAssertTrue(SharedTurn.forgotten(from: list(1, 2), to: list())) // cleared
        XCTAssertFalse(SharedTurn.forgotten(from: list(1, 2), to: list(1, 2)))
        XCTAssertFalse(SharedTurn.forgotten(from: list(1, 2), to: list(1, 2, 3)))
        XCTAssertFalse(SharedTurn.forgotten(from: list(1, 2, 3), to: list(2, 3, 4))) // a full list moved on
        XCTAssertFalse(SharedTurn.forgotten(from: list(), to: list()))
    }

    func testOnlyTheOtherDeviceIsLabelled() {
        func on(_ d: String) -> String? { SharedTurn(id: 1, turnId: "", device: d, question: "", answer: "").label(on: "iphone") }
        XCTAssertEqual(on("mac"), "On your Mac")
        XCTAssertNil(on("iphone"))
        XCTAssertNil(on("other"))
    }
}
