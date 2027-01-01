import XCTest

@testable import TcrBarCore

/// `Fleet.sectionsInDisplayOrder(pinning:)` — the panel's list cut into one
/// section per named group, and one per state for the accounts in no group.
///
/// The two decisions under test are Gil's overrides of
/// `docs/plans/account-groups-plan.md:44-55`: real sections with DUPLICATED
/// rows (no primary group, no de-duplication), and one section per named group
/// whatever state its accounts are in (2027-01-01). Both are asserted here
/// rather than described, because both are the kind of rule a later "cleanup"
/// deletes as an apparent bug.
///
/// Account names are obviously fake — this repository is public.
final class FleetSectionsTests: XCTestCase {

    // MARK: - Duplication, which is the point

    /// An account in two groups appears under BOTH headings — two rows, one
    /// account. The override's whole cost, asserted so nobody "fixes" it.
    func testAccountInTwoGroupsAppearsUnderBoth() {
        let fleet = Fleet(accounts: [sectionAccount("both@example.com", groups: ["dev", "ops"])])
        let sections = fleet.sectionsInDisplayOrder()

        XCTAssertEqual(sections.map(\.group), [.named("dev"), .named("ops")])
        XCTAssertEqual(
            sections.flatMap { $0.rows }.map(\.account.name),
            ["both@example.com", "both@example.com"])
    }

