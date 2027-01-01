import XCTest

@testable import TcrBarCore

/// An account whose login ends within a week: what the wire carries, and what the panel says.
final class SignInAgainTests: XCTestCase {
    /// 2027-01-31 00:00 UTC.
    private let end = #","signInAgainByMs":1801353600000"#

    private func row(_ extra: String, status: String = "active") throws -> Account {
        let json = """
            {"name":"alice@example.com","priority":0,"status":"\(status)","disabled":false,
             "quotaState":"ok","held":[],"probeStatus":"ok","source":"live","plan":"Max 5x"\(extra)}
            """
        return try JSONDecoder().decode(Account.self, from: Data(json.utf8))
    }

    func testTheEndIsSaidInTheReadersTimeZone() throws {
        let account = try row(end)
        XCTAssertEqual(account.signInAgainByMs, 1_801_353_600_000)
        XCTAssertEqual(
            account.signInAgainText(
                timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Jerusalem"))),
            "sign in again by 31 Jan")
        XCTAssertEqual(
            account.signInAgainText(
                timeZone: try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))),
            "sign in again by 30 Jan")
        XCTAssertEqual(
            account.signInAgainText(
                short: true, timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Jerusalem"))),
            "sign in by 31 Jan")
        XCTAssertTrue(
            account.cardSummaryLabel(now: Date()).contains(", sign in again by 3"),
            account.cardSummaryLabel(now: Date()))
    }

    /// A row without the key, as every older CLI sends it, says nothing; and an account that needs
    /// a re-login already says that and not both.
    func testOnlyALoginThatEndsSoonSaysSo() throws {
        XCTAssertNil(try row("").signInAgainText())
        XCTAssertFalse(try row("").cardSummaryLabel(now: Date()).contains("sign in again"))
        XCTAssertNil(try row(end, status: "error").signInAgainText())
    }

    /// The words take the room of the 7-day meter and the signal, which they are drawn over. On
    /// the widest day they stay inside it at both densities, so they never cover the 5-hour meter.
    func testTheWordsFitTheRoomTheyTakeOnALine() throws {
        // `V4`'s tokens, as ``AccountLineFitTests`` has them.
        let room = AccountLineFit.Room(looseWidth: 372 - 2 * 10 - 2 * 8, groupInset: 8)
        for (name, label, percent) in [(13.0, 11.0, 12.0), (15.0, 12.0, 13.0)] {
            let m = AccountLineFit.Metrics(
                dot: 8, gap: 7, meterGap: 4, labelMinWidth: 14, percentMinWidth: 33,
                signalWidth: 56, nameMinWidth: 54, barMaxWidth: 32, nameSize: name,
                labelSize: label, percentSize: percent, signalSize: label + 0.5)
            let free =
                AccountLineFit.meterWidth(bar: AccountLineFit.barWidth(room, m), m) + m.gap
                + AccountLineFit.signalColumn(m)
            // 28 January 2027, and the 28th of March, May and November.
            for days in [0, 59, 120, 304] as [Int64] {
                let account = try row(
                    #","signInAgainByMs":\#(1_801_094_400_000 + days * 86_400_000)"#)
                let words = try XCTUnwrap(
                    account.signInAgainText(timeZone: try XCTUnwrap(TimeZone(identifier: "UTC"))))
                XCTAssertTrue(words.contains(" 28 "), words)
                XCTAssertLessThanOrEqual(
                    NameRowFit.textWidth(words, size: m.signalSize, weight: .regular), free, words)
            }
        }
    }

    /// The words are drawn over the 7-day meter and the signal, so both are hidden while they are
    /// there, and keep their room.
    func testTheWordsHideWhatTheyAreDrawnOver() throws {
        let line = try source("PanelV4/AccountLineRow.swift")
        let hidden = "\n                    .opacity(signInAgain == nil ? 1 : 0)\n"
        let meter = "account.quotaBarTintSource(for: .sevenDay))"
        XCTAssertEqual(line.components(separatedBy: meter + hidden).count - 1, 1)
        let signal = ".frame(maxWidth: .infinity, alignment: .trailing)"
        let after = hidden.replacingOccurrences(of: "                    ", with: "                ")
        XCTAssertEqual(line.components(separatedBy: signal + after).count - 1, 1)
    }

    private func source(_ file: String) throws -> String {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TcrBar")
        return try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
    }

    /// The click starts the account's own re-login wherever the words are drawn: on both lines, and
    /// on the card in the list, kept open and floating.
    func testAClickOnTheWordsStartsTheRelogin() throws {
        func times(_ needle: String, _ file: String) throws -> Int {
            try source(file).components(separatedBy: needle).count - 1
        }
        let link = "SignInAgainLink(text: signInAgain, account: account.name, action: onSignIn)"
        XCTAssertEqual(try times(link, "PanelV4/AccountLineRow.swift"), 2)
        XCTAssertEqual(try times(link, "PanelV4/AccountCard.swift"), 1)
        XCTAssertEqual(try times("onSignIn: onSignIn", "PanelV4/AccountHoverCard.swift"), 1)
        XCTAssertEqual(
            try times("onSignIn: { onSignIn(row.account) }", "PanelV4/AccountsTabV4.swift"), 4)
        XCTAssertEqual(
            try times("onSignIn: { account in reloginAccount(account) }", "FleetView.swift"), 1)
        XCTAssertEqual(
            try times("let signIn = { reloginAccount(row.account) }", "FleetView.swift"), 1)
        XCTAssertEqual(try times("onSignIn: signIn", "FleetView.swift"), 1)
    }
}
