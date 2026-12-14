import Foundation

/// What Settings states about this build and this Mac: TcrBar's marketing
/// version, its short sha, and the `tcr` it shells out to.
///
/// One value, read at one place (`SettingsDependencies.buildFacts`), so the
/// sidebar and Settings › Updates cannot read the bundle or the disk behind
/// the render harness's back. They did: `--render-settings` runs the bare
/// binary, so the sidebar read "TcrBar (development build)" and every Updates
/// render named this Mac's own `tcr` path, home folder included.
public struct SettingsBuildFacts: Sendable {
    public var version: String?
    public var sha: String?
    /// The `tcr` path as Settings › Updates names it, or the remedy when none
    /// was found. A function because the live answer walks the disk.
    public var cliPath: @Sendable () -> String

    public init(version: String?, sha: String?, cliPath: @escaping @Sendable () -> String) {
        self.version = version
        self.sha = sha
        self.cliPath = cliPath
    }

    /// The running app: the bundle's version and sha, and
    /// `TcrTool.resolve()`'s answer.
    public static var live: SettingsBuildFacts {
        SettingsBuildFacts(
            version: AppBuild.shortVersion, sha: AppBuild.gitSha,
            cliPath: {
                switch TcrTool.resolve() {
                case .success(let url): return url.path
                case .failure: return "Not found. " + TcrTool.overrideRemedy
                }
            })
    }

    /// The version every render states, panel and settings alike: release
    /// shaped, so the lines carrying it are reviewed at the width a user sees.
    public static let fixtureVersion = "1.2.32"

    /// What every `--render-settings` image states. Constants only: nothing
    /// here reads the bundle, the disk or this Mac's home folder.
    public static let renderFixture = SettingsBuildFacts(
        version: fixtureVersion, sha: "1a2b3c4", cliPath: { "/usr/local/bin/tcr" })
}