    /// The two rows of one account carry DIFFERENT identities, because a
    /// `ForEach` identity that collides paints one row's data onto the other
    /// rather than crashing.
    func testDuplicatedRowsCarryDistinctCompositeIdentities() {
        let fleet = Fleet(accounts: [sectionAccount("both@example.com", groups: ["dev", "ops"])])
        let ids = fleet.sectionsInDisplayOrder().flatMap { $0.rows }.map(\.id)

        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 2, "two rows of one account must not share a SwiftUI identity")
    }

    /// Every id across the whole list is unique, on a fleet that has all the
    /// collision shapes at once: multi-membership, a group named after the
    /// ungrouped heading, and two accounts in the same group.
    func testEveryRowIdentityIsUniqueAcrossTheWholeList() {
        let fleet = Fleet(accounts: [
            sectionAccount("a@example.com", groups: ["dev", "Ungrouped"]),
            sectionAccount("b@example.com", groups: ["dev"]),
            sectionAccount("c@example.com", groups: nil),
        ])
        let ids = fleet.sectionsInDisplayOrder().flatMap { $0.rows }.map(\.id)

        XCTAssertEqual(ids.count, 4)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    // MARK: - Bands

    /// A named group is one section holding all its accounts: live first, then
    /// out of tokens, then parked, by name within each. The wire order and the
    /// names both run against that, so neither can pass for it.
    func testAMixedGroupIsOneSectionLiveThenSpentThenParked() {
        let sections = mixedGroup().sectionsInDisplayOrder()

        XCTAssertEqual(sections.map(\.group), [.named("dev")])
        XCTAssertEqual(
            sections.flatMap { $0.rows.map(\.account.name) },
            [
                "x@example.com", "y@example.com", "z@example.com", "m@example.com",
                "a@example.com", "b@example.com",
            ])
        XCTAssertEqual(
            sections.flatMap { $0.rows.map(\.band) },
            [.live, .live, .live, .outOfTokens, .parked, .parked])
    }

    /// A group sits where its best state puts it: `zoo` holds one live account,
    /// so it comes before the wholly spent and the wholly parked group though
    /// its name sorts last.
    func testAGroupSitsWhereItsBestStatePutsIt() {
        let fleet = Fleet(accounts: [
            sectionAccount("p@example.com", groups: ["attic"], disabled: true),
            sectionAccount("s@example.com", groups: ["barn"], quotaState: .spent),
            sectionAccount("off@example.com", groups: ["zoo"], disabled: true),
            sectionAccount("on@example.com", groups: ["zoo"]),
        ])
        XCTAssertEqual(
            fleet.sectionsInDisplayOrder().map(SectionOutline.init),
            [
                SectionOutline(.live, .named("zoo"), ["on@example.com", "off@example.com"]),
                SectionOutline(.outOfTokens, .named("barn"), ["s@example.com"]),
                SectionOutline(.parked, .named("attic"), ["p@example.com"]),
            ])
    }

    /// A box keeps its identity and its open/closed key when its accounts change
    /// state, one of them or all: otherwise SwiftUI would drop the box and build
    /// another.
    func testAGroupsIdentityDoesNotChangeWhenAccountsChangeState() {
        func dev(parked: Int) -> [FleetSection] {
            Fleet(
                accounts: (1...3).map {
                    sectionAccount("m\($0)@example.com", groups: ["dev"], disabled: $0 <= parked)
                }
            ).sectionsInDisplayOrder()
        }
        let live = dev(parked: 0)
        XCTAssertEqual(live.map(\.expansionKey), ["g:dev"])
        for parked in 1...3 {
            XCTAssertEqual(dev(parked: parked).map(\.id), live.map(\.id), "\(parked) parked")
            XCTAssertEqual(dev(parked: parked).map(\.expansionKey), ["g:dev"], "\(parked) parked")
        }
    }

    /// A parked account in a mixed group still says so itself, because the legend
    /// speaks for the whole box: its line reads `parked` in the v4 panel, and the
    /// older panel drops the card's pill only in a wholly parked group.
    func testAParkedRowInAMixedGroupStillSaysParked() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let section = try XCTUnwrap(mixedGroup().sectionsInDisplayOrder().last)
        let parked = try XCTUnwrap(section.rows.first { $0.account.name == "a@example.com" })

        XCTAssertEqual(parked.form(carriesLease: false, carriesExit: false), .waitingLine)
        XCTAssertEqual(parked.account.waitingLineSignal(in: parked.band, now: now)?.text, "parked")
        XCTAssertFalse(section.isWhollyParked, "the box would drop this row's parked pill")
        XCTAssertTrue(
            try viewCode("FleetView.swift").contains(
                squashed("suppressParkedPill: section.isWhollyParked")),
            "the older panel decides the parked pill by something other than the whole box")
    }

    /// The accounts in no group keep one section per state, each with an identity
    /// of its own.
    func testAccountsInNoGroupAreStillOneSectionPerState() {
        let sections = Fleet(accounts: [
            sectionAccount("off@example.com", groups: nil, disabled: true),
            sectionAccount("spent@example.com", groups: nil, quotaState: .spent),
            sectionAccount("live@example.com", groups: nil),
        ]).sectionsInDisplayOrder()

        XCTAssertEqual(
            sections.map(SectionOutline.init),
            [
                SectionOutline(.live, .ungrouped, ["live@example.com"]),
                SectionOutline(.outOfTokens, .ungrouped, ["spent@example.com"]),
                SectionOutline(.parked, .ungrouped, ["off@example.com"]),
            ])
        XCTAssertEqual(Set(sections.map(\.id)).count, 3)
    }

    /// Three live accounts, one out of tokens and two parked by hand, in one
    /// group.
    private func mixedGroup() -> Fleet {
        Fleet(accounts: [
            sectionAccount("b@example.com", groups: ["dev"], disabled: true),
            sectionAccount("m@example.com", groups: ["dev"], quotaState: .spent),
            sectionAccount("z@example.com", groups: ["dev"]),
            sectionAccount("x@example.com", groups: ["dev"]),
            sectionAccount("a@example.com", groups: ["dev"], disabled: true),
            sectionAccount("y@example.com", groups: ["dev"]),
        ])
    }

    /// A wholly-parked group — `tcr group park`, which is the live fleet's
    /// `henry-token` — lands entirely in the parked band even though no row
    /// carries `disabled`. Parking blocks the account for every request
    /// (`Manager::parked_blocks`), so filing it under "Live" would claim
    /// capacity the router will never use.
    func testWhollyParkedGroupLandsInTheParkedBand() {
        let fleet = Fleet(accounts: [
            sectionAccount("p1@example.com", groups: ["henry-token"], parkedGroups: ["henry-token"]),
            sectionAccount("p2@example.com", groups: ["henry-token"], parkedGroups: ["henry-token"]),
        ])
        let sections = fleet.sectionsInDisplayOrder()

        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections.first?.band, .parked)
        XCTAssertEqual(sections.first?.rows.map(\.account.name), ["p1@example.com", "p2@example.com"])
    }

    /// A disabled row is parked even when its quota says spent — the operator's
    /// decision outranks the reset countdown, exactly as `displayOrder` orders
    /// them.
    func testDisabledOutranksSpent() {
        let fleet = Fleet(accounts: [
            sectionAccount("x@example.com", groups: ["dev"], quotaState: .spent, disabled: true)
        ])
        XCTAssertEqual(fleet.sectionsInDisplayOrder().map(\.band), [.parked])
    }

    /// A never-probed row and a dead-credential row are LIVE, not spent and not
    /// parked: neither is measured as out of tokens and neither was parked by
    /// the operator.
    func testUnmeasuredAndNeedsReloginAreLive() {
        let fleet = Fleet(accounts: [
            sectionAccount("u@example.com", groups: ["dev"], quota: nil),
            sectionAccount("r@example.com", groups: ["dev"], status: "error"),
        ])
        XCTAssertEqual(fleet.sectionsInDisplayOrder().map(\.band), [.live])
        XCTAssertEqual(fleet.sectionsInDisplayOrder().first?.rows.count, 2)
    }

    // MARK: - Group keys

    /// `groups == nil` (a server too old to report the field) and `groups == []`
    /// (reported, none) both render as ungrouped — one section, not two, and no
    /// "not reported" heading nobody can act on.
    func testNilAndEmptyGroupsBothRenderUngroupedInOneSection() {
        let fleet = Fleet(accounts: [
            sectionAccount("nil@example.com", groups: nil),
            sectionAccount("empty@example.com", groups: []),
        ])
        let sections = fleet.sectionsInDisplayOrder()

        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections.first?.group, .ungrouped)
        XCTAssertEqual(
            sections.first?.rows.map(\.account.name),
            ["empty@example.com", "nil@example.com"])
    }

    /// A fleet with no groups at all is one ungrouped section — the panel still
    /// renders a list, it does not go empty.
    func testFleetWithNoGroupsAtAllIsOneUngroupedSection() {
        let fleet = Fleet(accounts: [
            sectionAccount("b@example.com", groups: nil),
            sectionAccount("a@example.com", groups: nil),
        ])
        let sections = fleet.sectionsInDisplayOrder()

        XCTAssertEqual(sections.map(\.group), [.ungrouped])
        XCTAssertEqual(sections.first?.rows.map(\.account.name), ["a@example.com", "b@example.com"])
        XCTAssertEqual(sections.first?.title, "Ungrouped")
    }

    /// Ungrouped sorts LAST within its band; named groups sort alphabetically
    /// regardless of the wire's array order.
    func testUngroupedSortsLastAndNamedGroupsAlphabetically() {
        let fleet = Fleet(accounts: [
            sectionAccount("z@example.com", groups: nil),
            sectionAccount("m@example.com", groups: ["ops"]),
            sectionAccount("a@example.com", groups: ["dev"]),
        ])
        XCTAssertEqual(
            fleet.sectionsInDisplayOrder().map(\.group),
            [.named("dev"), .named("ops"), .ungrouped])
    }

    /// A group actually named "Ungrouped" is a different section from the
    /// unlabelled bucket, and their rows' identities do not collide.
    func testGroupNamedUngroupedDoesNotImpersonateTheUnlabelledBucket() {
        let fleet = Fleet(accounts: [
            sectionAccount("a@example.com", groups: ["Ungrouped"]),
            sectionAccount("a@example.com", groups: nil),
        ])
        let sections = fleet.sectionsInDisplayOrder()

        XCTAssertEqual(sections.map(\.group), [.named("Ungrouped"), .ungrouped])
        XCTAssertEqual(Set(sections.flatMap { $0.rows }.map(\.id)).count, 2)
    }

    /// An empty fleet yields no sections — no empty headings.
    func testEmptyFleetYieldsNoSections() {
        XCTAssertEqual(Fleet(accounts: []).sectionsInDisplayOrder().count, 0)
    }

    // MARK: - Row ordering and the control account

    /// Within a section, accounts sort by name.
    func testRowsWithinASectionSortByName() {
        let fleet = Fleet(accounts: [
            sectionAccount("c@example.com", groups: ["dev"]),
            sectionAccount("a@example.com", groups: ["dev"]),
            sectionAccount("b@example.com", groups: ["dev"]),
        ])
        XCTAssertEqual(
            fleet.sectionsInDisplayOrder().first?.rows.map(\.account.name),
            ["a@example.com", "b@example.com", "c@example.com"])
    }

    /// The control account is pinned first inside EVERY section it appears in,
    /// and flagged — it is not hoisted above the bands, which would put it
    /// outside its own group and state.
    func testControlAccountIsPinnedFirstInEverySectionItAppearsIn() {
        let fleet = Fleet(accounts: [
            sectionAccount("a@example.com", groups: ["dev"]),
            sectionAccount("z@example.com", groups: ["dev", "ops"]),
            sectionAccount("b@example.com", groups: ["ops"]),
        ])
        let sections = fleet.sectionsInDisplayOrder(pinning: "z@example.com")

        XCTAssertEqual(
            sections.map { $0.rows.map(\.account.name) },
            [["z@example.com", "a@example.com"], ["z@example.com", "b@example.com"]])
        XCTAssertEqual(sections.map { $0.rows.map(\.isControl) }, [[true, false], [true, false]])
        XCTAssertEqual(sections.map(\.containsControl), [true, true])
    }

    /// A control account that is spent leads its own state, not the box: the pin
    /// never lifts it above a live account.
    func testControlAccountIsNotHoistedOutOfItsState() {
        let fleet = Fleet(accounts: [
            sectionAccount("live@example.com", groups: ["dev"]),
            sectionAccount("also-spent@example.com", groups: ["dev"], quotaState: .spent),
            sectionAccount("ctl@example.com", groups: ["dev"], quotaState: .spent),
        ])
        let sections = fleet.sectionsInDisplayOrder(pinning: "ctl@example.com")

        XCTAssertEqual(
            sections.map { $0.rows.map(\.account.name) },
            [["live@example.com", "ctl@example.com", "also-spent@example.com"]])
        XCTAssertEqual(sections.first?.rows.map(\.isControl), [false, true, false])
    }

    /// A `nil` control name — none set, or a build that cannot ask — leaves
    /// everything ordered strictly by name and nothing flagged.
    func testNilControlNameLeavesPlainNameOrder() throws {
        let fleet = Fleet(accounts: [
            sectionAccount("z@example.com", groups: ["dev"]),
            sectionAccount("a@example.com", groups: ["dev"]),
        ])
        let rows = try XCTUnwrap(fleet.sectionsInDisplayOrder(pinning: nil).first?.rows)

        XCTAssertEqual(rows.map(\.account.name), ["a@example.com", "z@example.com"])
        XCTAssertEqual(rows.map(\.isControl), [false, false])
    }

    /// A control name that matches no row changes nothing — the controller can
    /// report a name this fleet no longer holds.
    func testUnknownControlNameChangesNothing() {
        let fleet = Fleet(accounts: [
            sectionAccount("z@example.com", groups: ["dev"]),
            sectionAccount("a@example.com", groups: ["dev"]),
        ])
        XCTAssertEqual(
            fleet.sectionsInDisplayOrder(pinning: "ghost@example.com").first?
                .rows.map(\.account.name), ["a@example.com", "z@example.com"])
    }

    // MARK: - Group outline

    /// A named group's section carries its own server-resolved colour.
    /// `.ungrouped` carries none — decision #1, its absent outline IS the
    /// signal — which is the same `nil` the next test locks down for a
    /// DIFFERENT reason (a real group whose colour never resolved).
    func testNamedGroupSectionCarriesItsColorAndUngroupedCarriesNone() {
        let fleet = Fleet(accounts: [
            sectionAccount(
                "a@example.com", groups: ["dev"], groupColors: ["dev": "#0a84ff"]),
            sectionAccount("b@example.com", groups: nil),
        ])
        let sections = fleet.sectionsInDisplayOrder()

        let dev = try? XCTUnwrap(sections.first { $0.group == .named("dev") })
        XCTAssertTrue(dev?.isOutlined ?? false)
        let devColor = dev?.outlineColor
        XCTAssertEqual(devColor?.red ?? -1, 0x0a / 255.0, accuracy: 0.001)
        XCTAssertEqual(devColor?.green ?? -1, 0x84 / 255.0, accuracy: 0.001)
        XCTAssertEqual(devColor?.blue ?? -1, 0xff / 255.0, accuracy: 0.001)

        let ungrouped = try? XCTUnwrap(sections.first { $0.group == .ungrouped })
        XCTAssertFalse(ungrouped?.isOutlined ?? true)
        XCTAssertNil(ungrouped?.outlineColor)
    }

    /// A named group with no `groupColors` entry — an older server, or the
    /// field genuinely absent — answers `isOutlined == false`, exactly like
    /// `.ungrouped` does, and the view draws NO outline for either. An
    /// earlier version of this answered `true` here and had the view fall
    /// back to a neutral box, mirroring `GroupTag`'s own colourless-chip
    /// fallback; that was reverted because an outline that is only ever a
    /// stroke has nothing left to say once its colour is gone — a chip
    /// still has its text. An absent box beats an invisible one.
    func testNamedGroupWithNoResolvedColorDrawsNoOutlineEitherJustLikeUngrouped() {
        let fleet = Fleet(accounts: [sectionAccount("a@example.com", groups: ["dev"])])
        let section = try? XCTUnwrap(fleet.sectionsInDisplayOrder().first)

        XCTAssertFalse(section?.isOutlined ?? true)
        XCTAssertNil(section?.outlineColor)
    }

    // MARK: - What the row and the view need

    /// A row carries its own state and its section the best one among its rows,
    /// so the box's place and the row's words each read the right one.
    func testASectionsBandIsTheBestOfItsRows() {
        let fleet = Fleet(accounts: [
            sectionAccount("a@example.com", groups: ["dev"]),
            sectionAccount("s@example.com", groups: ["dev", "ops"], quotaState: .spent),
            sectionAccount("p@example.com", groups: ["ops"], disabled: true),
        ])
        let sections = fleet.sectionsInDisplayOrder()
        XCTAssertEqual(sections.map(\.band), [.live, .outOfTokens])
        XCTAssertEqual(
            sections.map { $0.rows.map(\.band) }, [[.live, .outOfTokens], [.outOfTokens, .parked]])
    }

    /// `isFirstOfBand` marks exactly the sections that open a band, so the view
    /// draws one band heading per run rather than one per section.
    func testIsFirstOfBandMarksOnlyTheOpeningSectionOfEachRun() {
        let fleet = Fleet(accounts: [
            sectionAccount("a@example.com", groups: ["dev"]),
            sectionAccount("b@example.com", groups: ["ops"]),
            sectionAccount("s@example.com", groups: ["spare"], quotaState: .spent),
        ])
        let sections = fleet.sectionsInDisplayOrder()

        XCTAssertEqual(sections.count, 3)
        XCTAssertEqual(sections.indices.map { sections.isFirstOfBand($0) }, [true, false, true])
    }

    /// Band headings read as sentences an operator can act on.
    func testBandTitles() {
        XCTAssertEqual(FleetBand.live.title, "Live")
        XCTAssertEqual(FleetBand.outOfTokens.title, "Out of tokens")
        XCTAssertEqual(FleetBand.parked.title, "Parked")
    }

    /// A lone "Ungrouped" heading under a band heading says nothing the band
    /// heading did not, and costs the viewport its own height plus a gap. On a
    /// fleet with no groups configured that was EVERY band — three dead rows
    /// saying nothing three times. Caught by rendering the panel and looking at
    /// the PNG, not by any test, which is why this one exists.
    func testALoneUngroupedSectionDrawsNoGroupHeading() {
        let fleet = Fleet(accounts: [
            sectionAccount("a@example.com", groups: []),
            sectionAccount("b@example.com", groups: []),
        ])
        let sections = fleet.sectionsInDisplayOrder()
        XCTAssertEqual(sections.count, 1, "no groups configured — one ungrouped section")
        XCTAssertFalse(
            sections.drawsGroupHeading(at: 0),
            "the only section in its band, and ungrouped — the heading is dead space")
    }

    /// A lone NAMED section still draws: "PARKED / henry-team" says WHICH group
    /// was parked, which the band heading cannot.
    func testALoneNamedSectionStillDrawsItsHeading() {
        let fleet = Fleet(accounts: [sectionAccount("a@example.com", groups: ["dev"])])
        let sections = fleet.sectionsInDisplayOrder()
        XCTAssertEqual(sections.count, 1)
        XCTAssertTrue(
            sections.drawsGroupHeading(at: 0),
            "a named group is information the band heading does not carry")
    }

    /// Ungrouped alongside a named section DOES draw — there it is the thing
    /// separating the two.
    func testUngroupedDrawsWhenItSharesABandWithANamedSection() {
        let fleet = Fleet(accounts: [
            sectionAccount("a@example.com", groups: ["dev"]),
            sectionAccount("b@example.com", groups: []),
        ])
        let sections = fleet.sectionsInDisplayOrder()
        XCTAssertEqual(sections.count, 2)
        for index in sections.indices {
            XCTAssertTrue(
                sections.drawsGroupHeading(at: index),
                "two sections in one band — both headings separate something")
        }
    }

    // MARK: - Group legend

    /// A wholly-parked named group's legend carries both the group name and
    /// " · PARKED" — the one place that word survives once the per-row pill
    /// is dropped inside it.
    func testLegendTextForWhollyParkedGroupCarriesParkedAndCount() {
        let fleet = Fleet(accounts: [
            sectionAccount(
                "p1@example.com", groups: ["henry-token"], parkedGroups: ["henry-token"]),
            sectionAccount(
                "p2@example.com", groups: ["henry-token"], parkedGroups: ["henry-token"]),
        ])
        let section = try! XCTUnwrap(fleet.sectionsInDisplayOrder().first)

        XCTAssertTrue(section.isWhollyParked)
        XCTAssertEqual(section.legendText, "HENRY-TOKEN · PARKED · 2")
    }

    /// A live named group says ACTIVE where a parked one says PARKED — the
    /// mockup's own two legends. This assertion used to read `"DEV · 2"`: the
    /// word was added when a live group became COLLAPSIBLE, because a
    /// one-line summary otherwise hides the single thing an operator reads a
    /// group for, which is whether it is serving traffic.
    func testLegendTextForLiveGroupSaysActive() {
        let fleet = Fleet(accounts: [
            sectionAccount("a@example.com", groups: ["dev"]),
            sectionAccount("b@example.com", groups: ["dev"]),
        ])
        let section = try! XCTUnwrap(fleet.sectionsInDisplayOrder().first)

        XCTAssertFalse(section.isWhollyParked)
        XCTAssertEqual(section.legendText, "DEV · ACTIVE · 2")
    }

    /// The ungrouped pile takes neither word. There is no group to be active
    /// or parked, and "UNGROUPED · ACTIVE" would name a state about a bucket
    /// rather than about a thing an operator can park.
    func testLegendTextForUngroupedTakesNoStateWord() {
        let fleet = Fleet(accounts: [sectionAccount("solo@example.com", groups: nil)])
        let section = try! XCTUnwrap(fleet.sectionsInDisplayOrder().first)

        XCTAssertEqual(section.legendText, "UNGROUPED · 1")
    }

    /// A mixed group's legend counts its active accounts out of all of them, in
    /// the same words whatever the others are.
    func testLegendTextForAMixedGroupCountsTheActiveOnes() {
        XCTAssertEqual(
            mixedGroup().sectionsInDisplayOrder().map(\.legendText), ["DEV · 3 OF 6 ACTIVE"])

        let noneLive = Fleet(accounts: [
            sectionAccount("s@example.com", groups: ["dev"], quotaState: .spent),
            sectionAccount("p@example.com", groups: ["dev"], disabled: true),
        ])
        XCTAssertEqual(
            noneLive.sectionsInDisplayOrder().map(\.legendText), ["DEV · 0 OF 2 ACTIVE"])
    }

    // MARK: - Sole group in band

    /// A band holding exactly one group section — named or ungrouped — draws
    /// no band heading: the group's own heading (or legend) already says
    /// everything the band heading over it would have said.
    func testSoleGroupInBandIsTrueForALoneNamedSection() {
        let fleet = Fleet(accounts: [
            sectionAccount(
                "p1@example.com", groups: ["henry-token"], parkedGroups: ["henry-token"])
        ])
        let sections = fleet.sectionsInDisplayOrder()
        XCTAssertEqual(sections.count, 1)
        XCTAssertTrue(sections.soleGroupInBand(at: 0))
    }

    /// Two groups sharing one band are each NOT sole — the band heading still
    /// draws to separate them.
    func testSoleGroupInBandIsFalseWhenTwoGroupsShareABand() {
        let fleet = Fleet(accounts: [
            sectionAccount("a@example.com", groups: ["dev"]),
            sectionAccount("b@example.com", groups: ["ops"]),
        ])
        let sections = fleet.sectionsInDisplayOrder()
        XCTAssertEqual(sections.count, 2)
        for index in sections.indices {
            XCTAssertFalse(sections.soleGroupInBand(at: index))
        }
    }
}

