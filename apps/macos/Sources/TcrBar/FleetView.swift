import SwiftUI
import TcrBarCore
import os

/// The dropdown panel.
///
/// Its one hard rule: never render a blank list. Every state that is not "a fleet
/// decoded cleanly" gets an explicit, distinguishable banner — `tcr` missing, the
/// poll failing (usually: no server), and an offline read whose counters are
/// structurally zero are three different facts, and an operator who cannot tell
/// them apart will misread the panel.
struct FleetView: View {
    @ObservedObject var poller: StatusPoller
    @ObservedObject var server: ServerController
    @ObservedObject var loginItem: LoginItem
    @ObservedObject var accounts: AccountController
    /// The identity-bound control account. See ``ControlAccountController``.
    @ObservedObject var control: ControlAccountController
    /// Owned by the app, for the same reason the poller is: the panel is a view
    /// and the mode is not, and an assertion released when the view went away
    /// would be a keep-awake control that keeps nothing awake. Under
    /// `MenuBarExtra` that teardown happened on every close; hosted in a popover
    /// it need not — which changes when that bug would bite, not whether it
    /// would.
    @ObservedObject var awake: AwakeController
    @ObservedObject var updater: Updater
    /// Mutating group membership from each row's right-click menu — the
    /// only way to change it from this panel now that the section-header
    /// menus are gone. See ``GroupController``.
    @ObservedObject var groupController: GroupController
    /// Deleting an account from each row's gear menu. See
    /// ``RemoveAccountController``.
    @ObservedObject var removeController: RemoveAccountController
    /// The one-time "Send `claude` through tcr?" prompt. Whether it shows is
    /// decided by the shell before the panel opens, never by this view. See
    /// ``ClaudeRouteController``.
    @ObservedObject var routeController: ClaudeRouteController
    /// The fan popover behind the heat clause. Owned by the shell so a command
    /// in flight outlives a closed panel; fed each poll's `fanControl` here.
    @ObservedObject var fans: FanControlModel
    /// Owned by the app so it survives the panel closing; bound here so the
    /// checkbox and the launch path can never disagree about its value.
    @Binding var startServerAtLaunch: Bool
    /// What this Mac shows of codex, decided by the caller once per panel open.
    /// The empty fleet reads it for its one Codex line
    /// (``CodexPresence/emptyFleetHint(home:)``). It is a parameter for the same
    /// reason ``snapshotMode`` is: the render harness passes `.absent`, except in
    /// the one scene that names its own.
    ///
    /// Add account… and the sign-in sheet read it through ``effectivePresence``,
    /// which also counts the fleet's own Codex rows.
    let codexPresence: CodexPresence
    let resolveCodexPresenceForLogin: (() async -> CodexPresence)?
    /// What the panel keeps under a Codex account's line for this app run: a
    /// refused re-login and a group add's warning. Owned by the shell so a note
    /// survives the panel closing, and observed so recording one redraws the
    /// lines. The render harness hands each scene its own.
    @ObservedObject var codexNotes: CodexNoteStore
    @ObservedObject private var codexBannerSnapshot: CodexBannerSnapshot
    /// The tcr inside TcrBar when this Mac has no other, resolved by the shell
    /// beside ``codexPresence``: the Codex line and a saved Codex sign-in say how
    /// to start codex through the pool with it. The render harness passes
    /// `initialBundledTcrWithoutCLI` instead.
    let bundledTcrWithoutCLI: String?

    /// Render the account list unscrolled, for the PNG harness only.
    ///
    /// `ImageRenderer` does not rasterise `ScrollView` content — measured, not
    /// assumed: the harness first produced a panel with a correct header above an
    /// empty void, and giving the scroll area a generous fixed height changed the
    /// output not by one byte. The scroll view is the thing that does not draw.
    ///
    /// So a snapshot lays the rows out in a plain stack. That is also the better
    /// review artifact: every row is visible at once instead of clipped to
    /// whatever the panel happens to show. Runtime is untouched — the default is
    /// `false` and the live panel still scrolls.
    var snapshotMode: Bool = false
    /// Keep the live `ScrollView` lists in `snapshotMode`, for the harness's
    /// window-hosted scenes only (`RenderStates.liveListScenes`).
    ///
    /// Those scenes draw the panel in a real window and capture what the window
    /// server composited, so the scroll views do draw there, and the clipped
    /// list is the thing they exist to show: where a list that overflows ends
    /// against the footer. Everything else `snapshotMode` pins stays pinned.
    var snapshotKeepsScrollViews: Bool = false
    /// The Accounts, Sessions and Tools lists drawn as plain stacks
    /// (``snapshotMode``) rather than in their scroll views.
    private var listsUnscrolled: Bool { snapshotMode && !snapshotKeepsScrollViews }
    /// Opens the "What's new" window. A closure rather than the controller so
    /// the render harness passes `{}` and can neither fetch nor open anything.
    var onWhatsNew: () -> Void = {}
    /// Opens the Settings window (gear button, `⌘,`). Same closure shape as
    /// ``onWhatsNew``, and for the same reason: the render harness passes `{}`.
    var onSettings: () -> Void = {}
    /// Runs a picker for the sign-in sheet, the codex folder to import or the codex
    /// to use, and keeps the panel up while it runs (the shell's
    /// `runOpenPanel(_:)`). Same closure shape as ``onSettings``, and for the same
    /// reason: the render harness passes nothing and can open no panel.
    var runOpenPanel: (NSOpenPanel) -> URL? = { _ in nil }
    /// Run when **Find Macs on this network** is switched ON, which is where
    /// notification permission is asked for. Same closure shape and same
    /// reason as the two above: the render harness passes `{}`, so a rendered
    /// fixture can never put a system permission prompt on screen.
    var onFindingTurnedOn: () -> Void = {}

    /// The panel's ONE peer reader, shared by the Peers tab and by the
    /// accounts tab's "Lent to …" lines.
    ///
    /// **It polls only while the Peers tab is on screen.** `PeersTabV4`
    /// starts and stops it on appear and disappear, exactly as before; the
    /// accounts tab asks for a SINGLE read when it appears
    /// (``refreshLentTo()``), because a lease is the lender's own record and
    /// changes when the operator lends, not on a cadence. A panel sitting on
    /// Accounts therefore runs one `tcr peer ls --json` per visit rather than
    /// one per poll interval.
    ///
    /// Hoisted out of `PeersView` so the two surfaces read ONE document. Two
    /// controllers would be two reads of one file at two instants, which is
    /// the disagreement `PeersSnapshot`'s own header exists to prevent.
    @StateObject private var peers = PeerController()
    @StateObject private var resets = CodexResetController()
    /// The Disk tab's scanner owner: inert until the tab is selected with the panel on screen.
    @StateObject private var disk: DiskController
    /// Which of Disk and Peers the strip shows (Settings), the shell's one instance.
    @ObservedObject private var panelTabs: PanelTabsPreference

    /// Surfaced in place rather than swallowed: a button that silently does
    /// nothing is worse than one that says why.
    @State private var loginError: String?

    /// The in-app sign-in, while one is running. Non-nil IS the sheet being
    /// up: one piece of state rather than a session plus a separate
    /// `isPresented` flag that can disagree with it.
    @State private var loginSession: LoginSession?
    @State private var checkingLoginCapability = false

    /// Honour the system Reduce Motion setting, the way ``QuotaBar`` does.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    /// Measured height of every child the list draws — each account row, each
    /// group heading and each band heading — keyed by that child's identity in
    /// the list, NOT by account id.
    ///
    /// **Keyed by ``FleetSectionRow/id``, and that is load-bearing.** An account
    /// in two groups is drawn twice (see ``accountList(_:)`` for the override
    /// that makes that correct), so `Account.id` — the account name — is no
    /// longer unique among the drawn rows. Under the old keying the two rows of
    /// one account wrote the same key, one measurement overwrote its twin, and
    /// `visibleRowsHeight(for:)` then summed n−1 heights for n rows: a viewport
    /// short of its own content by a whole row for every duplicated account,
    /// which reads as a list clipped mid-card. The composite id is unique per
    /// drawn row by construction (`FleetSectionsTests`), so each row owns its
    /// own slot.
    ///
    /// The headings share this dictionary because they share the same problem:
    /// they are children of the same `VStack` and cost the viewport their own
    /// height plus a gap, and nothing else measures them. Their keys carry the
    /// `b:`/`h:` prefixes from ``bandHeightKey(_:)`` and ``groupHeightKey(_:)``,
    /// which cannot collide with a row key — every row key starts with a
    /// ``FleetGroupKey/token``, i.e. `g:` or `u:`.
    ///
    /// A `ScrollView` has a flexible ideal height, and the window this panel
    /// lives in sizes itself to its content's *ideal* height — so a scroll view
    /// carrying only a `maxHeight` collapses to roughly one row no matter how
    /// many accounts the fleet has. Measuring the rows and giving the scroll
    /// view a concrete height is what makes the panel grow with the fleet.
    ///
    /// That was true of the `MenuBarExtra` window this panel used to live in and
    /// is equally true of the `NSPopover` it lives in now, whose hosting
    /// controller is set to `sizingOptions = [.preferredContentSize]`
    /// (`MenuBarShell.swift`) for exactly this reason.
    ///
    /// Per-child rather than one summed total because rows are not uniform
    /// height — the needs-relogin state and several conditional detail lines all
    /// grow a row. `visibleRowsHeight(for:)` sums all of these and clamps the
    /// total to what `PanelHeight.listBudget` leaves of `Tok.panelMaxHeight`.
    @State private var rowHeights: [String: CGFloat] = [:]

    /// The spend line as drawn, and the height one line of it would be.
    ///
    /// That line wraps rather than truncates and has no bounded length, so a
    /// busy fleet's summary is two or three lines — height the panel used to
    /// add on top of its own cap, pushing Quit and the checkboxes off the
    /// bottom. The difference between these two comes out of the LIST's budget
    /// instead (`PanelHeight.listBudget`), so the panel's total height is what
    /// it was before this line existed.
    ///
    /// Both are measured rather than computed: the font, the panel width and
    /// the string itself decide where it wraps, and the baseline is a hidden
    /// one-line `Text` in the same font drawn as an overlay, which takes part
    /// in no layout of its own.
    @State private var usageLineHeight: CGFloat = 0
    @State private var usageLineBaseline: CGFloat = 0

    /// The v4 Accounts tab's content height, as ONE measurement.
    ///
    /// The pre-v4 list publishes a height per child and `visibleRowsHeight(for:)`
    /// sums them; `AccountsTabV4` is a single subtree that owns its own sections,
    /// boxes, cards and gaps, so its height arrives whole. Nothing under
    /// `PanelV4/` emits `RowHeightsKey` — which is exactly why the v4 panel was
    /// pinned at the cap on every fleet (interface review finding 11) — and
    /// adding an emitter to `AccountCard` would only have the view re-derive
    /// gaps this subtree already knows.
    ///
    /// Published raw and folded through `PanelHeight.settled`, the same dead
    /// band the row measurements use, for the reason that function's own
    /// doc-comment gives: this number sizes the frame around the very content
    /// being measured, and sub-pixel drift there is an `onPreferenceChange`
    /// loop with a pass budget rather than a convergence test.
    @State private var v4ContentHeight: CGFloat = 0

    /// The Sessions and Tools lists' content heights, one number each, measured
    /// and settled exactly as ``v4ContentHeight`` is.
    ///
    /// Both tabs used to frame their `ScrollView` at ``visibleRowsHeight(for:)``,
    /// whose row dictionary nothing in the v4 panel fills, so both sat at the
    /// whole budget on every fleet: review finding 11 again, on two more tabs.
    /// That stopped being harmless when the panel took the tallest tab's height
    /// (`PanelV4`): a list pinned at the cap would have pinned every tab there.
    @State private var sessionsContentHeight: CGFloat = 0
    @State private var toolsContentHeight: CGFloat = 0

    /// Which row's hover card is showing (option H, unit H2), by
    /// ``FleetSectionRow/id``, because an account in two groups draws two
    /// lines. The card hangs from ``v4Body``, never from the list; see
    /// `AccountHoverCard.swift`.
    @State private var hoverCard = HoverCardTracker()

    /// The account whose segment the pointer is on in the strip over the
    /// Accounts tab (unit H3), by ``Account/id``. Lights every line of that
    /// account; opens no hover card.
    @State private var litAccount: String?

    /// The accounts whose card is kept open in the Accounts tab ("Keep Card
    /// Open" in the row's right-click menu, Gil 2026-10-14), by
    /// ``Account/id``. Persisted under ``keptOpenCardsKey`` in TcrBar's own
    /// `UserDefaults`, the way ``expandedGroups`` is, so the choice outlives a
    /// panel close and an app restart on this Mac and never reaches the `tcr`
    /// config file. Pruned on each poll (``pruneKeptOpenCards()``).
    @State private var keptOpen: KeptOpenCards

    /// Internal, not `private`, for the reason ``expandedGroupsKey`` is.
    static let keptOpenCardsKey = "keptOpenAccountCards"

    /// Accounts / Sessions / Tools (F2 + F3). `.accounts` selected by default.
    @State private var selectedTab: PanelTab = .accounts

    /// The Claude Code session files joined to the wire's `Session`s for the
    /// Sessions tab — see ``SessionFiles``. Read once on appear and again
    /// every poll; never on every render, since ``SessionFiles/read(directory:)``
    /// touches disk.
    @State private var sessionFiles: [String: SessionFile] = [:]

    /// The Codex sessions' rollout files, remembered across polls — see
    /// ``CodexRolloutJoin``. Merged into ``sessionFiles`` by
    /// ``refreshSessionFiles()``.
    @State private var codexRolloutJoin = CodexRolloutJoin()
    @State private var sessionFilesReading = false

    /// What the box itself is doing, for the Tools tab's machine line. `nil`
    /// until the first reading lands, which is the state the line draws
    /// nothing in: the alternative is "load 0.0 of 0" for one frame, and a
    /// zero nobody measured is the one thing this tab refuses everywhere
    /// else. Read on appear and on every poll — never per render, since
    /// ``MachineStats/read()`` walks the process table.
    @State private var machine: MachineStats?
    @State private var machineReading = false
    /// Whether the fan popover shows. The model is ``fans``.
    @State private var showFanPopover = false

    /// What each RUNNING Bash call's process tree is costing, keyed by
    /// ``SessionToolEntry/id`` — the row's `640% · 2.1G`, and the pid
    /// its ✕ would signal. Empty for every call this build could not match a
    /// process to, which is the state that draws neither figure nor button.
    ///
    /// Refreshed on the same poll as ``sessionFiles`` and ``machine``, and
    /// never per render: it walks the process table. The CPU figure is a rate
    /// between two of these polls, so the FIRST poll for a call carries none
    /// (``RunningCallStats/cpuPercent`` is `nil`) and the row prints memory
    /// alone rather than a 0% nobody measured.
    @State private var runningProcesses: [String: RunningCallStats] = [:]
    /// A process walk is out (``refreshProcesses()``).
    @State private var processesReading = false
    /// A refresh was asked for while a walk was out; one more runs when it returns.
    @State private var processesStale = false

    /// When this app first saw the fleet read live with every account at
    /// zero requests, in a row. `nil` once any account has served a request,
    /// or the read stops being live, so a proxy that starts answering resets
    /// the clock rather than keeping the old start time. See
    /// ``NoRequestsBanner``.
    @State private var zeroRequestsSince: Date?

    /// The running `claude` process count, from the same off-main walk that
    /// fills ``runningProcesses`` (``PanelProcesses``). `nil` before the first
    /// read.
    @State private var claudeCount: Int?

    /// Where Claude is routed, read once per poll rather than once per render
    /// so `body` never touches disk. See ``ClaudeRouteRead``.
    @State private var claudeRoute: ClaudeRouteRead.Route?

    /// The running codex sessions the render harness names for the Codex line.
    /// The live panel never reads it: the shell decides that line at each
    /// opening (``CodexBannerSnapshot``).
    @State private var codexCount: Int?

    /// When the Codex request count stopped moving, as the render harness names
    /// it. The live clock is the shell's (``CodexQuietClock``).
    @State private var codexZeroRequestsSince: Date?

    /// Whether this Mac shares its accounts with trusted Macs, for the Codex
    /// refusal line, when the render harness names it; `nil` reads the peers
    /// controller.
    private let peerSharingSeed: Bool?

    /// The home folder a Codex path is shortened against, as `~`.
    private let homeDirectory: String

    /// The tcr inside TcrBar when this Mac has no other, for the Codex line that
    /// says to start codex with `tcr run --codex`; `nil` while unknown.
    private let bundledTcrSeed: String?

    /// The version the footer line states, as the render harness names it. An
    /// unbundled binary has no Info.plist, so without a seed every render read
    /// a bare "TcrBar" and the version line was never drawn at its real width.
    /// `nil` in the live app, which reads ``AppBuild``.
    private let appVersionSeed: String?

    /// The kill a confirm is currently open for, `nil` when none is.
    ///
    /// The request holds what the DIALOG needs to name — the command and the
    /// session — and what the kill needs to RE-MATCH: the session pid and the
    /// call's start. It deliberately does not hold a pid. A pid is a claim
    /// about the poll that produced it, and the process it named can exit
    /// between the poll and the click, with its number handed to something
    /// else; ``performKill(_:)`` matches again at click time and signals only
    /// what that match returns.
    @State private var killRequest: KillRequest?

    /// Every stored property above still gets its usual default — this exists
    /// only so ``RenderStates`` can seed ``selectedTab`` deterministically.
    /// `@State`'s wrapped value can only be seeded through
    /// `State(initialValue:)` in an initializer; a plain assignment in
    /// `.onAppear` would work for the live app but leaves the render
    /// harness's very first (and only) frame racing SwiftUI's own appearance
    /// timing, which `ImageRenderer` does not document.
    init(
        poller: StatusPoller,
        server: ServerController,
        loginItem: LoginItem,
        accounts: AccountController,
        control: ControlAccountController,
        awake: AwakeController,
        updater: Updater,
        groupController: GroupController,
        removeController: RemoveAccountController,
        routeController: ClaudeRouteController,
        startServerAtLaunch: Binding<Bool>,
        codexPresence: CodexPresence,
        resolveCodexPresenceForLogin: (() async -> CodexPresence)? = nil,
        // `nil` means a store of the panel's own, made below: a default argument
        // is evaluated off the main actor, where the store cannot be made.
        codexNotes: CodexNoteStore? = nil,
        codexBannerSnapshot: CodexBannerSnapshot? = nil,
        bundledTcrWithoutCLI: String? = nil,
        snapshotMode: Bool = false,
        snapshotKeepsScrollViews: Bool = false,
        onWhatsNew: @escaping () -> Void = {},
        onSettings: @escaping () -> Void = {},
        runOpenPanel: @escaping (NSOpenPanel) -> URL? = { _ in nil },
        onFindingTurnedOn: @escaping () -> Void = {},
        initialTab: PanelTab = .accounts,
        panelTabs: PanelTabsPreference? = nil,
        diskSettings: DiskSettings? = nil,
        // Found in review (2026-09-12): `snapshotMode` never reads
        // real session files (comment above, `body`'s `.onAppear`), so every
        // render-states Sessions/Tools fixture used to join to NOTHING and
        // read `.unknown` → the summary line's "idle" bucket for every
        // session, regardless of what the fixture's own `Session.tools`
        // narrative says. `RenderStates` seeds this so its fixture sessions
        // actually carry the busy/waiting/idle status their own doc-comments
        // describe, instead of the pixelmatch gate comparing a made-up
        // "0 busy · 0 waiting · 3 idle" against the mockup's real counts.
        initialSessionFiles: [String: SessionFile] = [:],
        // Seeded for the same reason `initialSessionFiles` is: `snapshotMode`
        // never reads the real machine (the render harness must draw the same
        // pixels on any box, at any load), so a fixture hands the machine line
        // its numbers and the live app leaves this `nil` and reads them.
        initialMachineStats: MachineStats? = nil,
        // Seeded for the same reason the two above are: `snapshotMode` never
        // reads the live process table, so without this the render harness
        // draws every running row with no cpu/memory clause and no ✕, and the
        // fixture reviews a layout the app no longer has.
        initialRunningProcesses: [String: RunningCallStats] = [:],
        // Which TIMED OUT TODAY classes start open. Seeded for one render
        // scene: the disclosure is the whole point of that card — a count
        // that opens to the commands behind it — and a harness that can only
        // ever draw it closed leaves the half that answers the question
        // unreviewed.
        initialExpandedTimeoutClasses: Set<String> = [],
        // Seeded for the same reason the three above are: the render harness
        // never runs the real clock or the real process table, so without
        // this the no-requests banner scene has no way to be five minutes
        // into a zero-request read.
        initialZeroRequestsSince: Date? = nil,
        initialClaudeCount: Int? = nil,
        initialClaudeRoute: ClaudeRouteRead.Route? = nil,
        // Seeded for the same reason as the three above, for the Codex line:
        // the render harness never reads the process table or the real clock, so
        // without these no scene can be five minutes into a quiet Codex pool with
        // codex running.
        initialCodexCount: Int? = nil,
        initialCodexZeroRequestsSince: Date? = nil,
        // Seeded because the harness never reads the peers file: the one scene
        // whose refusal line says trusted Macs cannot serve Codex requests names
        // the sharing it draws. `nil`, the live app's value, reads the controller.
        initialPeerSharing: Bool? = nil,
        // The home a Codex path is shortened against. The harness never names
        // the real home: `nil`, the live app's value, reads ``HomePath/current``.
        initialHomeDirectory: String? = nil,
        // The tcr inside TcrBar when no other is found, which the Codex line
        // names. Seeded because a render never reads the bundle or the disk for
        // it; the live app resolves it beside ``codexPresence``.
        initialBundledTcrWithoutCLI: String? = nil,
        // The marketing version the footer line states. Seeded because a render
        // runs outside the bundle and has none; the live app reads the bundle.
        initialAppVersion: String? = nil,
        // The row (``FleetSectionRow/id``) whose hover card shows on the first
        // frame. The render harness has no pointer, so this is the only way it
        // can draw the card; the live app leaves it `nil` and the pointer
        // drives it.
        initialHoverCard: String? = nil,
        // The account (``Account/id``) whose strip segment is pointed at on
        // the first frame, for the same reason: the harness has no pointer.
        initialLitAccount: String? = nil,
        // The kept-open set for the first frame. `nil`, the live app's value,
        // reads ``keptOpenCardsKey``; the render harness passes its own set
        // for every scene, so an operator's real choice never leaks into a
        // render.
        initialKeptOpen: KeptOpenCards? = nil,
        // The fans, owned by the shell. `nil` (the render harness) is a pinned
        // model that runs nothing and reads no registration.
        fans: FanControlModel? = nil
    ) {
        self.poller = poller
        self.server = server
        self.loginItem = loginItem
        self.accounts = accounts
        self.control = control
        self.awake = awake
        self.updater = updater
        self.groupController = groupController
        self.removeController = removeController
        self.routeController = routeController
        self.fans = fans ?? .pinned(fanControl: nil, heat: nil, registration: .notRegistered)
        self._startServerAtLaunch = startServerAtLaunch
        self.codexBannerSnapshot = codexBannerSnapshot ?? CodexBannerSnapshot()
        self.codexPresence = codexPresence
        self.resolveCodexPresenceForLogin = resolveCodexPresenceForLogin
        self.codexNotes = codexNotes ?? CodexNoteStore()
        self.bundledTcrWithoutCLI = bundledTcrWithoutCLI
        self.snapshotMode = snapshotMode
        self.snapshotKeepsScrollViews = snapshotKeepsScrollViews
        self.onWhatsNew = onWhatsNew
        self.onSettings = onSettings
        self.runOpenPanel = runOpenPanel
        self.onFindingTurnedOn = onFindingTurnedOn
        self._selectedTab = State(initialValue: initialTab)
        self.panelTabs = panelTabs ?? PanelTabsPreference()
        self._disk = StateObject(wrappedValue: DiskController(settings: diskSettings))
        self._sessionFiles = State(initialValue: initialSessionFiles)
        self._machine = State(initialValue: initialMachineStats)
        self._runningProcesses = State(initialValue: initialRunningProcesses)
        self._expandedTimeoutClasses = State(initialValue: initialExpandedTimeoutClasses)
        self._zeroRequestsSince = State(initialValue: initialZeroRequestsSince)
        self._claudeCount = State(initialValue: initialClaudeCount)
        self._claudeRoute = State(initialValue: initialClaudeRoute)
        self._codexCount = State(initialValue: initialCodexCount)
        self._codexZeroRequestsSince = State(initialValue: initialCodexZeroRequestsSince)
        self.peerSharingSeed = initialPeerSharing
        self.homeDirectory = initialHomeDirectory ?? HomePath.current
        self.bundledTcrSeed = initialBundledTcrWithoutCLI
        self.appVersionSeed = initialAppVersion
        self._hoverCard = State(initialValue: HoverCardTracker(shown: initialHoverCard))
        self._litAccount = State(initialValue: initialLitAccount)
        self._keptOpen = State(
            initialValue: initialKeptOpen
                ?? KeptOpenCards(
                    UserDefaults.standard.stringArray(forKey: Self.keptOpenCardsKey) ?? []))
    }

    /// `TCRBAR_LEGACY_PANEL=1` draws the pre-v4 panel instead, for one release,
    /// so the two can be put side by side on the same live fleet. Read once per
    /// render off the environment rather than a preference: it is a comparison
    /// switch for whoever is holding the migration, not a setting anyone ships.
    static var drawsLegacyPanel: Bool {
        ProcessInfo.processInfo.environment["TCRBAR_LEGACY_PANEL"] == "1"
    }

    var body: some View {
        let _ = PanelDrawCount.body()
        Group {
            if Self.drawsLegacyPanel {
                legacyBody
            } else {
                v4Body
            }
        }
        // `snapshotMode` never touches disk here: the render harness's session
        // ids are fixture strings that join to nothing real, so the read
        // would only ever populate an unused dictionary — see
        // `RenderStates.swift`'s sessions-tab fixtures.
        //
        // The Codex lines are not read here: the shell decides them at each
        // opening from its own poll (`CodexBannerSnapshot`), because this view
        // does not exist yet when the first opening is decided. The one fact
        // only this view has, whether this Mac shares its accounts, is handed
        // to it.
        .onAppear {
            if !snapshotMode {
                codexBannerSnapshot.peerSharing = peers.snapshot.sharing
                // The process walk (claude count, Tools stats) runs when the
                // session files land, off the main thread: refreshProcesses().
                refreshSessionFiles()
                refreshMachine()
                claudeRoute = ClaudeRouteRead.current()
            }
            syncPeersProvider()
        }
        .onChange(of: peers.snapshot.sharing) { sharing in
            if !snapshotMode { codexBannerSnapshot.peerSharing = sharing }
        }
        .onChange(of: poller.lastPollAt) { _ in
            if !snapshotMode {
                refreshSessionFiles()
                refreshMachine()
                refreshZeroRequestsSince()
                claudeRoute = ClaudeRouteRead.current()
                pruneKeptOpenCards()
            }
            syncPeersProvider()
        }
        // The kill confirm. `docs/design/tools-tab.md`: "a destructive control
        // confirms … kill asks once, names the command it will signal."
        // EVERY time, with no "don't ask again": the cost of a wrong kill is a
        // command an operator cannot get back, and the rule that a confirm can
        // be switched off is how a destructive control becomes a one-click one.
        //
        // Attached here rather than inside the Tools list because the list is
        // rebuilt on every poll — a dialog anchored to a row that re-renders
        // mid-confirm dismisses itself under the pointer.
        .confirmationDialog(
            "Kill this command?",
            isPresented: Binding(
                get: { killRequest != nil },
                set: { presented in if !presented { killRequest = nil } }
            ),
            presenting: killRequest
        ) { request in
            Button("Kill", role: .destructive) { performKill(request) }
            Button("Cancel", role: .cancel) { killRequest = nil }
        } message: { request in
            Text(request.message)
        }
        // The sheet IS `loginSession != nil` — dismissing by any route (Esc,
        // click-away) runs the same cancel the button does, because a login
        // left running would keep a loopback listener open, ready to accept a
        // callback for a flow the person just abandoned: for the rest of a
        // Claude login's 2-minute timeout, and for good on a Codex sign-in,
        // whose `codex login` has no timeout. Quitting TcrBar, or a rebuild
        // that drops the session, cancels it too (`LoginSession.cancel()`).
        .sheet(
            isPresented: Binding(
                get: { loginSession != nil },
                set: { presented in if !presented { endLogin(cancelling: true) } }
            )
        ) {
            if let loginSession {
                LoginSheetHost(
                    session: loginSession,
                    bundledTcrWithoutCLI: bundledTcrWithoutCLI,
                    onCopyLink: { url in
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    },
                    onCancel: { endLogin(cancelling: true) },
                    onDone: { endLogin(cancelling: false) },
                    onChoose: { request in beginLogin(request) },
                    onImportLink: { chooseCodexFolder(for: loginSession) },
                    onConfirmImport: {
                        if let request = loginSession.request { beginLogin(request) }
                    },
                    onChooseCodex: { chooseCodexExecutable(for: loginSession) }
                )
            }
        }
    }

    /// The panel as `docs/design/panel-tabs-mockup.html` draws it — chrome from
    /// ``PanelV4``, the Accounts tab transcribed class by class under
    /// `PanelV4/`, and Sessions and Tools still drawn by the views below (Gil,
    /// 2026-09-13: "i think just accounts need fixing … the others i think ours
    /// look better").
    private var v4Body: some View {
        PanelV4(
            freshness: poller.lastPollAt.map { freshnessLabel(since: $0, now: Date()) },
            tabs: v4Tabs,
            selected: visibleTab,
            badges: v4Badges,
            onSelect: { selectedTab = $0 },
            onSettings: onSettings,
            accountCount: v4AccountCount,
            summary: { tab in v4Summary(tab) },
            content: { tab in v4Content(tab) },
            footer: { tab in v4Footer(tab) }
        )
        // Every tab stays drawn under the selected one (`PanelV4`), so a
        // switch fires no `onAppear`. The lent-to read the Accounts tab makes
        // on each visit rides the selection instead.
        .onChange(of: visibleTab) { tab in
            if tab == .accounts { refreshLentTo() }
        }
        // At the panel root, so the list's `ScrollView` cannot clip it and,
        // being an overlay, it cannot change the panel's size. See
        // `AccountHoverCard.swift`.
        .accountHoverCard(
            shown: hoverCard.shown,
            onHover: { inside in
                if inside {
                    hoverCard.cardEntered()
                } else {
                    hoverCard.cardLeft()
                    settleHoverCardSoon()
                }
            },
            card: { row in hoverCardBody(row) }
        )
    }

    /// The account's full card, as it was drawn in the list before option H,
    /// with the same gear and right-click menu from `AccountRow`'s one
    /// definition.
    @ViewBuilder
    private func hoverCardBody(_ row: FleetSectionRow) -> some View {
        if case .loaded(let fleet) = poller.state {
            let signIn = { reloginAccount(row.account) }
            AccountHoverCardContent(
                row: row, now: Date(), snapshotMode: snapshotMode,
                namesProvider: fleet.holdsCodex,
                reset: cardReset(row.account, in: fleet),
                onSignIn: signIn
            ) {
                v4AccountRow(row.account, in: fleet, actionsOnly: true)
            } menu: {
                v4AccountRow(row.account, in: fleet, menuOnly: true)
            }
        }
    }

