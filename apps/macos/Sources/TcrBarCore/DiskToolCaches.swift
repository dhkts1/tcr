import Foundation

/// A cache whose own tool has a command that cleans it, so the Disk tab can
/// offer Clean on its row by running that command, never by deleting the
/// folder itself. Adding a cache here is a case and its answer in each switch.
///
/// What makes a run provably safe, checked again by ``DiskActions`` when it
/// acts: the tool, asked the way it answers for itself (`go env GOCACHE`,
/// `uv cache dir`), names this very folder as its cache; the clean is then
/// pointed at that folder explicitly (`GOCACHE=`, `--cache-dir`); and the
/// tool is not using it now. Each tool's own command is what keeps anything
/// still needed: a later build or install fetches or rebuilds what went.
///
/// Left out, with why (2026-12-18):
/// - A cargo cache (the registry, or a staging folder a build script made):
///   cargo has no stable command that cleans its cache (`cargo clean gc`
///   is unstable, behind `-Z gc`).
/// - npm (`npm cache clean --force`): its cache is `~/.npm`, under no watched
///   root, so it is never a row.
/// - Apple's `com.apple.*` caches in `C/` (`gpuarchiver`, `metal`): the
///   system owns them and gives no command.
/// - Any other cache: no command is known to be its tool's own, so its row
///   stays view-only.
public enum DiskToolCache: String, Sendable {
    /// `~/Library/Caches/go-build`: `go clean -cache` deletes every entry.
    /// Go takes no lock on it, so it is not run while a `go` command runs.
    case goBuild = "go-build"
    /// `~/.cache/uv`: `uv cache prune` deletes what no environment uses. It
    /// takes uv's own lock and is never given `--force`: while another uv
    /// holds the lock it is in use, and the answer is to try later.
    case uv = "uv"

    /// The program, found on the login shell's PATH.
    public var program: String {
        switch self {
        case .goBuild: return "go"
        case .uv: return "uv"
        }
    }

    /// The question whose answer is the tool's cache folder.
    var locate: (arguments: [String], environment: [String: String]) {
        switch self {
        // A go.mod or go.work near the working folder could ask for another
        // toolchain, which `go` would download: local only.
        case .goBuild: return (["env", "GOCACHE"], ["GOTOOLCHAIN": "local"])
        case .uv: return (["cache", "dir"], [:])
        }
    }

    /// The tool's own clean, of `folder` and nothing else.
    func clean(_ folder: String) -> (arguments: [String], environment: [String: String]) {
        switch self {
        case .goBuild:
            return (["clean", "-cache"], ["GOCACHE": folder, "GOTOOLCHAIN": "local", "GOFLAGS": ""])
        case .uv:
            // uv waits for its lock up to UV_LOCK_TIMEOUT, then fails, which
            // is read as in use.
            return (
                ["cache", "prune", "--cache-dir", folder],
                ["UV_LOCK_TIMEOUT": "\(Int(Self.uvLockWait))", "UV_NO_PROGRESS": "1"]
            )
        }
    }

    /// How long uv waits for its lock before it says the cache is in use.
    static let uvLockWait: TimeInterval = 10

    /// What the confirm sheet shows will run.
    public var command: String {
        switch self {
        case .goBuild: return "go clean -cache"
        case .uv: return "uv cache prune"
        }
    }

    /// What the command takes, in a sentence for the confirm sheet.
    public var takes: String {
        switch self {
        case .goBuild: return "Deletes every cached build result; the next go build compiles again."
        case .uv: return "Deletes what no environment uses; uv downloads it again if it is needed."
        }
    }

    /// The row's tool, if it is a cache row of one: a lifted entry of a cache
    /// root named for it. Never a root's "other" row, a leftover group or a
    /// link. The name alone puts Clean on the row; pressing it asks the tool.
    public static func of(_ ref: DiskItemRef, roots: DiskRoots) -> DiskToolCache? {
        guard ref.kind == .caches, ref.memberCount == 0, ref.linkTarget == nil, !roots.isRest(ref) else {
            return nil
        }
        return DiskToolCache(rawValue: (ref.path as NSString).lastPathComponent)
    }
}
