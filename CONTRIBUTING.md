# Contributing to tcr

Thanks for looking at this. `tcr` is a rotating Anthropic API proxy that runs on a developer's own
machine and holds live OAuth credentials for real accounts, so a few of the rules below are stricter
than you might expect from a project this size. Each one is here because something went wrong once,
and the reasoning is given rather than asserted. If a rule looks like ceremony, read the paragraph
under it before working around it.

If you are an AI agent working in this repository, read [CLAUDE.md](CLAUDE.md) as well; it carries the
same rules at more depth plus the operational hazards of working next to a live proxy.

## The two things to read before your first commit

**This repository is public.** Everything you commit is world-readable the moment it is pushed, and
history on a public repo cannot be un-published: removing a secret requires rewriting a protected
branch, and every fork and clone keeps its own copy regardless. So: no OAuth access or refresh
tokens, no proxy API key, no real account emails, no organization or account UUIDs, no real workspace
names. None of it belongs in code, in fixtures, in tests, in commit messages, or in PR titles or
bodies. Use obviously-fake values (`alice@example.com`, `11111111-1111-...`); the existing tests
already do, so follow them. The live config at `~/.config/tcr.json` holds working credentials
for real accounts: never copy it into the repo, never paste its contents anywhere, and never point a
test at it. Tests write their own temp-file configs.

**There is probably a live proxy running.** A `tcr` server may be serving real traffic on
`127.0.0.1:3456` with active Claude Code sessions pointed at it. Never restart, kill or signal it
unless you were explicitly asked to. Anthropic's prompt cache is per-account, so a session that comes
back on a different account pays a full cold prefix. A restart is the single most expensive event in
this system, and it is a human's choice made at a quiet moment, not a step in your workflow.
Building is safe; see the note on `cp` below for the one build-adjacent thing that is not.

## Getting set up