    /// A leave waits a moment before the card goes, so the pointer can cross
    /// from a line onto its card (``HoverCardTracker/settle()``).
    private func settleHoverCardSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + V4.hoverCardGraceSeconds) {
            hoverCard.settle()
        }
    }

    /// Every account row the Accounts tab would draw, or `nil` when there is no
    /// fleet to draw — what `PanelDensity.auto` decides against. Parked and
    /// disabled rows count: they cost the panel exactly as much height as a
    /// serving one, and the rule is about how much is in the panel.
    private var v4AccountCount: Int? {
        guard case .loaded(let fleet) = poller.state else { return nil }
        return fleet.accounts.count
    }
    /// A row `tcr` sent that this build could not read, on one line under the
    /// summary. Nothing else shares this line.
    ///
    /// Review finding 15 first put this notice on screen: `Fleet.unreadableNotice`
    /// had four references, all inside `StatusPoller`, and reached no view — so
    /// thirteen accounts rendered as twelve with no sentence saying one was
    /// lost, which `Fleet`'s own doc-comment (`FleetStatus.swift:2111-2114`)
    /// says must never happen. The same finding put "which account every
    /// quota measurement was taken through" on this line too, sharing it with
    /// the notice above; that clause moved to the control account's own card
    /// as a `CONTROL` pill (a whole row was a lot of space for one designation
    /// that a pill says in the same place every other designation already
    /// lives), so this line is the notice alone now, drawn only when there is
    /// one.
    ///
    /// The notice is `Tok.spent`, as the review's After asks.
    @ViewBuilder
    private func accountsProvenanceLine(_ fleet: Fleet) -> some View {
        if let notice = fleet.unreadableNotice {
            Text(notice)
                .font(V4.font(V4.muteSize))
                .foregroundStyle(Tok.spent)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, V4.summaryPaddingSide)
                .padding(.bottom, V4.summaryPaddingBottom)
                .accessibilityLabel("\(notice). tcr sent a row this build could not decode.")
        }
    }

    /// The line a colleague's panel never had: the proxy is up, an account
    /// was added, and nothing has reached it. `Tok.near`, the same amber
    /// `verdictLine` already uses for "nothing failed, but nothing happened
    /// either." See ``NoRequestsBanner``.
    @ViewBuilder
    private func noRequestsBanner(_ fleet: Fleet) -> some View {
        if let text = noRequestsBannerText(fleet) {
            Text(text)
                .font(V4.font(V4.muteSize))
                .foregroundStyle(Tok.near)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, V4.summaryPaddingSide)
                .padding(.bottom, V4.summaryPaddingBottom)
        }
    }

    /// The one Codex line, under the Claude one and built the same way: amber
    /// when it asks for action, dim when it only reports. The live panel draws
    /// what the shell decided at this opening; a render the harness has not
    /// opened builds it from the harness's seeds. See ``CodexBanner``. Its
    /// commands are drawn as ``CommandProseText``: without their backticks,
    /// never broken inside a path or a flag, and copied from the line's menu.
    private func codexSessionsNotice(_ fleet: Fleet) -> String? {
        snapshotMode && !codexBannerSnapshot.hasOpened
            ? SessionsCodexCopy.trafficWithoutSessionsLine(fleet) : codexBannerSnapshot.sessionsLine
    }

    private func currentCodexBanner(_ fleet: Fleet) -> CodexBanner? {
        CodexBanner.current(
            fleet: fleet, codexProcesses: codexCount,
            codexQuietFor: codexZeroRequestsSince.map { Date().timeIntervalSince($0) },
            peerSharing: peerSharingSeed ?? peers.snapshot.sharing,
            bundledTcrWithoutCLI: snapshotMode ? bundledTcrSeed : bundledTcrWithoutCLI)
    }

    @ViewBuilder
    private func codexBanner(_ fleet: Fleet) -> some View {
        if let banner = snapshotMode && !codexBannerSnapshot.hasOpened
            ? currentCodexBanner(fleet) : codexBannerSnapshot.shown
        {
            CommandProseText(text: banner.text, size: V4.muteSize)
                .font(V4.font(V4.muteSize))
                .foregroundStyle(banner.tint == .near ? Tok.near : Tok.dim)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, V4.summaryPaddingSide)
                .padding(.bottom, V4.summaryPaddingBottom)
                .accessibilityLabel(CommandProse.spoken(banner.text))
        }
    }

    /// "Send `claude` through tcr?", drawn when the shell decided at open that
    /// this opening shows it (``ClaudeRouteController/promptShown``). It is
    /// never added or removed while the panel is open; answering swaps its
    /// buttons for one line in the same space. See ``ClaudeRoutePromptView``.
    @ViewBuilder
    private var claudeRoutePrompt: some View {
        if routeController.promptShown {
            ClaudeRoutePromptView(
                outcome: routeController.promptOutcome,
                pending: routeController.pending,
                onAnswer: { answer in
                    if answer == .everyLaunch, !ClaudeRouteConfirm.everyLaunch() { return }
                    Task { await routeController.answerPrompt(answer) }
                }
            )
            .padding(.horizontal, V4.summaryPaddingSide)
            .padding(.bottom, V4.summaryPaddingBottom)
        }
    }

    /// Is there a fleet to draw tabs over? `.loaded` with at least one account
    /// — the exact case ``v4Content`` gives a tab body to. Every other state
    /// (pending, tool missing, command failed, undecodable, empty fleet) falls
    /// to one banner that is the same on all three tabs.
    private var hasFleet: Bool {
        if case .loaded(let fleet) = poller.state, !fleet.accounts.isEmpty { return true }
        return false
    }

    /// The tabs the strip may offer, and the one that is really on screen.
    ///
    /// Review finding 14: with no fleet, two of the three tabs led nowhere.
    /// Tapping Sessions moved the selected pill and changed nothing else — a
    /// control reporting a state change that did not happen — and, worse, it
    /// took Start server, Refresh, Add account and Take over port off the one
    /// screen whose entire purpose is recovery, because ``v4Footer`` gates
    /// those on the Accounts tab. Hidden controls, on the state that needs
    /// them most.
    ///
    /// So a panel with no fleet offers the one tab it can actually draw.
    /// ``selectedTab`` is left untouched rather than reset: it is the
    /// operator's standing choice (and a persisted preference), and a fleet
    /// coming back should return them to the tab they were on, not to
    /// whatever an outage picked for them.
    ///
    /// Disk and Peers show as Settings says (``PanelTabsPreference``). The
    /// render harness keeps the four tabs its existing scenes were drawn with;
    /// the Disk scenes compose their own strip.
    private var v4Tabs: [PanelTab] {
        guard hasFleet else { return [.accounts] }
        if snapshotMode { return PanelTab.allCases.filter { $0 != .disk } }
        let shown = Set(panelTabs.shown(from: PanelTab.allCases.map(\.rawValue)))
        return PanelTab.allCases.filter { shown.contains($0.rawValue) }
    }

    /// The tab whose body, summary, footer text and actions are actually
    /// drawn. Reading ``selectedTab`` directly is the bug: it can name a tab
    /// the strip is not offering, which a tab hidden in Settings now also is.
    private var visibleTab: PanelTab { v4Tabs.contains(selectedTab) ? selectedTab : .accounts }

    /// A badge per tab, from the same counts on EVERY tab — including the one
    /// being looked at, which the pre-v4 strip dropped: it drew zero badge
    /// pixels on Accounts while showing both counts on Sessions and Tools.
    /// Accounts itself carries no count of its own; the summary line directly
    /// above it already counts the fleet.
    private var v4Badges: [PanelTab: Int] {
        var out: [PanelTab: Int] = [:]
        // A pairing request is the one thing on this panel that is WAITING on
        // the operator (decision row 10), and it expires in ten minutes. It
        // had no badge at all, so a knock could arrive and expire while
        // somebody sat on the Accounts tab and was never told.
        //
        // `pendingCount` is the producer's own count, not `pending.count`:
        // when the binary holds rows back the two disagree on purpose, and
        // the number a badge shows is the number of requests, not the number
        // of rows this build happened to be sent.
        //
        // Read off the SAME controller the Peers tab and the account cards
        // read, so the badge and the rows cannot show two instants. Its
        // cadence is that controller's: a poll while the Peers tab is open,
        // and one read per visit to the Accounts tab.
        if peers.snapshot.pendingCount > 0 { out[.peers] = peers.snapshot.pendingCount }
        guard case .loaded(let fleet) = poller.state else { return out }
        if !fleet.sessions.isEmpty { out[.sessions] = fleet.sessions.count }
        if !fleet.toolsRunning.isEmpty { out[.tools] = fleet.toolsRunning.count }
        return out
    }

    @ViewBuilder
    private func v4Summary(_ tab: PanelTab) -> some View {
        if case .loaded(let fleet) = poller.state, !fleet.accounts.isEmpty {
            switch tab {
            case .accounts:
                if let money = SummaryLine.accounts(fleet) { money }
                accountsProvenanceLine(fleet)
                noRequestsBanner(fleet)
                // The question about claude follows the Claude line, and the
                // Codex line comes last. The shell freezes it for this opening,
                // so polling cannot insert it or move the account list.
                claudeRoutePrompt
                codexBanner(fleet)
            // Both gated on `sessionsSupported`, which is the guard the pre-v4
            // header at ``header`` has always carried and the v4 summary block
            // dropped: a server that predates the sessions wire reports no
            // sessions and no tool calls, and "0 sessions · 0 busy · 0 waiting
            // · 0 idle" over the banner that says so is four fabricated
            // measurements. `FleetStatus.swift:2241-2244` refuses the same
            // false zero one clause over (`toolsOverOneMinute` returns `nil`
            // rather than 0) and `StatusPoller.swift:102-106` refuses it for
            // the menu bar. The tab body's own banner — "This server predates
            // sessions — update tcr." — is then the only sentence on screen
            // about either count, which is the whole truth and all of it.
            case .sessions:
                if fleet.sessionsSupported {
                    sessionsSummaryLine(fleet)
                        .padding(.horizontal, V4.summaryPaddingSide)
                        .padding(.bottom, V4.summaryPaddingBottom)
                }
            case .tools:
                if fleet.sessionsSupported {
                    toolsSummaryLine(fleet)
                        .padding(.horizontal, V4.summaryPaddingSide)
                        .padding(.bottom, V4.summaryPaddingBottom)
                }
            // No summary line: a summary of nothing is a fabricated
            // measurement, which is the same refusal the two tabs above make
            // when the server predates the sessions wire. Disk's headline is
            // inside its own tab, beside the figures it sums.
            case .peers, .disk:
                EmptyView()
            }
        }
        v4UpdateRow
    }

    /// The v4 panel's version of ``updateStateLine``, drawn under
    /// ``v4Summary`` on EVERY tab — outside the `switch` above, which is why
    /// it survives a tab change the summary itself does not. Restored after
    /// the v4 migration (#248) left an available update announced only by
    /// Sparkle's own dialog, Settings, and the right-click menu: `rg -n
    /// updateStateLine FleetView.swift` before this change found it wired
    /// only from the legacy `header`, which `v4Body` never draws.
    ///
    /// Shares ``UpdateState/headerMessage`` with the legacy line rather than
    /// reconstructing the wording: one sentence, one place that decides what
    /// each state says. `.unknown`/`.upToDate` draw nothing, matching
    /// ``updateStateLine``'s own reasoning — a permanent "you're up to date"
    /// row has no place here either.
    @ViewBuilder
    private var v4UpdateRow: some View {
        if let message = updater.updateState.headerMessage {
            let isFailure: Bool = {
                if case .failed = updater.updateState { return true }
                return false
            }()
            HStack(alignment: .top, spacing: V4.buttonGap) {
                Text(message)
                    .font(V4.font(V4.muteSize))
                    .foregroundStyle(isFailure ? Tok.spent : Tok.accent)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    // The failure line is the retry: no button next to a
                    // sentence that already reads as an error, matching
                    // ``updateStateLine``'s own tappable-text treatment.
                    .onTapGesture { if isFailure { updater.checkForUpdates() } }
                if !isFailure {
                    Spacer(minLength: 0)
                    V4Button(title: "Update…", role: .normal) { updater.checkForUpdates() }
                }
            }
            .padding(.horizontal, V4.summaryPaddingSide)
            .padding(.bottom, V4.summaryPaddingBottom)
        }
    }

    @ViewBuilder
    private func v4Content(_ tab: PanelTab) -> some View {
        switch poller.state {
        case .loaded(let fleet) where !fleet.accounts.isEmpty:
            switch tab {
            case .accounts:
                // Over the list and outside its `ScrollView`, so it does not
                // scroll; the list's own budget is unchanged and the panel
                // grows by the strip (option H's note: "the list is the same").
                accountsStrip(fleet)
                if fleet.source.countersAreStructural {
                    offlineNotice(fleet.source)
                }
                if listsUnscrolled {
                    accountsTabV4(fleet)
                        .hoverCardList()
                } else {
                    ScrollView {
                        accountsTabV4(fleet)
                            // On the CONTENT, never on the `ScrollView`: a
                            // reader attached outside the frame reports the
                            // frame back to itself, which is a measurement of
                            // this line rather than of the fleet.
                            .background(
                                GeometryReader { proxy in
                                    Color.clear.preference(
                                        key: V4ContentHeightKey.self,
                                        value: proxy.size.height)
                                }
                            )
                    }
                    .frame(height: v4ListHeight(for: fleet))
                    // The VISIBLE list, after the frame, so "the lower half"
                    // means the lower half of what the reader can see.
                    .hoverCardList()
                    .onPreferenceChange(V4ContentHeightKey.self) {
                        v4ContentHeight = PanelHeight.settled(v4ContentHeight, $0)
                    }
                }
            case .sessions:
                sessionsTab(fleet)
            case .tools:
                toolsTab(fleet)
            case .peers:
                // The SAME controller the accounts tab reads `lentTo` from.
                // One per panel: two would poll `tcr peer ls` twice and could
                // show two instants of one file, which is the disagreement
                // `PeersSnapshot`'s own header exists to prevent.
                // `isActive`: the tab is drawn, hidden, under every other
                // one (`PanelV4`), so its three-second read starts when it is
                // selected rather than when it appears.
                PeersView(
                    controller: peers, snapshotMode: snapshotMode,
                    isActive: visibleTab == .peers,
                    onOpenSettings: onSettings,
                    // The same act the menu bar item runs, off the same
                    // `Updater` the header's own "Update…" button uses, so the
                    // card cannot start a second kind of update check.
                    onCheckForUpdates: { updater.checkForUpdates() },
                    onFindingTurnedOn: onFindingTurnedOn)
            case .disk:
                // Drawn hidden under the selected tab like Peers, so it starts
                // its scanner on being selected, not on appearing.
                DiskTabV4(controller: disk, snapshotMode: snapshotMode, isActive: visibleTab == .disk)
            }
        default:
            // Every not-a-fleet state keeps the banner it already had: those
            // are sentences, not layout, and the migration has no quarrel
            // with them.
            content
        }
    }

    /// One `tcr peer ls --json`, for the lent-to lines. Never on a cadence:
    /// see ``peers``. Skipped in `snapshotMode`, where the whole harness
    /// contract is that nothing shells out.
    private func refreshLentTo() {
        guard !snapshotMode else { return }
        Task { await peers.refresh() }
    }

    /// The strip over the Accounts tab (unit H3), from the same sections,
    /// caps and forms ``AccountsTabV4`` draws, so its segments read in the
    /// list's own order.
    private func accountsStrip(_ fleet: Fleet) -> some View {
        FleetStripHeader(
            strip: AccountsTabV4<EmptyView, EmptyView>.strip(
                fleet: fleet, controlName: control.current, expandedGroups: expandedGroups,
                lentTo: peers.snapshot.lentTo, exits: peers.snapshot.exits,
                keptOpen: keptOpen, now: Date()),
            lit: litAccount
        ) { account, inside in
            if inside {
                litAccount = account
            } else if litAccount == account {
                litAccount = nil
            }
        }
    }

    private func accountsTabV4(_ fleet: Fleet) -> some View {
        accountsTabBody(fleet)
            // One read per visit to this tab, for the lent-to lines. The read
            // itself is a detached task inside ``refreshLentTo()``, so a slow
            // `tcr` cannot hold up this draw. The tab appears with the panel
            // whichever tab is selected (`PanelV4` draws all of them), so this
            // reads only when it is the one on screen; ``v4Body``'s
            // `onChange(of: visibleTab)` covers a switch to it.
            .onAppear { if visibleTab == .accounts { refreshLentTo() } }
    }

    private func accountsTabBody(_ fleet: Fleet) -> some View {
        AccountsTabV4(
            fleet: fleet,
            controlName: control.current,
            expandedGroups: expandedGroups,
            onToggleGroup: { toggleGroupExpansion($0) },
            now: Date(),
            lentTo: peers.snapshot.lentTo,
            exits: peers.snapshot.exits,
            exitPeers: peers.snapshot.rows.filter { $0.trust == .trusted }.map(\.title),
            exitPeerRows: peers.snapshot.entries,
            // Every account line is a `Menu` now (`AccountLineRow`), and
            // `ImageRenderer` draws a `Menu` as the "prohibited" glyph, so a
            // render has to ask for the still label.
            snapshotMode: snapshotMode,
            onSetExit: { account, route, must in
                peers.run(
                    PeerCommand.accountExit(account: account, route: route, must: must))
            },
            onOpenLender: { lender in
                // Two windows, one request: the pane opens that Mac's sheet
                // when it appears, and clears the route so it does not
                // re-open on the next visit.
                SettingsNavigation.shared.peerSheet = lender
                onSettings()
            },
            hoveredRow: hoverCard.shown,
            litAccount: litAccount,
            keptOpen: keptOpen,
            onHoverLine: { rowID, inside in
                if inside {
                    hoverCard.rowEntered(rowID)
                } else {
                    hoverCard.rowLeft(rowID)
                    settleHoverCardSoon()
                }
            },
            // Read here, on the panel's own controllers, because option H's
            // rows never drew them: a refused delete looked like no click.
            //
            // A Codex row also carries its own note: why it is signed out, from
            // the refresh error the server reports. It rides the same lines, so
            // it shows under the row without a hover and is read in list order.
            notices: { account in
                AccountRowNotice.collect(
                    deleteFailure: removeController.failure(for: account.ref),
                    deleteNotice: removeController.notice(for: account.ref),
                    groupFailure: groupController.failure(forAccount: account.ref),
                    toggleFailure: accounts.failure(for: account.ref),
                    codexNote: account.provider == .codex
                        ? CodexCardFacts.noteLine(
                            reloginRefusal: codexNotes.notes.reloginRefusal(for: account.ref),
                            loginError: codexNotes.notes.signedOutError(for: account.ref),
                            codexHome: codexNotes.notes.signedOutCodexHome(for: account.ref),
                            groupAddWarning: codexNotes.notes.groupAddWarning(for: account.ref)
                        ).map(AccountRowNotice.init(codexNote:))
                        : nil)
            },
            // The card's Reset button opens the same alert the menu's "Redeem
            // reset" does, from the same row (``cardReset(_:in:)``).
            reset: { account in cardReset(account, in: fleet) },
            onSignIn: { account in reloginAccount(account) },
            menu: { account in
                // The row's own actions, from the ONE definition of them —
                // `AccountRow`'s menu, rendered with no row around it. A second
                // copy of that menu for the v4 card is a second thing to keep in
                // step with `tcr`'s subcommands.
                v4AccountRow(account, in: fleet, menuOnly: true)
            },
            actions: { account in
                // The SAME definition again, drawn this time as the visible
                // controls in the card's trailing slot. `.contextMenu` was the
                // card's only interaction until now: seven per-account actions,
                // two destructive, reachable by pointer alone.
                v4AccountRow(account, in: fleet, actionsOnly: true)
            }
        )
    }

    /// The Reset button on an account's card: the confirm alert, the controller and
    /// the poll that follow the account's own "Redeem reset" menu item, called on the
    /// same `AccountRow` (``AccountRow/confirmRedeemReset()``), so the button and
    /// the menu are one way to spend a reset. Disabled while one is in flight. `nil`
    /// on an account that offers none, whose card draws no reset row.
    private func cardReset(_ account: Account, in fleet: Fleet) -> CardResetAction? {
        guard ResetRowFacts.canRedeem(account) else { return nil }
        return CardResetAction(
            pending: resets.isPending(account.ref),
            choices: ResetRowFacts.choices(account),
            disabledReason: ResetRowFacts.disabledReason(account),
            redeem: { kind in
                let row = v4AccountRow(account, in: fleet)
                if CodexCardFacts.canRedeemReset(account) {
                    row.confirmRedeemReset()
                } else {
                    row.confirmClaudeReset(kind)
                }
            })
    }

    /// One `AccountRow`, built exactly as the legacy panel builds it, rendering
    /// either its menu items alone or its visible controls alone. Both slots of
    /// the v4 card come through here so the two can never be wired to different
    /// controllers.
    private func v4AccountRow(
        _ account: Account, in fleet: Fleet, menuOnly: Bool = false, actionsOnly: Bool = false
    ) -> AccountRow {
        AccountRow(
            account: account,
            countersAreStructural: fleet.source.countersAreStructural,
            accounts: accounts,
            resets: resets,
            control: control,
            onChanged: { await poller.pollOnce() },
            onRelogin: { reloginAccount(account) },
            onReimport: { reimportAccount(account) },
            onMint: { mintAccountToken(account.ref) },
            onMintGroup: { group in mintGroupTokens(group) },
            groupController: groupController,
            removeController: removeController,
            codexNotes: codexNotes,
            allAccounts: fleet.accounts,
            snapshotMode: snapshotMode,
            menuOnly: menuOnly,
            actionsOnly: actionsOnly,
            cardKeptOpen: AccountsTabV4<EmptyView, EmptyView>.keepsTallCard(
                account, lentTo: peers.snapshot.lentTo, exits: peers.snapshot.exits)
                ? nil : keptOpen.contains(account.id),
            onToggleKeptOpen: { toggleKeptOpen(account.id) }
        )
    }

    /// `.foot` plus everything that has to sit above its rule: the action row,
    /// a login failure, and the not-supervised controls.
    private func v4Footer(_ tab: PanelTab) -> some View {
        PanelFooter(
            leading: v4FooterLeading(tab),
            leadingSystemImage: tab == .sessions ? "shippingbox" : nil,
            leadingHelp: tab == .accounts ? appBuildHelp : nil,
            link: tab == .accounts ? updateCheckLink : nil,
            trailing: v4FooterTrailing(tab)
        ) {
            VStack(alignment: .leading, spacing: V4.buttonGap) {
                if tab == .disk, let settings = disk.settings {
                    DiskAutoCleanLine(controller: disk, settings: settings, now: Date())
                }
                if tab == .accounts {
                    v4Actions
                }
                if let loginError {
                    Text(PredatesCodexRefusal.displayed(loginError))
                        .font(V4.font(V4.muteSize))
                        .foregroundStyle(Tok.spent)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // The Accounts tab draws this sentence inside `v4Actions`,
                // beside "Take over port…"; the other tabs, which draw no
                // server buttons, keep it on a line of its own.
                if server.drawsServerRow, tab != .accounts {
                    serverSentenceText
                }
                v4FooterAwakeQuit
            }
        }
    }

    /// What the server is doing, when it is not TcrBar's own child.
    ///
    /// Only when something is off (``ServerController/drawsServerRow``):
    /// "Supervised by TcrBar (pid N)" is what "Stop server" right above already
    /// says. Two lines tall whatever it says, so the panel does not move when one
    /// sentence replaces another; what `tcr` printed is the hover help.
    private var serverSentenceText: some View {
        Text(server.panelSentence(serving: poller.state.loadedFleet != nil))
            .font(V4.font(V4.footerSize))
            .foregroundStyle(Tok.mute)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: V4.serverSentenceHeight)
            .help(server.summary)
    }

    /// "Check for updates", the footer line's link beside the version (the
    /// footer mockup's option B). The same `Updater` as the menu bar item and
    /// the "Update…" button, so the panel cannot start a second kind of update
    /// check.
    private var updateCheckLink: PanelFooterLink {
        PanelFooterLink(
            title: "Check for updates",
            help: "Runs the same check as Check for Updates in the menu bar."
        ) { updater.checkForUpdates() }
    }

    /// The version line's hover help: the full label with its build sha, then
    /// the build number, so the line itself can state the version alone.
    private var appBuildHelp: String? {
        guard let label = AppBuild.label else { return nil }
        guard let build = AppBuild.buildDetail(buildNumber: AppBuild.buildNumber) else {
            return label
        }
        return "\(label), \(build)"
    }

    /// Last row above the rule, on every tab: it is app state, not tab state,
    /// so it does not switch with `visibleTab` the way `v4Actions` does.
    ///
    /// Left, the keep-awake switch; right, Quit behind the same confirm alert
    /// Settings uses (``QuitConfirmation``) — the panel's own most-expensive
    /// action, same as `v4Actions`' "Take over port…".
    ///
    /// "Check for updates" no longer sits here, beside Quit: it is a link on
    /// the version line below the rule (``updateCheckLink``), the footer
    /// mockup's option B. It left that line once because the build hash ran
    /// the label into the server sha and the link cut it to "TcrBar 1.1.18 ·
    /// a…"; the line now states the version alone and the hash is its hover
    /// help (``appBuildHelp``), which is what makes the room. Here it drew in
    /// the system accent, a blue no mockup uses, on a row that is otherwise
    /// app state.
    private var v4FooterAwakeQuit: some View {
        HStack(spacing: V4.buttonGap) {
            if snapshotMode {
                // `ImageRenderer` draws a `.switch` Toggle as a yellow
                // "prohibited" placeholder whatever its state, and these renders
                // are the README's screenshots. So the harness draws the switch
                // itself, which also makes its on/off state visible in a render
                // for the first time. The live panel never takes this branch.
                HStack(spacing: V4.buttonGap) {
                    Text("Keep awake")
                        .font(V4.font(V4.muteSize))
                        .foregroundStyle(Tok.mute)
                    SnapshotSwitch(isOn: awake.isOn)
                }
            } else {
                Toggle(
                    isOn: Binding(get: { awake.isOn }, set: { awake.setOn($0) })
                ) {
                    Text("Keep awake")
                        .font(V4.font(V4.muteSize))
                        .foregroundStyle(Tok.mute)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help("While any session is busy.")
                .accessibilityLabel("Keep this Mac awake")
            }
            Spacer(minLength: 0)
            V4Button(title: "Quit", role: .danger) { QuitConfirmation.confirm() }
        }
    }

    /// Where this tab's numbers come from — the mockup gives each tab its own
    /// provenance line rather than repeating one global block on all three.
    /// Sessions and Tools name codex once the loaded fleet holds a Codex
    /// account (``SessionsCodexCopy``); before a fleet loads they say what
    /// they always said.
    private func v4FooterLeading(_ tab: PanelTab) -> String {
        switch tab {
        // The version alone: its build sha is the hover help
        // (``appBuildHelp``), which leaves the line room for its link.
        case .accounts:
            guard let version = snapshotMode ? appVersionSeed : AppBuild.shortVersion else {
                return "TcrBar"
            }
            return "TcrBar \(version)"
        // Both Claude-only lines, here and in ``SessionsCodexCopy``, are sized
        // to fit beside their trailing fact at 372 pt: the longer "proxy +
        // Claude Code session files" and "from request bodies only · nothing
        // logged" both drew truncated, and the second is the panel's one
        // privacy claim.
        case .sessions:
            if case .loaded(let fleet) = poller.state {
                return SessionsCodexCopy.sessionsFooter(fleet)
            }
            return "proxy + session files"
        case .tools:
            if case .loaded(let fleet) = poller.state {
                return SessionsCodexCopy.toolsFooter(holdsCodex: fleet.holdsCodex)
            }
            return "request bodies only · nothing logged"
        case .peers: return "peer mesh · nothing built yet"
        case .disk: return DiskTab.footerLeading(roots: disk.roots.roots.count, progress: disk.progress)
        }
    }

    private func v4FooterTrailing(_ tab: PanelTab) -> String? {
        if tab == .sessions { return "sparkline: req/min, 30m" }
        if tab == .disk {
            return DiskTab.footerTrailing(disk.progress, last: disk.lastActivity, kept: disk.kept.count)
        }
        guard case .loaded(let fleet) = poller.state, let sha = fleet.serverSha else { return nil }
        // With a Codex account the Tools footer's provenance sentence says
        // "request and response bodies · nothing logged", 268.8 pt, and beside
        // "server abc1234" the row leaves it 239.0: the privacy claim would be
        // cut to make room for a build id the other tabs still show. The
        // sentence outranks the id (`PanelFooter`'s own rule), so here the id
        // goes.
        if tab == .tools, fleet.holdsCodex { return nil }
        return "server \(sha)\(fleet.serverDirty ? "-dirty" : "")"
    }

    /// `.btn` — the two fleet actions the mockup keeps, plus the server controls
    /// the app cannot do without. Above the footer rule, which is where the
    /// sheet puts them and the opposite of where the pre-v4 panel did.
    ///
    /// Two rows, not one: four buttons do not fit across 352 pt, and the second
    /// row is where the destructive one goes. That separation is the whole point
    /// of the pre-v4 `dangerZone` and it survives the migration — "Refresh"
    /// costs nothing and "Take over port…" costs every live session a cold
    /// prompt-cache prefix, so a misclick between neighbours must not be able to
    /// spend that. What does NOT survive is its layout: a hairline of its own
    /// under the footer text, which put the panel's most expensive control below
    /// the line that ends the panel.
    ///
    /// The everyday pair sits on the left and the server control on the right
    /// edge, directly above Quit in ``v4FooterAwakeQuit``: the two controls
    /// that stop something share one column, and the two rows line up instead
    /// of one hugging the left while the other splits left and right (operator
    /// ask, 2026-09-24, chosen from a drawn mockup).
    private var v4Actions: some View {
        VStack(alignment: .leading, spacing: V4.buttonGap) {
            HStack(spacing: V4.buttonGap) {
                V4Button(title: "Refresh") { Task { await poller.pollOnce() } }
                if !fleetIsEmpty {
                    V4Button(
                        title: "Add account…",
                        help: CodexSignInCopy.addAccountHelp(isPresent: effectivePresence.isPresent)
                            ?? Self.addAccountHelp
                    ) { addAccount() }
                }
                Spacer(minLength: 0)
                if server.state.isOurChild {
                    V4Button(title: "Stop server") { server.stop() }
                } else {
                    V4Button(title: "Start server") { server.start() }
                }
            }
            // Disabled rather than silently no-op: the spawn path refuses a
            // second child, so with one already supervised the click would do
            // nothing and look like a failure.
            //
            // The sentence that says why sits on the same row, at its left: it
            // and the button are one fact about the proxy, and on a row of
            // their own each left the other's side empty, so the not-supervised
            // footer ran to four rows where the footer mockup draws two.
            if server.drawsServerRow {
                HStack(spacing: V4.buttonGap) {
                    serverSentenceText
                    Spacer(minLength: 0)
                    V4Button(
                        title: "Take over port…",
                        role: .danger,
                        help:
                            "Replace the proxy currently holding the port. Expensive — asks first."
                    ) { confirmTakeover() }
                    // The sentence wraps; the button never truncates for it.
                    .fixedSize()
                    .disabled(server.state.isOurChild)
                }
            }
        }
        .padding(.top, V4.actsMarginTop)
    }

    private var legacyBody: some View {
        VStack(alignment: .leading, spacing: Tok.rowSpacing) {
            header
            Hairline()
            content
            Hairline()
            footer
        }
        .padding(Tok.gutter)
        .frame(width: Tok.panelWidth)
        .background(Tok.panel)
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Tok.tightSpacing) {
            HStack {
                // v4-spec: panel title 17pt/700 — `.headline` resolves to
                // 13pt/semibold on macOS, well under the mockup's size.
                // Literal per the tokens-parity fence; swap for a `Tok` name
                // once one exists.
                Text("tcr fleet").font(Tok.panelTitleFont)
                Spacer()
                if let at = poller.lastPollAt {
                    // `docs/design/panel-tabs-mockup.html` F14: the header's
                    // trailing slot answers "is this current", not "what time
                    // is it" — the system clock is already a couple of
                    // centimetres away in the same menu bar. Computed once per
                    // render, same as `trailingStatus`'s `now:` parameter
                    // elsewhere in this file — there is no live timer driving
                    // a re-render between polls, so this reads as of the last
                    // paint, not truly live-ticking.
                    //
                    // v4-spec: freshness is 12.5pt/400, `--mute`, not `--dim`
                    // — `Tok.inkFaint` is this build's mute-role token
                    // (`Tokens.swift`'s own naming: "Tertiary text and
                    // hints"), so this corrects the colour role along with
                    // the size.
                    Text(freshnessLabel(since: at, now: Date()))
                        .font(Tok.tabular(Tok.freshnessFont))
                        .foregroundStyle(Tok.inkFaint)
                }
                // Gear opens Settings — in the header, not the footer, and
                // present regardless of which tab is selected: it is window
                // chrome, not tab content, the same reasoning the mockup's
                // own note gives for repeating it on all three tabs
                // (`docs/design/panel-tabs-mockup.html`). `⌘,` is the
                // platform's own settings shortcut.
                Button(action: onSettings) {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Tok.inkDim)
                .keyboardShortcut(",", modifiers: [.command])
                .help("Settings… ⌘,")
                .accessibilityLabel("Settings")
            }
            // Only when the read is NOT healthy. On a healthy read this said
            // "13 accounts — live", which the tallies below say with more
            // detail. Every other state — pending, tool missing, command
            // failed, undecodable, stale — is carried nowhere else in the
            // panel, so it still prints, and it is then the most important
            // sentence on screen.
            if !poller.state.isHealthyRead {
                Text(poller.state.summary)
                    .font(Tok.secondaryFont).lineSpacing(Tok.secondaryLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // F1: each tab answers a different question in this slot, so the
            // summary line switches with `selectedTab` rather than always
            // showing the Accounts one — `docs/design/panel-tabs-mockup.html`
            // draws three different sentences here, one per panel.
            if case .loaded(let fleet) = poller.state, !fleet.accounts.isEmpty,
                selectedTab == .accounts
            {
                capacitySummary(fleet)
            }
            if selectedTab == .accounts {
                usageSummary
            }
            if case .loaded(let fleet) = poller.state, selectedTab == .sessions,
                fleet.sessionsSupported, !fleet.sessions.isEmpty
            {
                sessionsSummaryLine(fleet)
            }
            if case .loaded(let fleet) = poller.state, selectedTab == .tools,
                fleet.sessionsSupported
            {
                toolsSummaryLine(fleet)
            }
            updateStateLine
        }
        // OUTSIDE `usageSummary`'s own `if`, and outside the subtree that
        // emits these two preferences — the same placement `RowHeightsKey`'s
        // observer already has on the ScrollView, and for the same reason.
        // Attached inside that branch, the emitter and its observers vanished
        // together the moment the spend line stopped rendering, so neither
        // closure fired and `usageLineHeight`/`usageLineBaseline` kept their
        // last values on a header that was no longer on screen — 14 to 28pt
        // still being subtracted from the account list's budget for the rest
        // of the session. That is not an exotic state: it is what the panel
        // shows the instant the proxy is restarted onto a build predating
        // `usage`, or the read goes offline.
        //
        // Here they fire with each key's `defaultValue` (0) when the emitting
        // subtree disappears, which is the reset — a header that draws no
        // spend line has no overflow, and `listBudget` gives the list the
        // whole cap back.
        .onPreferenceChange(UsageLineHeightKey.self) {
            usageLineHeight = PanelHeight.settled(usageLineHeight, $0)
        }
        .onPreferenceChange(UsageLineBaselineKey.self) {
            usageLineBaseline = PanelHeight.settled(usageLineBaseline, $0)
        }
    }

    /// The fleet's spend, burn rate, model mix and cache hit rate, on one line:
    /// `$12.4 today · $3.10/hr · opus-5 62% · sonnet-5 38% · cache 96%`.
    ///
    /// Draws nothing at all when no row carries a `usage` object —
    /// ``Fleet/usageSummaryLine`` returns `nil` there, which is the case
    /// against an older proxy and against an offline read. A line of zeros
    /// would answer a question this build cannot answer, so silence is the
    /// honest output; every figure on this line is a measurement or it is
    /// absent. All of the arithmetic and the wording live on `Fleet`, where a
    /// test can assert on the finished string.
    ///
    /// Measured twice — as drawn, and as one line of the same font would be —
    /// so the height it takes when it wraps comes out of the account list's
    /// budget rather than out of the footer's place on screen. The baseline
    /// `Text` is hidden and drawn as an overlay, so it occupies no layout.
    /// This view only EMITS those two measurements; `header` observes them,
    /// outside this `if`, so that they reset when the line stops rendering.
    @ViewBuilder
    private var usageSummary: some View {
        if case .loaded(let fleet) = poller.state, let line = fleet.usageSummaryLine {
            Text(line)
                .font(Tok.secondaryDigitFont).lineSpacing(Tok.secondaryLineSpacing)
                .foregroundStyle(Tok.inkDim)
                .fixedSize(horizontal: false, vertical: true)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: UsageLineHeightKey.self,
                            value: proxy.size.height)
                    }
                )
                .overlay(alignment: .topLeading) {
                    Text(verbatim: "0")
                        .font(Tok.secondaryDigitFont).lineSpacing(Tok.secondaryLineSpacing)
                        .lineLimit(1)
                        .hidden()
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: UsageLineBaselineKey.self,
                                    value: proxy.size.height)
                            }
                        )
                }
        }
    }

    /// Renders only for ``UpdateState/available(version:)`` and
    /// ``UpdateState/failed(_:)`` — see ``UpdateState/headerMessage``, which
    /// is what actually decides that; this view just draws whatever it
    /// returns. `.unknown` and `.upToDate` add no row: a permanent
    /// "you're up to date" line has no place in a 380pt panel. Same rule that
    /// drops the poll summary on a healthy read and moved `server <sha>` to the
    /// footer — a header line has to say something the next line does not.
    ///
    /// `.available` is a button so clicking it runs the same
    /// `checkForUpdates()` the footer's own button does — Sparkle drives the
    /// rest of the install flow from there, never this view.
    @ViewBuilder
    private var updateStateLine: some View {
        if let message = updater.updateState.headerMessage {
            let isFailure: Bool = {
                if case .failed = updater.updateState { return true }
                return false
            }()
            Button(message) { updater.checkForUpdates() }
                .buttonStyle(.plain)
                .font(Tok.secondaryFont).lineSpacing(Tok.secondaryLineSpacing)
                .foregroundStyle(isFailure ? Tok.spent : Tok.accent)
                .fixedSize(horizontal: false, vertical: true)
                // `.plain` draws no chrome, so the clickable region was the
                // glyph boxes themselves — about 14pt tall, and nothing at all
                // in the gaps between words. The padding and the explicit
                // content shape make the whole line one target.
                .padding(.vertical, Tok.space2)
                .contentShape(Rectangle())
        }
    }

    /// The one question the panel exists to answer: is there capacity right now,
    /// and if not, when does it come back. All counting lives on `Fleet`.
    ///
    /// The verdict and its tallies were two stacked lines and are now one that
    /// wraps, which gives the header a line back. Concatenated `Text` rather
    /// than an `HStack` because an `HStack` cannot wrap — it would overflow or
    /// truncate — while concatenated runs flow onto a second line and keep
    /// their own colours.
    private func capacitySummary(_ fleet: Fleet) -> some View {
        // v4-spec: summary line is 15pt/400 with numbers at 600 — literal
        // per the tokens-parity fence; `.subheadline`/`Tok.secondaryDigitFont`
        // were 13pt/11pt.
        var line =
            Text(fleet.capacitySummary)
            .font(Tok.nameFont)
            .foregroundColor(Tok.color(for: fleet.capacityState))
        for tally in fleet.breakdown {
            line =
                line
                + Text(" · ").font(Tok.summaryFont).foregroundColor(Tok.inkFaint)
                + Text(tally.label)
                .font(Tok.nameFont).monospacedDigit()
                .foregroundColor(Tok.color(for: tally.kind))
        }
        return
            line
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("\(fleet.capacitySummary), \(fleet.breakdownLabel)")
            .padding(.top, Tok.tightSpacing)
            // `Text.lineSpacing` returns `Text` on its own but not once two
            // `Text` runs are concatenated with `+` (that operator is only
            // defined for `Text + Text`, and `.lineSpacing` here would make
            // the right side `some View`) — so this line, unlike every other
            // call site, takes `Tok.secondaryLineSpacing` once at the end
            // rather than per run. The lead run is drawn at `.subheadline`,
            // not a `Tok` size, so this is the same approximation the rest of
            // this token applies, carried one level further.
            .lineSpacing(Tok.secondaryLineSpacing)
            // Bound to the two facts that drive this line's colour, not the
            // summary TEXT: a count ticking should still read instantly, the
            // same as a digit always has. `capacityState` tints the lead run,
            // `breakdown` tints the tallies after it, and this line's height
            // never depends on either.
            .animation(reduceMotion ? nil : Tok.standardAnimation, value: fleet.capacityState)
            .animation(reduceMotion ? nil : Tok.standardAnimation, value: fleet.breakdown)
    }

    // MARK: Body

    @ViewBuilder
    private var content: some View {
        switch poller.state {
        case .pending:
            banner(
                icon: "clock",
                title: "Waiting for the first poll",
                detail: "Polling every \(Int(poller.interval))s.",
                tint: Tok.offline
            )
        case .toolMissing(let searched):
            banner(
                icon: Tok.unreadableGlyph,
                title: "tcr is not on PATH",
                detail: "Searched \(searched.count) locations. \(TcrTool.overrideRemedy)",
                tint: Tok.spent
            )
        case .commandFailed(let code, let message):
            if PredatesCodexRefusal.matches(message) {
                // The selected tcr cannot read a config holding a Codex account, and
                // its refusal names a credential version, not the fix. The banner
                // names the tcr and the fix; tcr's own words stay in the tooltip.
                banner(
                    icon: Tok.unreadableGlyph,
                    title: CodexSignInCopy.predatesCodexTitle,
                    detail: CodexSignInCopy.predatesCodexDetail,
                    tint: Tok.spent
                )
                .help(message)
            } else {
                banner(
                    icon: Tok.unreadableGlyph,
                    title: "tcr status failed (exit \(code))",
                    detail: message.isEmpty ? "The server is probably not running." : message,
                    tint: Tok.spent
                )
            }
        case .undecodable(let message):
            // The decoder's own text is a Swift `DecodingError` description —
            // key paths and type names. It is the right thing to keep and the
            // wrong thing to lead with, so it moves to the tooltip.
            //
            // The body is the remedy alone, not a restatement: the header line
            // directly above already says what happened (`PollState.summary`),
            // and a banner that repeats the sentence above it is one the reader
            // has to check twice to find the new information in.
            banner(
                icon: Tok.unreadableGlyph,
                title: "Unreadable status output",
                detail: "Usually a version mismatch: update TcrBar, or the server.",
                tint: Tok.unknown
            )
            .help(message)
        case .loaded(let fleet):
            if fleet.accounts.isEmpty {
                // The remedy is a button now, not an instruction: signing in
                // runs in the app (``beginLogin(_:)``), and telling
                // someone to go and type a command is the worst version of an
                // empty state — it names work the panel can do for them.
                VStack(alignment: .leading, spacing: V4.buttonGap) {
                    // An empty fleet is a starting point, not a reading this
                    // build cannot classify: it drew the unreadable-row
                    // triangle in the `unknown` purple, the glyph and colour
                    // the panel keeps for an account row it failed to decode.
                    banner(
                        icon: "tray",
                        title: "No accounts configured",
                        detail: "tcr answered, and the fleet is empty. Add one to start serving.",
                        tint: Tok.dim,
                        // Only on evidence of codex: with none there is no line,
                        // and the empty fleet is the one it always was.
                        extra: codexPresence.emptyFleetHint(home: homeDirectory)
                    )
                    V4Button(
                        title: "Add account…",
                        help: CodexSignInCopy.addAccountHelp(isPresent: effectivePresence.isPresent)
                            ?? Self.addAccountHelp
                    ) { addAccount() }
                }
            } else {
                fleetRows(fleet)
            }
        }
    }

    private func fleetRows(_ fleet: Fleet) -> some View {
        VStack(alignment: .leading, spacing: Tok.rowSpacing) {
            panelTabBar(fleet)
            switch selectedTab {
            case .accounts:
                if fleet.source.countersAreStructural {
                    offlineNotice(fleet.source)
                }
                if snapshotMode {
                    accountList(fleet)
                } else {
                    ScrollView {
                        accountList(fleet)
                    }
                    .frame(height: visibleRowsHeight(for: fleet))
                    .onPreferenceChange(RowHeightsKey.self) {
                        rowHeights = PanelHeight.settled(rowHeights, $0)
                    }
                }
            case .sessions:
                sessionsTab(fleet)
            case .tools:
                toolsTab(fleet)
            case .peers:
                PeersView(
                    snapshotMode: snapshotMode, onOpenSettings: onSettings,
                    onCheckForUpdates: { updater.checkForUpdates() },
                    onFindingTurnedOn: onFindingTurnedOn)
            case .disk:
                DiskTabV4(controller: disk, snapshotMode: snapshotMode)
            }
        }
    }

    // MARK: Tabs (F2 + F3)
    //
    // Sessions and Tools used to frame their lists at `visibleRowsHeight(for:)`
    // as a FIXED budget, so that no tab switch could start a content-dependent
    // resize: the popover's layout-cycle crash (`ffe8a86`) is what such a
    // resize would risk reopening. In the v4 panel that budget was the whole
    // cap, because nothing there fills `rowHeights`.
    //
    // Both lists now measure their content once, as the Accounts tab does
    // (`sessionsContentHeight`, `toolsContentHeight`), and the switch itself
    // no longer resizes anything: `PanelV4` draws every tab at the tallest
    // one's height, so a measurement moves the panel only when content
    // changes, never because a tab was selected.

    /// The segmented control at the top of the panel — SF Symbols
    /// `gauge`/`person.2`/`terminal`/`network`, a count badge on the two
    /// session-derived tabs,
    /// mirroring `docs/design/panel-tabs-mockup.html`.
    private func panelTabBar(_ fleet: Fleet) -> some View {
        HStack(spacing: 3) {
            ForEach(PanelTab.allCases, id: \.self) { tab in
                tabButton(tab, badge: badge(for: tab, fleet: fleet))
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: Tok.radiusSmall + 2).fill(Tok.raised))
    }

    /// `nil` on `.accounts` (the mockup carries no badge on it either); a
    /// live session count on `.sessions`; the RUNNING count on `.tools` — the
    /// one figure a glance at the closed tab cannot otherwise see. Both zero
    /// out to `nil` rather than drawing a `0` badge, the same "a zero count
    /// should never render" rule the account cards follow.
    private func badge(for tab: PanelTab, fleet: Fleet) -> Int? {
        switch tab {
        case .accounts: return nil
        case .sessions: return fleet.sessions.isEmpty ? nil : fleet.sessions.count
        case .tools: return fleet.toolsRunning.isEmpty ? nil : fleet.toolsRunning.count
        // No badge until there is something countable to badge, and a peer
        // count is not it: a pinned peer that is asleep is the normal state,
        // so a "2" here would read as activity when it means membership.
        case .peers, .disk: return nil
        }
    }

    /// Damping 1.0 (critically damped — settles without overshoot, i.e. "no
    /// bounce"), response ~0.3s. Local to the tab switch rather than
    /// `Tok.standardAnimation` (`.easeOut(duration: 0.15)`, tuned for a
    /// tint/parked-state crossfade elsewhere in this file and not owned by
    /// this lane) — a tab switch and a colour fade are different motions and
    /// sharing one token would make the next edit to either fight the other.
    /// `response`/`dampingFraction` rather than the newer `Spring` type: this
    /// package's deployment target is macOS 13 (`Package.swift`), and `Spring`
    /// needs macOS 14.
    private var tabSwitchAnimation: Animation {
        .spring(response: 0.3, dampingFraction: 1.0)
    }

    private func tabButton(_ tab: PanelTab, badge: Int?) -> some View {
        let isOn = tab == selectedTab
        return Button {
            if reduceMotion {
                selectedTab = tab
            } else {
                withAnimation(tabSwitchAnimation) { selectedTab = tab }
            }
        } label: {
            HStack(spacing: Tok.space2) {
                Image(systemName: tab.systemImage)
                Text(tab.title)
                if let badge {
                    Text("\(badge)")
                        .font(.caption2.weight(.semibold))
                        .contentTransition(.numericText())
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: badge)
                        // v4-spec: tab badge 11pt on rgba(255,255,255,.14),
                        // radius 9, padding 0 6 — literal per the
                        // tokens-parity fence.
                        .font(.system(size: Tok.tabBadgeFontSize))
                        .padding(.horizontal, 6)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                }
            }
            // v4-spec: segmented tab label 12.5pt/600/+0.02em.
            .font(Tok.tabLabelFont)
            .tracking(0.02 * 12.5)
            .foregroundStyle(isOn ? Tok.ink : Tok.inkDim)
            .frame(maxWidth: .infinity)
            // v4-spec: item min-height 32, radius 8.
            .frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(isOn ? Tok.hover : Color.clear))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badge.map { "\(tab.title), \($0)" } ?? tab.title)
    }

    /// One row per session, grouped by the account it is pinned to — an
    /// unpinned session (``Session/account`` `nil`) groups under
    /// "Unassigned", listed last.
    @ViewBuilder
    private func sessionsTab(_ fleet: Fleet) -> some View {
        if let detail = fleet.sessionsUnavailableDetail {
            // One sentence per ``Fleet/SessionsChannel`` case rather than the
            // single "the server is old" guess this used to print at an
            // up-to-date server — see `sessionsUnavailableDetail`.
            banner(
                icon: "person.2",
                title: "No sessions yet",
                detail: detail,
                tint: Tok.unknown)
        } else if fleet.sessions.isEmpty {
            // A proxy too old to record Codex sessions lists none, while a
            // Codex row says codex was busy: that is said, rather than an
            // idle hour nobody had.
            banner(
                icon: "person.2",
                title: "No live sessions",
                detail: codexSessionsNotice(fleet)
                    ?? SessionsCodexCopy.emptyDetail(fleet),
                tint: Tok.inkDim)
        } else {
            let joined = SessionJoin.join(sessions: fleet.sessions, files: sessionFiles)
            // Half this tab can be cache-warm stubs — two requests, no tool
            // call, then silence (``SessionWarmup``, measured 2026-09-17: 14
            // of 28 live sessions, $2.06). Folded below the real rows rather
            // than dropped: `warmupsExpanded` un-folds them back to full rows,
            // the same "nothing destroyed, only grouped" rule the tab's own
            // "Show N more sessions" button already follows.
            let fold = SessionsFold(joined, now: Date())
            let displayed = warmupsExpanded ? joined : fold.visible
            let trafficNotice = codexSessionsNotice(fleet)
            if listsUnscrolled {
                sessionsTabBody(displayed: displayed, fold: fold, trafficNotice: trafficNotice)
            } else {
                ScrollView {
                    sessionsTabBody(displayed: displayed, fold: fold, trafficNotice: trafficNotice)
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: V4ContentHeightKey.self, value: proxy.size.height)
                            }
                        )
                }
                .tabListFrame(contentHeight: sessionsContentHeight, budget: listBudget(for: fleet))
                .onPreferenceChange(V4ContentHeightKey.self) {
                    sessionsContentHeight = PanelHeight.settled(sessionsContentHeight, $0)
                }
            }
        }
    }

    /// `trafficNotice` is ``SessionsCodexCopy/trafficWithoutSessionsLine(_:)``: above the
    /// list, because the list itself cannot say that its Codex sessions are
    /// missing, only that the ones it has are there.
    private func sessionsTabBody(
        displayed: [JoinedSession], fold: SessionsFold, trafficNotice: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: Tok.cardGap) {
            if let trafficNotice {
                Text(trafficNotice)
                    .font(V4.font(V4.muteSize))
                    .foregroundStyle(Tok.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            sessionsList(displayed)
            warmupFoldLine(fold)
        }
    }

    /// "`14 warm-ups · $2.06`", muted like ``byToolLine(_:)`` — a fact worth a
    /// glance, not worth the vertical space or visual weight of a real
    /// session row. Tapping it is the SAME toggle ``sessionsExpanded``'s own
    /// "Show N more sessions" button uses elsewhere on this tab: nothing here
    /// is a second interaction pattern, only a second thing to fold.
    @ViewBuilder
    private func warmupFoldLine(_ fold: SessionsFold) -> some View {
        if let label = fold.foldLabel {
            Button(action: { warmupsExpanded.toggle() }) {
                HStack(spacing: Tok.space1) {
                    Image(systemName: warmupsExpanded ? "chevron.up" : "chevron.down")
                    Text(label)
                }
                .font(V4.font(V4.byToolLineSize))
                .foregroundStyle(Tok.mute)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, V4.sectionHeadMarginSide)
            .accessibilityHint(
                warmupsExpanded
                    ? "Folds the warm-up sessions back into this line."
                    : "Shows every warm-up session folded into this line.")
        }
    }

    /// Grouped by PROJECT, not account — `docs/design/panel-tabs.md` §3:
    /// account is already the Accounts tab's whole job, and on the live fleet
    /// the biggest account bucket holds 90% of sessions while the biggest
    /// project bucket holds 50%. ``SessionSections/byProject(_:)`` does the
    /// grouping and the ordering; nothing here re-derives either.
    private func sessionsList(_ sessions: [JoinedSession]) -> some View {
        let sections = SessionSections.byProject(sessions)
        // The cap is across the WHOLE tab, not per project — the mockup's own
        // button counts that way ("Show 7 more sessions") — so the budget is
        // spent walking sections in their own (spend) order and stops
        // mid-section if that is where the fifth session falls.
        let limit = sessionsExpanded ? Int.max : Self.sessionsVisibleRows
        var remaining = limit
        var visible: [SessionProjectSection] = []
        for section in sections {
            guard remaining > 0 else { break }
            let rows = Array(section.rows.prefix(remaining))
            remaining -= rows.count
            visible.append(SessionProjectSection(key: section.key, rows: rows))
        }
        let hidden = sessions.count - visible.reduce(0) { $0 + $1.rows.count }
        // `Tok.cardGap` — the same gap the Accounts tab's own list uses.
        return VStack(alignment: .leading, spacing: Tok.cardGap) {
            ForEach(visible) { section in
                if section.hasHeader {
                    // v4-spec: each project's session block is a card, with
                    // the project name as its first row and the sessions
                    // indented under a 2px left rule.
                    V4Card {
                        V4Row {
                            NameText(text: section.key.title).layoutPriority(1)
                        } trailing: {
                            DimText(text: section.headerSummary).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(section.rows) { row in
                                sessionRow(row, showProjectTag: false)
                                    .padding(.vertical, V4.sessRowPaddingV)
                            }
                        }
                        // `.sess{margin:8px 0 2px;padding-left:10px;
                        // border-left:2px solid var(--line)}`.
                        .padding(.top, V4.sessMarginTop)
                        .padding(.bottom, V4.sessMarginBottom)
                        .padding(.leading, V4.sessPaddingLeft)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Tok.cardLine).frame(width: V4.sessRuleWidth)
                        }
                    }
                } else {
                    // A project with fewer than two sessions draws no header
                    // (``SessionProjectSection/hasHeader``): its one session
                    // is an ordinary row, tagged with its own dim project
                    // name instead of sitting under a one-row card.
                    ForEach(section.rows) { row in
                        sessionRow(row, showProjectTag: true)
                    }
                }
            }
            if hidden > 0 {
                disclosureButton(
                    "Show \(hidden) more \(hidden == 1 ? "session" : "sessions")",
                    hint: "Shows every session the proxy has seen in the last hour."
                ) { toggleSessionsExpansion() }
            }
        }
    }

    /// An idle (or unknown-state) session draws ONE line — dot, name,
    /// subtitle, trailing "idle 40m" — never the second line's request
    /// count, cache percentage or sparkline. `docs/design/panel-tabs-mockup.html`'s
    /// `m-075377`/`token-b4` rows are exactly this shape: no metrics line at
    /// all under an idle session, where a busy or waiting one always has
    /// one. Splitting on that rather than always drawing both lines and
    /// hiding parts of the second is what keeps an idle row from claiming a
    /// sparkline and a cache reading nobody is currently producing.
    private var isCompactRow: (SessionActivity) -> Bool {
        { $0 == .idle || $0 == .unknown }
    }

    /// `showProjectTag` is true only for a row drawn WITHOUT a project header
    /// above it — ``SessionProjectSection/hasHeader`` false, the "fewer than
    /// two sessions" case — so its own project name has nowhere else to
    /// appear on screen. A row already sitting under a project header omits
    /// it: the header already said which project, and repeating it on every
    /// row is the exact restatement `docs/design/panel-tabs.md` §3 exists to
    /// avoid.
    @ViewBuilder
    private func sessionRow(_ row: JoinedSession, showProjectTag: Bool) -> some View {
        if isCompactRow(row.activity) {
            V4Row {
                HStack(spacing: V4.dotTrailingGap) {
                    StatusDot(activity: row.activity)
                    NameText(text: row.displayName)
                    MuteText(text: sessionSubtitle(row, showProject: showProjectTag))
                }
                .layoutPriority(1)
            } trailing: {
                Text(trailingStatus(row, now: Date()))
                    .font(V4.font(V4.dimSize))
                    .foregroundStyle(row.activity == .waiting ? Tok.near : Tok.dim)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                V4Row {
                    HStack(spacing: V4.dotTrailingGap) {
                        StatusDot(activity: row.activity)
                        NameText(text: row.displayName)
                    }
                    .layoutPriority(1)
                } trailing: {
                    if let series = row.session.reqPerMinute, !series.isEmpty {
                        Sparkline(values: series)
                            .stroke(V4.trend, lineWidth: V4.sparklineStroke)
                            .frame(width: V4.sparklineWidth, height: V4.sparklineHeight)
                    }
                }
                // `repo · model` drops to its own line when a sparkline occupies
                // the right of the row, as the mockup wraps it. Kept
                // inline, it competes with a 64 pt sparkline for the same width
                // and the SESSION NAME is what loses — "teamclau…".
                //
                // `mute` at 12, the mockup's `.sub`, one step under the
                // metrics line below it. In `dim` at the metrics' own size the
                // name, the subtitle and the metrics were three lines of near
                // equal weight, and the row had no order to read in.
                MuteText(text: sessionSubtitle(row, showProject: showProjectTag))
                HStack(spacing: 0) {
                    Text("\(row.session.requests) req")
                        .monospacedDigit()
                        .lineLimit(1)
                        .layoutPriority(1)
                        .contentTransition(.numericText())
                        .animation(
                            reduceMotion ? nil : .easeOut(duration: 0.2),
                            value: row.session.requests)
                    // `docs/design/panel-tabs-mockup.html`'s "$4.12" — the
                    // SERVER's own per-session figure (`SessionRow::cost_usd`,
                    // wire 2), never a price-per-token this app computes. No
                    // clause at all on a server that does not send it: the two
                    // earlier rounds of this bridge left the `$` out entirely
                    // for exactly that reason, and the field existing is what
                    // changed, not the rule. `costLabel` marks partial prices as lower
                    // bounds and omits a rounded zero while some work remains unpriced.
                    if let cost = row.session.costLabel {
                        Text(" · \(cost)").monospacedDigit()
                            .lineLimit(1).layoutPriority(1)
                    }
                    // How long this session's prompt cache stays warm, from the server's
                    // own tier (`SessionRow::cache_ttl_secs`) and the last request time.
                    // Absent from the server means no clause, the same rule as the `$`
                    // above. Re-evaluated on every render, which the 3 s poll's published
                    // `lastPollAt` drives, so it counts down while the panel is open.
                    if let reading = CacheCountdown.reading(
                        lastSeenMs: row.session.lastSeenMs,
                        ttlSecs: row.session.cacheTtlSecs,
                        now: Date())
                    {
                        Text(" · " + reading.text)
                            .foregroundStyle(cacheCountdownColor(reading.tone))
                            .monospacedDigit()
                            .lineLimit(1).layoutPriority(1)
                    }
                    // `cache %` is GONE (`docs/design/panel-tabs.md` §3):
                    // measured across all ten live sessions at the time this
                    // rewrite was made, it carried exactly one distinct value
                    // (100) — a field with one value across every row is not
                    // information, and the pt it cost is better spent letting
                    // the trailing duration column (``sessionStatusLine(_:now:)``)
                    // breathe.
                    Spacer(minLength: 0)
                    // A rolling digit transition here would need this string's
                    // VALUE, not its rendered text, to drive `.animation(value:)`
                    // — it is age-since-oldest-running-tool, recomputed from
                    // `Date()` on every render, so a state-driven transition has
                    // no discrete value to key off. Left as a plain `Text`.
                    //
                    // In the SAME fixed column as the sparkline above it, so a
                    // session's two trailing readings line up with each other
                    // and with every other row's.
                    // The metrics are the measurement; the status is a
                    // restatement of the dot two lines up. When they cannot
                    // both fit, the status drops a WORD rather than losing
                    // characters — see ``sessionStatusLine(_:now:)``.
                    sessionStatusLine(row, now: Date())
                }
                .font(V4.font(V4.dimSize))
                .foregroundStyle(Tok.dim)
                .frame(minHeight: V4.lineHeight(V4.dimSize))
            }
        }
    }

    /// "tcr · fable-5" — project and model on the session's title
    /// row, `docs/design/panel-tabs-mockup.html`'s `.sub`. Neither, one, or
    /// both may be missing (no session file, no reported model); this joins
    /// only what's present rather than drawing a bare "·". The model goes
    /// through ``QuotaFormat/modelLabel(_:)`` — the same `claude-` prefix
    /// and date-suffix strip the usage-by-model view already applies — so
    /// this row reads "opus-5", not the wire's "claude-opus-5", matching the
    /// mockup exactly instead of growing a second, subtly different
    /// shortener.
    ///
    /// `showProject` is false for a row sitting under a project header
    /// (``sessionsList(_:)``'s headed branch): the header already names the
    /// project, and stating it again on every row under it is exactly the
    /// restatement the project-header rewrite exists to remove.
    ///
    /// The account the session is on sits between the two, short-named by
    /// ``AccountName/short(_:)`` ("henry3", or "henry/research" for a second row
    /// of one login): which Claude account a session runs on was the one thing
    /// the tab did not say (operator ask, 2026-09-24). BEFORE the model, because
    /// a compact row truncates this line's tail, and drawn last it was the
    /// account that got cut ("sonnet-5 · h…" in `--render-states`). Absent while
    /// the proxy has not attributed the session to an account yet, never
    /// guessed.
    ///
    /// In a fleet holding both providers a Codex session's subtitle leads with
    /// `Codex` (``SessionsCodexCopy/subtitleLead(for:in:)``), read off the
    /// fleet in ``poller`` as ``v4Badges`` reads it. A Claude row's subtitle is
    /// what it always was.
    private func sessionSubtitle(_ row: JoinedSession, showProject: Bool) -> String {
        var lead: String?
        if case .loaded(let fleet) = poller.state {
            lead = SessionsCodexCopy.subtitleLead(for: row.session, in: fleet)
        }
        return [
            lead,
            showProject ? row.project : nil,
            row.session.account.map(AccountName.short),
            row.session.model.map(QuotaFormat.modelLabel),
        ]
        .compactMap { $0 }.joined(separator: " · ")
    }

    /// `docs/design/panel-tabs-review.md` finding 2: a session with a tool
    /// running shows the age of its OLDEST running tool, not its own
    /// `lastSeenMs` — a session cannot be "busy 3m" while a tool it owns has
    /// run for 9. This is also the fix for the finding's other half: reading
    /// `row.session.tools.running` here is the exact array
    /// ``Fleet/toolsRunning`` pools for the Tools tab, so the two tabs can no
    /// longer derive two different counts for the same session.
    /// The running status as the mockup draws it: the COUNT in `ok` at 600
    /// ("2 running"), then how long the oldest call has been going, in `dim`.
    ///
    /// Three candidates, widest first. The middle one drops the word "oldest"
    /// — a word, not a measurement, and the tab's own footer legend already
    /// says what the number is — so a tight row loses vocabulary before it
    /// loses digits. Truncation is the last of the three and cuts the TAIL: the
    /// first draft let SwiftUI cut the head, which turned "2 running" into
    /// "…ing" and took the row's only green with it.
    @ViewBuilder
    private func sessionStatusLine(_ row: JoinedSession, now: Date) -> some View {
        let running = row.session.tools.running
        if !running.isEmpty, let oldestStartedMs = running.compactMap(\.startedMs).min() {
            let elapsed = max(
                0,
                now.timeIntervalSince(
                    Date(timeIntervalSince1970: Double(oldestStartedMs) / 1000)))
            let count = Text("\(running.count) running")
                .font(V4.font(V4.dimSize, .semibold))
                .foregroundColor(Tok.ok)
            let duration = durationLabel(elapsed)
            ViewThatFits(in: .horizontal) {
                sessionStatusText(count, " · oldest \(duration)").fixedSize()
                sessionStatusText(count, " · \(duration)").fixedSize()
                sessionStatusText(count, " · \(duration)")
            }
        } else {
            Text(trailingStatus(row, now: now))
                .font(V4.font(V4.dimSize))
                .foregroundStyle(row.activity == .waiting ? Tok.near : Tok.dim)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func sessionStatusText(_ count: Text, _ tail: String) -> some View {
        (count
            + Text(tail)
            .font(V4.font(V4.dimSize))
            .foregroundColor(Tok.dim))
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func trailingStatus(_ row: JoinedSession, now: Date) -> String {
        let running = row.session.tools.running
        guard !running.isEmpty, let oldestStartedMs = running.compactMap(\.startedMs).min() else {
            // `docs/design/panel-tabs-mockup.html`'s "waiting 12m" / "idle
            // 40m" — the activity word the dot already carries as colour,
            // said again in text so the row still reads without it (the
            // same "the color-alone trigger never fires" property every
            // other status on this tab already has). `.unknown` prints no
            // word: it is the join-has-no-file case, not a fourth state
            // this build has a name for, and inventing one here would claim
            // a reading nobody made.
            //
            // A Codex session says how long ago it was last seen, "2m ago":
            // tcr cannot see what codex does between requests, so it never
            // calls one idle or waiting.
            let age = row.ageLabel(now: now)
            if row.session.provider == .codex { return SessionsCodexCopy.trailing(age: age) }
            switch row.activity {
            case .waiting: return "waiting \(age)"
            case .idle: return "idle \(age)"
            case .busy, .unknown: return age
            }
        }
        let elapsed = max(
            0, now.timeIntervalSince(Date(timeIntervalSince1970: Double(oldestStartedMs) / 1000)))
        return "\(running.count) running · oldest \(durationLabel(elapsed))"
    }

    private func cacheCountdownColor(_ tone: CacheCountdown.Tone) -> Color {
        switch tone {
        case .normal: return Tok.dim
        case .cold: return Tok.inkFaint
        case .near: return Tok.near
        case .danger: return Tok.spent
        }
    }

    private func activityColor(_ activity: SessionActivity) -> Color {
        switch activity {
        case .busy: return Tok.ok
        case .waiting: return Tok.near
        case .idle, .unknown: return Tok.inkFaint
        }
    }

    /// The ten slowest calls across every session, then running now, then
    /// fleet-wide totals — this tab's order.
    @ViewBuilder
    private func toolsTab(_ fleet: Fleet) -> some View {
        if let detail = fleet.sessionsUnavailableDetail {
            banner(
                icon: "terminal",
                title: "No tool data yet",
                detail: detail,
                tint: Tok.unknown)
        } else if listsUnscrolled {
            toolsList(fleet)
        } else {
            ScrollView {
                toolsList(fleet)
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: V4ContentHeightKey.self, value: proxy.size.height)
                        }
                    )
            }
            .tabListFrame(contentHeight: toolsContentHeight, budget: listBudget(for: fleet))
            .onPreferenceChange(V4ContentHeightKey.self) {
                toolsContentHeight = PanelHeight.settled(toolsContentHeight, $0)
            }
        }
    }

    /// The tab, top to bottom, in the order `docs/design/tools-tab.md` puts
    /// the operator's own questions: what is running (and about to time out),
    /// what keeps timing out, what was slowest, and — last, as one line — how
    /// many calls each tool made.
    private func toolsList(_ fleet: Fleet) -> some View {
        VStack(alignment: .leading, spacing: Tok.cardGap) {
            runningNowSection(fleet)
            timedOutSection(fleet)
            slowestSection(fleet)
            if fleet.toolsRunning.isEmpty && fleet.toolsSlowest.isEmpty
                && fleet.toolsTimeoutClasses == nil
            {
                Text("No tool calls recorded yet.")
                    .font(Tok.dimLineFont)
                    .foregroundStyle(Tok.inkDim)
            }
            byToolLine(fleet)
        }
    }

    /// RUNNING NOW — one two-line item per call, nearest its own deadline first
    /// (``Fleet/toolsRunning`` sorts them), five before the fold.
    @ViewBuilder
    private func runningNowSection(_ fleet: Fleet) -> some View {
        let entries = fleet.toolsRunning
        if !entries.isEmpty {
            let visible =
                toolsRunningExpanded ? entries : Array(entries.prefix(Self.runningVisibleItems))
            let hidden = entries.count - visible.count
            // Finding 5 stated the denominator the ring fills toward here, as
            // "· ring fills toward the 600s timeout". It now sits on the ring
            // itself (its help and its spoken "4m 18s of 600s"): no
            // explanatory captions over the rows (Gil, 2026-10-14). That holds
            // for a codex call too, whose ring may fill toward its own timeout.
            toolsSection("RUNNING NOW", subtitle: "\(entries.count)") {
                ForEach(Array(visible.enumerated()), id: \.offset) { index, entry in
                    if index > 0 { itemRule }
                    runningToolItem(entry)
                }
                if hidden > 0 {
                    disclosureButton(
                        "Show \(hidden) more",
                        hint: "Shows every tool call the proxy currently has running."
                    ) { toggleToolsRunningExpansion() }
                }
            }
        }
    }

    /// TIMED OUT TODAY — the count in the headline said 31 and named nothing.
    /// This says WHICH KIND of command, which is the thing an operator can
    /// change. Hidden entirely against a server that does not report the
    /// field: ``Fleet/toolsTimeoutClasses`` returns `nil` there rather than a
    /// card of zeroes.
    @ViewBuilder
    private func timedOutSection(_ fleet: Fleet) -> some View {
        if let classes = fleet.toolsTimeoutClasses, !classes.isEmpty {
            let total = classes.reduce(0) { $0 + $1.count }
            toolsSection("TIMED OUT TODAY", subtitle: "\(total)") {
                ForEach(classes) { timeoutClass in
                    timeoutClassRow(timeoutClass, total: total)
                    if expandedTimeoutClasses.contains(timeoutClass.name) {
                        ForEach(Array(timeoutClass.calls.enumerated()), id: \.offset) { _, entry in
                            timedOutItem(entry)
                                .padding(.leading, V4.sessPaddingLeft)
                        }
                    }
                }
            }
        }
    }

    /// SLOWEST TODAY — three items in the same two-line shape as RUNNING NOW,
    /// with a pill where the ring goes.
    @ViewBuilder
    private func slowestSection(_ fleet: Fleet) -> some View {
        let entries = fleet.toolsSlowest
        if !entries.isEmpty {
            let visible =
                toolsSlowestExpanded ? entries : Array(entries.prefix(Self.slowestVisibleItems))
            let hidden = entries.count - visible.count
            toolsSection("SLOWEST TODAY", subtitle: nil) {
                ForEach(Array(visible.enumerated()), id: \.offset) { index, entry in
                    if index > 0 { itemRule }
                    slowestToolItem(entry)
                }
                if hidden > 0 {
                    disclosureButton(
                        "Show \(hidden) more",
                        hint: "Shows the rest of today's ten slowest tool calls."
                    ) { toggleToolsSlowestExpansion() }
                }
            }
        }
    }

    /// BY TOOL, as ONE muted line rather than a card of three bars:
    /// "Bash 19,913 · Agent 412 · Read/Grep/Edit 4,352 · median 2.1s".
    ///
    /// `docs/design/tools-tab.md`: "'BY TOOL' answers a question nobody
    /// asked." The counts are still worth a glance — they are not worth the
    /// vertical space of the section that answers "is something stuck".
    @ViewBuilder
    private func byToolLine(_ fleet: Fleet) -> some View {
        if let categories = fleet.toolsByCategory, !categories.isEmpty {
            Text(ToolCategory.summaryLine(categories, medianSeconds: fleet.toolsMedianSeconds))
                .font(V4.font(V4.byToolLineSize))
                .foregroundStyle(Tok.mute)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, V4.sectionHeadMarginSide)
        }
    }

    /// The 1 pt rule between two items in a card. Items here are two lines
    /// each, so without it the command line of one reads as a third line of
    /// the one above.
    private var itemRule: some View {
        Rectangle()
            .fill(Tok.cardLine)
            .frame(height: V4.panelBorderWidth)
            .padding(.vertical, V4.rowGap / 2)
            .accessibilityHidden(true)
    }

    /// One Tools-tab section: its head, an optional subtitle, and its rows,
    /// inside the panel's shared card box.
    ///
    /// The head lives inside the card rather than above it because the card IS
    /// the section — the mockup draws it that way, and a head floating over a
    /// box labels the gap as much as the box.
    private func toolsSection<Content: View>(
        _ title: String, subtitle: String?, @ViewBuilder rows: @escaping () -> Content
    ) -> some View {
        // The head sits ABOVE the card, not inside it — `.sec` is a sibling of
        // `.card` in the mockup, with `margin:12px 4px 4px`. Inside, it reads as
        // the card's first row and competes with the rows that carry data.
        VStack(alignment: .leading, spacing: 0) {
            SectionHead(title: title, unit: subtitle.map { "· \($0)" })
                .padding(.horizontal, V4.sectionHeadMarginSide)
                .padding(.bottom, V4.sectionHeadMarginBottom)
            V4Card {
                // `V4Card` stacks at 0 and a card's rows carry their own line
                // box; these rows are two lines each with a 34 pt ring beside
                // them, so without a gap the rings touch and the meta line of
                // one row reads as the third line of the row above.
                VStack(alignment: .leading, spacing: V4.rowGap) {
                    rows()
                }
            }
        }
    }

    /// One `TIMED OUT TODAY` row: the class, what it means, a bar for its
    /// share of today's timeouts, and the count. Clicking opens the commands
    /// behind it.
    ///
    /// The bar is a share of the STATED total, never of the biggest class
    /// (`docs/design/panel-tabs-mockup.html` F15), so the widths are
    /// comparable to each other and to the headline's own number.
    @ViewBuilder
    private func timeoutClassRow(_ timeoutClass: ToolTimeoutClass, total: Int) -> some View {
        // A class the server sent a count but no commands for is drawn as a
        // ROW, not as a disabled button: `.disabled` greys the whole line, so
        // the class with nothing to open read as the least important one on
        // the card rather than as one that simply does not open.
        if timeoutClass.calls.isEmpty {
            timeoutClassBody(timeoutClass, total: total)
        } else {
            Button {
                toggleTimeoutClass(timeoutClass.name)
            } label: {
                timeoutClassBody(timeoutClass, total: total)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                "\(timeoutClass.name), \(timeoutClass.count) of \(total) timeouts today"
            )
            .accessibilityHint("Shows the commands in this class.")
        }
    }

    private func timeoutClassBody(_ timeoutClass: ToolTimeoutClass, total: Int) -> some View {
        let expanded = expandedTimeoutClasses.contains(timeoutClass.name)
        let share = total > 0 ? Double(timeoutClass.count) / Double(total) : 0
        let hasCalls = !timeoutClass.calls.isEmpty
        return Group {
            V4Row {
                HStack(spacing: V4.rowGap) {
                    // No chevron on a class the server sent a count but no
                    // commands for: an affordance that opens nothing is worse
                    // than none.
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: V4.discGlyph))
                        .foregroundStyle(Tok.mute)
                        .opacity(hasCalls ? 1 : 0)
                        .accessibilityHidden(true)
                    Text(timeoutClass.name)
                        .font(V4.font(V4.dimSize, .semibold))
                        .foregroundStyle(Tok.ink)
                        .lineLimit(1)
                    if let caption = timeoutClass.caption {
                        MuteText(text: caption)
                    }
                }
            } trailing: {
                HStack(spacing: V4.quotaGap) {
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: V4.barRadius)
                            .fill(V4.barTrack(colorScheme))
                            .frame(width: V4.barCappedWidth)
                        RoundedRectangle(cornerRadius: V4.barRadius)
                            // Amber, not the neutral ink the BY TOOL bars
                            // used: a timeout IS a warning, so the colour
                            // says the same thing the section head does.
                            .fill(Tok.near)
                            .frame(width: max(V4.barMinWidth, V4.barCappedWidth * share))
                    }
                    .frame(height: V4.barHeight)
                    Text("\(timeoutClass.count)")
                        .font(V4.font(V4.dimSize))
                        .foregroundStyle(Tok.dim)
                        .lineLimit(1)
                        .frame(width: V4.timeoutCountWidth, alignment: .trailing)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(timeoutClass.name), \(timeoutClass.count) of \(total) timeouts today")
    }

    /// A running call, as the mockup's two-line item: who and how long on the
    /// first line, the command on its own full-width second one.
    ///
    /// The command gets its own line because it is the DISTINGUISHING text —
    /// `docs/design/tools-tab.md`'s own layout rule, from the "essential text
    /// truncation" guideline: two full-width lines beat 36 characters
    /// squeezed beside a ring.
    private func runningToolItem(_ entry: SessionToolEntry) -> some View {
        let now = Date()
        let elapsed = entry.call.startedMs.map { started in
            max(0, now.timeIntervalSince(Date(timeIntervalSince1970: Double(started) / 1000)))
        }
        // A call HAS a timeout to be near only when this build knows its cap:
        // its own, when the wire carries one (a codex call), or the Bash
        // tool's 600s for a Claude `Bash` call. An Agent, a Read or a codex
        // call with no timeout has none, so it draws no ring and can never be
        // "20s from" anything. `ToolCall.timeoutCap(bashTimeout:)` is the ONE
        // place that decides that — the running list's own sort
        // (`Fleet.toolsRunning`) reads the same expression — and the ring, the
        // tint and the label all read it here too; the first draft decided it
        // per site and printed "17s left" beside a call with no ring.
        let cap = entry.call.timeoutCap(bashTimeout: bashTimeoutSeconds)
        let remaining = cap.flatMap { cap in elapsed.map { cap - $0 } }
        // The ONE expression this row and the tab's own summary line
        // (``toolsSummaryLine``, via ``Fleet/toolsNearTimeoutCount(now:timeoutSeconds:warnWithinSeconds:)``)
        // both read — see ``SessionToolEntry/isNearTimeout(now:timeoutSeconds:warnWithinSeconds:)``'s
        // own doc-comment for the mockup defect this sharing exists to prevent.
        let isNearTimeout = entry.isNearTimeout(
            now: now, timeoutSeconds: bashTimeoutSeconds, warnWithinSeconds: V4.toolTimeoutWarnSeconds)
        // What this call's process tree costs, and the only evidence that
        // there is a process to kill at all. `nil` — no match this poll —
        // draws no clause and no ✕: a button that signals nothing, or worse
        // signals whatever now holds a recycled pid, is the one control this
        // tab must not offer on a guess.
        let stats = runningProcesses[entry.id]
        return toolItem(
            entry: entry,
            meta: ProcessStatsLabel.clause(stats),
            metaHover: ProcessStatsLabel.hover(stats, tool: entry.call.tool),
            trailing: {
                // `pillGap`, not `rowGap`: the mockup's own
                // `.tool .tt{gap:6px}` for this row, and two of the points
                // that pay for the cpu/memory clause beside the session name.
                HStack(spacing: V4.pillGap) {
                    if let cap {
                        ProgressRing(
                            fraction: (elapsed ?? 0) / cap,
                            tint: isNearTimeout ? Tok.spent : Tok.okFill,
                            accessibilityText: elapsed.map {
                                "\(durationLabel($0)) of \(Int(cap))s"
                            },
                            size: V4.toolRowRingSize
                        )
                        // The denominator, where the ring is: the section
                        // head used to carry it as a caption over every row.
                        // `cap`, as the ring itself: a codex call's own
                        // timeout, or the Bash tool's 600s.
                        .help("Fills toward the \(Int(cap))s tool timeout")
                    }
                    // Elapsed and "20s left" are ONE reading, so they are one
                    // Text: a call in the warning band is red AND says how
                    // long is left, never colour alone.
                    Text(
                        ToolCallLabel.running(
                            elapsed: elapsed, remaining: remaining,
                            warnWithin: V4.toolTimeoutWarnSeconds)
                    )
                    .font(V4.font(V4.dimSize))
                    .foregroundStyle(isNearTimeout ? Tok.spent : Tok.dim)
                    .lineLimit(1)
                    // tcr cannot match a codex call to a process, so it never
                    // offers to kill one, and says so in the ✕'s place: an
                    // empty slot would read as a button that failed to draw.
                    if entry.provider == .codex {
                        noKillLabel
                    } else if stats != nil {
                        killButton(entry)
                    }
                }
            })
    }

    /// The words a running Codex call's row shows where a Claude call's ✕
    /// goes, in the panel's mute style, in a slot of their own width
    /// (``V4/noKillWidth``). The help and VoiceOver say why.
    private var noKillLabel: some View {
        Text(SessionsCodexCopy.noKill)
            .font(V4.font(V4.muteSize))
            .foregroundStyle(Tok.mute)
            .lineLimit(1)
            .frame(width: V4.noKillWidth)
            .help(SessionsCodexCopy.noKillHelp)
            .accessibilityLabel(SessionsCodexCopy.noKillHelp)
    }

    /// The ✕ at the trailing end of a running row.
    ///
    /// Drawn only for a call this build MATCHED to a process — see
    /// ``runningToolItem(_:)``. It is not disabled for the unmatched case, it
    /// is absent: a greyed ✕ says "this command cannot be killed", which is a
    /// claim about the command, when the truth is that this panel could not
    /// find its process.
    ///
    /// The label names the command rather than the row, because "Kill" alone
    /// in a list of five running calls is five identical buttons to a screen
    /// reader.
    private func killButton(_ entry: SessionToolEntry) -> some View {
        Button {
            killRequest = makeKillRequest(for: entry)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: V4.killGlyph, weight: .semibold))
                // The hit target is the FRAME, not the glyph, and
                // `contentShape` is what makes the whole frame clickable
                // rather than the drawn pixels of the ✕ itself.
                .frame(width: V4.killHitTarget, height: V4.killHitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Tok.inkFaint)
        .accessibilityLabel(ProcessStatsLabel.killLabel(subject: killSubject(entry)))
        .accessibilityHint("Asks first. The session gets a tool error and continues.")
        .help("Kill this command")
    }

    /// What the button and the dialog CALL this command — its head, or the
    /// tool's own name for a call whose head this build never had (a head is
    /// held in memory only, `panel-tabs.md` "Constraints", so a panel that
    /// started after the call did has none).
    private func killSubject(_ entry: SessionToolEntry) -> String {
        guard let head = entry.call.commandHead, !head.isEmpty else { return entry.call.tool }
        return head
    }

    /// The confirm's own content, built at CLICK time from the row.
    private func makeKillRequest(for entry: SessionToolEntry) -> KillRequest? {
        guard let sessionPid = sessionFiles[entry.sessionId]?.pid,
            let startedMs = entry.call.startedMs
        else { return nil }
        return KillRequest(
            sessionPid: sessionPid,
            startedMs: startedMs,
            subject: killSubject(entry),
            sessionName: toolCallOwnerName(entry.sessionId))
    }

    /// A kill the operator has been asked about but has not yet confirmed.
    struct KillRequest: Equatable {
        let sessionPid: Int32
        let startedMs: Int64
        /// The command head, as the dialog and the log line name it.
        let subject: String
        let sessionName: String

        /// "`cargo build --release` in tcr-c7. The session gets a
        /// tool error and continues."
        ///
        /// The second sentence is the one that decides the click: an operator
        /// who does not know whether this ends the SESSION will not press the
        /// button, and the answer — it does not — is the whole reason this
        /// control is offerable at all.
        var message: String {
            ProcessStatsLabel.killConfirmation(subject: subject, session: sessionName)
        }
    }

    /// Confirmed: re-match, then signal — or log why not.
    ///
    /// The re-match is not belt-and-braces. Between the poll that drew the ✕
    /// and this click the shell can exit, and macOS can hand its pid to
    /// something else; signalling the pid the poll returned would then kill a
    /// stranger. ``ProcessKill/target(matched:sessionPid:)`` takes the match
    /// made HERE, and refuses outright when there is none.
    private func performKill(_ request: KillRequest) {
        killRequest = nil
        let matched = ProcessMatch.shellChild(
            ofSessionPid: request.sessionPid, startedMs: request.startedMs,
            in: ProcessTable.read())
        switch ProcessKill.target(matched: matched, sessionPid: request.sessionPid) {
        case .success(let group):
            let sent = ProcessKill.signal(processGroup: group)
            // The command head stays `.private`: it is the first 120
            // characters of a Bash command, and a command line can carry a
            // token or a key. The group, the session's name and the refusal
            // are public, so the line still says what happened.
            let subject = request.subject
            let session = request.sessionName
            if sent {
                TcrBarLog.panel.log(
                    "TcrBar: killed process group \(group, privacy: .public) — \(subject, privacy: .private) in \(session, privacy: .public)"
                )
            } else {
                TcrBarLog.panel.log(
                    "TcrBar: SIGTERM to process group \(group, privacy: .public) failed — \(subject, privacy: .private) in \(session, privacy: .public)"
                )
            }
        case .failure(let refusal):
            TcrBarLog.panel.log(
                "TcrBar: kill refused (\(String(describing: refusal), privacy: .public)) — \(request.subject, privacy: .private) in \(request.sessionName, privacy: .public)"
            )
        }
        // The row's stats are now a reading of a process that is ending. One
        // extra table walk here is cheaper than a row that keeps drawing a
        // ✕ for the thing it just killed until the next poll lands.
        refreshProcesses()
    }

    /// One poll's session files: Claude Code's, and, when this Mac has a codex
    /// home, the first line of the rollout codex wrote for each Codex session
    /// the proxy lists (``CodexRolloutJoin``, which looks each one up once).
    /// A Claude file wins an id clash. Read on appear and on each poll, never
    /// in `snapshotMode`, like the Claude files alone were.
    /// ``MachineStats/read(heat:)`` on a background task, assigned back here
    /// on the main actor: the process walk is kernel calls, and a poll that
    /// waits on them freezes the panel for that long. A poll that lands while
    /// the last read is still out skips rather than queues. The heat is the
    /// proxy's, from the latest poll (``Fleet/heat``): the app reads no SMC.
    /// The fan popover's model takes the same poll's facts first, every poll,
    /// skipped or not.
    private func refreshMachine() {
        let heat = poller.state.loadedFleet?.heat
        let fanControl = poller.state.loadedFleet?.fanControl
        fans.update(fanControl: fanControl, heat: heat)
        guard !machineReading else { return }
        machineReading = true
        Task {
            let reading = await Task.detached(priority: .utility) {
                MachineStats.read(heat: heat, fanControl: fanControl)
            }.value
            machineReading = false
            machine = reading
        }
    }

    private func refreshSessionFiles() {
        guard !sessionFilesReading else { return }
        sessionFilesReading = true
        let home = codexPresence.codexHome
        let ids = Set(
            poller.state.loadedFleet?.sessions.filter { $0.provider == .codex }.map(\.sessionId) ?? [])
        let join = codexRolloutJoin
        Task {
            let reading = await PanelSessionFiles.read(
                codexHome: home, sessionIds: ids, join: join, now: Date())
            sessionFilesReading = false
            // A changed home starts a fresh lookup rather than publishing the old home's join.
            guard home == codexPresence.codexHome else {
                refreshSessionFiles()
                return
            }
            codexRolloutJoin = reading.join
            sessionFiles = reading.files
            refreshProcesses()
        }
    }

    /// One poll's process reading for every RUNNING Bash call on the tab.
    ///
    /// Bash only: `ProcessMatch` matches a SHELL child, and an Agent or Read
    /// call has no shell to match — `docs/design/tools-tab.md`, "An Agent row
    /// has nothing to kill". A call whose session file carries no pid, or
    /// which the wire gave no `startedMs`, is skipped here rather than
    /// half-matched later.
    ///
    /// The same walk also gives ``claudeCount`` (see ``NoRequestsBanner``), so
    /// a poll walks the process table once, on a background task
    /// (``PanelProcesses``), and the main thread only assigns the answer. A
    /// request that lands while a walk is out marks it stale and is served by
    /// one more walk when that one returns, so a kill's re-read is never lost.
    private func refreshProcesses() {
        guard !processesReading else {
            processesStale = true
            return
        }
        processesReading = true
        processesStale = false
        let calls = runningCallKeys()
        let previous = runningProcesses
        Task {
            let reading = await PanelProcesses.read(
                calls: calls, previous: previous, now: Date())
            processesReading = false
            claudeCount = reading.claudeCount
            runningProcesses = reading.running
            if processesStale { refreshProcesses() }
        }
    }

    /// Every running Bash call this poll can match to a process; empty when
    /// the read did not load or nothing is running.
    private func runningCallKeys() -> [RunningCallKey] {
        guard case .loaded(let fleet) = poller.state else { return [] }
        return fleet.toolsRunning.compactMap { entry -> RunningCallKey? in
            guard entry.call.tool == "Bash",
                let pid = sessionFiles[entry.sessionId]?.pid,
                let startedMs = entry.call.startedMs
            else { return nil }
            return RunningCallKey(id: entry.id, sessionPid: pid, startedMs: startedMs)
        }
    }

    /// Drops every kept-open account the poll that just landed no longer
    /// lists, so a card never stays open as a ghost of an account that left.
    /// Only off a loaded fleet: an unreachable proxy says nothing about which
    /// accounts exist, and pruning on it would close every card.
    private func pruneKeptOpenCards() {
        guard case .loaded(let fleet) = poller.state else { return }
        let pruned = keptOpen.pruned(to: fleet.accounts)
        guard pruned != keptOpen else { return }
        keptOpen = pruned
        UserDefaults.standard.set(keptOpen.ids, forKey: Self.keptOpenCardsKey)
    }

    /// Tells the Peers tab whether the fleet holds a Codex account, from the poll
    /// that just landed (`false` while no fleet is loaded). No Mac lends, serves or
    /// carries a Codex request, so with one the tab names Claude in every promise
    /// about borrowing or carrying. Written only when it changes, so an unchanged
    /// fleet costs the tab no redraw. It reads nothing from the machine, so it runs
    /// in `snapshotMode` too.
    private func syncPeersProvider() {
        let holdsCodex = poller.state.loadedFleet?.holdsCodex == true
        if peers.holdsCodex != holdsCodex {
            peers.holdsCodex = holdsCodex
        }
    }

    /// "Keep Card Open" / "Close Card": the line turns into the card, or the
    /// card back into the line, at once.
    private func toggleKeptOpen(_ accountID: String) {
        keptOpen.toggle(accountID)
        UserDefaults.standard.set(keptOpen.ids, forKey: Self.keptOpenCardsKey)
    }

    /// Advances or clears ``zeroRequestsSince`` off the poll that just landed.
    /// The pure zero/live check is ``NoRequestsBanner/totalRequests(_:)``; this
    /// function only starts and stops its own clock.
    private func refreshZeroRequestsSince() {
        guard case .loaded(let fleet) = poller.state,
            let total = NoRequestsBanner.totalRequests(fleet)
        else {
            zeroRequestsSince = nil
            return
        }
        if total > 0 {
            zeroRequestsSince = nil
        } else if zeroRequestsSince == nil {
            zeroRequestsSince = Date()
        }
    }

    /// The Accounts tab's no-requests banner text, or `nil` when it must not
    /// show. See ``NoRequestsBanner``. Beside a Codex account the proxy does
    /// serve requests, so the sentence names Claude.
    ///
    /// In a fleet holding a Codex account the live clock already clears without
    /// an enabled Claude account; the first guard makes the text say the same to
    /// a seeded clock. A Claude-only fleet skips the check and draws exactly what
    /// it drew.
    private func noRequestsBannerText(_ fleet: Fleet) -> String? {
        guard !fleet.holdsCodex || NoRequestsBanner.totalRequests(fleet) != nil else { return nil }
        guard let since = zeroRequestsSince, let route = claudeRoute else { return nil }
        return NoRequestsBanner.text(
            liveFor: Date().timeIntervalSince(since),
            claudeCount: claudeCount,
            route: route,
            namesClaude: fleet.holdsCodex)
    }

    /// One of today's slowest calls — the same item, with a pill where the
    /// running item's ring is.
    private func slowestToolItem(_ entry: SessionToolEntry) -> some View {
        toolItem(
            entry: entry,
            trailing: {
                if let seconds = entry.call.seconds {
                    // A killed call says so in WORDS, never red against grey
                    // alone, and the spoken value says it too. Judged against
                    // the call's own timeout: the Bash tool's 600s for a Claude
                    // call, and for a codex call the timeout it named, or none,
                    // so it never reads "timed out" at a limit it did not have.
                    let timeout = ToolCallLabel.judgedTimeout(
                        for: entry, bashTimeout: bashTimeoutSeconds)
                    let spoken = ToolCallLabel.spoken(seconds: seconds, timeout: timeout)
                    let timedOut = ToolCallLabel.timedOut(seconds: seconds, timeout: timeout)
                    V4Pill(
                        text: ToolCallLabel.pill(seconds: seconds, timeout: timeout),
                        role: timedOut ? .bad : .neutral,
                        uppercased: timedOut
                    )
                    .accessibilityValue(spoken ?? "")
                    .help(spoken ?? "")
                }
            })
    }

    /// One of the commands behind a timeout class — the same item again, with
    /// the pill the class already implies left off: every call in this list
    /// timed out, and saying so once per row is thirteen pills saying the
    /// heading.
    private func timedOutItem(_ entry: SessionToolEntry) -> some View {
        toolItem(entry: entry, trailing: { EmptyView() })
    }

    /// The shape every item on this tab shares: `session · tool` and a
    /// trailing column on line one, the command head full width on line two.
    ///
    /// One function rather than three near-copies, because the three lists
    /// must never drift on how a call names itself — the same reason
    /// ``MonoText`` is shared.
    private func toolItem<Trailing: View>(
        entry: SessionToolEntry,
        meta: String = "",
        metaHover: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            V4Row {
                HStack(spacing: 0) {
                    // The NAME keeps the width, on every row, measurement or
                    // not (Gil, 2026-09-14, ruling on the first render of this
                    // row): it is the row's distinguishing text and the one
                    // string a reader scans for. The first attempt let it
                    // ellipsise to `teamcla…` so that ` · 640% cpu · 2.1 GB`
                    // could be drawn whole; the fix was to spend the ~24 pt
                    // the word `cpu` cost instead — see
                    // ``ProcessStatsLabel/clause(_:)``.
                    NameText(text: toolCallOwnerName(entry.sessionId))
                        .layoutPriority(1)
                    // ` · Bash`, REPLACED by ` · 640% · 2.1G` once a process
                    // is matched. The tool word goes rather than the figure
                    // because this row's tool is already said by the ring (a
                    // codex call that names a timeout draws one too, but only
                    // a Bash call is ever matched to a process, so a ring
                    // beside no tool word is a Bash call's), by the ✕ (only a
                    // Bash call can be killed) and by the hover text, which is
                    // `pid 48765 · Bash · 640% cpu` — the pid and the unit
                    // being what you check after deciding, not while scanning.
                    //
                    // `meta` is empty for every other row and for a call no
                    // process matched: this panel draws a figure it measured
                    // or it draws nothing, and inventing one to fill a slot is
                    // the one thing a panel about trust cannot do.
                    // Two types, because the mockup gives the two strings two
                    // sizes: `.tool .who` at 12 for `· Bash`, `.tool .stat` at
                    // 11 for the figure. The point that buys is also what made
                    // the line fit with the session name whole.
                    if meta.isEmpty {
                        MuteText(
                            text: " · "
                                + ToolCallLabel.rowWord(
                                    forTool: entry.call.tool, provider: entry.provider))
                    } else {
                        StatText(text: meta)
                            .help(metaHover ?? "")
                            .accessibilityValue(metaHover ?? "")
                    }
                }
            } trailing: {
                trailing()
            }
            if let head = entry.call.commandHead, !head.isEmpty {
                MonoText(text: head, lineLimit: V4.commandLineLimit)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func sectionHeading(_ text: String) -> some View {
        // v4-spec: section head is 11pt/700/+0.1em uppercase — `.caption2` is
        // ~10pt; literal per the tokens-parity fence. The text itself is
        // already authored uppercase at every call site, so no `.uppercased()`
        // is added here.
        Text(text)
            .font(Tok.sectionHeadFont)
            .foregroundStyle(Tok.inkFaint)
            .tracking(0.1 * 11)
    }

    /// Whose session a pooled tool call belongs to — the name every item on
    /// this tab leads with, through ``toolItem(entry:trailing:)``.
    /// `docs/design/panel-tabs-mockup.html`'s "Bash · tcr-c7" — the
    /// same ``JoinedSession/displayName`` the Sessions tab already draws for
    /// this session id, read off ``sessionFiles`` directly: `Fleet.toolsRunning`/
    /// `toolsSlowest` are pooled at the MODEL layer from the bare wire
    /// sessions and carry no file join (`SessionToolEntry` is `{sessionId,
    /// call}` only), so joining here — the one place this tab draws a
    /// session id — is cheaper than threading `SessionFile` through the
    /// model just to duplicate a lookup the Sessions tab already owns. Falls
    /// back to the id's first 8 characters, same as `JoinedSession`'s own
    /// rule, when no file matches.
    private func toolCallOwnerName(_ sessionId: String) -> String {
        if let name = sessionFiles[sessionId]?.name, !name.isEmpty { return name }
        return String(sessionId.prefix(8))
    }

    /// The Bash tool's own timeout — the denominator for a Claude `Bash` call,
    /// whose wire names none, and the reason `docs/design/panel-tabs.md` names
    /// 600s specifically: "The ten slowest calls today all sit at 600s: the
    /// Bash tool's own timeout." A codex call that names its own timeout fills
    /// toward that instead (``ToolCall/timeoutCap(bashTimeout:)``), and SLOWEST
    /// TODAY judges it by that (``ToolCallLabel/judgedTimeout(for:bashTimeout:)``).
    /// Any other running call has no known denominator and draws no ring, per
    /// finding 5's own fix ("state the denominator … set to the third ring") —
    /// inventing one for a tool this build has no timeout figure for would be
    /// the same overclaim finding 5 exists to remove.
    private var bashTimeoutSeconds: Double { V4.toolTimeoutSeconds }

    /// How many running calls the tab draws before its disclosure button —
    /// `docs/design/tools-tab.md`'s "five visible, show N more". Five is
    /// what fits above the fold beside the two sections under it.
    static let runningVisibleItems = 5

    /// How many of today's ten slowest the tab draws. Three, not the five
    /// the pre-redesign list drew: each item is now two lines, and the
    /// section above it answers a question asked more often.
    static let slowestVisibleItems = 3

    /// `"45s"`, `"4m 12s"`. The rule itself is ``ToolCallLabel/duration(_:)``,
    /// in `TcrBarCore` where a test can read it.
    private func durationLabel(_ seconds: Double) -> String {
        ToolCallLabel.duration(seconds)
    }

    /// "updated 4s ago" — `docs/design/panel-tabs-mockup.html` F14. No day/hour
    /// tier: a poll older than a few minutes is already covered by the
    /// non-healthy-read summary line above it in ``header``.
    private func freshnessLabel(since: Date, now: Date) -> String {
        let elapsed = max(0, now.timeIntervalSince(since))
        // Found in review (2026-09-12): a fixture pinned to a fixed past
        // `referenceDate` (`RenderStates.referenceDate`) produced "updated
        // 54097m ago" against a real `Date()` — a five-digit minute count is
        // a defect regardless of what produced the gap, so this tiers all
        // the way up rather than assuming a poll is always recent.
        if elapsed < 60 { return "updated \(Int(elapsed.rounded()))s ago" }
        if elapsed < 3600 { return "updated \(Int((elapsed / 60).rounded()))m ago" }
        if elapsed < 86400 { return "updated \(Int((elapsed / 3600).rounded()))h ago" }
        return "updated \(Int((elapsed / 86400).rounded()))d ago"
    }

    /// Sessions tab summary — two lines, top to bottom: the lead line, then
    /// the numbers line ("$143/h · $2,995 today · $1,582 live · 10/18 accounts
    /// · 303 err").
    ///
    /// The lead line is `panel-tabs-mockup.html`'s `.sum`: "12 sessions · ●
    /// 7 busy · ● 1 waiting · ● 4 idle" at the summary size, the total in ink
    /// at 600 and each state behind its own dot (``sessionsLead``). It was
    /// "5 live, 2 working" at 11 pt with "1 waiting on you" pushed to the
    /// right edge: the one line that says what the tab holds drew smaller than
    /// the rows under it, and idle sessions were never counted at all. The
    /// waiting clause keeps its urgency by turning amber when it is not zero.
    ///
    /// Joined with ``sessionFiles`` the same way ``sessionsList(_:)`` does,
    /// through the identical ``JoinedSession/activity`` reading — so the
    /// state line's "working"/"waiting on you" counts and the row-level dot
    /// colour and trailing word (``activityColor(_:)``, ``trailingStatus(_:now:)``)
    /// can never name a different session busy or waiting than the other does.
    private func sessionsSummaryLine(_ fleet: Fleet) -> some View {
        let joined = SessionJoin.join(sessions: fleet.sessions, files: sessionFiles)
        let working = joined.filter { $0.activity == .busy }.count
        let waiting = joined.filter { $0.activity == .waiting }.count
        var numbers: [Text] = []
        // A fleet holding a Codex account counts each pool apart
        // (``SessionsCodexCopy/summaryClauses(_:)``): Codex requests are never
        // priced, so one fleet-wide burn rate and one account ratio would file
        // them as Claude's missing dollars. Every other fleet keeps the line
        // below.
        if let clauses = SessionsCodexCopy.summaryClauses(fleet) {
            numbers = clauses.map(summaryPhrase)
        } else {
            if let hourly = fleet.burnRateSegment {
                numbers.append(summaryPhrase(hourly))
            }
            if let today = fleet.todayCost {
                numbers.append(summaryPhrase("\(QuotaFormat.usd(today)) today"))
            }
            if let live = fleet.sessionsLiveCostLabel {
                numbers.append(summaryPhrase("\(live) live"))
            }
            if !fleet.accounts.isEmpty {
                numbers.append(
                    summaryPhrase(
                        "\(fleet.sessionsDistinctAccountCount)/\(fleet.accounts.count) accounts"))
            }
            if fleet.toolsTotalErrors > 0 {
                numbers.append(summaryPhrase("\(fleet.toolsTotalErrors) err"))
            }
        }
        let idle = joined.count - working - waiting
        return VStack(alignment: .leading, spacing: Tok.tightSpacing) {
            // Two sizes, widest first, at one fixed line height: a fleet with
            // three-digit counts steps the line down two points rather than
            // wrapping it, so no count can move the list below.
            ViewThatFits(in: .horizontal) {
                sessionsLead(joined.count, working, waiting, idle, size: V4.summarySize)
                sessionsLead(
                    joined.count, working, waiting, idle,
                    size: V4.summarySize - V4.sessionsLeadStepDown)
            }
            .frame(height: V4.lineHeight(V4.summarySize), alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                "\(joined.count) sessions, \(working) busy, \(waiting) waiting, \(idle) idle")
            joinedBySeparator(numbers)
                .font(V4.font(V4.muteSize))
                .foregroundColor(Tok.mute)
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(Tok.secondaryLineSpacing)
        }
    }

    /// One rendering of the Sessions lead line at `size`, unwrapped, for
    /// ``sessionsSummaryLine(_:)``'s `ViewThatFits`.
    private func sessionsLead(
        _ total: Int, _ busy: Int, _ waiting: Int, _ idle: Int, size: CGFloat
    ) -> some View {
        HStack(spacing: 0) {
            Text("\(total) sessions")
                .font(V4.font(size, .semibold))
                .foregroundStyle(Tok.ink)
            sessionsLeadClause("\(busy) busy", dot: Tok.statusBusy, halo: true)
            sessionsLeadClause(
                "\(waiting) waiting", dot: Tok.statusWaiting, halo: true,
                ink: waiting > 0 ? Tok.near : Tok.dim)
            sessionsLeadClause("\(idle) idle", dot: Tok.statusIdle, halo: false)
        }
        .font(V4.font(size))
        .foregroundStyle(Tok.dim)
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
    }

    /// ` · ● 7 busy`: the separator, the state's dot, then the clause.
    private func sessionsLeadClause(
        _ text: String, dot: Color, halo: Bool, ink: Color = Tok.dim
    ) -> some View {
        HStack(spacing: 0) {
            Text(" · ").foregroundStyle(Tok.mute)
            SummaryDot(tint: dot, halo: halo)
                .padding(.trailing, V4.dotTrailingGap)
            Text(text).foregroundStyle(ink)
        }
    }

    /// Tools tab summary — two lines: a state sentence ("3 running, 1 near
    /// timeout") with a right-aligned "N in warning" account count, then the
    /// machine/error numbers line.
    ///
    /// The "near timeout" count is
    /// ``Fleet/toolsNearTimeoutCount(now:timeoutSeconds:warnWithinSeconds:)`` —
    /// the exact predicate RUNNING NOW's own rows colour by
    /// (``runningToolItem(_:)``) — so this sentence cannot say "1 near
    /// timeout" over rows that disagree with it, which is the bug in the
    /// bridge's own mockup this rewrite exists to rule out. "N in warning" is
    /// ``Fleet/accountsNearLimitCount``, the same count the Accounts tab's own
    /// summary sentence already uses.
    private func toolsSummaryLine(_ fleet: Fleet) -> some View {
        let now = Date()
        let running = fleet.toolsRunning.count
        let nearTimeout = fleet.toolsNearTimeoutCount(
            now: now, timeoutSeconds: bashTimeoutSeconds, warnWithinSeconds: V4.toolTimeoutWarnSeconds)
        var numbers: [Text] = []
        if let machine {
            numbers.append(
                summaryPhrase(machine.loadClause).foregroundColor(machineLoadTint(machine.loadTint)))
            // Heat right after load, because both describe the box, and never
            // tinted: load stays the line's only coloured clause. The CPU and
            // the fans are two phrases, so a wrap can fall between them. Each
            // is a LINK inside the one wrapping Text, so it opens the fan
            // popover without splitting the line into views that wrap apart.
            for phrase in machine.heatPhrases {
                numbers.append(heatLink(phrase))
            }
            numbers.append(summaryPhrase(machine.restClause))
        }
        if fleet.toolsTotalErrors > 0 {
            numbers.append(summaryPhrase("\(fleet.toolsTotalErrors) err today"))
        }
        numbers.append(summaryPhrase("\(fleet.toolsTotalTimeouts) timed out"))
        let numbersLine = joinedBySeparator(numbers)
            .font(V4.font(V4.muteSize))
            .foregroundColor(Tok.mute)
            .lineSpacing(Tok.secondaryLineSpacing)
        return VStack(alignment: .leading, spacing: Tok.tightSpacing) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(running) running, \(nearTimeout) near timeout")
                    .font(Tok.secondaryDigitFont)
                    .fontWeight(.semibold)
                    .foregroundColor(nearTimeout > 0 ? Tok.spent : Tok.ink)
                Spacer(minLength: V4.buttonGap)
                Text("\(fleet.accountsNearLimitCount) in warning")
                    .font(V4.font(V4.muteSize))
                    .foregroundColor(fleet.accountsNearLimitCount > 0 ? Tok.near : Tok.mute)
            }
            // ``toolsNumbersReservedLines`` lines RESERVED, whatever the line
            // holds, so the heat clause appearing, vanishing or changing width
            // never moves the cards below (Gil 2026-10-14: no layout shifts).
            // The reserve is a hidden Text of that many lines in the same font
            // and spacing rather than a height in points:
            // `SettingsPanes.waitingLine` measured wrapped lines half a point
            // off a computed reserve.
            //
            // The reserve is `fixedSize` vertically like the line itself. Without
            // it a hidden Text is compressible: the ZStack's height became a range
            // from the visible line's height up to the reserve, and when the line
            // filled fewer lines than the reserve the stack below laid out
            // differently, cutting the first slowest command to one line and
            // packing the running rows tighter (scene 17 against 17d, 2026-10-18).
            ZStack(alignment: .topLeading) {
                Text(Array(repeating: "0", count: Self.toolsNumbersReservedLines).joined(separator: "\n"))
                    .font(V4.font(V4.muteSize))
                    .lineSpacing(Tok.secondaryLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
                    .hidden()
                    .accessibilityHidden(true)
                numbersLine
                    .lineLimit(Self.toolsNumbersReservedLines)
                    .fixedSize(horizontal: false, vertical: true)
                    // A link's colour is the tint, not the run's own: the
                    // clause stays the line's grey, never an accent blue.
                    .tint(Tok.mute)
            }
            .help(machine?.heatDetail ?? "")
            .environment(
                \.openURL,
                OpenURLAction { url in
                    guard url == FanPopover.linkURL else { return .systemAction }
                    fans.popoverOpened()
                    showFanPopover = true
                    return .handled
                }
            )
            // Anchored to the line; a popover is a window of its own, so it
            // covers the panel and moves nothing in it.
            .popover(isPresented: $showFanPopover, arrowEdge: .bottom) {
                FanPopover(fans: fans)
            }
        }
    }

    /// One heat phrase as a link to the fan popover: unbreakable like every
    /// other phrase (``summaryPhrase(_:)``), the line's own grey with a dotted
    /// underline, the mockup's `.open` style, so it reads as something to
    /// click without becoming a second coloured clause.
    private func heatLink(_ phrase: String) -> Text {
        var link = AttributedString(QuotaFormat.unbreakable(phrase))
        link.link = FanPopover.linkURL
        link.underlineStyle = Text.LineStyle(pattern: .dot)
        return Text(link)
    }

    /// How many lines the Tools numbers line keeps, filled or not. THREE, not
    /// the mockup's two: `docs/design/fan-readout-mockup.html` panel 6 (every
    /// clause at its widest) was rendered with `--render-states` on
    /// 2026-10-18 and ran past two lines in the 372 pt panel, cutting
    /// "128 timed out" to "1…". The mockup's own rule for that outcome is
    /// that the reserve grows to three for every state.
    static let toolsNumbersReservedLines = 3

    /// `[Text]` joined by a dimmed " · ", the one place both summary numbers
    /// lines build their trailing clause list — so a future third summary line
    /// reaches for this instead of writing a fourth copy of the same
    /// `reduce`.
    /// One phrase of a summary numbers line, with its internal spaces made
    /// non-breaking by ``QuotaFormat/unbreakable(_:)``. Every part handed to
    /// ``joinedBySeparator(_:)`` is built here, so no caller can pass a phrase
    /// the layout is free to split down the middle.
    private func summaryPhrase(_ phrase: String) -> Text {
        Text(QuotaFormat.unbreakable(phrase))
    }

    private func joinedBySeparator(_ parts: [Text]) -> Text {
        parts.enumerated().reduce(Text("")) { acc, entry in
            let (index, part) = entry
            return index == 0 ? part : acc + Text(" · ").foregroundColor(Tok.inkFaint) + part
        }
    }

    /// Only the LOAD clause of the Tools numbers line is tinted, by Gil's own
    /// dispatch rule: amber from one load unit per core, red past two, at
    /// which point the answer to "can I start another coder" is no. The rest
    /// of that line (memory, compiles, disk, errors, timeouts) is never
    /// tinted — one coloured clause on a line is a signal, several are
    /// decoration.
    private func machineLoadTint(_ tint: MachineStats.LoadTint) -> Color {
        switch tint {
        case .calm: return Tok.mute
        case .busy: return Tok.near
        case .overloaded: return Tok.spent
        }
    }

    /// The account list, cut into sections: one per named group, and one per
    /// state for the accounts in no group.
    ///
    /// This comment used to say a flat list was "the only shape this panel draws
    /// now", and cited `docs/plans/account-groups-plan.md:44-55` (decision \#4)
    /// for three rejected attempts at sectioning. **Gil has overridden that**,
    /// this session, knowing the cost. The objection was never that sectioning
    /// looked wrong — it was that a list cut by group must either duplicate a
    /// row for a multi-membership account or invent a "primary" group the data
    /// does not have. The override takes the first: an account in two groups
    /// gets TWO rows, one under each heading, and nothing here de-duplicates.
    /// The price is that the row count is no longer the account count and an
    /// operator will read the same email twice; the alternative was the app
    /// asserting which group an account "really" belongs to, which is a fact
    /// nobody has.
    ///
    /// Ordering, band membership and the duplication all live in
    /// ``Fleet/sectionsInDisplayOrder(pinning:)`` and are unit-tested there
    /// (`FleetSectionsTests`). Nothing is re-derived here: this function draws
    /// the array it is handed, in array order, and asks
    /// ``Array/isFirstOfBand(_:)`` when to open a band rather than comparing
    /// bands itself.
    ///
    /// The control account's hairline separator is GONE with the flat list that
    /// justified it. It marked the boundary under a globally pinned control row,
    /// and there is no such row any more — `sectionsInDisplayOrder` pins the
    /// control account to the front of each section it appears in, because
    /// hoisting it above the first band heading would put it outside every group
    /// and every state it belongs to. `visibleRowsHeight(for:)` therefore passes
    /// no `controlHairline` term: it existed to pay for a separator this list no
    /// longer draws, and charging for it now would make the viewport 8.5pt too
    /// TALL — the same drift the old comment warned about, in the other
    /// direction.
    private func accountList(_ fleet: Fleet) -> some View {
        let sections = fleet.sectionsInDisplayOrder(pinning: control.current)
        // v4-spec: gap between cards is 14pt — `Tok.cardGap` since #240,
        // which is that same value under the tokens lane's own name.
        // `Tok.rowSpacing` (8) is the gap between lines INSIDE a card.
        return VStack(alignment: .leading, spacing: Tok.cardGap) {
            // Identified by `FleetSection.id`, not by group alone: the accounts
            // in no group draw one section per state, and two sections sharing
            // a SwiftUI identity paint one section's rows into the other's slot.
            ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                if drawsBandHeading(sections, at: index) {
                    bandHeading(section.band, soleGroupInBand: sections.soleGroupInBand(at: index))
                }
                sectionBody(
                    section, drawsHeading: drawsGroupHeading(sections, at: index), fleet: fleet)
            }
        }
    }

    /// One section's heading and rows, outlined in the group's colour when
    /// ``FleetSection/outlineColor`` resolves one (never for `.ungrouped`,
    /// and never for a named group with no resolved colour either — see
    /// that property's own doc-comment for why the two draw identically).
    ///
    /// `drawsHeading` is threaded through rather than recomputed, and
    /// `listChildKeys` below gates on the SAME call `accountList` made: a
    /// heading drawn but unkeyed is a row the viewport never charges for,
    /// and a heading keyed but not drawn charges for a row that is not
    /// there. Both clip.
    ///
    /// `FleetSectionRow` is `Identifiable` on the composite (group, account)
    /// id, which is why the inner `ForEach` can iterate `section.rows`
    /// directly: the duplicated account's two rows carry different
    /// identities.
    private func sectionBody(_ section: FleetSection, drawsHeading: Bool, fleet: Fleet)
        -> some View
    {
        // Two collapsed shapes, one expansion switch (`expandedGroups`).
        //
        // "maybe smoush the group" (Gil, 2026-09-12): a wholly-parked NAMED
        // group renders one line per account — no quota bars, no cost line —
        // and now stops after ``parkedVisibleRows`` of them with a "Show N
        // more accounts" button, `docs/design/panel-tabs-mockup.html`'s own
        // HENRY-TOKEN shape (3 of 5 visible).
        //
        // Any other group of four or more with no account to act on
        // (``FleetSection/collapsesByDefault``) renders NO cards at all: one
        // summary line, its state tally, and a button. That is the mockup's
        // ORCHARD group, and it is a real state rather than a clipped list —
        // `snapshotMode` draws it exactly as the live panel does.
        let expanded = expandedGroups.contains(section.group.token)
        let summarised = section.collapsesByDefault && !expanded
        let smooshed = section.isWhollyParked && !expanded
        let visibleParked = Array(section.rows.prefix(Self.parkedVisibleRows))
        let hiddenParked = section.rows.count - visibleParked.count
        return VStack(alignment: .leading, spacing: Tok.rowSpacing) {
            // The plain-text heading is for a section with no stroke to carry
            // a legend on — the unlabelled pile, or a named group whose
            // colour never resolved. An outlined section draws its name as
            // the legend in the `.overlay` below instead of here, never both.
            if drawsHeading && section.outlineColor == nil {
                groupHeading(section)
            }
            if summarised {
                measured(summaryHeightKey(section)) {
                    collapsedGroupSummary(section)
                }
            } else if smooshed {
                ForEach(visibleParked) { row in
                    measured(row.id) { smooshedAccountRow(row) }
                }
                if hiddenParked > 0 {
                    measured(disclosureHeightKey(section)) {
                        disclosureButton(
                            "Show \(hiddenParked) more \(hiddenParked == 1 ? "account" : "accounts")",
                            hint: "Shows the rest of this parked group."
                        ) { toggleGroupExpansion(section.group.token) }
                    }
                }
            } else {
                ForEach(section.rows) { row in
                    accountRow(row, in: section, fleet: fleet)
                }
            }
        }
        // Real padding now, not the old negative one — see `groupOutline`'s
        // own doc-comment for why. Zero for a section with nothing to
        // outline, so an unoutlined section's layout is byte-for-byte what
        // it was before this round.
        .padding(section.outlineColor == nil ? 0 : Tok.groupOutlineInset)
        .background(groupOutline(for: section))
        .overlay(alignment: .topLeading) {
            if section.outlineColor != nil {
                groupHeading(section)
                    .padding(.leading, Tok.space3)
                    .offset(y: -Tok.groupLegendHeight / 2)
            }
        }
    }

    /// How many accounts a collapsed, wholly-parked group still shows before
    /// the "Show N more accounts" button —
    /// `docs/design/panel-tabs-mockup.html`'s HENRY-TOKEN group draws three of
    /// its five. Three is enough for the group to read as a list of real
    /// accounts rather than as a number, and small enough that a large parked
    /// group cannot push the live ones off the panel.
    static let parkedVisibleRows = 3

    /// The whole of a collapsed group: "6 accounts · $8.42 today", its
    /// state tally, and the button that opens it.
    ///
    /// Everything drawn here is a ``FleetSection`` property — the line, the
    /// tally and the button's wording — so what an operator reads is testable
    /// without SwiftUI and cannot drift from what the section actually holds.
    private func collapsedGroupSummary(_ section: FleetSection) -> some View {
        let line = section.closedLine(Self.closedLineMetrics)
        return VStack(alignment: .leading, spacing: Tok.space1) {
            HStack(spacing: Tok.tightSpacing) {
                // v4-spec: the dim line is 13pt/400. Tabular, like every
                // other changing number on this panel.
                Text(line.text)
                    .font(Tok.dimLineFont)
                    .monospacedDigit()
                    .foregroundStyle(Tok.inkDim)
                    .lineLimit(1)
                Spacer(minLength: Tok.tightSpacing)
                ForEach(line.tallies, id: \.kind.token) { tally in
                    StatusPill(section.tallyLabel(tally), tint: tallyTint(tally.kind))
                }
            }
            disclosureButton(
                section.expandButtonLabel,
                hint: "Shows every account in this group."
            ) { toggleGroupExpansion(section.group.token) }
        }
    }

    /// ``collapsedGroupSummary(_:)``'s line: the panel less its gutters and the
    /// group's inset, and the gaps around and inside its `Spacer`.
    private static let closedLineMetrics = ClosedGroupLine.Metrics(
        room: Tok.panelWidth - 2 * Tok.gutter - 2 * Tok.groupOutlineInset,
        textSize: Tok.dimLineSize, pillsGap: 3 * Tok.tightSpacing, pillGap: Tok.tightSpacing,
        pillSize: Tok.pillFontSize, pillTracking: Tok.pillTracking, pillPaddingH: Tok.pillPaddingH)

    /// The tint for one ``FleetTally/Kind``. `.needsRelogin` shares `spent`'s
    /// red because both mean the account serves nothing right now; the pill's
    /// own text is what distinguishes them, the same way every other status on
    /// this panel reads without its colour.
    private func tallyTint(_ kind: FleetTally.Kind) -> Color {
        switch kind {
        case .ok: return Tok.color(for: QuotaState.ok)
        case .near: return Tok.color(for: QuotaState.near)
        case .spent, .needsRelogin, .rejected, .unreachable: return Tok.spent
        case .unknown: return Tok.unknown
        case .unmeasured: return Tok.unmeasured
        case .disabled: return Tok.disabled
        }
    }

    /// The one disclosure control on this panel — "Show 6 accounts in this
    /// group", "Show 2 more accounts", "Show 7 more sessions".
    ///
    /// v4-spec's button box (13pt label, radius 7, min-height 28, `line`
    /// border over a 10% white wash) drawn by hand rather than
    /// `.buttonStyle(.bordered)`: the system chrome is a capsule of a
    /// different height and cannot span the group's width, and this control's
    /// whole job is to be the width of the thing it opens.
    ///
    /// `hint` is spoken, never drawn — the label already says what the button
    /// shows, and a VoiceOver user gets the consequence instead of the same
    /// words twice.
    private func disclosureButton(
        _ title: String, hint: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: Tok.space1) {
                Image(systemName: "chevron.down")
                Text(title)
            }
            .font(Tok.buttonFont)
            .foregroundStyle(Tok.ink)
            .frame(maxWidth: .infinity, minHeight: Tok.buttonMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: Tok.buttonRadius).fill(Tok.raised)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Tok.buttonRadius)
                .strokeBorder(Tok.hairlineStrong, lineWidth: Tok.hairlineWidth)
        )
        .accessibilityHint(hint)
    }

    /// One line per account inside a collapsed, wholly-parked group: the
    /// name, its plan in dim text, and the SAME quota-state pill
    /// `AccountRow.information` draws — never its rotation pill, since every
    /// row here is parked by construction and the group's own legend already
    /// says so once for all of them. No quota bars and no cost line, on
    /// purpose: those are the two things this state exists to hide until the
    /// legend is clicked.
    private func smooshedAccountRow(_ row: FleetSectionRow) -> some View {
        let account = row.account
        return HStack(spacing: Tok.tightSpacing) {
            Text(account.name)
                .font(Tok.nameFont).lineSpacing(Tok.bodyLineSpacing)
                .foregroundStyle(account.disabled ? Tok.disabled : Tok.ink)
                .lineLimit(1)
                .help(account.name)
            if let plan = account.plan, !plan.isEmpty {
                Text(plan)
                    .font(Tok.muteLineFont).lineSpacing(Tok.detailLineSpacing)
                    .foregroundStyle(Tok.inkFaint)
                    .lineLimit(1)
            }
            Spacer(minLength: Tok.tightSpacing)
            smooshedStatePill(account)
        }
        .padding(.vertical, Tok.space1)
    }

    /// The quota-state pill for a smooshed row — the same five cases
    /// `AccountRow.information` draws its own quota pill from, mirrored here
    /// rather than shared because that property also reads `AccountRow`'s
    /// private `quotaTint` (which demotes a stale reading this collapsed
    /// view never shows a bar for in the first place).
    @ViewBuilder
    private func smooshedStatePill(_ account: Account) -> some View {
        if account.health == .needsRelogin {
            StatusPill("needs re-login", tint: Tok.spent)
        } else if account.isRejected || account.isRefusedHold || account.isForbiddenHold {
            StatusPill(LegacyRowCopy.rejectedPillWord(account), tint: Tok.spent)
        } else if account.hasQuotaEvidence {
            StatusPill(account.quotaState.token, tint: Tok.color(for: account.quotaState))
        } else if account.probeStatus.isFailure {
            StatusPill(account.probeStatus.token, tint: Tok.unmeasured)
        } else {
            StatusPill("unmeasured", tint: Tok.unmeasured)
        }
    }

    /// Draws NOTHING when ``FleetSection/outlineColor`` is `nil` — an
    /// earlier version of this drew a neutral ``Tok/hairlineStrong`` box for
    /// a named group with no resolved colour, mirroring ``GroupChip``'s own
    /// colourless-but-still-legible fallback. That does not transfer here: a
    /// chip stays informative without colour because it has text inside it;
    /// an outline IS the colour, so stripping it leaves a box that groups
    /// nothing while still competing for the eye — measured at 2.56:1 dark /
    /// 2.23:1 light against the panel, visible enough to be clutter and not
    /// visible enough to read as a boundary. An absent box beats an
    /// invisible one, so an unresolved colour now draws exactly like
    /// `.ungrouped`.
    ///
    /// The resolved colour itself is drawn at full strength, undimmed, even
    /// where its own measured contrast is low (`henry-team`'s green is
    /// 1.73:1 on the light panel) — that is reported, not silently
    /// corrected, because the group heading already names the group in
    /// text: the outline's colour is redundant decoration here, not
    /// information the reader has no other way to get, so it does not need
    /// to clear a text-legibility bar to be worth drawing.
    /// **Draws at the section's OWN bounds now, not past them.** The
    /// negative-padding version of this function bled the stroke outward
    /// into the surrounding `rowSpacing` gap so no real padding was ever
    /// added — cheap for `PanelHeight`, since nothing it measures grew, but
    /// the outward bleed only had room to survive vertically, where the gap
    /// between sections gave it somewhere to go. Horizontally there is no
    /// such gap: the account list sits in a fixed-width column, so the same
    /// bleed ran straight into that column's edge and was clipped —
    /// Gil, 2026-09-12: "the group doesnt do outline around all the group
    /// its just on top and under". `sectionBody` now insets its CONTENT by
    /// `Tok.groupOutlineInset` on all four sides instead, so this stroke —
    /// drawn unpadded, as a plain background — sits fully inside the padded
    /// box and is never asked to bleed past anything. The outer-equals-
    /// inner-plus-inset relationship `Tok.groupOutlineRadius`'s own doc
    /// comment describes still holds; only which side carries the inset
    /// changed.
    @ViewBuilder
    private func groupOutline(for section: FleetSection) -> some View {
        if let rgb = section.outlineColor {
            RoundedRectangle(cornerRadius: Tok.groupOutlineRadius)
                .strokeBorder(
                    Color(red: rgb.red, green: rgb.green, blue: rgb.blue),
                    lineWidth: Tok.groupOutlineWidth
                )
        }
    }

    /// The outer heading: what these accounts can do for you right now.
    /// ``FleetBand/title`` supplies the words — "Live", "Out of tokens",
    /// "Parked" — so the panel and any future caller cannot name a band two
    /// different ways.
    ///
    /// Drawn NOTHING when `soleGroupInBand` — see
    /// ``Array/soleGroupInBand(at:)``'s own doc-comment for why a band
    /// holding exactly one group section does not also get a band heading
    /// over it. Skipped rather than drawn-and-hidden, the same discipline
    /// ``groupHeading(_:)`` already follows: an unkeyed, undrawn heading
    /// charges the viewport nothing, and a keyed-but-undrawn one would
    /// charge for a row that is not there.
    /// Whether the list draws a band heading above the section at `index`.
    ///
    /// The draw loop and ``listChildKeys(_:)`` both ask THIS, not
    /// ``Array/isFirstOfBand(_:)`` directly: a heading drawn but unkeyed is a
    /// row the viewport never charges for, and a heading keyed but not drawn
    /// charges for a row that is not there. Both clip. `bandHeading` itself
    /// then makes the same two refusals (sole group in band, and the LIVE
    /// band) — kept there too because that is where each one's reason lives.
    private func drawsBandHeading(_ sections: [FleetSection], at index: Int) -> Bool {
        guard sections.isFirstOfBand(index), sections.indices.contains(index) else { return false }
        let section = sections[index]
        return !sections.soleGroupInBand(at: index) && section.band != .live
    }

    /// Whether the list draws a plain-text group heading above the section at
    /// `index` — ``Array/drawsGroupHeading(at:)``, minus the unlabelled pile.
    ///
    /// v4 draws no "Ungrouped" heading: the mockup's Accounts panel opens on
    /// the solo cards with nothing over them, and a heading whose whole
    /// content is "these have no group" is the row of dead space
    /// `drawsGroupHeading`'s own doc-comment already argues against for the
    /// single-section case. The model's rule is left alone — this is a
    /// drawing decision, and `FleetSectionsTests` pins the model's.
    private func drawsGroupHeading(_ sections: [FleetSection], at index: Int) -> Bool {
        guard sections.indices.contains(index) else { return false }
        return sections.drawsGroupHeading(at: index) && sections[index].group != .ungrouped
    }

    @ViewBuilder
    private func bandHeading(_ band: FleetBand, soleGroupInBand: Bool) -> some View {
        // The LIVE band draws no heading at all in v4 (Gil, reading the panel
        // beside `docs/design/panel-tabs-mockup.html`: the mockup's Accounts
        // panel opens straight onto the solo cards, and each group labels
        // itself with its own legend). `outOfTokens` and `parked` keep theirs:
        // the mockup never draws either state, so its silence is not evidence
        // for deleting the only label an ungrouped spent row has — a named
        // group carries "· PARKED" in its legend, an unlabelled pile carries
        // nothing.
        if !soleGroupInBand && band != .live {
            measured(bandHeightKey(band)) {
                Text(band.title.uppercased())
                    .font(Tok.sectionHeadFont).lineSpacing(Tok.detailLineSpacing)
                    .tracking(Tok.pillTracking)
                    .foregroundStyle(Tok.inkDim)
            }
        }
    }

    /// The inner heading: one group, or the unlabelled pile. Two shapes now:
    ///
    /// - Plain text, set apart from the band heading by case and weight
    ///   rather than by an indent (so a row and its heading keep the same
    ///   left edge), for a section with no outline to carry a legend on —
    ///   unchanged from before this round.
    /// - A LEGEND when ``FleetSection/outlineColor`` resolves one: the
    ///   group's name sitting ON its own stroke, in its own colour, small
    ///   caps with tracking — "why parked ontop of it and henry token group
    ///   name so on the side not some header" (Gil, 2026-09-12). This is
    ///   what replaces the old stacked band-heading-over-group-heading pair;
    ///   `sectionBody` draws it in an `.overlay`, never alongside the plain
    ///   text form. Its words are ``FleetSection/legendText``. In a
    ///   wholly parked group it is the one place PARKED is said, because the
    ///   per-row pill is dropped there (`AccountRow.suppressParkedPill`).
    ///
    ///   A wholly-parked group's legend is a real `Button`, not decorative
    ///   text with a tap gesture bolted on — `docs/design/panel-tabs-
    ///   review.md` finding 9 caught exactly that shape ("2 more · click to
    ///   expand", styled identically to the static text beside it) on the
    ///   sibling tabs mockup, and a `Text.onTapGesture` here would be the
    ///   same defect: no keyboard path, no announced role beyond whatever
    ///   `.accessibilityAddTraits` bolts on by hand. A live group's legend
    ///   stays plain `Text` — it has nothing to activate, and a control that
    ///   does nothing on activation is worse than no control (same review,
    ///   finding 1's whole premise).
    @ViewBuilder
    private func groupHeading(_ section: FleetSection) -> some View {
        if let rgb = section.outlineColor {
            let color = Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
            // The mockup's own legend glyph — a rounded square in the group's
            // colour, `<rect rx=4>` at 11px, ahead of the name
            // (`docs/design/panel-tabs-mockup.html:291`). It is the second
            // channel the group's identity rides on: the outline is the same
            // hue and a reader who cannot separate two purples still gets a
            // mark tying legend to box.
            let legend = HStack(spacing: 4) {
                Image(systemName: "square.fill")
                    .font(.system(size: 8))
                Text(section.legendText)
                    .tracking(Tok.pillTracking)
            }
            .font(Tok.sectionHeadFont)
            .lineSpacing(Tok.detailLineSpacing)
            .foregroundStyle(color)
            .padding(.horizontal, Tok.space1)
            .padding(.vertical, Tok.space1)
            // Matches the panel body behind it, so the stroke line reads
            // as broken by the legend rather than running behind it.
            //
            // `Tok.panel` is a flat, fully opaque `Color` — this panel is
            // NOT a real translucent material (no `NSVisualEffectView`
            // anywhere in this target; `FleetView`'s own root is
            // `.background(Tok.panel)`, a plain fill). The tabs-mockup
            // review's finding 11 (an opaque legend patch reads as a
            // black bar over a backdrop-filter panel) is a defect in that
            // CSS approximation and does not reproduce here — checked
            // against both appearances in `--render-states`, scene
            // `15-parked-group`: the legend's background is pixel-
            // identical to the panel around it in both. Revisit this
            // comment the day this panel ever gains real vibrancy.
            .background(Tok.panel)
            if section.isWhollyParked || section.collapsesByDefault {
                Button {
                    toggleGroupExpansion(section.group.token)
                } label: {
                    legend
                }
                .buttonStyle(.plain)
                .accessibilityHint(
                    expandedGroups.contains(section.group.token)
                        ? "Collapses this group."
                        : "Expands this group."
                )
            } else {
                legend
            }
        } else {
            measured(groupHeightKey(section)) {
                Text(section.title)
                    .font(Tok.secondaryFont.weight(.semibold)).lineSpacing(Tok.secondaryLineSpacing)
                    .foregroundStyle(.primary)
            }
        }
    }

    /// Persisted across launches under ``expandedGroupsKey`` — a collapsed
    /// group an operator has already opened once should stay open, not
    /// re-collapse on the next poll or the next time the panel opens. Keyed on
    /// ``FleetSection/expansionKey``: a Claude box's key is its group's
    /// ``FleetGroupKey/token``, as the legacy panel's is, rather than the bare
    /// name, for the same collision reason `FleetSectionRow.id` uses it — a
    /// group literally named `Ungrouped` cannot borrow the sentinel's key — and
    /// a Codex box's key adds `codex:`, so the two boxes of one group open apart.
    ///
    /// ONE set for both collapsed shapes — the parked smoosh and a live
    /// group's summary line. "This group is open" is one fact about one group,
    /// and a second set keyed the same way would let the two disagree about a
    /// group that is parked today and live tomorrow.
    @State private var expandedGroups: Set<String> = Set(
        UserDefaults.standard.stringArray(forKey: FleetView.expandedGroupsKey) ?? [])

    /// Internal, not `private`, so ``RenderStates`` — this file's `--render-
    /// states` harness, same target — can seed and clear it around one scene
    /// (`15b-parked-group-expanded`) without a second copy of the literal.
    static let expandedGroupsKey = "expandedGroupNames"

    private func toggleGroupExpansion(_ key: String) {
        if expandedGroups.contains(key) {
            expandedGroups.remove(key)
        } else {
            expandedGroups.insert(key)
        }
        UserDefaults.standard.set(Array(expandedGroups), forKey: Self.expandedGroupsKey)
    }

    /// Whether the SESSIONS tab is showing every session or the first
    /// ``sessionsVisibleRows``. One flag for the whole tab, not one per
    /// account: the mockup's own button ("Show 7 more sessions") counts across
    /// accounts, and a per-account switch would leave a reader clicking five
    /// buttons to answer one question.
    ///
    /// Default ON, and `UserDefaults.bool` alone cannot express that: it
    /// returns `false` for a key nobody has written, which is the same answer
    /// as a reader who collapsed the list on purpose. So the default reads the
    /// OBJECT first. Gil, 2026-09-13, with eleven live sessions and five rows
    /// drawn: "why i still dont see all my tools and sessions and all?" A cap
    /// that hides six of eleven by default answers a question nobody asked;
    /// the button stays, for the reader who wants the short list.
    @State private var sessionsExpanded: Bool =
        UserDefaults.standard.object(forKey: FleetView.sessionsExpandedKey) as? Bool ?? true

    static let sessionsExpandedKey = "sessionsListExpanded"

    /// How many session rows the Sessions tab draws before its own disclosure
    /// button — `docs/design/panel-tabs-mockup.html` shows five of twelve.
    static let sessionsVisibleRows = 5

    private func toggleSessionsExpansion() {
        sessionsExpanded.toggle()
        UserDefaults.standard.set(sessionsExpanded, forKey: Self.sessionsExpandedKey)
    }

    /// Whether the Sessions tab's warm-up fold (``SessionWarmup``) is
    /// expanded back to full rows. Not persisted, unlike ``sessionsExpanded``:
    /// which fourteen sessions are warm-ups changes with every poll, so
    /// yesterday's choice says nothing about today's fold.
    @State private var warmupsExpanded = false

    /// Whether RUNNING NOW and SLOWEST TODAY are showing every item or the
    /// first few. Not persisted, unlike the Sessions tab's own flag: those
    /// two lists change with every poll, so a choice made about yesterday's
    /// fourteen running calls says nothing about today's three.
    @State private var toolsRunningExpanded = false
    @State private var toolsSlowestExpanded = false

    /// Which TIMED OUT TODAY classes are open. By class NAME, not index: the
    /// rows re-sort by count on every poll, and an index would silently
    /// reassign an open row to a different class.
    @State private var expandedTimeoutClasses: Set<String> = []

    private func toggleToolsRunningExpansion() { toolsRunningExpanded.toggle() }

    private func toggleToolsSlowestExpansion() { toolsSlowestExpanded.toggle() }

    private func toggleTimeoutClass(_ name: String) {
        if expandedTimeoutClasses.contains(name) {
            expandedTimeoutClasses.remove(name)
        } else {
            expandedTimeoutClasses.insert(name)
        }
    }

    /// Height key for a collapsed group's summary block. Same `<letter>:`
    /// shape as every other key here, and `s:` cannot collide with a row key
    /// (those start with `g:`/`u:`) or with the band and heading keys.
    private func summaryHeightKey(_ section: FleetSection) -> String { "s:\(section.id)" }

    /// Height key for a disclosure button drawn under a section's rows.
    private func disclosureHeightKey(_ section: FleetSection) -> String { "d:\(section.id)" }

    /// Height key for a band heading. The `b:` prefix cannot collide with a row
    /// key — those start with a ``FleetGroupKey/token``, `g:` or `u:` — and the
    /// band's raw value rather than its title keeps it out of the operator's
    /// typing entirely.
    private func bandHeightKey(_ band: FleetBand) -> String { "b:\(band.rawValue)" }

    /// Height key for a group heading, built on ``FleetSection/id``.
    private func groupHeightKey(_ section: FleetSection) -> String { "h:\(section.id)" }

    /// Publish a list child's measured height under `key`.
    ///
    /// Raw `proxy.size.height`, deliberately un-rounded: `PanelHeight.settled`
    /// is the only place the grid is applied, and a dead band that cannot see
    /// the raw value degenerates into the oscillation it exists to stop. Read
    /// its doc-comment before changing what is published here.
    private func measured<Content: View>(
        _ key: String,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        content().background(
            GeometryReader { proxy in
                Color.clear.preference(key: RowHeightsKey.self, value: [key: proxy.size.height])
            }
        )
    }

    private func accountRow(
        _ row: FleetSectionRow, in section: FleetSection, fleet: Fleet
    ) -> some View {
        let account = row.account
        // The group name this row is drawn under, if any — so the row can
        // suppress the one tag that would only restate the heading directly
        // above it. `nil` for the ungrouped pile, which carries no group name
        // to restate in the first place.
        let enclosingGroupName: String? = {
            if case .named(let name) = row.group { return name }
            return nil
        }()
        return AccountRow(
            account: account,
            countersAreStructural: fleet.source.countersAreStructural,
            accounts: accounts,
            resets: resets,
            control: control,
            onChanged: { await poller.pollOnce() },
            onRelogin: { reloginAccount(account) },
            onReimport: { reimportAccount(account) },
            onMint: { mintAccountToken(account.ref) },
            onMintGroup: { group in mintGroupTokens(group) },
            groupController: groupController,
            removeController: removeController,
            codexNotes: codexNotes,
            allAccounts: fleet.accounts,
            enclosingGroupName: enclosingGroupName,
            // The legend of a wholly parked group says PARKED once for every
            // card under it, in text that survives without colour. The legend
            // of a mixed group does not, so there a parked card keeps its pill.
            suppressParkedPill: section.isWhollyParked,
            snapshotMode: snapshotMode
        )
        .background(
            GeometryReader { proxy in
                // `row.id`, never `account.id`: a duplicated account draws two
                // of these and `account.id` would make the second overwrite the
                // first's measurement.
                Color.clear.preference(
                    key: RowHeightsKey.self,
                    value: [row.id: proxy.size.height])
            }
        )
    }

    /// Height of the scroll viewport: every row, clamped to what the header
    /// left of `Tok.panelMaxHeight`.
    ///
    /// It used to stop at the first four rows, which left the panel short of its
    /// own cap while it had more to show — and a row count is the wrong unit
    /// anyway, since rows are not uniform height. A two-account fleet now draws
    /// in full and a thirteen-account one fills to 520pt and scrolls.
    ///
    /// `Tok.panelMaxHeight` is the cap on the LIST, and the panel is
    /// `header + Hairline + list + Hairline + footer`: a header that wraps to
    /// three lines used to add its extra height on top of that cap and push
    /// Quit off the bottom. The wrapped spend line's overflow is subtracted
    /// here instead — the cap itself is unchanged at 520, and a one-line header
    /// still gets the whole of it. The arithmetic is `PanelHeight`, where a
    /// test can run it.
    ///
    /// Fallback: before SwiftUI has laid out and reported any row height (the
    /// first frame, prior to the first `onPreferenceChange`), `rowHeights` is
    /// empty and this returns the budget itself, so the panel never renders at
    /// zero or one-row height while waiting for a real measurement.
    private func visibleRowsHeight(for fleet: Fleet) -> CGFloat {
        let sections = fleet.sectionsInDisplayOrder(pinning: control.current)
        let orderedHeights = listChildKeys(sections).compactMap { rowHeights[$0] }
        return PanelHeight.visibleRowsHeight(
            rowHeights: orderedHeights,
            spacing: Tok.rowSpacing,
            // No `controlHairline` term. It paid for the separator the flat
            // list drew under a globally pinned control row; sectioning removed
            // both the pin and the separator, so charging for it here would
            // hand the viewport 8.5pt of empty space under the last card.
            budget: listBudget(for: fleet))
    }

    /// What the account list may occupy: the cap, less whatever the header grew
    /// past one line. Shared by both viewports so the v4 tab and the legacy
    /// list can never disagree about the budget itself — only about how each
    /// one measures the content inside it.
    private func listBudget(for fleet: Fleet) -> CGFloat {
        PanelHeight.listBudget(
            cap: Tok.panelMaxHeight,
            headerOverflow: PanelHeight.headerOverflow(
                lineHeight: usageLineHeight,
                oneLineHeight: usageLineBaseline,
                // The line's own render condition, read from the fleet
                // rather than from the last measurement: a measurement
                // taken while the line existed does not expire on its own.
                lineIsDrawn: fleet.usageSummaryLine != nil),
            minimum: Tok.panelMinListHeight)
    }

    /// The v4 Accounts viewport: the tab's own measured content, clamped to
    /// that budget.
    ///
    /// Review finding 11. The v4 tab was calling ``visibleRowsHeight(for:)``,
    /// whose dictionary NOTHING under `PanelV4/` has ever populated, so it took
    /// its empty-dictionary branch on every frame and returned the budget
    /// itself: a two-account fleet was drawn in a 520 pt viewport, the same as
    /// a thirteen-account one, with the remainder painted as panel fill under
    /// the last card.
    ///
    /// One measurement rather than a dictionary because `AccountsTabV4` is one
    /// subtree that already owns its sections, boxes, cards and the gaps
    /// between them: there is nothing here to sum, and an emitter per card
    /// would make the view re-derive spacing the subtree knows exactly.
    ///
    /// What this does NOT subtract is a wrapped v4 summary. `headerOverflow`
    /// reads the two preferences the LEGACY header emits, which the v4 header
    /// does not, so a summary that wraps adds its second line on top of the cap
    /// rather than spending it. Bounded, and deliberately left: the unbounded
    /// spend line that made overflow worth measuring is drawn by the legacy
    /// header only, and the v4 summary is at most three short lines.
    private func v4ListHeight(for fleet: Fleet) -> CGFloat {
        PanelHeight.viewportHeight(
            contentHeight: v4ContentHeight, budget: listBudget(for: fleet))
    }

    /// Every child `accountList` draws, in draw order, as its height key.
    ///
    /// One function for both jobs, which is the point: the drawing loop and the
    /// measuring sum have to agree about which children exist, and they used to
    /// drift over a single hairline (8.5pt of clipped card). Headings are
    /// children of the same `VStack` as the rows, so each one costs the viewport
    /// its own height plus one gap — and `PanelHeight.visibleRowsHeight` derives
    /// the gaps from this array's COUNT, so listing the headings here is what
    /// makes that arithmetic right rather than an approximation.
    ///
    /// A key with no measurement yet is dropped by the caller's `compactMap`,
    /// which is the same first-frame behaviour the rows have always had.
    private func listChildKeys(_ sections: [FleetSection]) -> [String] {
        var keys: [String] = []
        for (index, section) in sections.enumerated() {
            if drawsBandHeading(sections, at: index) {
                keys.append(bandHeightKey(section.band))
            }
            // Same predicate as the draw loop, deliberately. See there.
            if drawsGroupHeading(sections, at: index) {
                keys.append(groupHeightKey(section))
            }
            // Same three branches as `sectionBody`, in the same order and on
            // the same predicates — a collapsed group draws ONE block where
            // the expanded one draws a card per account, and charging the
            // viewport for six cards it is not drawing is how a panel ends up
            // with a scroll view taller than its own content.
            let expanded = expandedGroups.contains(section.group.token)
            if section.collapsesByDefault && !expanded {
                keys.append(summaryHeightKey(section))
            } else if section.isWhollyParked && !expanded {
                keys.append(contentsOf: section.rows.prefix(Self.parkedVisibleRows).map(\.id))
                if section.rows.count > Self.parkedVisibleRows {
                    keys.append(disclosureHeightKey(section))
                }
            } else {
                keys.append(contentsOf: section.rows.map(\.id))
            }
        }
        return keys
    }

    private func offlineNotice(_ source: StatusSource) -> some View {
        HStack(spacing: Tok.tightSpacing) {
            Image(systemName: "wifi.slash")
            Text(
                "Source: \(source.token). Quota is real; request and token counts show zero "
                    + "because they were not measured."
            )
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(Tok.secondaryFont).lineSpacing(Tok.secondaryLineSpacing)
        .foregroundStyle(Tok.offline)
    }

    /// `extra`, when given, is one more line under the detail, in its type and
    /// `Tok.dim`: the empty fleet's Codex hint. Every other banner passes none.
    private func banner(
        icon: String, title: String, detail: String, tint: Color, extra: String? = nil
    ) -> some View {
        HStack(alignment: .top, spacing: Tok.gutter) {
            Image(systemName: icon).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: Tok.tightSpacing) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(Tok.secondaryFont).lineSpacing(Tok.secondaryLineSpacing)
                    .foregroundStyle(Tok.inkDim)
                    .fixedSize(horizontal: false, vertical: true)
                if let extra {
                    Text(extra)
                        .font(Tok.secondaryFont).lineSpacing(Tok.secondaryLineSpacing)
                        .foregroundStyle(Tok.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, Tok.tightSpacing)
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: Tok.tightSpacing) {
            // The running server's build, beside who supervises it — two facts
            // about the same process, neither about capacity. It used to sit in
            // the header, pushing the fleet's own numbers down for a string
            // read about once a release.
            HStack(spacing: Tok.tightSpacing) {
                // v4-spec: footer is 12.5pt/400, `--mute` throughout — both
                // runs were two different sizes/roles (`Tok.secondaryFont`
                // 11pt/dim, `Tok.detailDigitFont` 10pt/faint). Literal per
                // the tokens-parity fence.
                Text(server.panelSentence(serving: poller.state.loadedFleet != nil))
                    .font(Tok.freshnessFont)
                    .foregroundStyle(Tok.inkFaint)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Tok.tightSpacing)
                if case .loaded(let fleet) = poller.state, let sha = fleet.serverSha {
                    Text("server \(sha)\(fleet.serverDirty ? "-dirty" : "")")
                        .font(Tok.tabular(Tok.freshnessFont))
                        .foregroundStyle(Tok.inkFaint)
                        .lineLimit(1)
                }
            }
            fleetActions

            if let loginError {
                Text(PredatesCodexRefusal.displayed(loginError))
                    .font(Tok.detailFont).lineSpacing(Tok.detailLineSpacing)
                    .foregroundStyle(Tok.spent)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Start server at launch / Launch at login / Keep this Mac awake,
            // and Check for Updates / What's New / Quit, all moved to the
            // Settings window the gear opens: the panel loses the three
            // toggles, Check for Updates, What's New and Quit from its
            // bottom block; Refresh and Add account stay. ``fleetActions``
            // above is the surviving pair.
            dangerZone
        }
    }

    /// Actions that act on the FLEET: the proxy, the poll, the account list.
    ///
    /// Split from ``appActions`` because five bordered buttons do not fit.
    ///
    /// This was one row. The panel is `Tok.panelWidth` (380) wide with a
    /// `Tok.gutter` (12) on each side, so a row has **356pt**, and the five
    /// labels plus their bordered padding want roughly 460 — AppKit resolved
    /// that by truncating, and the row rendered as
    /// `Start se… · Refresh · Add ac… · Check fo… · Quit`. Three of the five no
    /// longer named their own action, and "Start se…" is not even unambiguous
    /// about its noun. A button whose label is cut is a button you have to click
    /// to identify.
    ///
    /// Note this was invisible to every test and to VoiceOver: SwiftUI truncates
    /// the DRAWN label and hands the full string to the accessibility layer, so
    /// the bug existed only for people looking at it. `--render-states` is what
    /// showed it, which is the harness working as intended.
    ///
    /// The split is by SCOPE, not by "what happened to fit". These three are
    /// about the fleet this panel monitors; the two below are about TcrBar
    /// itself — a distinction the footer already makes further down, where
    /// `launchAtLogin` is documented as living beside Quit precisely because it
    /// "is about TcrBar, not about the fleet".
    private var fleetActions: some View {
        HStack(spacing: Tok.tightSpacing) {
            if server.state.isOurChild {
                Button("Stop server") { server.stop() }
            } else {
                Button("Start server") { server.start() }
            }
            Button("Refresh") { Task { await poller.pollOnce() } }
            // Used to be disabled while a proxy served the port, enforcing a
            // `tcr login` refusal that stopped existing 2026-08-11 (`a385f0f`,
            // "feat: route tcr login through a live proxy instead of
            // refusing"): `probe_add_route` (src/verbs/login/admission.rs) now probes the
            // running proxy and, when it is a modern build, routes the
            // finished credential *through* the server instead of refusing.
            // Gil runs a modern proxy, so the gate this button enforced no
            // longer applies to the only case that matters here — and a
            // disabled button in front of a working flow is a worse defect
            // than an occasional refusal from an older `tcr`.
            //
            // An older proxy still refuses, but it does so BEFORE any browser
            // opens, and its refusal is now the sheet's failure line
            // (`LoginSheet`), where the person who clicked can read it —
            // rather than in a Terminal window they have to go and find.
            if !fleetIsEmpty {
                Button("Add account…") { addAccount() }
                    .help(
                        CodexSignInCopy.addAccountHelp(isPresent: effectivePresence.isPresent)
                            ?? Self.addAccountHelp)
            }
            Spacer(minLength: 0)
        }
        .buttonStyle(.bordered)
    }

    /// Whether the poll came back with a fleet and that fleet has no accounts
    /// in it — the ONE state that draws its own "Add account…" button, in the
    /// empty banner where the eye already is.
    ///
    /// The action row hides its copy in that state rather than drawing a
    /// second identical button 8 pt below the first. `--render-states` is what
    /// showed that: `07-empty-fleet` had two of them stacked, which a green
    /// build and every test said nothing about.
    private var fleetIsEmpty: Bool {
        guard case .loaded(let fleet) = poller.state else { return false }
        return fleet.accounts.isEmpty
    }

    /// What the "Add account…" button does, said once. Three buttons draw this
    /// tooltip — the v4 action row, the legacy action row and the empty-fleet
    /// state — and it used to be three separate strings, two of which still
    /// promised a Terminal window after the flow stopped using one.
    static let addAccountHelp =
        "Signs in through your browser, in this app. The account is written only when "
        + "the browser comes back; an older tcr with no --non-interactive flag falls back "
        + "to a Terminal window."

    /// One message for every `LoginLauncher` hand-off below — the two `tcr
    /// mint` ones, and the login fallback for a `tcr` too old to have
    /// `--non-interactive`.
    ///
    /// They carried four identical copies of the same two-case switch, and the
    /// `toolMissing` copy named the problem with no way out of it — while the
    /// poll banner five hundred lines up already knew the remedy and gave it.
    /// `static` because it reads nothing from the view.
    private static func loginFailureMessage(_ why: LoginLauncher.Failure) -> String {
        switch why {
        case .toolMissing(let searched):
            return "tcr not found (searched \(searched.count) locations). "
                + TcrTool.overrideRemedy
        case .couldNotWriteScript(let message):
            return "Could not open Terminal: \(message)"
        }
    }

    /// This Mac's codex evidence with the fleet's own Codex rows counted: a fleet
    /// that holds a Codex account is evidence on any Mac. Add account… offers the
    /// chooser on it, and each Add account… button names both providers.
    private var effectivePresence: CodexPresence {
        var presence = codexPresence
        if let fleet = poller.state.loadedFleet { presence.fleetHoldsCodex = fleet.holdsCodex }
        return presence
    }

    /// Sign in, in the app.
    ///
    /// This used to be a Terminal hand-off with no alternative, because
    /// `tcr login` prompted on stdin. `--non-interactive` removed the prompts
    /// (`src/verbs/login/login_ui.rs`'s `LoginUi`), so the panel runs the login itself and
    /// shows a sheet — see ``beginLogin(_:)`` for what happens when
    /// the `tcr` on this machine predates that flag. The ellipsis in the label
    /// is still doing real work: this opens a browser window.
    ///
    /// On a Mac with no sign of codex this is the Claude sign-in, started at
    /// once, exactly as it always was. With one, the sheet opens on the chooser
    /// first, and nothing runs until a Claude or a Codex account, or the import,
    /// is picked. The chooser's Codex help depends on whether this tcr has
    /// `tcr login --codex`, which is asked once and remembered.
    private func addAccount() {
        Task { await addAccountAfterProbe() }
    }

    private func addAccountAfterProbe() async {
        guard !checkingLoginCapability else { return }
        checkingLoginCapability = true
        defer { checkingLoginCapability = false }
        guard !snapshotMode else { return }
        var presence = effectivePresence
        if let resolveCodexPresenceForLogin {
            presence = await resolveCodexPresenceForLogin()
            presence.fleetHoldsCodex = poller.state.loadedFleet?.holdsCodex == true
        }
        guard presence.isPresent else {
            beginLogin(.claude(account: nil))
            return
        }
        loginError = nil
        guard !snapshotMode else { return }
        switch TcrTool.resolve() {
        case .failure(let missing):
            loginError = Self.loginFailureMessage(.toolMissing(searched: missing.searched))
        case .success(let tcr):
            let codex = presence.codexExecutable
            loginSession = LoginSession(
                request: nil, phase: .choosing,
                codexSupported: await LoginCapability.probeCodex(executable: tcr),
                resolvedCodexExecutable: { codex })
        }
    }

    /// Same sign-in, aimed at one existing row, by the row's own provider: a
    /// Claude row runs `tcr login --account <name>` and a Codex row
    /// `tcr login --codex --account <name>`. Either requests that identity and
    /// refuses to write anything if the browser hands back a different one.
    private func reloginAccount(_ account: Account) {
        beginLogin(account.reloginRequest)
    }

    /// Take the login the codex folder a row was imported from holds now. The
    /// sheet opens on the confirmation, which states that sharing the login costs
    /// that codex one sign-in, and nothing runs until it is accepted.
    private func reimportAccount(_ account: Account) {
        guard let request = account.reimportRequest,
            case .codexImport(let home, let name) = request
        else { return }
        loginError = nil
        guard !snapshotMode else { return }
        loginSession = LoginSession(request: request, phase: .confirmingImport(home: home, account: name))
    }

    /// Start a sign-in, in the sheet, or fall back to a Terminal window.
    ///
    /// The fallback is not a nicety. TcrBar and `tcr` update independently, so
    /// the binary this app resolves can be older than the app itself; without
    /// the probe, a person on an older `tcr` would get a child that exits
    /// immediately on an unknown argument where they used to get a Terminal
    /// window that worked. ``LoginCapability/probe(executable:)`` asks that
    /// binary once and remembers the answer.
    ///
    /// A Codex sign-in or import asks again at every click
    /// (``LoginCapability/readCodexPath(executable:)``): a `tcr` with
    /// `tcr login --codex` runs it here; one that can only import a codex login
    /// gets the two commands in Terminal; and one that predates Codex accounts
    /// gets the sheet's failed phase naming it, and no script at all, since
    /// nothing it can run would work. A Terminal fallback closes the sheet first.
    ///
    /// A sheet already up, the chooser or the import's confirmation, runs the
    /// request itself; otherwise a new one is presented.
    private func beginLogin(_ request: LoginRequest) {
        Task { await beginLoginAfterProbe(request) }
    }

    private func beginLoginAfterProbe(_ request: LoginRequest) async {
        guard !checkingLoginCapability else { return }
        checkingLoginCapability = true
        defer { checkingLoginCapability = false }
        loginError = nil
        guard !snapshotMode else { return }

        switch TcrTool.resolve() {
        case .failure(let missing):
            loginError = Self.loginFailureMessage(.toolMissing(searched: missing.searched))
            return
        case .success(let executable):
            switch request {
            case .claude(let name):
                guard await LoginCapability.probe(executable: executable) else {
                    closeSheetForTerminal()
                    if case .failure(let why) = LoginLauncher.launch(reloggingIn: name) {
                        loginError = Self.loginFailureMessage(why)
                    }
                    return
                }
            case .codex, .codexImport:
                switch await LoginCapability.readCodexPath(executable: executable) {
                case .inSheet:
                    break
                case .terminal:
                    closeSheetForTerminal()
                    let launched: Result<URL, LoginLauncher.Failure>
                    if case .codexImport(let home, let name) = request {
                        launched = LoginLauncher.launchCodexImport(codexHome: home, reloggingIn: name)
                    } else {
                        launched = LoginLauncher.launchCodexLogin(reloggingIn: request.account)
                    }
                    if case .failure(let why) = launched {
                        loginError = Self.loginFailureMessage(why)
                    }
                    return
                case .probeFailed:
                    let reason =
                        "Could not check Codex sign-in support in \(HomePath.short(executable.path)). Try again or update that tcr."
                    loginSession = LoginSession(request: request, phase: .failed(reason: reason))
                    return
                case .predatesCodex:
                    loginSession = LoginSession(
                        request: request, phase: .failed(reason: await pathTcrFlag(for: executable)))
                    return
                }
            }
        }

        if let session = loginSession {
            session.begin(request)
        } else {
            let codex = effectivePresence.codexExecutable
            let session = LoginSession(request: request, resolvedCodexExecutable: { codex })
            loginSession = session
            session.start()
        }
    }

    /// Close a sheet that is up before a Terminal window takes over: the sign-in
    /// is no longer the sheet's to show.
    private func closeSheetForTerminal() {
        if loginSession != nil { endLogin(cancelling: true) }
    }

    /// The failed sheet's detail for a tcr that predates Codex accounts, naming it
    /// and its version as Settings › Updates does. It runs `tcr --version`, which
    /// reads no config.
    private func pathTcrFlag(for executable: URL) async -> String {
        let version = await LoginCapability.readVersion(executable: executable)
        return CodexSignInCopy.pathTcrFlag(path: executable.path, version: version)
    }

    /// Close the sheet, and re-poll when something actually changed. A saved
    /// account serves immediately through the running proxy, so the fleet is
    /// one poll away from showing it — the row list itself only fills in fully
    /// after the proxy restarts (`CLAUDE.md`'s config-reload rule), which the
    /// sheet says out loud.
    ///
    /// A Codex re-login that tcr refused wrote nothing, so nothing the server
    /// reports says why the row still reads `re-login`. tcr's reason is kept
    /// under the row for this app run (``CodexNoteStore``). Re-imports and fresh
    /// adds record nothing: there is no row of theirs to explain.
    private func endLogin(cancelling: Bool) {
        if cancelling { loginSession?.cancel() }
        if let session = loginSession, case .codex(let name?) = session.request,
            let refusal = session.refusal,
            let row = poller.state.loadedFleet?.accounts.first(where: { $0.name == name })
        {
            codexNotes.recordReloginRefusal(refusal, for: row)
        }
        let saved: Bool
        if case .saved = loginSession?.phase { saved = true } else { saved = false }
        loginSession = nil
        if saved { Task { await poller.pollOnce() } }
    }

    /// The import link's folder picker, shown through the shell's runner so the
    /// panel stays up behind it. A chosen folder opens the import's confirmation
    /// in the same sheet; no choice leaves the sheet as it was.
    private func chooseCodexFolder(for session: LoginSession) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".codex", isDirectory: true)
        panel.message = CodexSignInCopy.importPanelMessage
        panel.prompt = CodexSignInCopy.panelPrompt
        guard let url = runOpenPanel(panel) else { return }
        session.confirmImport(home: url.path, account: nil)
    }

    /// `Choose codex…`: the codex executable tcr could not find, picked by hand,
    /// through the shell's runner like the folder picker.
    ///
    /// Hidden folders are shown, because npm, nvm and volta all install codex
    /// under one. Aliases are not resolved, so a symlink is stored as chosen and
    /// not as the versioned file it points at today. An accepted choice is stored
    /// for every later Codex sign-in, and the same request runs again with it; a
    /// refused one stores nothing, and the sheet says why under tcr's reason.
    private func chooseCodexExecutable(for session: LoginSession) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.resolvesAliases = false
        panel.message = CodexSignInCopy.codexPanelMessage
        panel.prompt = CodexSignInCopy.panelPrompt
        guard let url = runOpenPanel(panel), let request = session.request else { return }
        let path = url.path
        guard CodexExecutableChoice.isAcceptable(path: path) else {
            session.refuseCodexChoice(
                CodexSignInCopy.refusedCodexChoice(shortPath: HomePath.short(path, home: homeDirectory)))
            return
        }
        UserDefaults.standard.set(path, forKey: TcrTool.codexOverrideDefaultsKey)
        let codex = effectivePresence.codexExecutable
        let rerun = LoginSession(request: request, resolvedCodexExecutable: { codex })
        loginSession = rerun
        rerun.start()
    }

    /// Hand `tcr mint --account <name>` to a Terminal window for one row.
    ///
    /// Same hand-off reasoning as ``addAccount()``/``reloginAccount(_:)``, not
    /// ``TokenCommand``: `tcr mint` prompts on stdin once per account and
    /// puts the resulting token on the clipboard itself, so it needs a real
    /// terminal exactly like `tcr login` does, and unlike the one-shot `tcr
    /// token` whose entire stdout is the secret. Surfaces failure the same
    /// way — a button that silently does nothing is worse than one that says
    /// why — and never renders or logs a token.
    private func mintAccountToken(_ account: AccountRef) {
        if case .failure(let why) = LoginLauncher.launchMint(target: .account(account.name)) {
            loginError = Self.loginFailureMessage(why)
        } else {
            loginError = nil
        }
    }

    /// Same hand-off as ``mintAccountToken(_:)``, for every account carrying
    /// `group`'s label at once (`tcr mint --group <name>`).
    private func mintGroupTokens(_ group: String) {
        if case .failure(let why) = LoginLauncher.launchMint(target: .group(group)) {
            loginError = Self.loginFailureMessage(why)
        } else {
            loginError = nil
        }
    }

    /// Kept apart from the routine controls on purpose. "Refresh" costs nothing
    /// and "Take over port…" costs every live session a cold prompt-cache
    /// prefix; a misclick between neighbours is not an acceptable way to spend
    /// that, so this lives below its own rule, right-aligned, away from the row
    /// the hand is already in.
    private var dangerZone: some View {
        VStack(alignment: .leading, spacing: Tok.tightSpacing) {
            Hairline()
            HStack {
                appBuildTag
                Spacer()
                Button("Take over port…") { confirmTakeover() }
                    .buttonStyle(.bordered)
                    .foregroundStyle(Tok.spent)
                    // Disabled rather than silently no-op: the spawn path refuses
                    // a second child, so with one already supervised the click
                    // would do nothing and look like a failure.
                    .disabled(server.state.isOurChild)
                    .help(
                        server.state.isOurChild
                            ? "TcrBar already supervises a server — stop it first."
                            : "Replace the proxy currently holding the port. Expensive — asks first."
                    )
            }
        }
        .padding(.top, Tok.tightSpacing)
    }

    /// Which TcrBar this is, in the last line of the panel.
    ///
    /// The panel names the running proxy's build (`server <sha>`) because that
    /// process routinely lags its source. TcrBar has the same gap and, until
    /// now, no answer for it: the bundle cannot be replaced while it runs, so
    /// an update that looks installed can leave the old app on screen — and the
    /// only way to find out was to quit and read About. ``AppBuild`` reads the
    /// keys `apps/macos/scripts/build-tcrbar.sh` has always written.
    ///
    /// It rides the danger row rather than adding a line of its own because
    /// that row is one right-aligned button with 250pt of empty space beside
    /// it, and the panel's height is already the scarce thing here — this is
    /// the one place a fact fits at no cost. It is not part of that group and
    /// must not read as part of it, so it carries `.tertiary` and the detail
    /// font, matching `server <sha>` above; every control in the danger group
    /// is `Tok.spent`. Drawn last so it sits at the very bottom, which is where
    /// a version tag is looked for.
    ///
    /// Absent rather than approximate: `swift run TcrBar` has no Info.plist, so
    /// there is no version, so nothing is drawn.
    @ViewBuilder
    private var appBuildTag: some View {
        if let label = AppBuild.label {
            Text(label)
                .font(Tok.detailDigitFont).lineSpacing(Tok.detailLineSpacing)
                .foregroundStyle(Tok.inkFaint)
                .lineLimit(1)
                .textSelection(.enabled)
                .help(AppBuild.buildDetail(buildNumber: AppBuild.buildNumber) ?? label)
        }
    }

    /// The alert names the real cost in plain language, defaults to Cancel, and
    /// styles the other button as destructive. Only on an explicit confirm does
    /// this call `startTakingOverPort()`, which spawns
    /// `tcr server --headless --replace`
    /// — the replacement is performed by `tcr`'s own singleton.
    /// TcrBar signals nothing it did not spawn.
    ///
    /// Once the fleet holds a Codex account the alert names Codex sessions too,
    /// which lose their pins with the rest (``RestartAlertCopy``).
    private func confirmTakeover() {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Take over the port from the running proxy?"
        let holdsCodex = poller.state.loadedFleet?.holdsCodex == true
        alert.informativeText = RestartAlertCopy.takeoverInformative(holdsCodex: holdsCodex)
        let takeOver = alert.addButton(withTitle: "Take over port")
        takeOver.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        // Cancel is the default: Return and Escape both back out.
        alert.window.defaultButtonCell = nil
        alert.buttons.last?.keyEquivalent = "\r"
        takeOver.keyEquivalent = ""

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        server.startTakingOverPort()
    }
}