/// A row with everything but the group/state fields fixed — the same shape
/// `GroupTagTests` uses, so the two files' fixtures cannot drift.
// MARK: - Collapse (the mockup's ORCHARD group)

extension FleetSectionsTests {

    /// Six live accounts in one named group, none of them out of tokens:
    /// the panel draws one summary line instead of six cards.
    func testLiveGroupOfSixCollapsesByDefault() {
        let fleet = Fleet(
            accounts: (1...6).map {
                sectionAccount("m\($0)@example.com", groups: ["orchard"])
            })
        let section = try! XCTUnwrap(fleet.sectionsInDisplayOrder().first)

        XCTAssertTrue(section.collapsesByDefault)
        XCTAssertEqual(section.expandButtonLabel, "Show 6 accounts in this group")
    }

    /// A NEAR row does not block the collapse, and this is the assertion that
    /// says so on purpose: the brief that ordered this feature said "no
    /// near/spent rows", while `docs/design/panel-tabs-mockup.html`'s own
    /// collapsed group tallies "5 OK · 1 NEAR" on its summary line. A near
    /// account is NAMED by the tally rather than hidden by it, so collapsing
    /// costs the operator nothing they could act on.
    func testNearRowDoesNotBlockCollapseAndIsNamedInTheTally() {
        var accounts = (1...5).map { sectionAccount("m\($0)@example.com", groups: ["orchard"]) }
        accounts.append(
            sectionAccount("m6@example.com", groups: ["orchard"], quotaState: .near, quota: 0.6))
        let section = try! XCTUnwrap(Fleet(accounts: accounts).sectionsInDisplayOrder().first)

        XCTAssertTrue(section.collapsesByDefault)
        XCTAssertEqual(section.breakdown.map(\.label), ["5 ok", "1 near"])
    }

