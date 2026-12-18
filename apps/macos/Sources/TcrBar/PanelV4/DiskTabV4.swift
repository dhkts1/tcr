import AppKit
import SwiftUI
import TcrBarCore

extension Notification.Name {
    /// Posted by `MenuBarShell` when the panel is shown (`object` is `true`)
    /// or closed (`false`), from the popover's own notifications: a closing
    /// popover does not reliably tear its views down, so `onDisappear` alone
    /// cannot be what stops the Disk scanner.
    static let tcrPanelShown = Notification.Name("TcrBarPanelShown")
}

/// The Disk tab's one owner of a ``DiskScanner``. It runs only while the tab
/// is selected AND the panel is on screen; the scanner is built on the first
/// start, so a panel whose Disk tab is hidden or never opened builds none.
@MainActor
final class DiskController: ObservableObject {
    @Published private(set) var items: [DiskItem] = []
    @Published private(set) var progress = DiskScanProgress()
    @Published private(set) var volume: DiskVolume?
    @Published private(set) var order = DiskTabOrder()
    /// What deleting a row frees, measured on demand (the exact walk), by row id.
    @Published private(set) var freed: [String: Int64] = [:]
    @Published private(set) var measuring: Set<String> = []

    private(set) var roots: DiskRoots
    /// Settings › Disk: the folders, the thresholds and the rules, read at each
    /// opening, so a change applies from the next one. `nil` in the harness.
    let settings: DiskSettings?
    /// The tab's scanner is open: the cleaning engine leaves the rows to it.
    /// (Whoever holds the scanner: a controller dropped with it open no
    /// longer counts, since the reference is weak.)
    static var isOpen: Bool { holder?.scanner != nil }
    /// The activity log is drawn over the tab.
    @Published var showingActivity = false
    /// The activity log, newest first, read when it is opened.
    @Published private(set) var activity: [DiskActivity] = []
    /// What automatic cleaning freed in the last seven days, measured, read from
    /// the log at each opening and after each delete.
    @Published private(set) var weekFreed: Int64 = 0

    private func readWeekFreed() {
        guard !isPinned else { return }
        weekFreed = DiskTab.weekFreed(
            DiskActivityLog.standard(home: NSHomeDirectory()).entries(), now: Date())
    }

    func showActivity() {
        if !isPinned { activity = DiskActivityLog.standard(home: NSHomeDirectory()).entries().reversed() }
        showingActivity = true
    }

    /// The harness's activity log and week figure, drawn as given; `open`
    /// draws the log over the tab.
    func pin(activity: [DiskActivity], weekFreed: Int64, open: Bool) {
        guard isPinned else { return }
        self.activity = activity
        self.weekFreed = weekFreed
        showingActivity = open
    }

    private let isPinned: Bool
    private var scanner: DiskScanner?
    private var tabSelected = false
    private var panelShown = PeerPollGate.shouldRead()
    private var observer: NSObjectProtocol?

    init(settings: DiskSettings? = nil) {
        self.settings = settings
        roots =
            settings.map { DiskRoots(roots: $0.roots) }
            ?? DiskRoots.standard(home: NSHomeDirectory(), environment: ProcessInfo.processInfo.environment)
        isPinned = false
        observer = NotificationCenter.default.addObserver(
            forName: .tcrPanelShown, object: nil, queue: .main
        ) { [weak self] note in
            let shown = note.object as? Bool ?? false
            Task { @MainActor in self?.panelShown(shown) }
        }
    }

    private init(
        pinned items: [DiskItem], progress: DiskScanProgress, volume: DiskVolume?, roots: DiskRoots,
        freed: [String: Int64], settings: DiskSettings?
    ) {
        self.roots = roots
        self.settings = settings
        isPinned = true
        self.items = items
        self.progress = progress
        self.volume = volume
        self.freed = freed
        order.update(items, progress: progress)
    }

    /// A controller for `--render-states`: fixed rows, no scanner, no stream.
    static func pinned(
        _ items: [DiskItem], progress: DiskScanProgress, volume: DiskVolume?, roots: DiskRoots,
        freed: [String: Int64] = [:], settings: DiskSettings? = nil
    ) -> DiskController {
        DiskController(
            pinned: items, progress: progress, volume: volume, roots: roots, freed: freed, settings: settings)
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        // A controller dropped with its scanner open (its panel rebuilt)
        // takes its stream and workers with it.
        scanner?.close()
    }

    func setSelected(_ selected: Bool) {
        tabSelected = selected
        reconcile()
    }

    private func panelShown(_ shown: Bool) {
        panelShown = shown
        reconcile()
    }

    /// Open the scanner when the tab is looked at, close it otherwise. Each
    /// opening starts a fresh order: the list may re-sort once per opening.
    private func reconcile() {
        guard !isPinned else { return }
        let wanted = tabSelected && panelShown
        if wanted, scanner == nil {
            volume = DiskVolume.readAvailable(NSHomeDirectory())
            order = DiskTabOrder()
            checkedThisOpening = false
            readWeekFreed()
            if let settings { roots = DiskRoots(roots: settings.roots) }
            let rules = settings?.rules ?? DiskCleaningRules()
            // One scanner, and so one event stream, in the process: a panel
            // built again (a notification asking for a tab) makes a second
            // controller, and the older one'"'"'s scanner closes here.
            if let other = Self.holder, other !== self { other.closeScanner() }
            Self.holder = self
            let scanner = DiskScanner(
                roots: roots, cache: .standard(home: NSHomeDirectory()), floor: Int64(rules.rowFloorGB * 1e9),
                maxAge: Double(rules.maxAgeDays) * 86_400
            ) {
                [weak self] items, progress in
                Task { @MainActor in self?.apply(items, progress) }
            }
            self.scanner = scanner
            scanner.open()
        } else if !wanted, scanner != nil {
            closeScanner()
        }
    }