/// Carries the measured height of each list child out of the scroll view,
/// keyed by that child's list identity — ``FleetSectionRow/id`` for a row, the
/// `b:`/`h:` heading keys for a band or group heading. **Not `Account.id`**: a
/// multi-group account draws two rows, and two rows publishing one key means
/// one measurement lands and the other is silently discarded.
///
/// A dictionary rather than one summed scalar because rows are not uniform
/// height — `visibleRowsHeight(for:)` needs the first N individually, in
/// display order, not just their total.

/// The panel's four tabs (F2 + F3, plus Peers).
/// `CaseIterable` so `panelTabBar` draws them in one declared order rather
/// than a second list a reviewer has to keep in sync with this one.
///
/// `peers` draws the real tab now, two switches, a card per Mac and a count
/// line, so it is a tab the panel may open on like any other. The sentence
/// here used to say the opposite, on the grounds that the case rendered a
/// placeholder.
///
/// # Why there is a raw value
///
/// ``DefaultTabPreference`` stores the chosen tab as a STRING, because it
/// lives in `TcrBarCore` and cannot import this target (that type's own
/// doc-comment says why). Two sites then have to turn a string back into a
/// tab: the "Open on" picker's tags (`SettingsPanes.swift`) and
/// `MenuBarShell.initialTab(from:)`. Spelled as literals, those were two
/// copies of one decision, and they drifted exactly as copies do, the picker
/// offered three of the four names and the shell mapped anything it did not
/// recognise to `.accounts`, so `peers` could be neither selected nor opened
/// on. The raw value is the one place that pairing lives: the picker tags
/// `allCases` and the shell reads `PanelTab(rawValue:)`, and neither can name
/// a tab this enum does not have. The four strings must stay equal to
/// ``DefaultTabPreference/validTabs``, which `DefaultTabPreferenceTests` and
/// `PeersPanelWiringTests` both pin.
enum PanelTab: String, Equatable, CaseIterable {
    case accounts, sessions, tools, disk, peers