    /// A dead credential keeps the whole group open. `needsRelogin` is the
    /// case that matters here: `FleetBand` files it under LIVE on purpose (it
    /// is not known to be out of tokens and nobody parked it), so unlike a
    /// spent account it is INSIDE this section, and a summary line would hide
    /// the one row whose remedy is a click.
    func testNeedsReloginKeepsTheGroupOpen() {
        var accounts = (1...5).map { sectionAccount("m\($0)@example.com", groups: ["orchard"]) }
        accounts.append(
            sectionAccount("m6@example.com", groups: ["orchard"], status: "error"))
        let section = try! XCTUnwrap(
            Fleet(accounts: accounts).sectionsInDisplayOrder().first { $0.band == .live })

        XCTAssertEqual(section.rows.count, 6)
        XCTAssertFalse(section.collapsesByDefault)
    }

    /// An account running out of tokens or being parked leaves a closed group
    /// closed, and the line it is closed to names it. Opening the box would move
    /// everything under it each time an account ran out (Gil's rule: nothing in
    /// the panel moves when a state changes).
    func testSpentAndParkedRowsDoNotOpenAClosedGroup() throws {
        func orchard(spent: Int, parked: Int) throws -> FleetSection {
            let accounts = (1...6).map {
                sectionAccount(
                    "m\($0)@example.com", groups: ["orchard"],
                    quotaState: $0 <= spent ? .spent : .ok, quota: $0 <= spent ? 1 : 0,
                    disabled: $0 > 6 - parked)
            }
            let sections = Fleet(accounts: accounts).sectionsInDisplayOrder()
            XCTAssertEqual(sections.count, 1)
            return try XCTUnwrap(sections.first)
        }
        for (spent, parked) in [(0, 0), (1, 0), (0, 1), (1, 2), (6, 0), (3, 3)] {
            let box = try orchard(spent: spent, parked: parked)
            XCTAssertEqual(box.rows.count, 6)
            XCTAssertTrue(box.collapsesByDefault, "\(spent) spent, \(parked) parked")
        }
        XCTAssertFalse(try orchard(spent: 0, parked: 6).collapsesByDefault)

        func tallies(_ box: FleetSection) -> [String] {
            box.collapsedTallies.map { box.tallyLabel($0) }
        }
        XCTAssertEqual(tallies(try orchard(spent: 0, parked: 0)), ["6 ok"])
        XCTAssertEqual(
            tallies(try orchard(spent: 1, parked: 2)), ["1 spent", "2 parked"],
            "the legend already counts the three active ones")
    }