    /// The process's one controller with a scanner open.
    private static weak var holder: DiskController?

    private func closeScanner() {
        guard let scanner else { return }
        scanner.close()
        if Self.holder === self { Self.holder = nil }
        self.scanner = nil
    }

    private func apply(_ items: [DiskItem], _ progress: DiskScanProgress) {
        guard scanner != nil else { return }
        scanned = items
        self.progress = progress
        refreshRows()
        checkShownOnce()
    }

    /// The scanner's rows, then one row per kept tombstone.
    private var scanned: [DiskItem] = []

    private func refreshRows() {
        let ids = Set(scanned.map(\.id))
        items = scanned + kept.filter { !ids.contains($0.path) }.map(Self.row)
        order.update(items, progress: progress)
    }

    /// A tombstone kept aside, as a row: its size is read on demand.
    static func row(_ kept: DiskKeptTombstone) -> DiskItem {
        DiskItem(
            ref: .init(path: kept.path, kind: .caches, name: (kept.original as NSString).lastPathComponent),
            touched: kept.at)
    }

    /// The tombstones kept aside, shown as rows and counted in the footer.
    @Published private(set) var kept: [DiskKeptTombstone] = []

    func keptTombstone(_ item: DiskItem) -> DiskKeptTombstone? {
        kept.first { $0.path == item.id }
    }

    /// The exact walk of one row, off the main thread. Seconds on a large row.
    func measureFreed(_ item: DiskItem) {
        guard let scanner, !measuring.contains(item.id) else { return }
        measuring.insert(item.id)
        let ref = item.ref
        Task {
            let result = await Task.detached(priority: .utility) {
                Result { try scanner.measureFreed([ref]).freed }
            }.value
            measuring.remove(ref.path)
            switch result {
            case .success(let bytes): freed[ref.path] = bytes
            case .failure(let error): freedError[ref.path] = "\(error)"
            }
        }
    }

    /// Why measuring a row's freed bytes failed, by row id, shown in its facts.
    @Published private(set) var freedError: [String: String] = [:]

    // MARK: Remove and Clean

    /// What Remove would meet, for the worktrees on screen, read in one batch
    /// (one read of the process table). Each action reads everything again.
    @Published private(set) var removeChecks: [String: DiskRemoveCheck] = [:]
    /// The confirm or the refusal over the tab, if any.
    @Published var sheet: DiskSheet?
    /// The last finished delete, with its measured free-space change.
    @Published private(set) var lastActivity: DiskActivity?
    @Published private(set) var busy = false
    private var actions: DiskActions?
    private var checkedThisOpening = false
    /// A leftover counts as orphaned after this long untouched (Settings › Disk, 24 h).
    var leftoverAge: TimeInterval { Double((settings?.rules ?? DiskCleaningRules()).leftoverHours) * 3_600 }

    private var liveActions: DiskActions {
        if let actions { return actions }
        let made = DiskActions(
            home: NSHomeDirectory(),
            checkoutRoots: roots.roots.filter { $0.kind == .worktrees || $0.kind == .checkouts }.map(\.path))
        actions = made
        return made
    }

    /// The render harness's way in: checks and a sheet, drawn as given.
    func pin(checks: [String: DiskRemoveCheck], sheet: DiskSheet?) {
        guard isPinned else { return }
        removeChecks = checks
        self.sheet = sheet
    }

    /// Once per opening, after the first fill: the worktrees among the first
    /// rows, the ones on screen, in one batch, and the deletes a quit left
    /// unfinished.
    private func checkShownOnce() {
        guard !isPinned, !checkedThisOpening, order.bySize else { return }
        checkedThisOpening = true
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let shown = order.ids.prefix(V4.diskRowsShown).compactMap { byID[$0] }
        let paths = shown.filter { Self.isWorktree($0, roots: roots) }.map(\.id)
        let actions = liveActions
        let folders = roots.roots.map(\.path)
        Task {
            let (checks, sweep, keptNow) = await Task.detached(priority: .utility) {
                () -> ([String: DiskRemoveCheck], String?, [DiskKeptTombstone]) in
                var sweep: String?
                do {
                    let kept = try actions.finishTombstones(roots: folders)
                    if let first = kept.first { sweep = first.description }
                } catch {
                    sweep = "could not finish earlier deletes: \(error)"
                }
                var keptNow: [DiskKeptTombstone] = []
                do {
                    keptNow = try actions.keptTombstones()
                } catch {
                    sweep = sweep ?? "could not read the tombstones kept aside: \(error)"
                }
                return (actions.checkRemove(paths), sweep, keptNow)
            }.value
            removeChecks.merge(checks) { $1 }
            kept = keptNow
            refreshRows()
            if let sweep {
                lastActivity = DiskActivity(
                    at: Date(), action: .deleteLeftover, path: "", automatic: true, error: sweep)
            }
        }
    }

    static func isWorktree(_ item: DiskItem, roots: DiskRoots) -> Bool {
        item.ref.kind == .worktrees && item.ref.linkTarget == nil && !roots.isRest(item.ref)
    }