    var title: String {
        switch self {
        // Shortened from "Accounts": at four tabs each segment gets an equal
        // 84.25 pt of the 372 pt panel, and "Accounts" plus its own count
        // badge overflowed it.
        //
        // Shortening is only half the fit, and this comment used to claim the
        // other two "fit already". Measured at the real system font, an equal
        // quarter share is 22 pt short of "Sessions" beside a two-digit badge,
        // so that label WRAPS to two lines. The four segments together want
        // 303.8 pt of the 337 pt the strip has, so the fix is the strip
        // letting each segment take its own width rather than an equal share.
        case .accounts: return "Accts"
        case .sessions: return "Sessions"
        case .tools: return "Tools"
        case .disk: return "Disk"
        case .peers: return "Peers"
        }
    }

    var systemImage: String {
        switch self {
        case .accounts: return "gauge"
        case .sessions: return "person.2"
        case .tools: return "terminal"
        case .disk: return "internaldrive"
        case .peers: return "network"
        }
    }
}

/// The Peers tab's body: two switches, the Macs between them, and one count
/// line (`PanelV4/PeersTabV4.swift`, built from
/// the Peers tab mockup (kept outside the tree) scenes 45 to 51).
///
/// A wrapper, and thin on purpose. It owns the ``PeerController``, one per
/// panel, started when the tab appears and stopped when it goes away, so a
/// panel sitting on the Accounts tab runs no peer subprocess at all, and
/// nothing else. Everything the tab knows is in `PeersTabV4`, which takes a
/// controller and can therefore be drawn from a pinned snapshot by
/// `--render-states` without a proxy, a listener or a subprocess.
struct PeersView: View {
    /// Injected by the render harness; the panel makes its own.
    @StateObject private var controller: PeerController
    private let snapshotMode: Bool
    private let onOpenSettings: () -> Void
    /// The app's own update check, for the card an older `tcr` collapses this
    /// tab to.
    ///
    /// Passed down rather than reached for, and `nil` by default, which is the
    /// state the render harness and every preview are in: the card then draws
    /// its sentence and no button, instead of a button wired to nothing.
    /// `MenuBarShell` owns the `Updater`, `FleetView` is handed it, and this is
    /// the one hop that was missing between the two.
    private let onCheckForUpdates: (() -> Void)?
    /// Run when the Find switch goes ON. Passed down rather than reached for,
    /// the same hop `onCheckForUpdates` documents above it: the tab has no way
    /// to the shell that owns the notifier, and `{}` is what the render
    /// harness passes.
    private let onFindingTurnedOn: () -> Void
    /// Whether this is the selected tab. The v4 panel draws every tab and
    /// shows one (`PanelV4`), so appearing no longer means being looked at;
    /// the read starts and stops on this instead. `true` by default, which is
    /// every caller that draws the tab alone.
    private let isActive: Bool