    /// Three accounts is under the threshold: the cards cost less height than
    /// the summary line plus its button would save.
    func testGroupOfThreeStaysOpen() {
        let fleet = Fleet(
            accounts: (1...3).map {
                sectionAccount("m\($0)@example.com", groups: ["orchard"])
            })
        let section = try! XCTUnwrap(fleet.sectionsInDisplayOrder().first)

        XCTAssertFalse(section.collapsesByDefault)
    }

    /// The ungrouped pile never collapses however large it is — there is no
    /// group name to legend it with and no group to expand.
    func testUngroupedPileNeverCollapses() {
        let fleet = Fleet(accounts: (1...9).map { sectionAccount("solo\($0)@example.com", groups: nil) })
        let section = try! XCTUnwrap(fleet.sectionsInDisplayOrder().first)

        XCTAssertFalse(section.collapsesByDefault)
    }

    /// A wholly-parked group is not the live collapse's business: it has its
    /// own smooshed shape, and answering true here would draw both.
    func testParkedGroupIsNotTheLiveCollapse() {
        let fleet = Fleet(
            accounts: (1...6).map {
                sectionAccount(
                    "p\($0)@example.com", groups: ["henry-token"], parkedGroups: ["henry-token"])
            })
        let section = try! XCTUnwrap(fleet.sectionsInDisplayOrder().first)

        XCTAssertTrue(section.isWhollyParked)
        XCTAssertFalse(section.collapsesByDefault)
    }

    /// "6 accounts · $8.42 today" — the mockup's own line, summed from the
    /// rows rather than carried as a string.
    func testCollapsedSummaryLineSumsTodaysSpend() {
        var accounts = (1...5).map {
            sectionAccount("m\($0)@example.com", groups: ["orchard"], todayCost: 1.40)
        }
        accounts.append(sectionAccount("m6@example.com", groups: ["orchard"], todayCost: 1.42))
        let section = try! XCTUnwrap(Fleet(accounts: accounts).sectionsInDisplayOrder().first)

        XCTAssertEqual(section.collapsedSummaryLine, "6 accounts · $8.42 today")
    }

    /// Not one row priced: the line drops the spend clause entirely rather
    /// than reporting `$0.00 today` about traffic nobody could price.
    func testCollapsedSummaryLineOmitsSpendWhenNothingIsPriced() {
        let fleet = Fleet(
            accounts: (1...6).map {
                sectionAccount("m\($0)@example.com", groups: ["orchard"])
            })
        let section = try! XCTUnwrap(fleet.sectionsInDisplayOrder().first)

        XCTAssertNil(section.todaySpend)
        XCTAssertEqual(section.collapsedSummaryLine, "6 accounts")
    }

    /// One priced row among five unpriced ones reports what WAS priced —
    /// `UsageTotals.addCost`'s own rule, not a second summing convention.
    func testCollapsedSummaryLineReportsThePricedSubset() {
        var accounts = (1...5).map { sectionAccount("m\($0)@example.com", groups: ["orchard"]) }
        accounts.append(sectionAccount("m6@example.com", groups: ["orchard"], todayCost: 2.50))
        let section = try! XCTUnwrap(Fleet(accounts: accounts).sectionsInDisplayOrder().first)

        XCTAssertEqual(section.collapsedSummaryLine, "6 accounts · $2.50 today")
    }

    // MARK: - The width of a closed group's line

    /// A closed group's sizes: the v4 panel's at its two densities and the older
    /// panel's, each with what it draws after the tallies for the control account.
    private var closedLines: [(name: String, metrics: ClosedGroupLine.Metrics, control: [String])] {
        func metrics(text: CGFloat, pillsGap: CGFloat, pillGap: CGFloat) -> ClosedGroupLine.Metrics {
            ClosedGroupLine.Metrics(
                room: 336, textSize: text, pillsGap: pillsGap, pillGap: pillGap, pillSize: 10.5,
                pillTracking: 0.63, pillPaddingH: 7)
        }
        return [
            ("compact", metrics(text: 12, pillsGap: 12, pillGap: 6), ["Control"]),
            ("comfortable", metrics(text: 13, pillsGap: 16, pillGap: 6), ["Control"]),
            ("older", metrics(text: 13, pillsGap: 12, pillGap: 4), []),
        ]
    }

