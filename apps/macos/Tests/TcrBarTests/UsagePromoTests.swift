import AppKit
import XCTest

@testable import TcrBarCore

/// The usage offer beside a plan: what the wire carries, and what the card says about it.
final class UsagePromoTests: XCTestCase {

    private func row(_ extra: String) throws -> Account {
        let json = """
            {"name":"alice@example.com","priority":0,"status":"active","disabled":false,
             "quotaState":"ok","held":[],"probeStatus":"ok","source":"live","plan":"Ultra"\(extra)}
            """
        return try JSONDecoder().decode(Account.self, from: Data(json.utf8))
    }

    func testTheOfferDecodesAndNamesItsEndInTheReadersTimeZone() throws {
        let account = try row(#","usagePromo":{"multiplier":2,"endsAtMs":1799020800000}"#)
        let promo = try XCTUnwrap(account.usagePromo)
        XCTAssertEqual(promo.label, "2x")
        XCTAssertEqual(
            promo.detail(timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Jerusalem"))),
            "2x usage until 4 Jan at 02:00")
        XCTAssertEqual(
            promo.detail(timeZone: try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))),
            "2x usage until 3 Jan at 16:00")
        XCTAssertTrue(CodexCardFacts.nameHelp(account).contains("2x usage until"))
        XCTAssertTrue(
            account.cardSummaryLabel(now: Date()).hasPrefix("alice@example.com, Ultra, 2x usage until"))
    }

    func testARowWithNoOfferSaysNothingAboutOne() throws {
        let account = try row("")
        XCTAssertNil(account.usagePromo)
        XCTAssertEqual(CodexCardFacts.nameHelp(account), "alice@example.com")
        XCTAssertFalse(account.cardSummaryLabel(now: Date()).contains("2x"))
    }

    /// The money line under the title holds one line whatever a poll adds to it: the first
    /// unpriced request of the day must not wrap the line and move the panel down.
    func testTheMoneyLineStaysOnOneLineWithTheOfferAndAnUnpricedClause() throws {
        let promo = UsagePromo(multiplier: 2, endsAtMs: 1_799_020_800_000)
        // 372 pt of panel, less 10 pt of panel padding and 4 pt of the line's own per side
        // (`V4.panelWidth`, `V4.panelPaddingSide`, `V4.summaryPaddingSide`), at 15 pt.
        let room: CGFloat = 372 - 2 * (10 + 4)
        func width(_ text: String, _ weight: NSFont.Weight = .regular) -> CGFloat {
            NameRowFit.textWidth(text, size: 15, weight: weight)
        }
        let spend = "$9999.9 today · cache 100% · "
        XCTAssertLessThanOrEqual(width(spend) + width(promo.untilDay(), .semibold), room)
        XCTAssertGreaterThan(
            width(spend + " · 99 unpriced today") + width(promo.label, .semibold), room,
            "the offer now fits beside an unpriced clause, so it need not give way to one")
    }

    func testTheFleetSpeaksTheOfferOfTheFirstAccountThatHasOne() throws {
        let plain = try row("")
        let offered = try row(#","usagePromo":{"multiplier":2,"endsAtMs":1799020800000}"#)
        XCTAssertNil(AccountsSummary.promoText(Fleet(accounts: [plain]), besideUnpriced: false))
        XCTAssertNil(AccountsSummary.promoHelp(Fleet(accounts: [plain])))
        let fleet = Fleet(accounts: [plain, offered])
        XCTAssertNil(AccountsSummary.promoText(fleet, besideUnpriced: true))
        XCTAssertTrue(
            try XCTUnwrap(AccountsSummary.promoText(fleet, besideUnpriced: false))
                .hasPrefix("2x until "))
        XCTAssertTrue(
            try XCTUnwrap(AccountsSummary.promoHelp(fleet)).contains("published dates"))
    }
}