    init(
        controller: PeerController? = nil,
        snapshotMode: Bool = false,
        isActive: Bool = true,
        onOpenSettings: @escaping () -> Void = {},
        onCheckForUpdates: (() -> Void)? = nil,
        onFindingTurnedOn: @escaping () -> Void = {}
    ) {
        _controller = StateObject(wrappedValue: controller ?? PeerController())
        self.snapshotMode = snapshotMode
        self.isActive = isActive
        self.onOpenSettings = onOpenSettings
        self.onCheckForUpdates = onCheckForUpdates
        self.onFindingTurnedOn = onFindingTurnedOn
    }

    var body: some View {
        PeersTabV4(
            controller: controller,
            snapshotMode: snapshotMode,
            isActive: isActive,
            onOpenSettings: onOpenSettings,
            onCheckForUpdates: onCheckForUpdates,
            onFindingTurnedOn: onFindingTurnedOn)
    }
}

/// A session row's req/min trend — `docs/design/panel-tabs-mockup.html`'s
/// `.spark` polyline. Draws `nil`/negative values as zero rather than
/// crashing the normalisation on an empty range; a flat all-zero series
/// still draws a flat line at the bottom, which is the honest shape for
/// "measured, and nothing happened."
struct Sparkline: Shape {
    let values: [UInt16]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard values.count > 1 else { return path }
        let maxValue = max(1, Double(values.max() ?? 1))
        let stepX = rect.width / CGFloat(values.count - 1)
        func point(_ index: Int) -> CGPoint {
            let x = CGFloat(index) * stepX
            let y = rect.height * (1 - CGFloat(Double(values[index]) / maxValue))
            return CGPoint(x: x, y: y)
        }
        path.move(to: point(0))
        for i in 1..<values.count { path.addLine(to: point(i)) }
        return path
    }
}

