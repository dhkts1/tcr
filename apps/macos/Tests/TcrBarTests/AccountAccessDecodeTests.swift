import XCTest

@testable import TcrBarCore

/// The `access` key on a status row, in the shape `tcr_status_wire::AccountAccess` serializes:
/// a member, an account Anthropic would not list programs for, and an older server's row.
final class AccountAccessDecodeTests: XCTestCase {
    private func row(_ access: String?) throws -> Account {
        let accessFragment = access.map { ",\"access\":\($0)" } ?? ""
        let json = """
            {"name":"alice@example.com","priority":0,"status":"active","disabled":false,
             "quota":0.1,"quotaState":"ok","fiveHour":0.1,"sevenDay":0.1,"held":[],
             "requests":0,"inputTokens":0,"outputTokens":0,"cacheReadTokens":0,
             "probeStatus":"ok","source":"live"\(accessFragment)}
            """
        return try JSONDecoder().decode(Account.self, from: Data(json.utf8))
    }

    func testAMemberReadsItsLevelAndMythosModels() throws {
        let account = try row(
            """
            {"programs":[{"name":"Cyber Verification Program",
              "lines":["Defense Access. SOC and incident response.","Doesn't apply to Fable 5.2."]}],
             "models":["claude-opus-5-5","claude-mythos-5-2"]}
            """)
        let access = try XCTUnwrap(account.access)
        XCTAssertEqual(access.cyberVerification?.level, "Defense Access")
        XCTAssertEqual(access.mythosModels, ["claude-mythos-5-2"])
    }

    func testAMissingProgramsListIsUnknownNotNone() throws {
        let unknown = try XCTUnwrap(try row("{\"models\":[]}").access)
        XCTAssertNil(unknown.programs)
        let none = try XCTUnwrap(try row("{\"programs\":[],\"models\":[]}").access)
        XCTAssertEqual(none.programs, [])
        XCTAssertNil(none.cyberVerification)
    }

    func testAnOlderServerRowHasNoAccess() throws {
        XCTAssertNil(try row(nil).access)
    }
}