    /// The build folders a row's Clean deletes: its table folders (not one
    /// filled from a package cache, which frees about nothing), or the whole
    /// row for a cargo target root.
    static func cleanFolders(_ item: DiskItem) -> [String] {
        if item.ref.kind == .targets { return [item.ref.path] }
        // An unsized dependency folder is still cleanable by hand: Clean's
        // sheet measures what it frees when it is confirmed.
        return item.buildOutputs.filter {
            $0.fromPackageCache != true && ($0.allocated > 0 || $0.notSized == true)
        }
        .map { item.ref.path + "/" + $0.relativePath }
    }

    /// The folder whose processes keep a row's build output: the worktree or
    /// checkout it is in. A cargo target root is its own.
    static func cleanHolder(_ item: DiskItem) -> String? {
        item.ref.kind == .targets ? nil : item.ref.path
    }

    /// The leftovers root a pattern row belongs to, if it is one.
    func leftoversRoot(_ item: DiskItem) -> DiskRoot? {
        guard item.ref.memberCount > 0, let root = roots.rowPath(for: item.ref.path)?.root,
            !root.patterns.isEmpty
        else { return nil }
        return root
    }

    /// The action button pressed: read everything for this row now, off the
    /// main thread, then show the confirm or the refusal.
    func ask(_ item: DiskItem) {
        guard !isPinned, !busy else { return }
        // A leftover group from the cache has no member list yet.
        guard item.ref.membersLoaded else { return }
        if let kept = keptTombstone(item) {
            // Off the main thread: what Delete would make unreachable.
            busy = true
            let actions = liveActions
            Task {
                let history = await Task.detached(priority: .userInitiated) {
                    actions.keptHistoryOnly(kept.path)
                }.value
                busy = false
                sheet = .kept(item, kept, refusals: [], historyOnly: history)
            }
            return
        }
        busy = true
        let actions = liveActions
        if let tool = DiskToolCache.of(item.ref, roots: roots) {
            Task {
                let refusals = await Task.detached(priority: .userInitiated) {
                    actions.checkCleanCache(item.id, tool: tool)
                }.value
                sheet = .cacheClean(item, tool, refusals: refusals)
                busy = false
            }
            return
        }
        let worktree = Self.isWorktree(item, roots: roots)
        let folders = Self.cleanFolders(item)
        let holder = Self.cleanHolder(item)
        let leftovers = leftoversRoot(item)
        let age = leftoverAge
        Task {
            let sheet: DiskSheet = await Task.detached(priority: .userInitiated) {
                if let root = leftovers {
                    let members = item.ref.members
                    let checked = actions.checkLeftovers(members, root: root, minimumAge: age)
                    let eligible = members.filter { checked[$0]?.isEmpty ?? false }
                    return .leftovers(item, eligible: eligible, staying: members.count - eligible.count)
                }
                let clean = { (kept: DiskRemoveCheck?) in
                    DiskSheet.clean(
                        item, folders.map { ($0, actions.checkClean($0, holder: holder)) }, kept: kept)
                }
                guard worktree else { return clean(nil) }
                let check = actions.checkRemove(item.id)
                if check.removable { return .remove(item, check) }
                // Its build output may go while the worktree stays, when the
                // processes were read and nothing holds the worktree.
                let read = !check.refusals.contains {
                    if case .blind = $0 { return true } else { return false }
                }
                if !folders.isEmpty, read, check.owners.isEmpty { return clean(check) }
                return .refused(item, check)
            }.value
            if case .remove(_, let check) = sheet { removeChecks[item.id] = check }
            if case .refused(_, let check) = sheet { removeChecks[item.id] = check }
            self.sheet = sheet
            busy = false
        }
    }

    /// The confirm pressed: each delete reads everything again inside
    /// DiskActions, off the main thread; whatever it refuses is shown.
    func confirm() {
        guard let sheet, !isPinned, !busy else { return }
        self.sheet = nil
        busy = true
        let actions = liveActions
        let holder: String?
        let root: DiskRoot?
        switch sheet {
        case .clean(let item, _, _):
            holder = Self.cleanHolder(item)
            root = nil
        case .leftovers(let item, _, _):
            holder = nil
            root = leftoversRoot(item)
        default:
            holder = nil
            root = nil
        }
        let age = leftoverAge
        let folders = roots.roots.map(\.path)
        let done: @Sendable (DiskActivity) -> Void = { entry in
            Task { @MainActor [weak self] in self?.finished(entry) }
        }
        Task {
            let refused: DiskSheet? = await Task.detached(priority: .userInitiated) {
                switch sheet {
                case .remove(let item, let shown):
                    let after = actions.remove(item.id, shown: shown, automatic: false, onLogged: done)
                    return after.removable ? nil : .refused(item, after)
                case .clean(let item, let folders, let kept):
                    var results: [(String, [DiskRefusal])] = []
                    for (folder, refusals) in folders where refusals.isEmpty {
                        results.append(
                            (folder, actions.clean(folder, holder: holder, automatic: false, onLogged: done)))
                    }
                    return results.allSatisfy(\.1.isEmpty) ? nil : .clean(item, results, kept: kept)
                case .leftovers(let item, let eligible, _):
                    guard let root else { return nil }
                    let results = actions.deleteLeftovers(
                        eligible, root: root, minimumAge: age, automatic: false, onLogged: done)
                    let stayed = results.values.filter { !$0.isEmpty }.count
                    return stayed == 0 ? nil : .leftovers(item, eligible: [], staying: stayed)
                case .kept(let item, let kept, _, _):
                    let refusals = actions.deleteKept(kept.path, roots: folders, onLogged: done)
                    return refusals.isEmpty ? nil : .kept(item, kept, refusals: refusals)
                case .cacheClean(let item, let tool, let shown):
                    guard shown.isEmpty else { return nil }
                    let refusals = actions.cleanCache(item.id, tool: tool, onLogged: done)
                    return refusals.isEmpty ? nil : .cacheClean(item, tool, refusals: refusals)
                case .refused:
                    return nil
                }
            }.value
            busy = false
            if let refused { self.sheet = refused }
        }
    }