struct RowHeightsKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// The spend line's drawn height, and the height of one line of it — the pair
/// `PanelHeight.listBudget` turns into the header's overflow. Same
/// preference-key pattern the rows use, for the same reason: the wrap point
/// depends on the font, the panel width and the string, so it is measured, not
/// computed.
/// The v4 Accounts tab's whole content height — ONE number, not a dictionary.
///
/// `AccountsTabV4` is a single subtree that owns its sections, its group boxes,
/// its cards and every gap between them, so unlike the pre-v4 list there is
/// nothing to sum and no gap count to infer. `max` for the same reason the two
/// usage keys use it: sibling subtrees in the same reader contribute and the
/// tallest is the one the viewport has to hold.
/// The keep-awake switch as `--render-states` draws it: a track and a thumb, at
/// about the size of the mini `.switch` the live panel uses. On is the system
/// accent with the thumb right; off is a dim track with the thumb left.
/// Decorative, because it only ever appears in a rendered image.
struct SnapshotSwitch: View {
    let isOn: Bool
    private static let width: CGFloat = 26
    private static let height: CGFloat = 15
    private static let inset: CGFloat = 1.5

    var body: some View {
        Capsule()
            .fill(isOn ? Tok.accent : Tok.ink.opacity(0.22))
            .frame(width: Self.width, height: Self.height)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle()
                    .fill(Color.white)
                    .frame(width: Self.height - 2 * Self.inset, height: Self.height - 2 * Self.inset)
                    .padding(Self.inset)
            }
            .accessibilityHidden(true)
    }
}

/// A list's whole content height, read by the `onPreferenceChange` on its own
/// `ScrollView`: the Accounts, Sessions and Tools lists each publish one.
struct V4ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

extension View {
    /// The Sessions and Tools lists' viewport: ideally its clamped content
    /// height, and free to run down to the footer when the panel is taller.
    ///
    /// Every tab is measured at its ideal height and then drawn at the
    /// tallest one's (`TallestTabLayout`), so the IDEAL is what sets the
    /// panel's height and it is unchanged:
    /// ``PanelHeight/viewportHeight(contentHeight:budget:)``. What changed is
    /// placement. A fixed height left a list with rows still to scroll to
    /// stopping at the budget on a panel the Accounts tab had made taller, with
    /// the spacer above the footer drawing an empty band under it (1.2.17).
    /// Now the list accepts up to ``PanelHeight/viewportMaxHeight(contentHeight:budget:)``,
    /// and the priority hands it that room ahead of the spacer, so the list
    /// ends `V4.actsMarginTop` above the footer, the gap the Accounts list
    /// leaves above its action row, or at its own last row when that comes
    /// first (``PanelHeight/filledList(offered:viewport:ceiling:gap:)``).
    ///
    /// The measurement cannot feed back: the reader sits on the content inside
    /// the scroll view, which is laid out at its own height whatever height the
    /// viewport is given.
    func tabListFrame(contentHeight: CGFloat, budget: CGFloat) -> some View {
        TabListLayout(
            viewport: PanelHeight.viewportHeight(contentHeight: contentHeight, budget: budget),
            ceiling: PanelHeight.viewportMaxHeight(contentHeight: contentHeight, budget: budget),
            gap: V4.actsMarginTop
        ) {
            self
        }
        .layoutPriority(1)
    }
}

/// Sizes and places one list by ``PanelHeight/filledList(offered:viewport:ceiling:gap:)``:
/// the list at its viewport when measured, stretched toward its content when
/// offered more, and the gap under a stretched list kept as part of its own
/// height so the spacer below cannot take it.
struct TabListLayout: Layout {
    let viewport: CGFloat
    let ceiling: CGFloat
    let gap: CGFloat

    private func filled(_ proposal: ProposedViewSize) -> PanelHeight.FilledList {
        PanelHeight.filledList(
            offered: proposal.height, viewport: viewport, ceiling: ceiling, gap: gap)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width =
            proposal.width
            ?? subviews.first?.sizeThatFits(ProposedViewSize(width: nil, height: viewport)).width
            ?? 0
        return CGSize(width: width, height: filled(proposal).occupied)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        let list = filled(ProposedViewSize(width: bounds.width, height: bounds.height)).list
        for subview in subviews {
            subview.place(
                at: bounds.origin, anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: list))
        }
    }
}

struct UsageLineHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct UsageLineBaselineKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

extension View {
    /// The panel's one card box — v4-spec's `.card`: radius 8, padding 10 12,
    /// the raised surface fill and a 1px `line` border.
    ///
    /// One definition for all three tabs. The Accounts tab had it inline on
    /// ``AccountRow``; Sessions and Tools drew their content flat against the
    /// panel, which is the gap Gil read off round 7's renders ("why sessions
    /// and tools missing containers?"). Writing a second, near-identical box
    /// for them would have been two places to change a radius.
    ///
    /// The radius stays a literal 8 after `feat/tokens-parity` landed (#240),
    /// and that is deliberate: its `Tok.cardRadius` is an alias for
    /// `radiusMedium`, 16, while the mockup's card measures at 8. Swapping
    /// the name in would double the curve. The gap between cards DID move to
    /// `Tok.cardGap` (14),
    /// which agrees with the sheet. Revisit when `feat/tokens-v4` restyles the
    /// radius family.
    func panelCard() -> some View {
        self
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 8).fill(Tok.raised)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Tok.hairlineStrong, lineWidth: Tok.hairlineWidth)
            )
    }
}

/// One account.
///
/// The enable/disable control is a `tcr` subprocess and nothing else: this app
/// never touches `~/.config/tcr.json`, which holds credentials. The row
/// does not optimistically flip its own `disabled` — on success it asks for a
/// fresh poll and renders whatever `tcr status` then reports, so a call that
/// resolved to some other account shows up as the wrong row changing rather than
/// as a lie. That is a backstop, not the expectation: resolution is an exact
/// name match falling back to an exact email match, case-sensitive both times
/// (`src/base/identity.rs`, `match_accounts`), and two accounts sharing an email
/// across orgs come back ambiguous rather than resolved. A non-zero exit is
/// rendered in place.
///
/// This row no longer lets a toggle succeed silently. `tcr` rewrites the config
/// and exits 0; a proxy that read `disabled` once at boot keeps reporting the old
/// value, and `tcr status` prefers the live server — so the refresh used to come
/// back unchanged and the row showed nothing at all. Every toggle now ends in a
/// stated outcome from ``ToggleVerdict``, drawn by `verdictLine` and spoken by
/// `rowAccessibilityLabel`.
///
/// No confirmation dialog: disabling is reversible and costs nothing.
struct AccountRow: View {
    let account: Account
    let countersAreStructural: Bool
    @ObservedObject var accounts: AccountController
    @ObservedObject var resets: CodexResetController
    /// The identity-bound control account. See ``ControlAccountController``.
    @ObservedObject var control: ControlAccountController
    /// Called after a successful toggle so the row re-reads reality. It returns
    /// the state of the read it just performed, which is what the verdict is
    /// computed against — reading the poller's published `state` afterwards could
    /// pick up a different, later poll.
    let onChanged: () async -> PollState
    /// Signs THIS account in again, in the app (``FleetView/reloginAccount(_:)``).
    /// Drawn on every row's context menu, and additionally as the standalone
    /// ``AccountRow/reloginButton`` on a `.needsRelogin` row.
    let onRelogin: () -> Void
    /// Takes the login the codex folder this row was imported from holds now
    /// (``FleetView/reimportAccount(_:)``). Offered only on a Codex row that names
    /// such a folder.
    let onReimport: () -> Void
    /// Hands `tcr mint --account <this row's name>` to a Terminal window. See
    /// ``FleetView/mintAccountToken(_:)``.
    let onMint: () -> Void
    /// Hands `tcr mint --group <name>` to a Terminal window for every account
    /// carrying that label — the group-level twin of ``onMint``, taking the
    /// group name since this row's own account is not necessarily the one
    /// whose tokens end up minted. See ``FleetView/mintGroupTokens(_:)``.
    let onMintGroup: (String) -> Void
    /// Mutating THIS row's own group membership from its context menu — the
    /// affordance the bridge specifically asked for: before this round,
    /// membership could only be changed from a section-header menu, and the
    /// instinct is to act on the account itself. See ``groupMenuItems``.
    @ObservedObject var groupController: GroupController
    /// Deleting this row's account. See ``RemoveAccountController``.
    @ObservedObject var removeController: RemoveAccountController
    /// Where a group add's warning about a Codex row is kept, under the row's
    /// line, for this app run. See ``CodexNoteStore``.
    let codexNotes: CodexNoteStore
    /// The whole fleet, so ``addToGroupMenu`` can offer every group this
    /// account is not already in, not just the ones visible in whatever
    /// section this row happens to be drawn under.
    let allAccounts: [Account]
    /// The name of the group section this row is currently drawn under, or
    /// `nil` for the ungrouped pile. Used only to suppress that ONE tag in
    /// ``designationsLine`` — see its doc-comment — never to filter or reorder
    /// ``Account/groupTags`` itself, which still lists every group this
    /// account belongs to.
    var enclosingGroupName: String?
    /// True when this row sits inside a wholly-parked NAMED group section
    /// (``FleetSection/isWhollyParked``) — every row there is parked for the
    /// same reason the group heading now names as a legend, so
    /// ``rotationPill`` drops the per-row "parked" pill it would otherwise
    /// draw. Defaults to `false`, unchanged for every other call site.
    var suppressParkedPill: Bool = false
    /// Mirrors ``FleetView/snapshotMode``. `ImageRenderer` cannot draw a
    /// `Menu` — it rasterises the yellow "unsupported control" placeholder
    /// the README hero used to ship — so a snapshot draws
    /// ``accountActionsMenuLabel`` on its own, with no `Menu` wrapping it.
    /// Defaults to `false` so every other call site (the live panel) is
    /// unchanged.
    var snapshotMode: Bool = false
    /// Render ONLY this row's menu items, with no row around them — what the v4
    /// account card attaches as its context menu (``AccountsTabV4``).
    ///
    /// A flag rather than a second view: every item in ``contextMenuItems`` is
    /// wired to this row's own controllers and its own `perform…` methods, and
    /// lifting them into a standalone menu view would make the gear menu and the
    /// card menu two definitions of what an account can do. The row is
    /// constructed exactly as the legacy panel constructs it; only its `body`
    /// differs.
    var menuOnly: Bool = false
    /// Render ONLY this row's visible controls, with no row around them — what
    /// the v4 account card draws in its trailing slot (``AccountsTabV4``).
    ///
    /// The sibling of ``menuOnly`` and for the same reason: `contextMenuItems`,
    /// ``accountActionsMenu`` and ``reloginButton`` are all wired to THIS row's
    /// controllers and its own `perform…` methods, so lifting either set into a
    /// standalone view would make the gear menu and the card's controls two
    /// definitions of what an account can do. The row is constructed exactly as
    /// the legacy panel constructs it; only its `body` differs.
    ///
    /// Takes precedence over ``menuOnly`` when both are set, which no call site
    /// does — the card passes one or the other.
    var actionsOnly: Bool = false
    /// Whether this account's card is kept open in the Accounts tab, or `nil`
    /// where the menu offers no "Keep Card Open" at all: the legacy panel,
    /// which has no hover card to keep, and an account that already draws
    /// its tall card (a lease line or an exit row).
    var cardKeptOpen: Bool? = nil
    /// Opens or closes this account's kept-open card (``FleetView``'s set,
    /// keyed by ``Account/id``).
    var onToggleKeptOpen: () -> Void = {}
    /// The last "Copy Access Token" that did not land — `tcr`'s own words,
    /// drawn under the row like the other failure lines. Row-local rather
    /// than a controller: nothing else needs to know, and a copy that did
    /// land leaves no state at all (the pasteboard is the only evidence).
    @State private var tokenCopyFailure: TokenCommand.Failure?

    /// Honour the system Reduce Motion setting, the way ``QuotaBar`` does.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The single tint for this row's quota evidence. The bar and the
    /// percentage run both read it, so the two can never disagree about
    /// whether a quota is known — or, now, about whether it is still LIVE.
    ///
    /// `Tok.unmeasured`, not `Tok.unknown`: `FleetTally.Kind` documents these as
    /// deliberately separate — "a quota state this build cannot name" is not the
    /// same fact as "no quota state at all", and colouring them alike re-merges
    /// exactly what the optional model exists to keep apart.
    ///
    /// `.needsRelogin` is checked FIRST, ahead of `hasQuotaEvidence`, for a
    /// reason that is not cosmetic. A broken account that died AFTER being
    /// probed keeps its last-learned `quota` and `quotaState` — often `.ok` —
    /// so `Tok.color(for: .ok)` would draw the SAME green a genuinely healthy
    /// row draws. Green in this palette means "you can work right now"; this
    /// account's apparent headroom is unreachable until re-login
    /// (`src/manager/select/mod.rs` sends it nothing), so drawing it green
    /// overclaims exactly the way an unfilled bar overclaims for a nil
    /// reading — the same reason `QuotaBar`'s own doc-comment makes a nil
    /// draw DASHED rather than empty. Stale-versus-live is that distinction
    /// one step over, and this row already committed to the principle.
    ///
    /// Neither existing hue fits the stale case. `Tok.unmeasured` is spoken
    /// for by "never probed" — reusing it re-merges the two causes this
    /// branch spent three rounds separating. Dashed/`Tok.unknown` would claim
    /// no reading exists, which misattributes the cause exactly like the grey
    /// `unmeasured` pill did before this branch started. Red (`Tok.spent`,
    /// already worn by the pill and the status word on this row) would claim
    /// the quota is EXHAUSTED, a different and equally false fact — the
    /// number is real and is not zero. `Tok.disabled` is the closest existing
    /// token in MEANING ("this row is not in play") even though its literal
    /// cause (an operator's own choice) is not this row's cause; it is reused
    /// rather than adding a colour, since this repo's palette is generated
    /// and gated on WCAG contrast, and a new token is a heavier change than
    /// muting a stale reading needs.
    private var quotaTint: Color {
        if hasStaleQuotaReading { return Tok.disabled }
        return account.hasQuotaEvidence ? Tok.color(for: account.quotaState) : Tok.unmeasured
    }

    /// The 5-hour bar's OWN tint — Gil's explicit call: a 7d-red account with an
    /// empty 5h window must not paint its 5h bar red.
    ///
    /// Routes through `Account.quotaBarTintSource(for:)`
    /// (`TcrBarCore/FleetStatus.swift`) rather than reading
    /// `effectiveQuotaState(for:)` directly — that was the bug this comment
    /// used to describe incorrectly: `effectiveQuotaState` alone cannot tell
    /// "this window has no reading" from "old server, borrow the composite
    /// state", so a naive call fell through to the COMPOSITE (7d-driven)
    /// state and painted an empty 5h bar red whenever the 7d window was
    /// spent — the exact overclaim two-window tinting exists to prevent, and
    /// an ordinary state, not an exotic one (`src/records/quota/mod.rs` populates the two
    /// windows independently from separate response headers, so one sitting
    /// at `None` while its sibling accumulates happens routinely). Proven
    /// with the `01d-unmeasured-window-proof` golden scene before the fix
    /// landed: the 5h outline rendered red. `quotaBarTintSource` makes the
    /// no-reading-vs-old-server distinction correctly (gates on the
    /// FRACTION, not the state word — see its own doc-comment) and is pinned
    /// by `QuotaWindowStateTests`.
    ///
    /// `hasStaleQuotaReading` demotes BOTH bars together, same as `quotaTint`.
    private var fiveHourTint: Color {
        if hasStaleQuotaReading { return Tok.disabled }
        switch account.quotaBarTintSource(for: .fiveHour) {
        case .unmeasured: return Tok.unmeasured
        // `quotaBarTintSource(for:)` never returns this — it belongs to the
        // Fable window, which this legacy row draws as a label, not a bar.
        case .measuredWithoutState: return Tok.mute
        case .state(let state): return Tok.color(for: state)
        }
    }

    /// The 7-day bar's own tint — the 5h counterpart to ``fiveHourTint``, same
    /// `quotaBarTintSource` routing and same stale-demotion rule.
    private var sevenDayTint: Color {
        if hasStaleQuotaReading { return Tok.disabled }
        switch account.quotaBarTintSource(for: .sevenDay) {
        case .unmeasured: return Tok.unmeasured
        case .measuredWithoutState: return Tok.mute
        case .state(let state): return Tok.color(for: state)
        }
    }