**Fork first, unless you already have push access.** Only a handful of collaborators can push
branches to this repository; everyone else contributes from a fork, which is a full copy under your
own account that you have write access to. This is the normal path, not a lesser one — you do not
need any permission here to open a pull request, and asking for push access is not the way in. The
mechanics of turning that fork into a pull request are under
[Pull requests and CI](#pull-requests-and-ci).

```sh
# From a fork (most people): press "Fork" on the repository page first.
git clone https://github.com/<your-username>/tcr
cd tcr
git remote add upstream https://github.com/dhkts1/tcr

# With push access: clone this repository directly.
git clone https://github.com/dhkts1/tcr
cd tcr
```

Either way, before you touch anything:

```sh
git config core.hooksPath .githooks      # do this before your first commit
brew install gitleaks                    # required; non-macOS instructions below
cargo build --release
```

**Clone with full history.** A `--depth 1` clone builds the Rust binary fine but **cannot build the
macOS app at all**, and that is deliberate. `apps/macos/scripts/build-tcrbar.sh:107-133` refuses when
`git rev-parse --is-shallow-repository` is true, because `CFBundleVersion` is `git rev-list --count
HEAD`, the commits the clone actually has, which is `1` in a shallow clone. That is numerically lower
than any full-clone build, and macOS reads a decreasing `CFBundleVersion` as a downgrade:
LaunchServices can keep preferring the older copy and updaters conclude there is nothing to install.
The build would report success while shipping a version that goes backwards, so it fails loudly
instead. If you hit it: `git fetch --unshallow`.

**`gitleaks` is required, not optional.** The pre-commit hook refuses to run without it, because a
secret scan that silently does not run is worse than no secret scan: the commit succeeds and nothing
ever suggests the gate was skipped. Install it with `brew install gitleaks` on macOS, or from
[the project's install instructions](https://github.com/gitleaks/gitleaks#installing) elsewhere. If
you genuinely cannot install it and have read your own diff carefully,
`TCR_ALLOW_MISSING_GITLEAKS=1 git commit ...` is the documented, deliberate opt-out; it announces
itself in the hook output. `--no-verify` also works and skips every gate, which is usually not what
you want.

### Finding the binary you just built

`<repo>/target/release/tcr` is frequently **not** where the build landed. `CARGO_TARGET_DIR` redirects
cargo's output, and many environments here set it, which leaves a stale orphan binary at the path you
expected. Installing it silently ships old code, and every "the fix is live" claim afterwards is
false. Resolve the real path instead:

```sh
cargo metadata --format-version 1 --no-deps | jq -r .target_directory
```

### Installing it onto your PATH

Use the script. Never `cp`.

```sh
scripts/install-cli.sh          # defaults to ~/.local/bin/tcr
```

`cp` onto a path something is currently executing is an in-place, same-inode rewrite of a live
executable. macOS answers by SIGKILLing every later `exec` of it with `Code Signature Invalid`; on
2026-08-06 that produced 25 crash reports in a 27-second window from exactly this pattern. Note that
`codesign -v` returns 0 on the affected file (the artifact is fine, the kernel's cached signature is
stale), so nothing you can run afterwards detects it. `install-cli.sh` stages the binary in the
destination's own directory and `rename(2)`s it into place, which is atomic and gives the destination
a new inode, so already-running processes keep their bytes. It also resolves the source from `cargo
metadata` (see above) and checks the binary's embedded `TCR_BUILD_SHA` against `HEAD`, so it will not
quietly install a stale build.

## Git hooks

`git config core.hooksPath .githooks` enables two hooks. They are not optional local nicety; CI
mirrors several of them, and one of them is the only thing standing between a token and a public
repository.

| Hook | What it does |
| --- | --- |
| `pre-commit` | Secret scan (gitleaks, on staged changes only), public-disclosure scan, `cargo fmt --check`, `swift-format lint --strict`, release-version gate, design-token staleness gate. |
| `pre-merge-commit` | Runs `pre-commit`. Git runs this hook and not `pre-commit` when a merge creates a commit, so without it every gate above was blind to a merge. |
| `pre-push` | Public-disclosure scan over the commits actually being pushed: their added lines **and their messages**. `git push --no-verify` to override. |

There is no post-merge rebuild any more (removed 2026-09-13): a pull no longer compiles the release binary, so `target/release/tcr` tracks the last explicit `cargo build --release` or `scripts/install-cli.sh`, not the checkout. `tcr status --json` still reports the running build's sha.

Two `pre-commit` gates are **hard failures when their tool or input is missing**: the gitleaks secret
scan (`TCR_ALLOW_MISSING_GITLEAKS=1` to override) and the private-name list at
`.githooks/private-names` (`TCR_ALLOW_MISSING_PRIVATE_NAMES=1`). Both guard against publishing
something unrecoverable. The formatting gates behave the opposite way on purpose: a missing `cargo` or
`swift-format` warns and skips, because a missing formatter costs a red CI job, which is visible and
recoverable.

`.githooks/private-names` is **local-only and gitignored**, so your clone will not have one and your
first commit will stop on it. That is not a broken checkout — a committed list of the real names
would itself be the disclosure the gate exists to prevent, so each checkout writes its own. If you
are contributing from a fork you have no such list to write, and
`TCR_ALLOW_MISSING_PRIVATE_NAMES=1 git commit ...` is the intended answer rather than a workaround;
the other five gates still run.

The disclosure scan reads **added lines only**, so pre-existing content can never block you. It rejects
absolute home paths (`/Users/<someone>/...`), real-looking email addresses, and any name listed in
`.githooks/private-names`. Synthetic users (`alice`, `bob`, `test`, `example`, `runner`, ...) and
`@example.com` / `@users.noreply.github.com` addresses are allowed, so fixtures and docs still work.

A `git worktree` of this repository is a separate checkout and does not carry the list either, so the
first commit in a fresh worktree stops the same way. Copy yours in (`cp .githooks/private-names
<worktree>/.githooks/`); it is gitignored, so the copy never goes anywhere.

The checks live in `.githooks/lib/disclosure-scan.sh` and all three hooks read them from there. Commit
time is the right first gate and cannot be the only one: it reads a diff, so it has never read a commit
**message**, and a commit made with `--no-verify`, made before a name was added to the list, or made in
a checkout whose `core.hooksPath` was never set is already in history by push time. A public repo's
history cannot be un-published. `.githooks/test-disclosure-scan.sh` holds the fixtures — a name, a home
path and a real address, each in a diff and in a message, every one of them watched being refused —
and CI runs it.

## Commits

Conventional commits, **bare type only**:

```
feat: add a thing
fix: stop the thing doing the other thing
docs: ...   refactor: ...   chore: ...   test: ...
```

A parenthesised scope (`fix(quota):`) is **rejected** by the commit gates. Put the scope in the body
of the message instead.

The release-version gate refuses a commit that changes shipped files while `Cargo.toml` still names a
version that has already been tagged and released. It is self-clearing: bump the version, stage
`Cargo.toml`, commit. Paths that install nothing (`*.md`, `docs/`, `assets/`, `.github/`,
`.githooks/`) are exempt, since a change there cannot make an artifact misreport its version.

## Pull requests and CI

`main` is protected. Changes land through a pull request with four passing checks: `ci`, `audit`,
`macos` and `plan`. No approving review is required (`required_approving_review_count` is `0`) — the
checks are the whole gate. `plan` is the easy one to overlook, because it lives in `release.yml`
(cargo-dist's `dist plan`, triggered on `pull_request`) rather than in `ci.yml`. Protection is
`strict`, so every merge puts every other open PR behind `main` until it is updated. An admin bypass exists; using it is a deliberate decision and GitHub records it
as `Bypassed rule violations` in the push output. Read that output, because a push can succeed *and*
have bypassed the rules.

### Opening one from a fork

Push the branch to your own copy — `git push origin fix/whatever`, where `origin` is your fork — and
open the pull request with the **base** set to `dhkts1/tcr` `main` and the **head** set to
your fork's branch. GitHub offers this as a "Compare & pull request" banner in the minutes after you
push; from a terminal, `gh pr create --repo dhkts1/tcr` does the same thing. Read the base
before you submit. A fresh fork's pull request form can default to your own copy as the base, which
produces a pull request from you to you — it looks completely normal and no maintainer will ever
see it.

Nothing in that sequence needs write access to this repository. The commits live in yours; the pull
request is a request that someone merge them, and merging is the only step that requires access here.

**Your checks will not start on their own, and that is deliberate.** Workflow runs from a fork wait
for a maintainer to approve them, because a pull request otherwise executes an unreviewed
contributor's code on this repository's runners the moment it is opened. So expect the checks to sit
unstarted after you open the pull request; that is the configured behaviour and not a broken
pipeline. When they do run, they get a read-only token and no repository secrets, which is why
`release-app.yml` — the workflow holding the signing and notarization credentials — is triggered by
tags alone and can never be reached from a pull request.

`.github/workflows/ci.yml` defines five jobs:

| Job | Runner | What it runs |
| --- | --- | --- |
| `ci` **(required)** | ubuntu | The gitleaks secret scan on every change, then passes only when its four parallel jobs did: `ci-lint` (`cargo fmt --all --check`, `cargo clippy --workspace --all-targets --locked -- -D warnings` and the repo's own checks), `ci-unit` and `ci-integration` (`cargo test --all --locked`, split by target so the two longest test binaries run at once), and `ci-release` (`cargo build --release --locked`) |
| `audit` **(required)** | ubuntu | `cargo audit` against `Cargo.lock`: fails on real RustSec advisories, warns on unmaintained deps |
| `macos` **(required)** | macOS | **Off unless the repository variable `MACOS_CI` is `on`; while off it is skipped, which counts as passed, so run it on a Mac before a release.** `cargo test --all --locked` again (different code paths: `src/stores/singleton/mod.rs` shells out to BSD `ps`/`lsof`, install placement relies on `rename(2)`, `$TMPDIR` is a sandbox path), the same clippy command as `ci` (only here does it compile the `#[cfg(target_os = "macos")]` code), plus `swift-format lint --strict`, `swift build` and `swift test` for the TcrBar app |
| `tsan` | ubuntu | ThreadSanitizer on nightly over the `concurrent_pacing_stress` harness and every `concurrent_lock_stress` test (the bound-token map and the usage buckets) |
| `miri` | ubuntu | UB detection over the pure leaf modules (`model::`, `account_uuid::`, `quota::`). `continue-on-error`, so it is informational rather than a gate |

`--locked` everywhere is deliberate: CI must fail rather than silently rewrite `Cargo.lock`, because
this is an auth-handling proxy and the reviewed dependency set is the one that should ship.

Clippy runs in both `ci` (Linux) and `macos`, because each OS compiles only its own side of a
`#[cfg(target_os = "macos")]` block. Clippy on a Mac never sees the Linux side: an import only macOS
code uses passes locally and fails in `ci`.
Before pushing a change that touches such code or its imports, run `scripts/linux-clippy.sh`, which
runs the same clippy command in a Docker container on the pinned toolchain and prints every hit.

Before opening a PR, read your own `git diff origin/main..HEAD`. Catch the obvious before a reviewer
or a bot does.

## Testing

Unit tests live beside the code they cover; integration tests are in `tests/` with fixtures under
`tests/fixtures/`. The Swift side has its own tests under `apps/macos/Tests`, run with `swift test`
from `apps/macos`.

Most integration test files are modules of one test crate, `tests/it/main.rs`, because every test
crate links the whole `tcr` library and one link is far cheaper than fifty. Run one file with
`cargo test --test it peer_wire::` and one test with `cargo test --test it peer_wire::<name>`. A few
files own process-wide state (a global `tracing` subscriber, the peer-lease fallback, an in-process
server) and are their own `[[test]]` in `Cargo.toml`, with the reason beside each; those still run
as `cargo test --test <file>`. `Cargo.toml` sets `autotests = false`, so a new file goes into one of
the two lists or it never builds; `every_test_file_is_a_module_here_or_its_own_test_target` in
`tests/it/main.rs` fails the suite until it does.

**A green suite is a floor, not a finish line.** Before you trust a test you just wrote, watch it
fail:

1. Break the production change it is supposed to guard.
2. Re-run the test.
3. Confirm the failure is the one you expected, not a compile error and not an unrelated assertion.
4. Restore the code.
5. Re-run, green.

A test that has only ever passed proves nothing about what it guards. When you restore the file after
this experiment, verify the *file* (`git status`, re-read the line) rather than just re-running.
`mv` preserves mtime, so a restored file can leave a stale build in place and the suite happily
re-runs the old binary.

Two related habits worth having here. An empty search result is a claim about your probe, not about
the world: run a positive control (grep for something you know is there) before concluding something
is absent. And when you claim something about how the code behaves, cite `file:line`. This codebase
documents *why* things are the way they are in module doc-comments, and several of them name the
specific bug they exist to prevent. Read the doc-comment before "fixing" what it describes.

For a change on the request path, `scripts/load-test.sh` runs the real binary against a fake
Anthropic and reports CPU per request, added latency and a flame graph per phase, without
touching a live proxy. [`docs/performance.md`](docs/performance.md) explains the numbers and
lists the figures from earlier runs to compare against.

## Where things are

| Path | What |
| --- | --- |
| `src/` | The `tcr` proxy, TUI and CLI |
| `tests/` | Integration tests and fixtures |
| `examples/load_test/` | The load-test driver and fake Anthropic behind `scripts/load-test.sh` |
| `apps/macos/` | TcrBar, the SwiftUI menu-bar app, and its build/release scripts |
| `scripts/` | `install-cli.sh`, the palette generator, and assorted analysis tools |
| `.githooks/` | `pre-commit`, `pre-merge-commit` and `pre-push`, enabled via `core.hooksPath` |
| `DESIGN.md`, `MITM-DESIGN.md` | Design rationale for the proxy and the MITM path |
| `CLAUDE.md` | The same operating rules at more depth, aimed at agents working in-tree |

## Questions

Open an issue with the [bug report](https://github.com/dhkts1/tcr/issues/new?template=bug_report.yml)
or [feature request](https://github.com/dhkts1/tcr/issues/new?template=feature_request.yml)
form. If you are reporting something involving credentials, quotas or account data, please
redact before posting; the issue tracker is as public as the repository.