    /// `ok`, `near`, `spent` and `parked` accounts in one group, which spent `cost`
    /// between them today.
    private func closedGroup(
        ok: Int, near: Int = 0, spent: Int = 0, parked: Int = 0, cost: Double?
    ) throws -> FleetSection {
        let total = ok + near + spent + parked
        let accounts = (0..<total).map { i -> Account in
            let state: QuotaState = i < ok ? .ok : i < ok + near ? .near : .spent
            return sectionAccount(
                "m\(i)@example.com", groups: ["orchard"],
                quotaState: i < total - parked ? state : .ok, disabled: i >= total - parked,
                todayCost: i == 0 ? cost : nil)
        }
        let section = try XCTUnwrap(Fleet(accounts: accounts).sectionsInDisplayOrder().first)
        XCTAssertTrue(section.collapsesByDefault)
        return section
    }

    /// Six accounts with 1 near, 1 spent and 1 parked cut the money to `$85.0…`. The
    /// line drops the count the legend gives and keeps all three pills; beside the
    /// Control pill there is no room for the near one.
    func testAMixedClosedLineKeepsItsMoney() throws {
        let box = try closedGroup(ok: 3, near: 1, spent: 1, parked: 1, cost: 85)
        for (name, metrics, control) in closedLines {
            let line = box.closedLine(metrics)
            XCTAssertEqual(line.text, "$85.0 today", name)
            XCTAssertEqual(
                line.tallies.map(box.tallyLabel), ["1 near", "1 spent", "1 parked"], name)
            guard !control.isEmpty else { continue }
            let beside = box.closedLine(metrics, pillsAfter: control)
            XCTAssertEqual(beside.text, "$85.0 today", name)
            XCTAssertEqual(beside.tallies.map(box.tallyLabel), ["1 spent", "1 parked"], name)
        }
        let unpriced = try closedGroup(ok: 3, near: 1, spent: 1, parked: 1, cost: nil)
        XCTAssertEqual(unpriced.collapsedSummaryLine, "6 accounts")
    }

    /// Three pills with two-digit counts and the Control pill leave too little room
    /// even for the money alone, so the near count gives way, and only that one.
    func testTheNearCountGivesWayBeforeTheMoneyIsCut() throws {
        let box = try closedGroup(ok: 10, near: 10, spent: 10, parked: 10, cost: 1_190)
        for (name, metrics, control) in closedLines where !control.isEmpty {
            XCTAssertGreaterThan(
                metrics.width(
                    text: box.collapsedSummaryLine,
                    pills: box.collapsedTallies.map(box.tallyLabel) + control), metrics.room, name)
            let line = box.closedLine(metrics, pillsAfter: control)
            XCTAssertEqual(line.text, "$1,190 today", name)
            XCTAssertEqual(line.tallies.map(box.tallyLabel), ["10 spent", "10 parked"], name)
        }
    }

    /// Whatever the counts and the spend, the line fits and its text is whole.
    func testAClosedLineAlwaysFits() throws {
        for (ok, near, spent, parked) in [
            (6, 0, 0, 0), (5, 1, 0, 0), (40, 40, 0, 0), (1, 1, 1, 1), (22, 22, 22, 22), (0, 0, 44, 44),
        ] {
            for cost in [8.42, 85, 1_190, 88_888, 888_888] {
                let box = try closedGroup(ok: ok, near: near, spent: spent, parked: parked, cost: cost)
                for (name, metrics, control) in closedLines {
                    let line = box.closedLine(metrics, pillsAfter: control)
                    XCTAssertLessThanOrEqual(
                        metrics.width(
                            text: line.text, pills: line.tallies.map(box.tallyLabel) + control),
                        metrics.room, "\(name): \(line)")
                    XCTAssertTrue(line.text.hasSuffix("\(QuotaFormat.usd(cost)) today"), line.text)
                }
            }
        }
    }

    // MARK: parkedStatsLine — worst-of and per-segment nil omission

    /// "worst" is the HIGHEST fraction any member reports for a window, never
    /// an average or the first row's own — a group is not less spent than its
    /// worst member.
    func testParkedStatsLineReportsTheWorstOfEachWindow() {
        let accounts = [
            sectionAccount(
                "p1@example.com", groups: ["henry-token"], parkedGroups: ["henry-token"],
                todayCost: 4.10, fiveHour: 0.18, sevenDay: 0.30, sevenDayOi: 0.40),
            sectionAccount(
                "p2@example.com", groups: ["henry-token"], parkedGroups: ["henry-token"],
                todayCost: 8.20, fiveHour: 0.05, sevenDay: 0.62, sevenDayOi: 0.12),
        ]
        let section = try! XCTUnwrap(Fleet(accounts: accounts).sectionsInDisplayOrder().first)

        XCTAssertEqual(
            section.parkedStatsLine,
            "$12.3 today · worst 5h 18% · 7d 62% · fable 40%",
            "the worst 5h and fable readings are p1's, the worst 7d is p2's — the line must "
                + "take the max of EACH window independently, not one row's whole readout")
    }

    /// No member carries the Fable window at all: the segment is omitted
    /// entirely, never "fable n/a" — the same absence rule every other figure
    /// here follows.
    func testParkedStatsLineOmitsFableWhenNoMemberHasThatWindow() {
        let accounts = (1...3).map {
            sectionAccount(
                "p\($0)@example.com", groups: ["henry-token"], parkedGroups: ["henry-token"],
                fiveHour: 0.10, sevenDay: 0.20, sevenDayOi: nil)
        }
        let section = try! XCTUnwrap(Fleet(accounts: accounts).sectionsInDisplayOrder().first)

        XCTAssertEqual(section.parkedStatsLine, "worst 5h 10% · 7d 20%")
    }

    /// Not one member priced, and none of the three windows measured either:
    /// every segment is independently absent, and the line is empty — never
    /// "worst n/a" or "$0.00 today" about a group nobody has a reading for.
    func testParkedStatsLineIsEmptyWhenNothingWasMeasured() {
        let accounts = (1...3).map {
            sectionAccount(
                "p\($0)@example.com", groups: ["henry-token"], parkedGroups: ["henry-token"],
                fiveHour: nil, sevenDay: nil, sevenDayOi: nil)
        }
        let section = try! XCTUnwrap(Fleet(accounts: accounts).sectionsInDisplayOrder().first)

        XCTAssertNil(section.todaySpend)
        XCTAssertEqual(section.parkedStatsLine, "")
    }

    // MARK: - One list per provider