    /// What colour the reset caption wears.
    ///
    /// `Tok.inkFaint` while the window is fine — the percentage beside it is the
    /// fact, and the countdown must not compete with it. On a `near` or `spent`
    /// window it takes that window's colour, because there the countdown IS the
    /// fact: it answers when capacity comes back, and it should be findable down
    /// a column of thirteen rows.
    ///
    /// Demoted with the bar and the percentage on a stale reading.
    private func captionTint(for window: Account.QuotaWindow) -> Color {
        if hasStaleQuotaReading { return Tok.disabled }
        guard case .state(let state) = account.quotaBarTintSource(for: window) else {
            return Tok.inkFaint
        }
        switch state {
        case .near, .spent: return Tok.color(for: state)
        case .ok, .unknown: return Tok.inkFaint
        }
    }

    /// True for exactly the shape this whole round exists to demote: a
    /// broken account that has a REAL last-learned quota reading, not an
    /// absent one. Gated on `hasQuotaEvidence` as well as `health`, not
    /// `health` alone — a broken account that was NEVER probed (the `04b`
    /// scene) has nothing filled to overclaim with: its bar is already the
    /// dashed "no reading" outline, unambiguous regardless of colour, and
    /// its percentage already reads "n/a". Recolouring either would be a
    /// change with nothing behind it, and `04b` stays byte-identical because
    /// this stays false for it. Shared by `quotaTint`, the bar's `.help`, and
    /// the two percentage runs, so all four demote together or not at all.
    private var hasStaleQuotaReading: Bool {
        account.health == .needsRelogin && account.hasQuotaEvidence
    }

    /// The 5h line's spend figures, demoted with everything else on the row
    /// when the reading is historical.
    ///
    /// `Color`, not `AnyShapeStyle`. This reached for SwiftUI's `.tertiary`,
    /// which has no `Color` spelling and forced the erasure — and which drew
    /// this figure at 1.86:1 on the light panel, measured off a
    /// `--render-states` bitmap. A hierarchical style resolves against the
    /// SYSTEM window background, never against `Tok.raised`, so none of the
    /// palette's measured ratios ever applied to it. `Tok.inkFaint` is this
    /// panel's own tertiary ink and `scripts/tcrbar-palette.py` gates it at
    /// 4.5:1 against both surfaces.
    private var usageFigureStyle: Color {
        hasStaleQuotaReading ? Tok.disabled : Tok.inkFaint
    }

    /// The Fable weekly figure's tint, from that window's OWN state.
    ///
    /// It carries the colour because it has no bar to carry it — the 7d line's
    /// own percentage can stay neutral beside a tinted bar, and this one cannot.
    /// `near` and `spent` take the window's hue for the same reason
    /// `captionTint(for:)` does: there the figure IS the news, and it should be
    /// findable down a column of thirteen rows. `ok` stays neutral rather than
    /// green, because that is twelve of those thirteen rows and colouring the
    /// unremarkable case spends the panel's colour budget on it.
    ///
    /// An ABSENT `sevenDayOiState` is neutral too, and deliberately does not
    /// fall back to the composite `quotaState` the way `effectiveQuotaState`
    /// does for the other two windows: the composite is the most-spent of all
    /// three, so borrowing it paints the Fable figure red because the 5-hour
    /// window is spent. That is not a hypothetical — `sevenDayOi` has been on
    /// the wire far longer than `sevenDayOiState`, so a live proxy sends the
    /// fraction with no state beside it routinely. The percentage is still a
    /// measurement and still prints; only the state colour is withheld.
    ///
    /// Demoted with the rest of the row on a stale reading, like every other
    /// figure on it.
    ///
    /// `Color` for the same reason as ``usageFigureStyle``: every branch is a
    /// token now, so nothing needs erasing.
    private var fableFigureStyle: Color {
        if hasStaleQuotaReading { return Tok.disabled }
        guard let state = account.sevenDayOiState else { return Tok.inkFaint }
        switch state {
        case .near, .spent: return Tok.color(for: state)
        case .ok, .unknown: return Tok.inkFaint
        }
    }

    /// Whether this account is in the rotation, said in BOTH directions.
    ///
    /// This row used to render a pill only when `disabled` was true, so "in
    /// rotation" was signalled by the absence of anything — and the only nearby
    /// text was a button reading "Disable", which names what a click would DO.
    /// That is not a null state, it is a legible one: the button's verb was read
    /// as a status, and the reader concluded from it that the proxy was routing
    /// traffic to a disabled account. It was not; `disabled` was false. A row
    /// that can be misread as its own opposite is a defect regardless of which
    /// fact happens to be true.
    ///
    /// "rotating" rather than "enabled" on purpose. The button's label is the
    /// verb (`tcr enable` / `tcr disable`, and it should stay a verb), so an
    /// "ENABLED" pill next to a "Disable" button puts two words with the same
    /// stem beside each other and asks the reader to notice which is a state.
    /// Rotation is the vocabulary nothing else in the row uses, and it names the
    /// consequence the operator actually cares about: whether requests land here.
    ///
    /// The in-rotation case is drawn in `Tok.inkFaint` rather than a status hue:
    /// it is the normal state of twelve of thirteen rows, and colouring the
    /// unremarkable case would spend the panel's colour budget on it. Colour
    /// stays with quota, which is the thing worth scanning for.
    ///
    /// This pill answers ONE question — can this account be picked for
    /// traffic — and there are at least THREE independent ways for the
    /// answer to be no, and this build can now see all three:
    /// `disabled` (an operator's own choice), `account.health ==
    /// .needsRelogin` (`src/manager/select/mod.rs` hard-excludes an
    /// `AccountStatus::Error` account from selection exactly like a disabled
    /// one, even though `disabled` itself reads false), and the third —
    /// `select.rs:809-822` also excludes an account whose `quota.status ==
    /// Some("rejected")`, Anthropic's own verdict — while the snapshot
    /// `status` this app decodes stays `"active"` (`Manager::snapshot` in
    /// `src/manager/snapshot.rs` only ever rewrites `Throttled`).
    ///
    /// That third gate is read from the wire's `gate` field
    /// (``Account/isRejected``), which the server has emitted since the status
    /// wire crate landed. An earlier version of this comment said `tcr status
    /// --json` emitted no gate field at all and deferred the fix; the field was
    /// already there. It is decoded as an OPTIONAL, so an older server (absent
    /// field) degrades to the previous behaviour rather than to a false claim
    /// in either direction.
    ///
    /// A row broken by the SECOND gate draws NEITHER "rotating" nor "parked":
    /// "parked" claims an operator decision that never happened, and
    /// "rotating" claims traffic can land here, which `select.rs` refuses.
    /// Silence is the case this pill was rewritten to avoid, but the reason
    /// silence used to be dangerous was that nothing nearby said the row
    /// could not serve — here the red NEEDS RE-LOGIN pill already says
    /// exactly that, unambiguously, so a second pill would only have two ways
    /// left to be wrong.
    /// Row-level marker for the identity-bound control account, drawn beside
    /// the name so it survives without opening the gear menu — the gear's own
    /// checkmark state is one click away, and `ImageRenderer` cannot rasterise
    /// a `Menu` at all (see the harness note on `--render-states`), so this is
    /// also the only place this fact is ever visually verifiable outside a live
    /// run.
    ///
    /// `Tok.accent` — the system control-accent colour, not one of the
    /// quota/rotation status hues (`ok`/`near`/`spent`/`unmeasured`/`disabled`/
    /// `unknown`) and not `Tok.awake` (already spoken for by keep-awake mode,
    /// a genuinely different fact). "Control account" is a designation, not a
    /// measured state, and `accent` is the one token in this palette already
    /// reserved for exactly that distinction elsewhere in the app.
    ///
    /// Silent — not merely dim — when `control.unavailable` or nothing is set:
    /// a phantom checkmark on an older `tcr` build (which cannot even confirm
    /// the concept exists) would be worse than the feature simply not
    /// appearing yet.
    /// The account's plan, beside the name — `MAX 20X`, `TEAM 5X`,
    /// `TEAM STANDARD`.
    ///
    /// It sits next to the NAME rather than out with the rotation pills because
    /// it is a fact about which account this is, not about how it is behaving
    /// right now. On this fleet the same email appears twice, and before this
    /// tag existed the two rows were visually identical — the panel simply had
    /// no way to say which was the personal Max org and which the company Team.
    ///
    /// Silent when the server reports no plan (never profiled, or a build that
    /// predates the field). A guessed label here would defeat the one thing the
    /// tag is for. `Tok.inkFaint` — the neutral hue, not one of the quota or
    /// rotation status colours: a plan is a designation, not a measured state,
    /// and tinting it like one would make an ordinary account look alarming.
    ///
    /// Dim TEXT rather than a ``StatusPill``, and that is a width decision, not
    /// a taste one. As a pill this read `TEAM STANDARD` — uppercased, tracked,
    /// padded and bordered — and the row is `Tok.panelWidth` (380pt) wide: the
    /// pill's chrome pushed the name past its budget and rendered it as `h…m`.
    /// A tag whose whole job is telling two same-named rows apart must not be
    /// the thing that erases the name. Plain text at the same font, with no
    /// chrome and no uppercasing, is narrow enough for the worst row (unmeasured
    /// + rotating + the longest label) and still reads as secondary.
    /// The row's DESIGNATIONS — what this account IS — on their own line under
    /// the name: its plan, and the groups it belongs to.
    ///
    /// This line exists because the row overflowed the panel. Every pill is
    /// `fixedSize()`, so a single `HStack` carrying `CONTROL` + `GROUP ONLY` +
    /// a quota pill + two group tags + the plan has a MINIMUM width past
    /// `Tok.panelWidth` (380pt) before the name gets a single point — and the
    /// enclosing `.frame(width:)` centres content it cannot fit rather than
    /// containing it, so both card edges were clipped and the header truncated.
    /// No amount of layout priority on the name fixes that: the name can shrink
    /// to nothing and the pills alone still overflow.
    ///
    /// The split is by MEANING, not just to save width, which is why it reads
    /// as a design rather than a workaround: the first line is identity and
    /// LIVE STATE (who this is, whether traffic lands here right now), and this
    /// one is standing facts that change on a plan upgrade or an operator's
    /// group edit. The group tags moved here with the plan because two long
    /// group names are the single biggest contributor to the width — the live
    /// fleet's `HENRY-TEAM-PARKED` alone is wider than three status pills.
    ///
    /// Drawn only when there is something to say; an account with no plan, no
    /// groups and a bare-email name reserves no space at all.
    ///
    /// The org half of the name leads this line — before the plan — because it
    /// is part of the row's IDENTITY rather than a fact about it. It is here at
    /// all only because line one has no room for it; putting it first keeps the
    /// two halves as close to each other as two lines allow.
    ///
    /// ``Account/groupTags`` with the ONE tag naming the section this row is
    /// already drawn under removed. An account in two groups renders once per
    /// group, so inside the `henry-team-parked` heading a `HENRY-TEAM-PARKED`
    /// pill restated the heading directly above it on every card in that
    /// section — no reader needed the reminder, and it was the single biggest
    /// remaining contributor to this line's width. The other groups an account
    /// belongs to still show: this drops exactly the one tag whose fact is
    /// already on screen, never the others.
    private var visibleGroupTags: [GroupTag] {
        guard let enclosingGroupName else { return account.groupTags }
        return account.groupTags.filter { $0.name != enclosingGroupName }
    }