    /// Move back on a kept tombstone's sheet: to its name, or a free one
    /// beside it; nothing is deleted.
    func moveBack(_ kept: DiskKeptTombstone) {
        guard !isPinned, !busy else { return }
        sheet = nil
        busy = true
        let actions = liveActions
        Task {
            let (to, refusals) = await Task.detached(priority: .userInitiated) {
                actions.moveBackKept(kept.path)
            }
            .value
            busy = false
            if to != nil {
                self.kept.removeAll { $0.path == kept.path }
                refreshRows()
            }
            if !refusals.isEmpty { sheet = .kept(Self.row(kept), kept, refusals: refusals) }
        }
    }

    private func finished(_ entry: DiskActivity) {
        lastActivity = entry
        readWeekFreed()
        removeChecks[entry.path] = nil
        if kept.contains(where: { $0.original == entry.path }) {
            kept.removeAll { $0.original == entry.path }
            refreshRows()
        }
        let row = roots.rowPath(for: entry.path)?.row ?? entry.path
        scanner?.rescan([row])
        volume = DiskVolume.readAvailable(NSHomeDirectory())
    }
}

/// What is drawn over the Disk tab after an action button: a confirm with
/// what was checked, or the reasons it stays.
enum DiskSheet: Equatable {
    case remove(DiskItem, DiskRemoveCheck)
    case refused(DiskItem, DiskRemoveCheck)
    /// Each build folder with what refuses it (empty: it goes). `kept` is the
    /// worktree's own check when the worktree itself stays.
    case clean(DiskItem, [(String, [DiskRefusal])], kept: DiskRemoveCheck?)
    case leftovers(DiskItem, eligible: [String], staying: Int)
    /// A tombstone kept aside: a confirm, or (with refusals) why it stays.
    /// `historyOnly`: commits only its reflog reaches (nil: unknown).
    case kept(DiskItem, DiskKeptTombstone, refusals: [DiskRefusal], historyOnly: Int? = 0)
    /// A cache its own tool cleans: a confirm, or (with refusals) why not now.
    case cacheClean(DiskItem, DiskToolCache, refusals: [DiskRefusal])

    static func == (a: DiskSheet, b: DiskSheet) -> Bool {
        switch (a, b) {
        case (.remove(let x, let c), .remove(let y, let d)), (.refused(let x, let c), .refused(let y, let d)):
            return x == y && c == d
        case (.clean(let x, let f, let k), .clean(let y, let g, let l)):
            return x == y && k == l && f.map(\.0) == g.map(\.0) && f.map(\.1) == g.map(\.1)
        case (.leftovers(let x, let e, let s), .leftovers(let y, let f, let t)):
            return x == y && e == f && s == t
        case (.kept(let x, let k, let r, let h), .kept(let y, let l, let s, let i)):
            return x == y && k == l && r == s && h == i
        case (.cacheClean(let x, let t, let r), .cacheClean(let y, let u, let s)):
            return x == y && t == u && r == s
        default: return false
        }
    }
}

/// The Disk tab, read only: what takes the disk, by root, largest first
/// (`docs/design/disk-tab-mockup.html`, scenes 1 to 3). Remove and Clean come
/// with the safety checks; their column is reserved here at its worst case so
/// adding them moves nothing.
struct DiskTabV4: View {
    @ObservedObject var controller: DiskController
    var snapshotMode = false
    var isActive = true
    @State var expanded: String?
    @State var filter: DiskRootKind?
    @State var showAll = false
    /// Paths under it are written `~/...`; the render harness passes its fixture home.
    var home = NSHomeDirectory()