    /// A fleet holding both providers draws two lists, Claude's first, each in the tab's own
    /// order: the loose sections, then the open groups, then the groups closed to one line.
    func testAMixedFleetListsEachProviderInTabOrderClaudeFirst() throws {
        let lists = try XCTUnwrap(try canonicalFleet().accountsTabSectionsByProvider(expandedGroups: []))
        XCTAssertEqual(lists.map(\.provider), [.anthropic, .codex])
        guard lists.count == 2 else { return }

        XCTAssertEqual(
            lists[0].sections.map(SectionOutline.init),
            [SectionOutline(.live, .named("orchard"), ["alice@example.com"])])
        XCTAssertEqual(
            lists[1].sections.map(SectionOutline.init),
            [
                SectionOutline(
                    .live, .ungrouped,
                    [
                        "bob@example.com/codex", "dana@example.com", "erin@example.com/codex",
                        "gil@example.com", "hal@example.com", "jo@example.com",
                    ]),
                SectionOutline(.outOfTokens, .ungrouped, ["carol@example.com"]),
                SectionOutline(.live, .named("orchard"), ["ivy@example.com"]),
                SectionOutline(.live, .named("research"), ["kim@example.com"]),
            ])
        for list in lists {
            XCTAssertTrue(
                list.sections.allSatisfy { $0.provider == list.provider },
                "a section in the \(list.provider.token) list belongs to another provider")
        }
    }

    /// A group holding accounts of both providers is drawn once in each list, each box
    /// holding its own provider's members, so its count, tally and spend cover one pool.
    func testAGroupSpanningBothIsDrawnOncePerSection() throws {
        let lists = try XCTUnwrap(try canonicalFleet().accountsTabSectionsByProvider(expandedGroups: []))
        let orchards = lists.map { list in list.sections.filter { $0.group == .named("orchard") } }
        XCTAssertEqual(orchards.map(\.count), [1, 1], "orchard is drawn once under each head")
        guard orchards.map(\.count) == [1, 1] else { return }

        let claude = orchards[0][0]
        let codex = orchards[1][0]
        XCTAssertEqual(claude.rows.map(\.account.name), ["alice@example.com"])
        XCTAssertEqual(codex.rows.map(\.account.name), ["ivy@example.com"])
        XCTAssertNotEqual(
            claude.id, codex.id, "the two orchard boxes would share one identity in the tab's list")
    }

    /// A fleet with no Codex row has no per-provider lists: the tab draws its one list, in
    /// the order and with the identities it always had.
    func testAClaudeOnlyFleetKeepsMainsSections() throws {
        let fleet = try decodeFleet([
            try canonicalRow("alice@example.com"),
            try canonicalRow("alice@example.com", ["name": "nina@example.com", "groups": [String]()]),
            try canonicalRow("alice@example.com", ["name": "henry@example.com", "disabled": true]),
        ])
        XCTAssertNil(
            fleet.accountsTabSectionsByProvider(pinning: "alice@example.com", expandedGroups: []))
        XCTAssertFalse(fleet.drawsProviderHeads)

        let sections = FleetSection.sections(
            of: fleet.accounts, provider: .anthropic, pinning: "alice@example.com")
        let displayed = fleet.sectionsInDisplayOrder(pinning: "alice@example.com")
        XCTAssertEqual(sections, displayed)
        XCTAssertEqual(sections.map(\.id), displayed.map(\.id))
        XCTAssertTrue(sections.allSatisfy { $0.provider == .anthropic })

        // Henry keeps alice's orchard, so he is parked in the one orchard, after her: the
        // loose section leads, then the named groups in display order.
        XCTAssertEqual(
            fleet.accountsTabSections(pinning: "alice@example.com", expandedGroups: [])
                .map(SectionOutline.init),
            [
                SectionOutline(.live, .ungrouped, ["nina@example.com"]),
                SectionOutline(.live, .named("orchard"), ["alice@example.com", "henry@example.com"]),
            ])
    }

    /// A fleet of one provider draws one list and no head over it, Codex-only included.
    func testACodexOnlyFleetDrawsNoHeads() throws {
        let codexOnly = try decodeFleet(
            ["bob@example.com/codex", "dana@example.com", "carol@example.com", "erin@example.com/codex"]
                .map { try canonicalRow($0) })
        let lists = try XCTUnwrap(codexOnly.accountsTabSectionsByProvider(expandedGroups: []))
        XCTAssertEqual(lists.map(\.provider), [.codex])
        XCTAssertFalse(codexOnly.drawsProviderHeads)
        XCTAssertNil(codexOnly.sectionHead(for: .codex))

        XCTAssertTrue(try canonicalFleet().drawsProviderHeads, "positive control: both providers")
    }

    /// The Accounts tab draws the lists, heads, keys and tally words pinned above, not copies
    /// of its own, and the strip leaves its gap between the two pools. The test target links
    /// TcrBarCore alone, so the two views are read as text: comment lines dropped, and all
    /// whitespace removed from the code and from each anchor, so a wrapped call still matches.
    func testTheAccountsTabDrawsProviderSectionsFromCore() throws {
        let tab = try viewCode("PanelV4/AccountsTabV4.swift")
        let byProvider =
            "fleet.accountsTabSectionsByProvider(pinning: controlName, expandedGroups: expandedGroups)"
        XCTAssertGreaterThanOrEqual(
            occurrences(of: byProvider, in: tab), 2,
            "the list and the strip no longer both read the per-provider lists")
        for anchor in [
            "fleet.sectionHead(for:",
            ".accessibilityLabel(head.spoken)",
            "V4.marginAfter(",
            "expandedGroups.contains(section.expansionKey)",
            "onToggleGroup(section.expansionKey)",
            "section.tallyLabel(tally)",
            "visible.inDrawOrder { form($0) == .card }, waiting: section.isWhollyParked,",
            "section.rows.inDrawOrder { form($0) == .card }, waiting: section.band != .live,",
            "liveNameWidth: waiting ? nil : nameWidth",
            "section.closedLine(V4.closedLineMetrics, pillsAfter: control)",
            "DimText(text: line.text)",
            "ForEach(line.tallies,",
            "AccountLineFit.lineNames(lists.flatMap(\\.sections))",
        ] {
            XCTAssertTrue(
                tab.contains(squashed(anchor)), "AccountsTabV4.swift no longer contains \(anchor)")
        }
        XCTAssertGreaterThanOrEqual(
            occurrences(of: "RowNotices(notices: notices(row.account))", in: tab), 4,
            "a row form lost the notices drawn under it")
        for stale in ["section.group.token", "text: tally.label"] {
            XCTAssertFalse(
                tab.contains(squashed(stale)),
                "AccountsTabV4.swift reads \(stale) again, which is the same for a Codex box")
        }

        let older = try viewCode("FleetView.swift")
        for anchor in [
            "section.closedLine(Self.closedLineMetrics)", "Text(line.text)", "ForEach(line.tallies,",
        ] {
            XCTAssertTrue(
                older.contains(squashed(anchor)), "FleetView.swift no longer contains \(anchor)")
        }

        let header = try viewCode("PanelV4/FleetStripHeader.swift")
        for anchor in ["index == strip.poolBreak", "V4.stripPoolSpacer"] {
            XCTAssertTrue(
                header.contains(squashed(anchor)),
                "FleetStripHeader.swift no longer contains \(anchor)")
        }
    }