    @ViewBuilder
    private var designationsLine: some View {
        if account.ref.displayHalves.orgTag != nil || account.plan != nil
            || account.windowUsageLabel != nil || !visibleGroupTags.isEmpty
        {
            HStack(spacing: Tok.tightSpacing) {
                orgIndicator
                planIndicator
                // At most two tags, the rest collapsed into a `+N` chip whose
                // tooltip names them all. The cap stays even with a line to
                // itself: an account can be in many groups, and this line has a
                // budget too — it is just a far larger one.
                ForEach(Array(visibleGroupTags.prefix(2))) { tag in
                    GroupChip(tag: tag)
                }
                if visibleGroupTags.count > 2 {
                    StatusPill("+\(visibleGroupTags.count - 2)", tint: Tok.inkFaint)
                        .help(visibleGroupTags.map(\.name).joined(separator: ", "))
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// The `/<org-slug>` half of the name, verbatim and never truncated —
    /// `fixedSize()`, like every other tag on this line.
    ///
    /// Rendered dim, at the tag font, because it is a continuation of the name
    /// above rather than a separate label: it reads as part of an identity that
    /// wrapped, which is what it is. The text is EXACTLY what the operator would
    /// type, separator included, so a name can be reassembled by reading the two
    /// lines left to right.
    ///
    /// Absent on a bare-email name, which is every row on a fleet where nobody
    /// holds two orgs — those rows look exactly as they always have.
    @ViewBuilder
    private var orgIndicator: some View {
        if let orgTag = account.ref.displayHalves.orgTag {
            Text(orgTag)
                .font(Tok.pillFont).lineSpacing(Tok.detailLineSpacing)
                .foregroundStyle(Tok.inkFaint)
                .fixedSize()
                .textSelection(.enabled)
                .help(LegacyRowCopy.orgTagHelp(account))
        }
    }

    @ViewBuilder
    private var planIndicator: some View {
        if let plan = account.plan, !plan.isEmpty {
            Text(planLineText(plan: plan))
                .font(Tok.pillFont).lineSpacing(Tok.detailLineSpacing)
                .foregroundStyle(Tok.inkFaint)
                .fixedSize()
                .help(LegacyRowCopy.planHelp(account))
        } else if let usageLabel = account.windowUsageLabel {
            // No plan on the wire, but there is still a spend figure to show
            // — draw it alone rather than losing it, the same "an absent
            // measurement never renders as a fabricated value" rule this
            // slot already followed when it lived on the quota row.
            Text(usageLabel)
                .font(Tok.pillFont).lineSpacing(Tok.detailLineSpacing)
                .foregroundStyle(usageFigureStyle)
                .fixedSize()
        }
    }

    /// "Max 20x · $540 · 1.5M output tokens this week" —
    /// `docs/design/panel-tabs-mockup.html`'s plan line, F8: spend and
    /// output tokens moved off the quota grid and onto this line, which
    /// already carried the plan name. `account.windowUsageLabel` is
    /// `"$4.20 · 48k out"` (see its own doc-comment for the day-fallback and
    /// partial-pricing markers it already carries); `nil` when the proxy
    /// never measured this account, and the plan then draws alone rather
    /// than growing a placeholder.
    private func planLineText(plan: String) -> String {
        guard let usageLabel = account.windowUsageLabel else { return plan }
        return "\(plan) · \(usageLabel)"
    }

    @ViewBuilder
    private var controlIndicator: some View {
        if control.isControl(account.name) {
            StatusPill("control", tint: Tok.accent)
                .help("This account is held out of rotation as the control account.")
                // Fades in and out rather than snapping. Safe against the
                // height hazard: this line's quota-state pill (`rotationPill`'s
                // neighbour below) is unconditional and the same height as
                // every `StatusPill`, so this line's height never changes
                // whether this pill is drawn or not.
                .transition(.opacity)
        }
    }

    /// Every branch below that draws a `StatusPill` carries `.transition(.opacity)`:
    /// this line's height is pinned regardless, by the quota-state pill further
    /// along the same `HStack` (`information`, `FleetView.swift`), which is
    /// never `EmptyView` — so fading this one in and out changes no measured
    /// height even on the two branches that go empty.
    @ViewBuilder
    private var rotationPill: some View {
        if suppressParkedPill && (account.disabled || account.isParkedByGroup) {
            EmptyView()
        } else if account.disabled {
            StatusPill("parked", tint: Tok.disabled)
                .help("Out of the rotation — `tcr` sends this account no traffic.")
                .transition(.opacity)
        } else if account.isParkedByGroup {
            // The SAME word as the row's own `disabled` above, deliberately:
            // the consequence is identical (no traffic lands here), and giving
            // one fact two names is how a reader learns to distrust both. What
            // differs is the cause, so the help names the group to unpark —
            // otherwise an operator sees a parked row with an enabled account
            // and has nowhere to go.
            //
            // Ordered after `disabled` for the same reason the server orders
            // its gate that way: a row benched by hand says so, and is never
            // reported as parked-by-group.
            StatusPill("parked", tint: Tok.disabled)
                .help(
                    "Out of the rotation — every member of "
                        + "\(account.parkedGroupNames.joined(separator: ", ")) is held back. "
                        + "`tcr group unpark "
                        + "\(account.parkedGroupNames.first ?? "")` puts them back, live."
                )
                .transition(.opacity)
        } else if account.health == .needsRelogin {
            EmptyView()
        } else if account.isRejected || account.isRefusedHold || account.isForbiddenHold {
            // Anthropic's own verdict, or ChatGPT's refusal of a Codex account,
            // and the third exclusion named above.
            // Drawn INSTEAD of "rotating": the router will never select this
            // account, so claiming it is in rotation is the exact
            // "misread as its own opposite" defect the other two gates were
            // fixed for. Nothing else on the row says it — `disabled` is false,
            // `status` reads "active", and the quota bars can look healthy.
            EmptyView()
        } else if account.servesGroupTrafficOnly {
            // Predicate lives on the model (`Account.servesGroupTrafficOnly`) so
            // it is testable without SwiftUI and matches the server's ANY rule.
            //
            // This branch exists because its absence was itself the bug: a
            // reserved account rendered `GIL` + `ROTATING` side by side, which
            // reads as "tagged AND in the pool" — the exact state an operator
            // reserves a group to prevent, shown as if nothing had happened.
            StatusPill("group only", tint: Tok.inkFaint)
                .help(
                    "Reserved — serves only requests that ask for one of its "
                        + "groups by name. Pool traffic never lands here, and this "
                        + "group's own traffic never leaves it: a `--group` request "
                        + "with no member free waits, or fails, rather than using "
                        + "another account."
                )
                .transition(.opacity)
        } else {
            StatusPill("rotating", tint: Tok.inkFaint)
                .help(LegacyRowCopy.rotatingHelp(account))
                .transition(.opacity)
        }
    }

    /// One utterance for the whole row.
    ///
    /// Without this, VoiceOver walks roughly eight separate elements per account
    /// — name, pills, bar, two percentage runs, status, countdown — which is
    /// about a hundred stops to traverse thirteen accounts. The toggle stays
    /// OUTSIDE the combined element so it remains separately focusable and
    /// actionable.
    private var rowAccessibilityLabel: String {
        var parts = [account.name]
        // Spoken right after the name, for the same reason the tag is drawn
        // there: on a fleet holding one email twice, the plan is what tells a
        // listener WHICH of two identically-named rows they are on. Without it
        // a VoiceOver user hears the same name announced twice with no way to
        // tell the personal Max org from the company Team one.
        if let plan = account.plan, !plan.isEmpty {
            parts.append(plan)
        }
        // Spoken beside the name for the same reason `controlIndicator` is
        // drawn beside it: this is an identity fact, not a rotation/quota one,
        // and a VoiceOver user reaching the row should not have to open the
        // gear menu to learn it.
        if control.isControl(account.name) {
            parts.append("control account")
        }
        // Spoken in both directions, for the same reason the pill is drawn in
        // both: silence is not a state, and a VoiceOver user has even less to
        // infer it from than a sighted one. A broken row says neither
        // "rotating" nor "parked" — same reason `rotationPill` draws neither:
        // `disabled` reads false, so "parked" would claim an operator
        // decision that never happened, and "rotating" would claim traffic
        // can land here, which `src/manager/select/mod.rs` refuses exactly
        // like a disabled account. The detail below already names the real
        // cause, so this element is not left silent either.
        if account.disabled {
            parts.append("parked, out of rotation")
        } else if account.isParkedByGroup {
            // Names the group, because a listener has no help tooltip to reach
            // for — the pill's own text is the same word either way.
            parts.append(
                "parked with group \(account.parkedGroupNames.joined(separator: ", ")), "
                    + "out of rotation")
        } else if account.health == .needsRelogin {
            parts.append("not in rotation")
        } else if account.isRejected || account.isRefusedHold || account.isForbiddenHold {
            parts.append(LegacyRowCopy.rejectedSpoken(account, now: Date()))
        } else {
            parts.append("rotating")
        }
        // Mirrors the pill's three cases. A VoiceOver user hearing "never
        // probed" about an account whose probe errored is told the same wrong
        // cause a sighted user was, with less to correct it from.
        // Broken beats the probe-based cases: a rejected refresh token is a
        // known cause with a known remedy, and speaking "never probed" over it
        // is the same wrong cause a sighted user was told, with less to correct
        // it from.
        if account.health == .needsRelogin {
            // The spoken half of the same fix as `quotaTint`: dropping the
            // number here (as an earlier round of this did) under-informs a
            // VoiceOver user exactly where a sighted one still sees a muted
            // bar and grey digits — deleting real information rather than
            // demoting it. `hasQuotaEvidence` is false on the never-probed
            // shape (the `04b` scene), where there truly is no number to
            // qualify, so only the probed-then-broken shape (`04c`) gets the
            // longer phrase.
            if account.hasQuotaEvidence {
                parts.append(
                    "refresh token rejected, re-login to restore traffic. Last "
                        + "reading before rejection: \(account.quotaState.token), "
                        + "\(QuotaFormat.percent(account.quota)) used — unreachable "
                        + "until re-login"
                )
            } else {
                parts.append("refresh token rejected, re-login to restore traffic")
            }
        } else if account.hasQuotaEvidence {
            parts.append("\(account.quotaState.token), \(QuotaFormat.percent(account.quota)) used")
        } else if account.probeStatus.isFailure {
            parts.append("quota probe \(account.probeStatus.token), quota unknown")
        } else {
            parts.append("never probed, quota unknown")
        }
        if let hold = account.soonestHold { parts.append(hold.countdownLabel) }
        // The spoken half of the 5h line's right-hand figures. Silent when the
        // account was not measured, exactly as the printed slot is — speaking
        // "zero dollars" over an absent measurement is the one thing this
        // whole feature must not do.
        if let usageLabel = account.windowUsageSpokenLabel { parts.append(usageLabel) }
        // The spoken half of the 7d line's Fable slot. Silent when the server
        // did not measure that window, exactly as the printed slot is — and
        // spoken when it did, because a gate that decides whether Fable
        // requests can land here is not a sighted-user-only fact.
        if let fable = account.fableWeeklySpokenLabel(now: Date()) { parts.append(fable) }
        // A bundled tcr too old for a config holding a Codex account refuses with
        // words that name a version; each failure says which tcr and the fix.
        if let failure = accounts.failure(for: account.ref) {
            parts.append("last action failed: \(PredatesCodexRefusal.displayed(failure.summary))")
        }
        if let failure = removeController.failure(for: account.ref) {
            parts.append("last action failed: \(PredatesCodexRefusal.displayed(failure.summary))")
        }
        if let refused = groupController.failure(forAccount: account.ref) {
            parts.append(
                "group '\(refused.group)' failed: \(PredatesCodexRefusal.displayed(refused.failure.summary))")
        }
        // Spoken for the same reason the pill is: a confirmation only a sighted
        // user gets is half built, and the `✓` in `rowLabel` is punctuation to a
        // screen reader.
        if let verdict = accounts.verdict(for: account.ref, reportedDisabled: account.disabled) {
            parts.append(verdict.spokenLabel)
        }
        // Same reason `removalNoticeLine` is drawn at all: a delete that landed
        // while the row stays listed (a proxy built before live removal) has
        // no other signal, and `tcr`'s words are the reason.
        if let notice = removeController.notice(for: account.ref) {
            parts.append("delete: \(notice)")
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        if actionsOnly {
            v4CardActions
        } else if menuOnly {
            contextMenuItems
        } else {
            rowBody
        }
    }

    /// The v4 card's trailing controls: the actions menu, and `Re-login…` ahead
    /// of it on a broken account.
    ///
    /// `Re-login…` is drawn rather than left in the menu because a card reading
    /// NEEDS RE-LOGIN offering no visible way to repair itself is the state the
    /// panel exists to get an operator out of. It leads the pair for the same
    /// reason the pre-v4 row puts it beside ``toggleButton``: it is the action
    /// the card's own pill is asking for.
    @ViewBuilder
    private var v4CardActions: some View {
        HStack(spacing: V4.pillGap) {
            if account.health == .needsRelogin {
                reloginButton
            }
            accountActionsMenu
        }
    }

    private var rowBody: some View {
        rowContent
            // The card box — radius, padding, fill and border — is
            // ``SwiftUI/View/panelCard()``, shared with the Sessions and Tools
            // tabs so all three read as one design. It carries the concentric
            // inset this comment used to describe: an outer radius with no
            // matching padding draws a border that bites into its own content
            // at the corners, which is why the padding and the radius are one
            // definition and not two call sites.
            //
            // That inset is also the row's ONLY inner padding now. `rowContent`
            // carried a second one (`Tok.rowPaddingV`) from before this card had
            // a border, when a row needed its own breathing room; inside a
            // bordered card it was 4pt of nothing.
            .panelCard()
            .contextMenu { contextMenuItems }
    }

    /// The row's own layout, unchanged from before the border was added except
    /// for its name: this used to be `body` directly. Split out so the border
    /// and the context menu are the ONE place that wraps every row shape,
    /// rather than three copies of the same background/overlay/contextMenu
    /// pair — the broken-row branch and the normal branch would otherwise have
    /// to repeat it identically.
    @ViewBuilder
    private var rowContent: some View {
        // A broken row draws its two buttons on their OWN line, below the name
        // and pills, rather than beside `information` the way `toggleButton`
        // alone sits for every other row. Measured, not assumed: beside
        // `information`, `ROTATING` + `NEEDS RE-LOGIN` + `Re-login…` +
        // `Disable` do not fit in the row's 356pt (`fleetActions`'s own
        // truncation bug, documented above, is exactly this failure mode) —
        // the name collapsed to a single truncated character. Every other row
        // keeps the original layout unchanged, because it already fits.
        if account.health == .needsRelogin {
            VStack(alignment: .leading, spacing: Tok.tightSpacing) {
                information
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(rowAccessibilityLabel)
                HStack(spacing: Tok.tightSpacing) {
                    Spacer()
                    reloginButton
                    toggleButton
                }
            }
        } else {
            HStack(alignment: .top, spacing: Tok.tightSpacing) {
                information
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(rowAccessibilityLabel)
                accountActionsMenu
            }
        }
    }

    /// Actions beyond the single toggle, reached three ways: the gear menu
    /// beside the row, right-click (or Control-click / two-finger click) for
    /// a context menu, and — on a broken row only — the standalone
    /// ``reloginButton``. Built from what ``AccountController`` and the
    /// row's own `onRelogin` closure already expose — nothing here calls
    /// anything new. All three routes share this one `@ViewBuilder` so the
    /// gear and the context menu cannot drift into two different notions of
    /// what the row can do.
    ///
    /// Deliberately does NOT add routing or pin controls: that is a separate
    /// feature, not this row's to invent.
    ///
    /// Which account items appear is decided by ``Account/availableActions``, one
    /// core value, so every route to this menu offers the same items: a Codex row
    /// is not offered the control account, a minted token or the group commands
    /// that can only fail on it. A Claude row's set is every item, so its menu is
    /// the one it always was.
    @ViewBuilder
    private var contextMenuItems: some View {
        let enabling = account.disabled
        let actions = account.availableActions
        // First, and in its own section: it changes how this panel draws the
        // account, not the account, and Gil asked for it in this menu (Gil,
        // 2026-10-14: "The row's right-click menu gains 'Keep card open' /
        // 'Close card'").
        if let kept = cardKeptOpen {
            Button(kept ? "Close Card" : "Keep Card Open") { onToggleKeptOpen() }
                .help(
                    kept
                        ? "Draws this account as one line again."
                        : "Shows this account's card in the list all the time, on this Mac.")
            Divider()
        }
        if CodexCardFacts.canRedeemReset(account) {
            Button("Redeem reset") { confirmRedeemReset() }
                .disabled(resets.isPending(account.ref))
        } else if account.provider == .anthropic {
            // A Claude account's banked resets, one item per kind it holds.
            ForEach(ResetRowFacts.choices(account), id: \.self) { kind in
                Button("Use \(kind.noun)…") { confirmClaudeReset(kind) }
                    .disabled(
                        resets.isPending(account.ref)
                            || ResetRowFacts.disabledReason(account) != nil)
            }
        }
        if actions.contains(.toggleEnabled) {
            Button(enabling ? "Enable" : "Disable") {
                Task { await performToggle(enabling: enabling) }
            }
            .disabled(accounts.isPending(account.ref))
        }
        if actions.contains(.relogin) {
            Button("Re-login…") { onRelogin() }
                .help(
                    account.provider == .codex
                        ? codexReloginHelp
                        : "Signs in through your browser, requesting this exact account. "
                            + "`tcr` refuses to save if the browser hands back a different "
                            + "one. The login it starts now mints a credential good for a "
                            + "year, so running it on a healthy row is a safe way to get "
                            + "ahead of the old one expiring."
                )
        }
        // A Codex row imported from a codex folder can take that folder's login
        // again, at the cost the confirmation states before anything runs.
        if account.availableActions.contains(.reimport), let home = account.codexHome {
            Button(CodexSignInCopy.reimportItem(shortPath: HomePath.short(home))) { onReimport() }
                .help(CodexSignInCopy.reimportHelp(shortPath: HomePath.short(home)))
        }
        Divider()
        // Hidden entirely while `control` cannot answer the question at all
        // (``ControlAccountController/unavailable``) — an older `tcr` has no
        // `control` subcommand, and an action this build cannot even read back
        // is worse than no action: a click would exit non-zero with a message
        // about a route that does not exist, on every single row, forever.
        if actions.contains(.controlAccount), !control.unavailable {
            if control.isControl(account.name) {
                Button("Clear Control Account") {
                    Task { await performSetControl(name: nil, key: account.id) }
                }
                .disabled(control.isPending(account.id))
            } else {
                Button("Use as Control Account") {
                    // `name` is what `tcr control` stores (a bare string — see
                    // `ControlAccountController.isControl`), while `key` is
                    // this row's own identity, so the spinner lands on the row
                    // that was clicked even when two rows share a name.
                    Task { await performSetControl(name: account.name, key: account.id) }
                }
                .disabled(control.isPending(account.id))
            }
        }
        // The rule under the control items closes their section, so a row that
        // is never offered them (a Codex row) draws one rule here, not two in a
        // row with nothing between them. A Claude row draws it as it always did.
        if actions.contains(.controlAccount) {
            Divider()
        }
        if actions.contains(.copyName) {
            Button("Copy Account Name") {
                copyToPasteboard(account.name)
            }
        }
        // The token is a secret: it goes from `tcr token`'s stdout straight
        // to the pasteboard and is never rendered, logged or kept. On a Codex
        // row it is a ChatGPT bearer, and the item's title and help say so
        // (``TokenCommand/menuTitle(for:)``); a Claude row's item has no help.
        if actions.contains(.copyAccessToken) {
            if let help = TokenCommand.menuHelp(for: account) {
                Button(TokenCommand.menuTitle(for: account)) {
                    Task { await performCopyToken() }
                }
                .help(help)
            } else {
                Button(TokenCommand.menuTitle(for: account)) {
                    Task { await performCopyToken() }
                }
            }
        }
        // Distinct wording from the button above on purpose: "Copy" hands over
        // a string that already exists and dies in hours, "Mint" makes a new
        // one that does not — the confusion between the two is exactly what
        // prompted this item to exist.
        if actions.contains(.mintToken) {
            Button("Mint Long-Lived Token…") {
                onMint()
            }
        }
        Divider()
        groupMenuItems
        Divider()
        // Last, and alone below its own rule — same placement logic as
        // `dangerZone`'s "Take over port…": the most expensive, least
        // reversible action on the row does not get to sit beside routine
        // ones a misclick could land on instead.
        if actions.contains(.deleteAccount) {
            Button("Delete Account…") {
                confirmDeleteAccount()
            }
            .disabled(removeController.isPending(account.ref))
        }
    }

    /// One entry per ``Account/groupMenuActions``, wired directly to
    /// ``GroupController``'s `remove(account:from:)`/`add(account:to:)` — the
    /// only way to change group membership from this panel now that the
    /// section-header menus are gone. Kept as a top-level `@ViewBuilder` (not
    /// folded into `contextMenuItems`'s body) so ``Account/groupMenuActions``'s
    /// own doc-comment, not this one, is the single place the menu's SHAPE is
    /// explained.
    @ViewBuilder
    private var groupMenuItems: some View {
        ForEach(account.groupMenuActions, id: \.self) { action in
            switch action {
            case .remove(let group):
                // Which items, in which order, and in whose words, is the core's
                // (``AccountActions/groupItems(for:group:accounts:controlName:)``),
                // so a Codex row is told why it has no run copy and no mint
                // rather than being offered two items that can only fail.
                let items = AccountActions.groupItems(
                    for: account, group: group,
                    accounts: allAccounts, controlName: control.current)
                ForEach(items, id: \.self) { item in
                    groupMenuItem(item, group: group)
                }
            case .removeAll:
                Button("Remove from all groups") {
                    Task {
                        for group in (account.groups ?? []) {
                            await groupController.remove(account: account.ref, from: group)
                        }
                        _ = await onChanged()
                    }
                }
            case .addToGroup:
                addToGroupMenu
            }
        }
    }

    /// One item of a group's submenu, as the core listed it.
    @ViewBuilder
    private func groupMenuItem(_ item: GroupMenuItem, group: String) -> some View {
        switch item {
        case .statement(let text):
            // Disabled because there is nothing to click — this states a fact
            // about the group, it does not offer to change it. Without the
            // routing line the panel renders a group that serves nothing
            // exactly like one that works: a member, a colour, a healthy row.
            // That is how a group whose only member was the control account
            // survived on the live fleet, silently falling back on every
            // request. The opted-in state gets its OWN line rather than just
            // the absence of the warning: silence would be cheaper and is the
            // wrong call here, because "opted in" and "I forgot to opt in"
            // would look identical.
            Button(text) {}
                .disabled(true)
        case .copyRun:
            // The USE command, above the two removals. This slot used to copy
            // `tcr group rm <group> <account>` — the twin of the button
            // right below it — which made three consecutive entries all
            // spell a deletion and offered no way at all to start a session
            // on the group. Copying the command that administers a label was
            // never what anyone wanted off a row that already carries it.
            let copyRun = GroupCommand.CopyCommandMenuEntry(
                arguments: GroupCommand.runArguments(group: group))
            Button(copyRun.title) {
                copyToPasteboard(copyRun.copiedText)
            }
        case .mintGroup(let title):
            // Same distinction as the row-level item: this mints a NEW
            // long-lived token for every member the mint can serve, it does
            // not copy anything that already exists.
            Button(title) {
                onMintGroup(group)
            }
        case .park(let title, let parked):
            // One click, either direction, with the current state on the
            // item itself — the only administrative entry in this menu that
            // takes effect without a restart, which is why it can be a
            // toggle at all rather than an instruction to go and edit the
            // config. It sits above the two removals because holding a
            // group back is the reversible thing to want; deleting it is
            // not. The state is the FLEET's, not this row's: a group is
            // parked or not for everyone. Disabled while the call is in
            // flight, so a second click cannot queue a second subprocess
            // against the same label.
            Button {
                Task { await groupController.setParked(group: group, parked: !parked) }
            } label: {
                // A leading checkmark rather than `Toggle`: `Menu` contents are
                // rasterised nowhere (see `RenderStates`' header) and a plain
                // Button with an explicit mark is what the rest of this menu uses.
                Label(title, systemImage: parked ? "checkmark" : "pause.circle")
            }
            .disabled(groupController.isPending("park/\(group)"))
        case .removeFromGroup:
            Button("Remove from \(group)") {
                Task {
                    await groupController.remove(account: account.ref, from: group)
                    // The proxy re-reads group membership on the poll
                    // itself; asking now shows it without waiting one out.
                    _ = await onChanged()
                }
            }
        case .deleteGroup:
            Button("Delete group “\(group)” for everyone…") {
                confirmDeleteGroup(group)
            }
        }
    }

    /// Never disabled, unlike before this round: "New group…" is always a
    /// usable entry even for a fleet with no groups at all yet, which is the
    /// exact gap this menu exists to close.
    ///
    /// The groups below it are the core's
    /// (``AccountActions/addToGroupEntries(for:accounts:)``): every group this
    /// account is not in, fleet-wide, with a reserved one listed disabled on a
    /// Codex row, which no Codex request can reach.
    @ViewBuilder
    private var addToGroupMenu: some View {
        Menu("Add to group…") {
            Button("New group…") { presentNewGroupPrompt() }
            let entries = AccountActions.addToGroupEntries(for: account, accounts: allAccounts)
            if !entries.isEmpty {
                Divider()
                ForEach(entries, id: \.group) { entry in
                    Button(entry.title) {
                        Task {
                            let attempt = await groupController.add(
                                account: account.ref, to: entry.group)
                            // A Codex row's add succeeds with a warning that no Codex
                            // request can ask for a group; it stays under the line.
                            if account.provider == .codex, case .accepted(let notice?) = attempt {
                                codexNotes.recordGroupAddNotice(
                                    notice, group: entry.group, for: account.ref)
                            }
                        }
                    }
                    .disabled(!entry.isEnabled)
                    if entry.offersCopy {
                        let copyAdd = GroupCommand.CopyCommandMenuEntry(
                            arguments: GroupCommand.addArguments(
                                group: entry.group, account: account.name))
                        Button(copyAdd.title) {
                            copyToPasteboard(copyAdd.copiedText)
                        }
                    }
                }
            }
        }
    }

    /// Every group anywhere in the fleet, not just this account's own —
    /// what ``NewGroupName/evaluate(_:existingGroups:)`` checks a typed name
    /// against so creating a group can never silently become a plain add
    /// into one that already exists.
    private var everyGroupFleetWide: Set<String> {
        Set(allAccounts.flatMap { $0.groups ?? [] })
    }

    /// Prompts for a new group's name with the same accessory-text-field
    /// `NSAlert` shape as ``confirmTakeover()`` elsewhere in this file —
    /// there is no other text-entry affordance in this panel to reuse.
    /// Re-prompts on an invalid or duplicate name so a typo does not have to
    /// be re-triggered from the context menu; Escape or Cancel back out with
    /// no call made.
    private func presentNewGroupPrompt() {
        let alert = NSAlert()
        alert.messageText = "New group"
        alert.informativeText = "This account is added to the group as soon as it's created."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "Group name"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let create = alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        create.keyEquivalent = "\r"

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let typed = field.stringValue
        let outcome = NewGroupName.evaluate(typed, existingGroups: everyGroupFleetWide)
        switch outcome {
        case .valid(let name):
            Task {
                let attempt = await groupController.add(account: account.ref, to: name)
                // The same warning as the candidate list's add, kept the same way.
                if account.provider == .codex, case .accepted(let notice?) = attempt {
                    codexNotes.recordGroupAddNotice(notice, group: name, for: account.ref)
                }
            }
        case .rejected, .duplicate:
            let failureAlert = NSAlert()
            failureAlert.alertStyle = .warning
            failureAlert.messageText = "Can't create that group"
            failureAlert.informativeText = outcome.rejectionMessage ?? "That name isn't usable."
            failureAlert.addButton(withTitle: "OK")
            failureAlert.runModal()
        }
    }

    /// Confirms before ``GroupController/removeAll(group:)`` — same
    /// destructive-`NSAlert` shape as ``confirmTakeover()`` (critical style,
    /// destructive button unlabeled-as-default, Cancel as the actual
    /// default). This is the one group action that reaches past this row:
    /// it removes `group` from every account on the fleet, not just
    /// ``account``, so the alert text says that explicitly rather than
    /// reading like an ordinary "remove from this group."
    private func confirmDeleteGroup(_ group: String) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Delete group “\(group)” for every account?"
        alert.informativeText = """
            This removes “\(group)” from every account on the fleet, not just \
            \(account.name) — every row currently tagged with it loses the tag.
            """
        let delete = alert.addButton(withTitle: "Delete Group")
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        // Cancel is the default: Return and Escape both back out.
        alert.window.defaultButtonCell = nil
        alert.buttons.last?.keyEquivalent = "\r"
        delete.keyEquivalent = ""

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await groupController.removeAll(group: group) }
    }

    /// Asks before spending a reset, then spends it. The menu's "Redeem reset" and the
    /// card's Reset button (`FleetView.cardReset(_:in:)`) both call this, so it is
    /// not private.
    func confirmRedeemReset() {
        guard !resets.isPending(account.ref) else { return }
        let alert = NSAlert()
        alert.messageText = "Redeem reset"
        alert.informativeText =
            "Redeem one reset for \(account.name)? This spends one banked reset."
        let redeem = alert.addButton(withTitle: "Redeem")
        redeem.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.window.defaultButtonCell = nil
        alert.buttons.last?.keyEquivalent = "\r"
        redeem.keyEquivalent = ""
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        performReset(retrying: false)
    }

    /// Asks before spending one `kind` reset of a Claude account, in the words
    /// `ResetRowFacts.confirmation(_:kind:timeZone:)` holds, then spends it. Cancel is the
    /// default, as on the Codex alert above.
    func confirmClaudeReset(_ kind: ResetKind) {
        guard !resets.isPending(account.ref) else { return }
        let words = ResetRowFacts.confirmation(account, kind: kind)
        let alert = NSAlert()
        alert.messageText = words.message
        alert.informativeText = words.informative
        let use = alert.addButton(withTitle: "Use reset")
        use.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.window.defaultButtonCell = nil
        alert.buttons.last?.keyEquivalent = "\r"
        use.keyEquivalent = ""
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        performReset(retrying: false, kind: kind)
    }

    private func performReset(retrying: Bool, kind: ResetKind? = nil) {
        Task {
            let attempt =
                retrying
                ? await resets.retry(account: account.ref)
                : await resets.redeem(account: account.ref, kind: kind, confirmed: true)
            guard case .finished(let outcome) = attempt else { return }
            // Read status even for a qualified or unknown result. Never adjust the
            // displayed count ourselves: only the poller's measured row supplies it.
            _ = await onChanged()
            let alert = NSAlert()
            alert.messageText = "Redeem reset"
            alert.informativeText = outcome.text
            if outcome.exitCode != 0 {
                alert.addButton(withTitle: "Retry").keyEquivalent = ""
            }
            alert.addButton(withTitle: "Cancel")
            alert.window.defaultButtonCell = nil
            alert.buttons.last?.keyEquivalent = "\r"
            let response = alert.runModal()
            if outcome.exitCode != 0, response == .alertFirstButtonReturn {
                performReset(retrying: true)
            }
        }
    }

    /// Confirms before ``RemoveAccountController/remove(account:org:)`` — same
    /// destructive-`NSAlert` shape as ``confirmTakeover()``/``confirmDeleteGroup(_:)``
    /// (critical style, destructive button unlabeled-as-default, Cancel as the
    /// actual default). Names the account, states the consequence in plain
    /// language (this is not reversible from the UI — the saved OAuth tokens
    /// are gone and getting the account back needs a fresh `tcr login`), and
    /// says what the panel will show: the account stops serving and its row
    /// goes, with no restart.
    ///
    /// A delete that lands polls at once rather than waiting out the poll
    /// interval, so the row leaves while the person who clicked is still
    /// looking. A refused one stays on the row with `tcr`'s reason
    /// (``AccountRowNotice``).
    ///
    /// The words are the core's (``RemoveAccountCommand/confirmation(for:in:deleted:)``):
    /// a Codex row's alert names its own sign-in, and the last one's says what
    /// changes for codex.
    private func confirmDeleteAccount() {
        let alert = NSAlert()
        alert.alertStyle = .critical
        let copy = RemoveAccountCommand.confirmation(
            for: account, in: allAccounts, deleted: Set(removeController.notices.keys))
        alert.messageText = copy.message
        alert.informativeText = copy.informative
        let delete = alert.addButton(withTitle: "Delete Account")
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        // Cancel is the default: Return and Escape both back out.
        alert.window.defaultButtonCell = nil
        alert.buttons.last?.keyEquivalent = "\r"
        delete.keyEquivalent = ""

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            if case .accepted = await removeController.remove(account: account.ref) {
                _ = await onChanged()
            }
        }
    }

    /// Shared by "Copy Account Name" and the per-group command copy — one
    /// place that clears then sets, so every copy in this menu behaves the
    /// same way.
    /// `tcr token <name>` off the main actor, then the pasteboard. A failure
    /// replaces any earlier one on this row; a success clears it.
    ///
    /// The name is enough because `tcr` guarantees it is unique. On a fleet
    /// holding one email twice it was not, and this refused with `'…' is
    /// ambiguous — matches 2 accounts`, so neither row's token could be copied.
    private func performCopyToken() async {
        switch await TokenCommand.fetch(query: account.name) {
        case .success(let token):
            copyToPasteboard(token)
            tokenCopyFailure = nil
        case .failure(let failure):
            tokenCopyFailure = failure
        }
    }

    private func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// The one place `tcr control` is actually run for this row — set when
    /// picked from another row's menu, or cleared when picked from the row that
    /// currently holds it. Mirrors ``performToggle(enabling:)``: exit 0 is
    /// permission to re-read, never the outcome itself, so `control.refresh()`
    /// runs afterward and the row draws whatever it actually says.
    private func performSetControl(name: String?, key: String) async {
        let attempt = await control.setControl(name: name, key: key)
        guard case .accepted = attempt else { return }
        await control.refresh()
    }

    /// The visible affordance for `contextMenuItems`. Right-click was the
    /// only way to reach Enable/Disable, Re-login… and Copy Account Name
    /// before this — undiscoverable, since nothing on the row hinted a menu
    /// existed. Replaces the row's old trailing `toggleButton` text button
    /// (still used, unchanged, on the `.needsRelogin` layout — see the
    /// doc-comment there) so the account name also gets back the width that
    /// button's text ("Disable"/"Enabling…") used to take, which matters
    /// because the name already truncates.
    ///
    /// `.menuStyle(.borderlessButton)` rather than the `.bordered` style
    /// every other control in this panel uses: those are all text buttons,
    /// and a bordered icon-only control reads as heavier chrome than a
    /// 13pt row wants. This is the one icon-only control in the panel, so
    /// there is no existing icon-menu style to match instead.
    @ViewBuilder
    private var accountActionsMenu: some View {
        if snapshotMode {
            // `ImageRenderer` cannot draw a `Menu` at all — it rasterises a
            // yellow prohibition glyph in its place, which is what shipped
            // in the README hero before this branch existed. A snapshot
            // draws the label on its own, non-interactive, so the PNG shows
            // the gearshape a user actually sees on the live panel.
            accountActionsMenuLabel
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("Account actions for \(account.name)")
                .help("Enable/disable, re-login, or copy the account name.")
        } else {
            Menu {
                contextMenuItems
            } label: {
                accountActionsMenuLabel
            }
            .menuStyle(.borderlessButton)
            // No disclosure chevron beside the gear. SwiftUI draws one on any
            // `Menu` unless it is asked not to, and it made this control the
            // only two-glyph button on the card: the header's own gear is a
            // plain `Button` and carries none, so the pair read as two
            // different kinds of control for no reason. The width it gives
            // back goes to the account name, which truncates first.
            .menuIndicator(.hidden)
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel("Account actions for \(account.name)")
            .help("Enable/disable, re-login, or copy the account name.")
        }
    }

    /// The gearshape glyph shared by the live `Menu` and its `snapshotMode`
    /// stand-in, so the two can never draw two different icons.
    private var accountActionsMenuLabel: some View {
        Image(systemName: "gearshape")
            .font(Tok.bodyFont).lineSpacing(Tok.bodyLineSpacing)
            .foregroundStyle(Tok.inkDim)
            // The Menu's own `.accessibilityLabel` below names the
            // control; without hiding the glyph too, VoiceOver reads
            // both the image ("gearshape, image") and the label,
            // announcing the same control twice.
            .accessibilityHidden(true)
    }

    /// The one place `tcr enable`/`tcr disable` is actually run. Shared by
    /// ``toggleButton`` and the context menu's own entry so the two can never
    /// drift into two different notions of what a toggle does — see the
    /// doc-comment on `toggleButton`'s old inline `Task` for why the
    /// read-back-and-record dance below is not optional.
    private func performToggle(enabling: Bool) async {
        // Exit 0 is not the outcome — it is permission to go and find out
        // what the outcome was. The refresh's own result is compared
        // against what was asked, and the row says which thing happened.
        //
        // `notice` is threaded through rather than dropped: `tcr` reports
        // half-done work (a park the config cannot persist, a proxy too old
        // for the route) on stderr while exiting 0, and the read-back
        // cannot see it — `disabled` flipped, so the comparison confirms.
        // Losing it here is what let the row stamp `parked ✓` on a change
        // that would not survive a restart.
        let attempt = await accounts.setEnabled(enabling, account: account.ref)
        guard case .accepted(let notice) = attempt else { return }
        let readback = await onChanged()
        accounts.record(
            readback: readback,
            requestedEnabled: enabling,
            account: account.ref,
            notice: notice
        )
    }

    /// ``AccountRef/displayHalves``'s email half, with a break OPPORTUNITY
    /// inserted right after `@` — never a break forced.
    ///
    /// An email has no spaces, so SwiftUI's line breaker sees it as one
    /// unbreakable word and, when it overflows the row, falls back to
    /// splitting wherever it runs out of width — `01g-widest-row`'s
    /// `henry.fitzgerald@example.com` wrapped as `henry.fitzgerald@ex` /
    /// `ample.com`, a character split mid-domain that defeats scanning. A
    /// zero-width space (`U+200B`) renders as nothing but IS a legal break
    /// point, so a wrap now lands where a reader already expects an address
    /// to fold: right after the `@`.
    ///
    /// This string is what the `Text` below DRAWS, not what a user should
    /// COPY: the inserted `U+200B` is invisible but real, so a drag-select
    /// copy of this text would paste `henry.fitzgerald@<U+200B>example.com`
    /// — a credential-adjacent string silently broken by an invisible
    /// character, with nothing on screen explaining why a login form
    /// rejected it. That is why `.textSelection` is deliberately OFF this
    /// `Text` (do not re-enable it without solving that first). The
    /// sanctioned way to get the real address is `.help(account.name)` on
    /// hover, or the row's own `Button("Copy Account Name")`, both of which
    /// read `account.name` directly and never see this hint.
    private var emailWithBreakHint: String {
        let email = account.ref.displayHalves.email
        guard let atIndex = email.firstIndex(of: "@") else { return email }
        let afterAt = email.index(after: atIndex)
        return email[..<afterAt] + "\u{200B}" + email[afterAt...]
    }

    private var information: some View {
        VStack(alignment: .leading, spacing: Tok.rowLineSpacing) {
            HStack(spacing: Tok.tightSpacing) {
                // The EMAIL HALF only. The `/<org-slug>` half is a tag on the
                // designations line below — see `orgIndicator`.
                //
                // This line used to carry the whole name and middle-truncate
                // it, which on a qualified name rendered `henry@ex…ample-team`:
                // not readable, not typable, and truncating the one thing that
                // says which of a person's orgs the row is. Splitting the two
                // halves across two lines is what lets BOTH be shown whole,
                // rather than choosing which end to sacrifice.
                //
                // `.help` deliberately stays the FULL name, not this half: the
                // tooltip is the "what do I type" answer, and the answer is the
                // whole thing.
                // WRAPS rather than truncates. Splitting the org half off is
                // not on its own enough: line one also carries the live-state
                // pills, every one of them `fixedSize()`, so on a row wearing
                // two of them a perfectly ordinary address still ran out of
                // room — `henry.mitchell@examp…` with ROTATING + UNMEASURED
                // beside it. The pills cannot yield, so the name has to be
                // allowed a second line instead of losing its tail.
                //
                // `fixedSize(horizontal:vertical:)` is what makes the wrap
                // real: without it the `Text` reports the one-line height it
                // was offered and clips, rather than growing.
                // No `.textSelection` here — see ``emailWithBreakHint``: this
                // string carries an invisible break hint a drag-select copy
                // would paste verbatim. `.help` below and "Copy Account
                // Name" are the sanctioned ways to get the real address.
                Text(emailWithBreakHint)
                    // v4-spec: account name is 15pt/600/-0.005em, system
                    // design — `Tok.bodyFont` is 13pt/medium/rounded, a
                    // token owned by `feat/tokens-parity`; literal here
                    // until that token's name lands.
                    .font(Tok.nameFont)
                    .tracking(-0.005 * 15)
                    .lineSpacing(Tok.bodyLineSpacing)
                    .foregroundStyle(account.disabled ? Tok.disabled : Tok.ink)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(account.name)
                controlIndicator
                Spacer(minLength: Tok.tightSpacing)
                rotationPill
                // A never-probed account's `quotaState` is Rust's default, not a
                // reading. Printing `ok` on it would be the panel asserting
                // something nothing has ever checked.
                //
                // Three cases, not two. "No quota reading" has two causes and
                // they are not interchangeable: nothing has asked yet, or the
                // asking failed. Both used to render UNMEASURED, so an account
                // whose probe errored was labelled with the one word this
                // palette reserves for *never probed* — telling the operator to
                // wait for a sweep that had already run and failed. Observed
                // live: a row reading UNMEASURED beside a status of `error`.
                // Broken beats every other case, including a stale
                // "never probed" read: `status == "error"` paired with
                // `probeStatus == .never` is the case actually occurring on
                // the live fleet, and it is a known cause with a known remedy,
                // not an absence of information.
                if account.health == .needsRelogin {
                    StatusPill("needs re-login", tint: Tok.spent)
                        .help(
                            "The refresh token was rejected — this account is out "
                                + "of rotation and serves no traffic until you re-login."
                        )
                } else if account.isRejected || account.isRefusedHold || account.isForbiddenHold {
                    // Ahead of the quota cases deliberately. A rejected account
                    // can carry a perfectly ordinary reading — the gate is
                    // Anthropic's, not a quota fact — so `spent`/`ok` would be
                    // a true number attached to a false conclusion about
                    // whether traffic can land here. The cause outranks the
                    // measurement, the same way `needs re-login` above does.
                    StatusPill(LegacyRowCopy.rejectedPillWord(account), tint: Tok.spent)
                        .help(LegacyRowCopy.rejectedPillHelp(account, now: Date()) ?? "")
                } else if account.hasQuotaEvidence {
                    StatusPill(account.quotaState.token, tint: quotaTint)
                } else if account.probeStatus.isFailure {
                    // The probe's own word, so the row names the cause rather
                    // than a category. Still `Tok.unmeasured`: "we have no
                    // reading" is the true part and stays in the cool,
                    // off-the-traffic-light hue — a failed probe is not a
                    // measured exhaustion and must not read as one.
                    StatusPill(account.probeStatus.token, tint: Tok.unmeasured)
                        .help(
                            account.probeError.map { "Quota probe failed: \($0)" }
                                ?? "The quota probe ran and failed "
                                + "(\(account.probeStatus.token)) — this account's "
                                + "quota is unknown."
                        )
                } else {
                    StatusPill("unmeasured", tint: quotaTint)
                        .help("Never probed — this account's quota is unknown, not zero.")
                }
            }
            // Covers `controlIndicator` and `rotationPill` fading in or out on
            // this line. `account` catches everything `rotationPill` reads;
            // `controlIndicator` reads `control`, a separate `@ObservedObject`,
            // so it needs its own binding — `account` changing says nothing
            // about which account is held out as the control one.
            .animation(reduceMotion ? nil : Tok.standardAnimation, value: account)
            .animation(
                reduceMotion ? nil : Tok.standardAnimation,
                value: control.isControl(account.name))
            designationsLine
            // Two window lines, 5-hour on top and 7-day directly under it —
            // Gil's explicit call (bridge, 2026-08-18) — each tinted by its OWN
            // window's state (`fiveHourTint`/`sevenDayTint`) rather than the
            // shared gating tint the single bar used to wear: a 7d-red account
            // with an empty 5h window must not paint its 5h bar red. The
            // composite `quota`/`quotaState` fields are UNCHANGED on the wire
            // and still drive the status pill above — only this bar+percentage
            // display stops using them, since with both windows drawn and
            // numbered here, a third "most-spent-of-both" percentage would be
            // the same fact restated rather than new information.
            //
            // Label, bar and percentage share ONE line per window, which took
            // the card from 96pt to 59pt. The earlier choice here was label
            // above its bar versus below it; above won because below read as
            // bar / label / bar / label with nothing saying which label went
            // with which. Beside cannot be misread at all — a label and its bar
            // are on the same line. The reset caption comes with it, so the
            // hourglass line that said the same thing lower down is gone.
            //
            // The extra top padding is asymmetric on purpose: at
            // `Tok.rowLineSpacing` alone this first line collided with the
            // pills, which carry their own vertical padding.
            quotaLine(
                window: "5h",
                fraction: account.fiveHour,
                tint: fiveHourTint,
                barLabel: "5-hour quota",
                resetAtMs: account.fiveHourResetAtMs,
                captionTint: captionTint(for: .fiveHour)
            ) {
                // The spend/output-tokens figure that used to sit here moved
                // to the plan line (`designationsLine` → `planIndicator`),
                // per `docs/design/panel-tabs-mockup.html`'s plan line
                // ("Max 20x · $540 · 1.5M output tokens this week") and the
                // panel-parity finding that this column should carry one
                // meaning — the reset countdown — on every row. See
                // `planIndicator`'s doc-comment for where it draws now.
                EmptyView()
            }
            .padding(.top, Tok.space1)
            quotaLine(
                window: "7d",
                fraction: account.sevenDay,
                tint: sevenDayTint,
                barLabel: "7-day quota",
                resetAtMs: account.sevenDayResetAtMs,
                captionTint: captionTint(for: .sevenDay)
            ) {
                // `status` is the account's own field and it keeps saying
                // "active" while `disabled` is true — verified against live
                // output, not just a fixture. Printing it next to a PARKED pill
                // puts "parked" and "active" in one line and makes the row argue
                // with itself, so the pill speaks for a parked account and the
                // raw status only shows when it can be true. `active` is dropped
                // too: the ROTATING pill already says it. The word now prints
                // only when it adds something — `throttled`, `error`, whatever
                // else `tcr` reports.
                if !account.disabled && account.status != "active" {
                    Text(account.status)
                        .font(Tok.secondaryFont).lineSpacing(Tok.secondaryLineSpacing)
                        // `active` and `error` must not be pixel-identical: an
                        // `error` account is what the UNMEASURED pill used to
                        // wear too, and the raw word alone drew in the same
                        // grey as a healthy account right above it.
                        .foregroundStyle(account.health == .needsRelogin ? Tok.spent : Tok.inkDim)
                        .lineLimit(1)
                }
                // The FABLE weekly window — a third quota window, with its own
                // reset, that gates Fable requests only and is reflected in
                // neither the `7d` bar beside it nor `held[]`/`quotaState`
                // (`docs/cli.md`, "The weekly quota pair on `--json`"). Until
                // this slot existed the panel drew no Fable figure at all
                // while the router was already gating on one.
                //
                // Absent, never `n/a`, when the server did not measure it:
                // `fableWeeklyLabel` is nil for an older server or a
                // never-learned window and this slot stays empty, the same
                // rule the 5h line's spend figures follow.
                if let fable = account.fableWeeklyLabel {
                    Text(fable)
                        .font(Tok.detailDigitFont).lineSpacing(Tok.detailLineSpacing)
                        .foregroundStyle(fableFigureStyle)
                        .lineLimit(1)
                }
            }
            // The serving counters this line used to print. A running total
            // since the proxy started answers "has this account been used",
            // which is read once; the Fable percentage above is a live gate on
            // what the router will do next, and only one of the two fits in
            // the slot. Absent — no tooltip at all — on a structurally zero
            // offline read, the same rule the printed line followed.
            .help(account.countersTooltip(countersAreStructural: countersAreStructural) ?? "")
            // A nil count here is not a quantity with an unknown value —
            // unlike `account.requests` above, this number is a MODIFIER
            // on the error string that is already being displayed, and
            // the error alone is the actionable fact regardless of how
            // many times it happened. See
            // `QuotaFormat.streamErrorLabel(count:error:)`'s doc comment
            // for why this suppresses the multiplier on `nil` instead of
            // following `QuotaFormat.count`'s "n/a" the way the line
            // above does, and returns `nil` outright on a MEASURED zero —
            // a count of 0 means the error has not recurred, and the line
            // must not render at all.
            if let error = account.lastStreamError, !error.isEmpty,
                let label = QuotaFormat.streamErrorLabel(count: account.streamErrorCount, error: error)
            {
                Text(label)
                    .font(Tok.detailFont).lineSpacing(Tok.detailLineSpacing)
                    .foregroundStyle(Tok.spent)
                    .lineLimit(2)
            }
            if let failure = accounts.failure(for: account.ref) {
                // `tcr`'s own words, verbatim, unless they are a bundled tcr's
                // refusal of a config holding a Codex account, which names a
                // version rather than the fix. A toggle that did not happen must
                // never be indistinguishable from one that did.
                Label(PredatesCodexRefusal.displayed(failure.summary), systemImage: Tok.unreadableGlyph)
                    .font(Tok.detailFont).lineSpacing(Tok.detailLineSpacing)
                    .foregroundStyle(Tok.spent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let failure = removeController.failure(for: account.ref) {
                Label(PredatesCodexRefusal.displayed(failure.summary), systemImage: Tok.unreadableGlyph)
                    .font(Tok.detailFont).lineSpacing(Tok.detailLineSpacing)
                    .foregroundStyle(Tok.spent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let failure = tokenCopyFailure {
                Label(PredatesCodexRefusal.displayed(failure.summary), systemImage: Tok.unreadableGlyph)
                    .font(Tok.detailFont).lineSpacing(Tok.detailLineSpacing)
                    .foregroundStyle(Tok.spent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // A refused group edit, drawn like every other refusal on this row.
            // It was recorded and never read: `GroupController` has stored these
            // all along and nothing displayed them, so a `tcr group add` that
            // exited non-zero — which is what an ambiguous name does on a fleet
            // holding one email twice — was indistinguishable from one that
            // worked. The group is named because the menu that started it has
            // closed by the time this appears.
            if let refused = groupController.failure(forAccount: account.ref) {
                Label(
                    PredatesCodexRefusal.displayed("group '\(refused.group)': \(refused.failure.summary)"),
                    systemImage: Tok.unreadableGlyph
                )
                .font(Tok.detailFont).lineSpacing(Tok.detailLineSpacing)
                .foregroundStyle(Tok.spent)
                .fixedSize(horizontal: false, vertical: true)
            }
            verdictLine
            removalNoticeLine
        }
    }

    /// One window of quota on one line — `5h ▓▓▓░░░ 12% in 2h 10m` — then
    /// whatever the caller puts on the right.
    ///
    /// Label and bar are fixed-width, so every card's percentage lands in the
    /// same column. That column is what makes thirteen rows scannable.
    ///
    /// `hasStaleQuotaReading` demotes label, bar, percentage and caption
    /// together: a row must not read half live and half historical.
    @ViewBuilder
    private func quotaLine<Trailing: View>(
        window: String,
        fraction: Double?,
        tint: Color,
        barLabel: String,
        resetAtMs: Int64?,
        captionTint: Color,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: Tok.tightSpacing) {
            Text(window)
                .font(Tok.secondaryDigitFont).lineSpacing(Tok.secondaryLineSpacing)
                .foregroundStyle(hasStaleQuotaReading ? Tok.disabled : Tok.inkFaint)
                .frame(width: Tok.windowLabelWidth, alignment: .leading)
            QuotaBar(fraction: fraction, tint: tint, label: barLabel)
                // Sighted-hover half of the same fix `quotaTint`/`fiveHourTint`
                // make for the fill colour: a muted bar alone can still read as
                // "just a dim healthy bar" rather than "not live" without a word
                // saying so on hover.
                .help(
                    hasStaleQuotaReading
                        ? "The last reading taken before the credential was rejected. "
                            + "This headroom is unreachable until you re-login."
                        : ""
                )
            Text(QuotaFormat.percent(fraction))
                .font(Tok.secondaryDigitFont).lineSpacing(Tok.secondaryLineSpacing)
                // Demoted alongside the bar, not left `.secondary`: the eye
                // should group these digits as historical rather than live, the
                // same distinction `fiveHourTint` draws for the fill. The number
                // itself is unchanged — it is still true, just no longer
                // reachable.
                .foregroundStyle(hasStaleQuotaReading ? Tok.disabled : Tok.inkDim)
            // Drawn whenever the wire has a reset for this window, beside the
            // number it belongs to. Colour: `captionTint(for:)`. `resetsCaption`,
            // not `resetCaption`: this column is the grid's one meaning now
            // that the spend figure that used to compete with it for the row's
            // width moved onto the plan line (`designationsLine`) — see that
            // formatter's own doc-comment.
            if let caption = QuotaFormat.resetsCaption(resetAtMs: resetAtMs, now: Date()) {
                Text(caption)
                    // Tabular, like the percentage it sits beside: this string
                    // carries digits (`in 4d 12h`) that change under the poll,
                    // and proportional figures shift the row when they do.
                    .font(Tok.secondaryDigitFont).lineSpacing(Tok.secondaryLineSpacing)
                    .foregroundStyle(captionTint)
                    .lineLimit(1)
            }
            Spacer(minLength: Tok.tightSpacing)
            trailing()
        }
    }

    /// What `tcr` said while a delete of this row succeeded. A delete that
    /// lands takes the row off the panel on the next poll, so this is drawn
    /// only when the row is still here afterwards, and `tcr`'s words say why:
    /// a proxy built before live removal keeps listing the row until it
    /// restarts (see ``RemoveAccountCommand``'s doc-comment).
    ///
    /// `Tok.near`, matching `verdictLine`'s `.notHonoured`/`.spokeUp` tint:
    /// nothing failed — the delete landed — so this must not wear the error
    /// colour the line above reserves for a `tcr` failure.
    @ViewBuilder
    private var removalNoticeLine: some View {
        if let notice = removeController.notice(for: account.ref) {
            Label(notice, systemImage: "arrow.triangle.2.circlepath")
                .font(Tok.detailFont).lineSpacing(Tok.detailLineSpacing)
                .foregroundStyle(Tok.near)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The outcome of the last successful toggle, as the fleet then reported it.
    ///
    /// Three tints for three different facts. A not-honoured toggle is drawn in
    /// `Tok.near` rather than `Tok.spent`: nothing failed — the call landed and
    /// the config changed — so it must not wear the colour this palette reserves
    /// for errors, which is already taken by the verbatim `tcr` failure directly
    /// above it. The two lines can appear for different reasons and have to stay
    /// tellable apart.
    @ViewBuilder
    private var verdictLine: some View {
        if let verdict = accounts.verdict(for: account.ref, reportedDisabled: account.disabled) {
            Label(verdict.rowLabel, systemImage: Self.verdictGlyph(verdict))
                .font(Tok.detailFont).lineSpacing(Tok.detailLineSpacing)
                .foregroundStyle(Self.verdictTint(verdict))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func verdictGlyph(_ verdict: ToggleVerdict) -> String {
        switch verdict {
        case .confirmed: return "checkmark.circle"
        case .notHonoured: return Tok.unreadableGlyph
        case .unverified: return "questionmark.circle"
        // A `tcr` notice never wears the tick, whatever it qualifies — including a
        // confirmation. `checkmark.circle` beside "the fleet now reports parked"
        // would put the glyph an operator scans for on a park that may not survive
        // a restart, which is the whole defect.
        case .spokeUp: return Tok.unreadableGlyph
        }
    }

    private static func verdictTint(_ verdict: ToggleVerdict) -> Color {
        switch verdict {
        case .confirmed: return Tok.ok
        case .notHonoured: return Tok.near
        case .unverified: return Tok.unmeasured
        // `Tok.near`, sharing the not-honoured hue for the same reason: nothing
        // failed — `tcr` exited 0 — so it must not take the error colour already
        // spoken for by the verbatim failure line above, and it must not take
        // `Tok.ok`, which is the clean case's alone.
        case .spokeUp: return Tok.near
        }
    }

    /// Runs `tcr login --account <name>` in the app, targeting THIS row's
    /// account. Drawn on a `.needsRelogin` row only, beside ``toggleButton``.
    ///
    /// `--account` (`src/main.rs` / `src/verbs/login/browser.rs`'s `login_hint`) requests
    /// that specific identity and refuses to write anything if the browser
    /// hands back a different one — this app used to say `tcr login` could
    /// not be targeted at all, which stopped being true the moment that flag
    /// shipped. Untargeted, the row's click could authenticate as whichever
    /// account happened to be signed into the browser; targeted, a mismatch
    /// refuses rather than overwriting the wrong account's credentials.
    @ViewBuilder
    private var reloginButton: some View {
        let button = Button("Re-login…") { onRelogin() }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(Tok.detailFont).lineSpacing(Tok.detailLineSpacing)
            .accessibilityLabel("Re-login \(account.name)")
        if account.provider == .codex {
            // A Codex row signs in to ChatGPT, and says so: in the help, and to
            // VoiceOver, which hears the hint where a card shows the button.
            button
                .help(codexReloginHelp)
                .accessibilityHint(CodexSignInCopy.reloginHint)
        } else {
            button
                .help(
                    "Signs in through your browser, requesting this exact account. "
                        + "`tcr` refuses to save if the browser hands back a different one."
                )
        }
    }

    /// Re-login's help on a Codex row: the ChatGPT sign-in, or, when this tcr is
    /// known to lack `tcr login --codex`, the Terminal window that runs instead.
    /// It reads the answer a probe already gave and never runs one, because it
    /// words a menu item. Never resolved in a render, which looks at no tcr.
    private var codexReloginHelp: String {
        guard !snapshotMode, case .success(let tcr) = TcrTool.resolve(),
            LoginCapability.knownCodexSupport(executable: tcr) == false
        else { return CodexSignInCopy.reloginHelp }
        return CodexSignInCopy.oldTcrHelp
    }

    /// `tcr enable <name>` / `tcr disable <name>`, keyed off the account's own
    /// `disabled` field so the label always names what the click will do.
    private var toggleButton: some View {
        let enabling = account.disabled
        let pending = accounts.isPending(account.ref)
        // A bare "…" names neither the action nor its progress, and a screen
        // reader announces it as punctuation. The button is already disabled
        // while in flight, so its label is the only signal anything is happening.
        let verb = enabling ? "Enable" : "Disable"
        let title = pending ? (enabling ? "Enabling…" : "Disabling…") : verb
        return Button(title) {
            Task { await performToggle(enabling: enabling) }
        }
        // `.bordered`, not `.borderless`. Borderless draws the label as bare
        // text, so the ONE actionable control in the row looked exactly like
        // the two informational pills beside it — thirteen rows of a word that
        // reads as a status and is actually a button. It survived review
        // because `ImageRenderer` cannot draw AppKit controls at all: every
        // `--render-states` PNG shows a placeholder here, so no snapshot could
        // have caught it. It took a screenshot of the running app.
        //
        // `.small` keeps the added chrome from competing with the account name,
        // which is still the thing being scanned for.
        .buttonStyle(.bordered)
        .controlSize(.small)
        .font(Tok.detailFont).lineSpacing(Tok.detailLineSpacing)
        .disabled(pending)
        // Thirteen rows otherwise render thirteen controls whose entire
        // accessible name is "Disable", with nothing to say which account is
        // about to leave rotation. `.help` is a tooltip, not an accessible name.
        .accessibilityLabel("\(verb) \(account.name)")
        .help(
            enabling
                ? "Run `tcr enable` for this account and re-read the fleet."
                : "Run `tcr disable` to take this account out of rotation. Reversible."
        )
    }

}

/// A clamped quota bar. Over-100% clamps visually but the numeric label beside it
/// still shows the real figure.
///
/// `fraction` is optional because a never-probed account has no reading at all.
/// A nil renders as a DASHED outline rather than an unfilled bar: an unfilled bar
/// is pixel-identical to `0`, and since the fraction is utilization, drawing one
/// would make the panel assert "nothing spent, full headroom" about an account
/// nothing has ever measured. Keeping unknown distinct from empty at the last
/// rendering step is the whole point of the optional model — collapsing it here
/// would undo it after the decoder, `readyCount` and the pill all took care to
/// preserve it.
struct QuotaBar: View {
    let fraction: Double?
    let tint: Color
    /// Which window this bar speaks for — "Quota" (the pre-existing composite
    /// bar) or "5-hour quota" / "7-day quota" for the two per-window bars this
    /// row now draws. Named so VoiceOver reading two bars in a row hears two
    /// distinct labels rather than "Quota" twice.
    var label: String = "Quota"
    /// Fixed, not whatever the line leaves over: a bar that filled the leftover
    /// width would be a different length on every card. See `Tok.barWidth`.
    var width: CGFloat = Tok.barWidth

    /// Honour the system Reduce Motion setting. SwiftUI does not suppress an
    /// explicit `.animation` for you.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// What assistive technology hears.
    ///
    /// Without this the bar is a nameless graphic, so the panel's single most
    /// important number is invisible to VoiceOver — and worse, the nil-vs-zero
    /// distinction that the decoder, `readyCount` and the pill all take care to
    /// preserve would survive only as a dashed outline. "Never measured" and
    /// "nothing spent" would be identical again, which is the exact defect the
    /// optional model exists to prevent.
    private var spokenValue: String {
        guard let fraction else { return "not measured" }
        return "\(Int((fraction * 100).rounded())) percent used"
    }

    var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: Tok.barRadius).fill(Tok.track)
            if let fraction {
                RoundedRectangle(cornerRadius: Tok.barRadius)
                    .fill(tint)
                    .frame(width: width * min(max(fraction, 0), 1))
            } else {
                RoundedRectangle(cornerRadius: Tok.barRadius)
                    .strokeBorder(tint, style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            }
        }
        // v4-spec: quota bar height is 7pt (`Tok.barHeight` is 6) — literal
        // per the tokens-parity fence.
        .frame(width: width, height: 7)
        .animation(reduceMotion ? nil : Tok.standardAnimation, value: fraction)
        // A second binding, not a merged one: `fraction` and `tint` change
        // independently (a re-poll moves the fill; a band crossing recolours
        // it) and SwiftUI animates each `.animation(_:value:)` on its own
        // value, so both ease without either gating the other.
        .animation(reduceMotion ? nil : Tok.standardAnimation, value: tint)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(spokenValue)
    }
}