    /// Fixed columns, sized from their worst cases ("999.9 GB", "11mo", "Remove").
    static let sizeColumn = V4.diskSizeColumn
    static let ageColumn = V4.diskAgeColumn
    static let actionColumn = V4.diskActionColumn
    static let rowsShown = V4.diskRowsShown
    /// A closed row's exact height: 6 + 24 + 3 + 17 + 4 + 2 + 6, so the
    /// list's viewport is eight rows to the point.
    static let rowHeight = V4.diskRowHeight

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headline
            diskBar
            rootFilter
            list
        }
        .onAppear { if !snapshotMode { controller.setSelected(isActive) } }
        .onChange(of: isActive) { active in
            guard !snapshotMode else { return }
            controller.setSelected(active)
        }
        .onDisappear { if !snapshotMode { controller.setSelected(false) } }
        // Over the list, never in it: opening a confirm moves no row.
        .overlay { if let sheet = controller.sheet { DiskSheetView(controller: controller, sheet: sheet) } }
        .overlay { if controller.showingActivity { DiskActivityView(controller: controller, now: now) } }
    }

    // MARK: Values

    private var now: Date { snapshotMode ? DiskTabV4.snapshotNow : Date() }
    static let snapshotNow = Date(timeIntervalSince1970: 1_797_000_000)

    private var byID: [String: DiskItem] {
        Dictionary(controller.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private var ordered: [DiskItem] {
        let rows = byID
        return controller.order.ids.compactMap { rows[$0] }.filter { filter == nil || $0.ref.kind == filter }
    }

    private var totals: [DiskRootKind: Int64] { DiskTab.totals(controller.items) }
    private var firstFillDone: Bool { controller.order.bySize }
    private var sizedCount: Int { DiskTab.counted(controller.items).filter { $0.size != nil }.count }

    // MARK: Headline

    private var headline: some View {
        let total = filter.map { totals[$0] ?? 0 } ?? totals.values.reduce(0, +)
        let lines = DiskTab.headlineLines(controller.items.filter { filter == nil || $0.ref.kind == filter })
        return HStack(alignment: .bottom, spacing: V4.diskHeadGap) {
            Text(DiskTab.sizeText(total))
                .font(V4.font(V4.diskBigSize, .bold))
                .foregroundStyle(total == 0 ? Tok.dim : Tok.ink)
                .fixedSize()
                .frame(minWidth: V4.diskBigMinWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: V4.diskHeadLineGap) {
                Text(lines.label)
                    .font(V4.font(V4.diskLabSize))
                    .foregroundStyle(Tok.dim)
                Text(lines.detail)
                    .font(V4.font(V4.diskLabSmallSize))
                    .foregroundStyle(Tok.mute)
            }
            Spacer(minLength: 0)
            if let volume = controller.volume {
                VStack(alignment: .trailing, spacing: V4.diskHeadLineGap) {
                    (Text(DiskTab.shortSizeText(volume.free)).foregroundColor(Tok.ink).fontWeight(.semibold)
                        + Text(" free").foregroundColor(Tok.mute))
                    Text("of \(DiskTab.shortSizeText(volume.total))").foregroundStyle(Tok.mute)
                }
                .font(V4.font(V4.diskFreeSize))
            }
        }
        .lineLimit(1)
        .frame(height: V4.diskHeadHeight, alignment: .bottom)
        .padding(.horizontal, V4.diskHeadMarginSide)
        .padding(.bottom, V4.diskHeadMarginBottom)
    }

    /// Disk used per root, against the whole volume; during the first fill,
    /// the share of rows sized, in the same 8 pt box.
    private var diskBar: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                if firstFillDone, let volume = controller.volume, volume.total > 0 {
                    ForEach(DiskRootKind.allCases, id: \.self) { kind in
                        Self.color(kind).frame(
                            width: proxy.size.width * CGFloat(totals[kind] ?? 0) / CGFloat(volume.total))
                    }
                } else {
                    let all = max(DiskTab.counted(controller.items).count, 1)
                    Tok.info.frame(width: proxy.size.width * CGFloat(sizedCount) / CGFloat(all))
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: V4.diskBarHeight)
        .background(Tok.ink.opacity(firstFillDone ? V4.diskBarTrackAlpha : V4.diskBarProgressTrackAlpha))
        .clipShape(RoundedRectangle(cornerRadius: V4.diskBarRadius))
        .padding(.horizontal, V4.diskHeadMarginSide)
        .padding(.bottom, V4.diskHeadMarginBottom)
    }

    private var rootFilter: some View {
        HStack(spacing: V4.diskRootsGap) {
            filterCell(nil, title: "All", width: V4.diskRootAllWidth)
            ForEach(DiskRootKind.allCases, id: \.self) { kind in
                filterCell(kind, title: Self.title(kind), width: nil)
            }
        }
        .padding(V4.diskRootsPadding)
        .background(
            RoundedRectangle(cornerRadius: V4.diskRootsRadius).fill(Tok.ink.opacity(V4.diskRootsFillAlpha))
        )
        .padding(.bottom, V4.diskRootsMarginBottom)
    }

    private func filterCell(_ kind: DiskRootKind?, title: String, width: CGFloat?) -> some View {
        let on = filter == kind
        let bytes = kind.map { totals[$0] ?? 0 } ?? totals.values.reduce(0, +)
        return Button {
            filter = kind
            showAll = false
        } label: {
            VStack(spacing: V4.diskRootLineGap) {
                HStack(spacing: V4.diskRootNameGap) {
                    if let kind {
                        RoundedRectangle(cornerRadius: V4.diskSwatchRadius).fill(Self.color(kind)).frame(
                            width: V4.diskSwatch, height: V4.diskSwatch)
                    }
                    Text(title).font(V4.font(V4.diskRootNameSize, .semibold)).foregroundStyle(
                        on ? Tok.ink : Tok.dim)
                }
                Text(DiskTab.shortSizeText(bytes)).font(V4.font(V4.diskRootSizeSize)).foregroundStyle(
                    Tok.mute)
            }
            .lineLimit(1)
            .frame(maxWidth: width == nil ? .infinity : width)
            .frame(width: width, height: V4.diskRootHeight)
            .background(
                RoundedRectangle(cornerRadius: V4.diskRootRadius).fill(
                    on ? Tok.ink.opacity(V4.diskRootSelectedAlpha) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    // MARK: The list

    private var list: some View {
        let rows = ordered
        let shown = showAll ? rows : Array(rows.prefix(Self.rowsShown))
        let largest = max(rows.compactMap(\.size).max() ?? 1, 1)
        let viewport = CGFloat(min(max(rows.count, 1), Self.rowsShown)) * Self.rowHeight
        let body = VStack(alignment: .leading, spacing: 0) {
            ForEach(shown) { item in
                row(item, largest: largest)
                Divider().overlay(Tok.cardLine)
            }
        }
        return VStack(alignment: .leading, spacing: 0) {
            columnHeader(count: rows.count)
            Group {
                if snapshotMode {
                    // Each row at its own height, the viewport cutting what is past it.
                    body.fixedSize(horizontal: false, vertical: true)
                        .frame(height: viewport, alignment: .top).clipped()
                } else {
                    ScrollView { body }.frame(height: viewport)
                }
            }
            if rows.count > Self.rowsShown {
                Button {
                    showAll.toggle()
                } label: {
                    HStack(spacing: V4.diskMoreGap) {
                        Image(systemName: showAll ? "chevron.up" : "chevron.down").font(
                            .system(size: V4.diskMoreGlyph))
                        Text(showAll ? "Show fewer" : "Show \(rows.count - Self.rowsShown) more")
                    }
                    .font(V4.font(V4.diskMoreSize, .semibold))
                    .foregroundStyle(Tok.dim)
                    .frame(maxWidth: .infinity, minHeight: V4.diskMoreHeight)
                    .overlay(RoundedRectangle(cornerRadius: V4.diskMoreRadius).strokeBorder(Tok.cardLine))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, V4.diskMoreTop)
            }
        }
        .padding(.horizontal, V4.diskListPaddingSide)
        .padding(.vertical, V4.diskListPaddingV)
        .background(RoundedRectangle(cornerRadius: V4.cardRadius).fill(Tok.cardFill))
        .overlay(RoundedRectangle(cornerRadius: V4.cardRadius).strokeBorder(Tok.cardLine))
    }

    private func columnHeader(count: Int) -> some View {
        HStack(spacing: V4.diskColumnGap) {
            Text("\(count) · \(firstFillDone ? "by size" : "by touched")")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("size").frame(width: Self.sizeColumn, alignment: .trailing)
            Text("touched").frame(
                width: Self.ageColumn + Self.actionColumn + V4.diskColumnGap, alignment: .leading)
        }
        .font(V4.font(V4.diskColumnHeadSize, .bold))
        .tracking(V4.diskColumnHeadTracking)
        .textCase(.uppercase)
        .foregroundStyle(Tok.mute)
        .lineLimit(1)
        .padding(.bottom, V4.diskColumnHeadPaddingBottom)
    }

    private func row(_ item: DiskItem, largest: Int64) -> some View {
        let open = expanded == item.id
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: V4.diskColumnGap) {
                HStack(spacing: V4.diskNameGap) {
                    RoundedRectangle(cornerRadius: V4.diskSwatchRadius).fill(Self.color(item.ref.kind)).frame(
                        width: V4.diskSwatch, height: V4.diskSwatch)
                    Text(displayName(item))
                        .font(V4.font(V4.diskNameSize, .semibold))
                        .foregroundStyle(Tok.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                sizeCell(item).frame(width: Self.sizeColumn, alignment: .trailing)
                Text(DiskTab.ageText(since: item.touched, now: now))
                    .font(V4.font(V4.diskAgeSize))
                    .foregroundStyle(Tok.mute)
                    .frame(width: Self.ageColumn, alignment: .trailing)
                // One fixed slot whatever it holds: Remove, Kept, Clean or nothing.
                actionCell(item).frame(width: Self.actionColumn, height: V4.diskActionHeight)
            }
            HStack(spacing: V4.diskLine2Gap) {
                ForEach(chips(item), id: \.text) { chip in
                    chipView(chip)
                }
                Text(why(item))
                    .font(V4.font(V4.diskWhySize))
                    .foregroundStyle(Tok.mute)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(height: V4.diskLine2Height)
            .padding(.leading, V4.diskIndent)
            .padding(.top, V4.diskLine2Top)
            GeometryReader { proxy in
                Self.color(item.ref.kind).opacity(V4.diskFillAlpha)
                    .frame(width: proxy.size.width * Self.share(item.size, of: largest))
            }
            .frame(height: V4.diskFillHeight)
            .background(Tok.ink.opacity(V4.diskFillTrackAlpha))
            .padding(.leading, V4.diskIndent)
            .padding(.top, V4.diskFillTop)
            if open { inside(item) }
        }
        .padding(.vertical, V4.diskRowPaddingV)
        .frame(minHeight: Self.rowHeight, maxHeight: open ? nil : Self.rowHeight, alignment: .top)
        .background(open ? Tok.ink.opacity(V4.diskOpenAlpha) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { expanded = open ? nil : item.id }
    }

    @ViewBuilder
    private func sizeCell(_ item: DiskItem) -> some View {
        if let size = item.size {
            Text(DiskTab.sizeText(size)).font(V4.font(V4.diskSizeTextSize)).foregroundStyle(Tok.ink)
                .lineLimit(1)
        } else if item.ref.linkTarget != nil {
            Text("link").font(V4.font(V4.diskAgeSize)).foregroundStyle(Tok.mute)
        } else {
            RoundedRectangle(cornerRadius: V4.diskSkeletonRadius).fill(Tok.ink.opacity(V4.diskSkeletonAlpha))
                .frame(width: V4.diskSkeletonWidth, height: V4.diskSkeletonHeight)
        }
    }

    // MARK: Inside an opened row

    private func inside(_ item: DiskItem) -> some View {
        let builds = item.buildOutputs.filter { $0.fromPackageCache != true }
        let buildBytes = builds.reduce(0) { $0 + $1.allocated }
        let source = item.sourceEstimate ?? 0
        let rest = max((item.size ?? 0) - buildBytes - source, 0)
        let scale = max(item.size ?? 1, 1)
        var lines: [(key: String, detail: String, bytes: Int64?)] = item.buildOutputs.map { output in
            let line = DiskTab.buildLine(output)
            return (output.relativePath + "/", line.detail, line.bytes)
        }
        if item.sourceEstimate != nil {
            lines.append(("source", "tracked files, git index estimate", source))
        }
        if item.sourceEstimate != nil || !builds.isEmpty {
            lines.append(("everything else", ".git and untracked", rest))
        }
        return VStack(alignment: .leading, spacing: V4.diskInsideGap) {
            ForEach(lines, id: \.key) { line in
                HStack(spacing: V4.diskColumnGap) {
                    (Text(line.key).font(V4.mono(V4.diskInsideKeySize)).foregroundColor(Tok.ink)
                        + Text("  " + line.detail).font(V4.font(V4.diskInsideDetailSize)).foregroundColor(
                            Tok.mute))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    GeometryReader { proxy in
                        Self.color(item.ref.kind)
                            .frame(width: proxy.size.width * Self.share(line.bytes, of: scale))
                    }
                    .frame(width: V4.diskInsideBarWidth, height: V4.diskInsideBarHeight)
                    .background(Tok.ink.opacity(V4.diskInsideTrackAlpha))
                    .clipShape(RoundedRectangle(cornerRadius: V4.diskInsideBarRadius))
                    Text(line.bytes.map(DiskTab.sizeText) ?? "-")
                        .font(V4.font(V4.diskInsideValueSize))
                        .foregroundStyle(Tok.ink)
                        .frame(width: Self.sizeColumn, alignment: .trailing)
                }
            }
            Text(facts(item))
                .font(V4.font(V4.diskFactsSize))
                .foregroundStyle(Tok.mute)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: V4.diskRowActionsGap) {
                if item.ref.linkTarget == nil, controller.freed[item.id] == nil {
                    V4Button(
                        title: controller.measuring.contains(item.id) ? "Measuring…" : "Measure freed",
                        help: "Walks the folder once and counts what deleting it would give back."
                    ) { controller.measureFreed(item) }
                }
                V4Button(title: "Reveal") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.ref.path)])
                }
            }
        }
        .padding(.leading, V4.diskIndent)
        .padding(.top, V4.diskInsideTop)
    }

    private func facts(_ item: DiskItem) -> String {
        var parts = [tilde(item.ref.path)]
        if let scanned = item.scannedAt {
            let how: String
            switch item.method {
            case .walk?: how = "Sized by a walk"
            case .walkCapped?: how = "Sized by a walk that stopped early, so at least this"
            default: how = "Sized by one directory-stats call"
            }
            parts.append("\(how), \(DiskTab.ageText(since: scanned, now: now)) ago")
        }
        if let freed = controller.freed[item.id] {
            parts.append("Deleting it frees \(DiskTab.sizeText(freed)), measured")
        }
        if let error = controller.freedError[item.id] {
            parts.append("Measuring what it frees failed: \(error)")
        }
        return parts.joined(separator: ". ") + "."
    }

    // MARK: Words

    private func displayName(_ item: DiskItem) -> String {
        guard controller.roots.isRest(item.ref) else { return item.ref.name }
        return "other in " + (item.ref.path as NSString).lastPathComponent
    }

    fileprivate struct Chip {
        let text: String
        var role: V4Pill.Role = .neutral
        /// Dashed and muted: a state still to be learned, or a figure that is an estimate.
        var pending = false
    }

    private func chips(_ item: DiskItem) -> [Chip] {
        var out: [Chip] = []
        if item.ref.linkTarget != nil { return [Chip(text: "link", role: .neutral)] }
        if controller.keptTombstone(item) != nil { return [Chip(text: "kept aside", role: .warn)] }
        switch item.ref.kind {
        case .worktrees:
            if let check = controller.removeChecks[item.id] {
                return Array((gitChips(check) + forecast(item)).prefix(3))
            }
            out.append(Chip(text: "worktree", role: .neutral))
        case .checkouts: out.append(Chip(text: "checkout", role: .neutral))
        case .targets: out.append(Chip(text: "build output", role: .neutral))
        case .caches:
            if controller.roots.isRest(item.ref) {
                out.append(Chip(text: "other", role: .neutral))
            } else {
                out.append(Chip(text: item.ref.memberCount > 0 ? "leftovers" : "cache", role: .neutral))
            }
        }
        if item.sourceEstimate != nil { out.append(Chip(text: "estimate", pending: true)) }
        if DiskTab.sizeIsAtLeast(item) { out.append(Chip(text: "at least", role: .warn)) }
        out += forecast(item)
        return out
    }

    private func why(_ item: DiskItem) -> String {
        if let target = item.ref.linkTarget { return "→ " + tilde(target) }
        if let freed = controller.freed[item.id] { return "frees \(DiskTab.sizeText(freed))" }
        if controller.roots.isRest(item.ref) { return "everything else here, folders under 1 GB" }
        if item.ref.memberCount > 0 { return "\(item.ref.memberCount) folders" }
        if let largest = item.buildOutputs.filter({ $0.fromPackageCache != true }).first,
            largest.allocated > 0
        {
            return "\(largest.relativePath)/ \(DiskTab.sizeText(largest.allocated))"
        }
        if let source = item.sourceEstimate { return "tracked files about \(DiskTab.sizeText(source))" }
        return ""
    }

    func tilde(_ path: String) -> String {

        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    static func title(_ kind: DiskRootKind) -> String {
        switch kind {
        case .worktrees: return "Worktrees"
        case .checkouts: return "Checkouts"
        case .targets: return "Targets"
        case .caches: return "Caches"
        }
    }

    /// Root identity colours, never a status hue (the mockup's `--root-*`).
    static func color(_ kind: DiskRootKind) -> Color {
        switch kind {
        case .worktrees: return Color(red: 0x6a / 255, green: 0xa9 / 255, blue: 0xff / 255)
        case .checkouts: return Color(red: 0xc7 / 255, green: 0x9a / 255, blue: 0xe8 / 255)
        case .targets: return Color(red: 0xe3 / 255, green: 0x9a / 255, blue: 0x6b / 255)
        case .caches: return Color(red: 0x8f / 255, green: 0xa0 / 255, blue: 0xb3 / 255)
        }
    }
}

extension DiskTabV4 {
    /// The mockup's `.chip`: 9.5 pt bold caps, smaller than a `V4Pill`, so
    /// two of them and a reason fit the row's second line.
    fileprivate func chipView(_ chip: Chip) -> some View {
        Text(chip.text.uppercased())
            .font(V4.font(V4.diskChipSize, .bold))
            .tracking(V4.diskChipTracking)
            .foregroundStyle(chip.pending ? Tok.mute : chip.role.tint)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, V4.diskChipPaddingH)
            .frame(height: V4.diskChipHeight)
            .overlay(
                RoundedRectangle(cornerRadius: V4.diskChipRadius)
                    .strokeBorder(
                        chip.pending ? Tok.cardLine : chip.role.border,
                        style: StrokeStyle(
                            lineWidth: V4.diskChipBorder,
                            dash: chip.pending ? [V4.diskChipDash, V4.diskChipDash] : [])))
    }
}

extension DiskTabV4 {
    /// A bar's share of its scale; nothing measured draws nothing.
    fileprivate static func share(_ bytes: Int64?, of scale: Int64) -> CGFloat {
        guard let bytes, scale > 0 else { return .zero }
        return CGFloat(bytes) / CGFloat(scale)
    }
}

extension DiskTabV4 {
    /// The mockup's chips for a worktree whose checks were read: MERGED or
    /// UNMERGED, CLEAN or DIRTY, and IN USE first when something live is inside.
    fileprivate func gitChips(_ check: DiskRemoveCheck) -> [Chip] {
        var out: [Chip] = []
        if !check.owners.isEmpty { out.append(Chip(text: "in use", role: .info)) }
        if check.refusals.contains(where: { if case .blind = $0 { return true } else { return false } }) {
            out.append(Chip(text: "unreadable", role: .warn))
        }
        out.append(check.merged == nil ? Chip(text: "unmerged") : Chip(text: "merged", role: .ok))
        out.append(check.dirty.isEmpty ? Chip(text: "clean", role: .ok) : Chip(text: "dirty", role: .warn))
        return out
    }

    /// The row's one action (``DiskTab/rowAction(worktree:check:cleanable:leftovers:kept:)``):
    /// Clean for a cache its own tool cleans (``DiskToolCache``), nothing for
    /// any other cache or "other" (shown only, never deleted).
    @ViewBuilder
    fileprivate func actionCell(_ item: DiskItem) -> some View {
        let action = DiskTab.rowAction(
            worktree: DiskController.isWorktree(item, roots: controller.roots),
            check: controller.removeChecks[item.id],
            cleanable: (!DiskController.cleanFolders(item).isEmpty && item.ref.kind != .caches)
                || DiskToolCache.of(item.ref, roots: controller.roots) != nil,
            leftovers: controller.leftoversRoot(item) != nil,
            kept: controller.keptTombstone(item) != nil)
        if let action {
            actionButton(
                action.title, style: action == .remove ? .remove : action == .kept ? .held : .clean, item)
        }
    }

    fileprivate enum ActionStyle { case remove, clean, held }

    fileprivate func actionButton(_ title: String, style: ActionStyle, _ item: DiskItem) -> some View {
        Button {
            controller.ask(item)
        } label: {
            Text(title)
                .font(V4.font(V4.diskActionSize, .semibold))
                .foregroundStyle(style == .remove ? Tok.spent : style == .held ? Tok.mute : Tok.ink)
                .lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: V4.diskActionRadius)
                        .fill(style == .held ? Color.clear : Tok.ink.opacity(V4.diskActionFillAlpha))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: V4.diskActionRadius)
                        .strokeBorder(
                            style == .remove ? Tok.spent.opacity(V4.dangerBorderAlpha) : Tok.cardLine,
                            style: StrokeStyle(
                                lineWidth: V4.diskChipBorder,
                                dash: style == .held ? [V4.diskChipDash, V4.diskChipDash] : []))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // A leftover group from the cache lists its members at the first
        // refresh: until then its button is there (no shift) and does nothing.
        .disabled(controller.busy || !item.ref.membersLoaded)
        .help(
            !item.ref.membersLoaded
                ? "Reading what is in it" : style == .held ? "Why it stays" : "\(title) \(item.ref.name)")
    }
}

extension DiskTabV4 {
    /// What automatic cleaning will do to this row: "auto-clean in 2d",
    /// "due", "due · paused", in a dashed chip, from the rules and the row's
    /// own idle signal.
    fileprivate func forecast(_ item: DiskItem) -> [Chip] {
        guard let rules = controller.settings?.rules,
            let note = DiskCleaningPlan.forecast(item, rules: rules, now: now)
        else { return [] }
        return [Chip(text: note, pending: true)]
    }
}