    /// The tab strip is drawn straight after the panel header and before the summary
    /// block. Every tab's summary is a different height, so a strip drawn after it moved
    /// by up to 33 pt on each tab switch (2026-10-16).
    func testTheTabStripSitsAboveEveryTabsSummary() throws {
        let panel = try viewCode("PanelV4/PanelV4.swift")
        let header = try XCTUnwrap(panel.range(of: squashed("PanelHeader(title:")))
        let tabs = try XCTUnwrap(panel.range(of: squashed("SegmentedTabs(")))
        let summary = try XCTUnwrap(panel.range(of: squashed("summary(tab)")))
        XCTAssertLessThan(header.lowerBound, tabs.lowerBound, "the tabs moved above the header")
        XCTAssertLessThan(
            tabs.lowerBound, summary.lowerBound,
            "the summary is drawn above the tabs again, so they move with its height")
    }

    /// The widest legend fits the box it is drawn on: a 17-letter name and two-digit
    /// counts, in the legend's own 11 pt bold and tracking (`V4.legendFontSize`,
    /// `V4.legendTracking`), between its start on the stroke and the far corner. The
    /// legend never wraps and is never cut, so past that it would run off the box.
    func testTheWidestLegendFitsItsBox() throws {
        let group = "warehouse-workers"
        XCTAssertEqual(group.count, 17)
        let accounts = (1...99).map {
            sectionAccount(
                "m\($0)@example.com", groups: [group], quotaState: $0 <= 20 ? .spent : .ok,
                disabled: $0 > 88)
        }
        let legend = try XCTUnwrap(
            Fleet(accounts: accounts).sectionsInDisplayOrder().first
        ).legendText
        XCTAssertEqual(legend, "WAREHOUSE-WORKERS · 68 OF 99 ACTIVE")

        func width(_ text: String) -> CGFloat {
            AccountLineFit.textWidth(text, size: 11, weight: .bold)
                + 0.08 * 11 * CGFloat(text.count)
        }
        // The panel's 372 less its 10 each side, less the legend's start (14), its
        // swatch and gap (18) and the box's corner radius (16).
        let room: CGFloat = 372 - 2 * 10 - 14 - 18 - 16
        XCTAssertLessThanOrEqual(width(legend), room)
        XCTAssertGreaterThan(
            width("WAREHOUSE-WORKERS · 99 · 20 SPENT · 11 PARKED"), room,
            "counting the spent and the parked apart fits now, and says more")
    }

    /// The code of `relative`, under apps/macos/Sources/TcrBar: comment lines dropped, then
    /// every whitespace character removed.
    private func viewCode(_ relative: String) throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // -> TcrBarTests
            .deletingLastPathComponent()  // -> Tests
            .deletingLastPathComponent()  // -> apps/macos
            .deletingLastPathComponent()  // -> apps
            .deletingLastPathComponent()  // -> repo root
        let file = repoRoot.appendingPathComponent("apps/macos/Sources/TcrBar/\(relative)")
        let source = try XCTUnwrap(
            try? String(contentsOf: file, encoding: .utf8),
            "\(file.lastPathComponent) has moved — update this test's path")
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        return squashed(code)
    }

    private func squashed(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    private func occurrences(of anchor: String, in code: String) -> Int {
        code.components(separatedBy: squashed(anchor)).count - 1
    }
}

/// A section as these assertions read it: its band, its group, and its rows' names in order.
private struct SectionOutline: Equatable {
    let band: FleetBand
    let group: FleetGroupKey
    let names: [String]

    init(_ band: FleetBand, _ group: FleetGroupKey, _ names: [String]) {
        self.band = band
        self.group = group
        self.names = names
    }

    init(_ section: FleetSection) {
        self.init(section.band, section.group, section.rows.map(\.account.name))
    }
}

/// One canonical row from apps/macos/Tests/Fixtures/codex-status.json, with `overrides`
/// written over its JSON object (`NSNull()` writes a JSON null).
private func canonicalRow(_ name: String, _ overrides: [String: Any] = [:]) throws -> [String: Any] {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // TcrBarTests
        .deletingLastPathComponent()  // Tests
        .appendingPathComponent("Fixtures/codex-status.json")
    let rows = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
    var row = try XCTUnwrap(rows.first { $0["name"] as? String == name }, "no canonical \(name)")
    for (key, value) in overrides { row[key] = value }
    return row
}

private func decodeFleet(_ rows: [[String: Any]]) throws -> Fleet {
    try Fleet.decode(JSONSerialization.data(withJSONObject: rows))
}

/// All ten canonical rows: alice (Claude, in orchard) and nine Codex rows.
private func canonicalFleet() throws -> Fleet {
    try decodeFleet(
        [
            "alice@example.com", "bob@example.com/codex", "carol@example.com", "dana@example.com",
            "erin@example.com/codex", "gil@example.com", "hal@example.com", "ivy@example.com",
            "jo@example.com", "kim@example.com",
        ].map { try canonicalRow($0) })
}

private func sectionAccount(
    _ name: String,
    groups: [String]?,
    parkedGroups: [String]? = nil,
    quotaState: QuotaState = .ok,
    quota: Double? = 0,
    status: String = "active",
    disabled: Bool = false,
    groupColors: [String: String]? = nil,
    todayCost: Double? = nil,
    fiveHour: Double? = 0,
    sevenDay: Double? = 0,
    sevenDayOi: Double? = 0
) -> Account {
    Account(
        name: name,
        priority: 1,
        status: status,
        disabled: disabled,
        quota: quota,
        quotaState: quotaState,
        fiveHour: fiveHour,
        sevenDay: sevenDay,
        sevenDayOi: sevenDayOi,
        held: [],
        requests: 0,
        inputTokens: 0,
        outputTokens: 0,
        cacheReadTokens: 0,
        cacheHitRatio: nil,
        probeStatus: .ok,
        probeError: nil,
        lastStreamError: nil,
        streamErrorCount: 0,
        source: .live,
        serverSha: "abc1234",
        serverDirty: false,
        groups: groups,
        reservedGroups: nil,
        parkedGroups: parkedGroups,
        groupColors: groupColors,
        usage: todayCost.map { cost in
            UsageRow(
                today: usageTotals(cost: cost), window: nil, lastHour: usageTotals(cost: 0),
                todayByModel: [:])
        }
    )
}

private func usageTotals(cost: Double?) -> UsageTotals {
    UsageTotals(
        requests: 1, inputTokens: 0, cacheCreationTokens: 0, cacheCreation1hTokens: 0,
        cacheReadTokens: 0, outputTokens: 0, costUsd: cost, unpricedRequests: 0)
}
