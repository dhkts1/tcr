//! Durable account-bound-token → minting account pins: the on-disk half of
//! `Manager::bound_tokens`.
//!
//! Anthropic's API hands back several kinds of state that only the account that produced them
//! can read again. Claude Code echoes every one of them in the conversation history on every
//! later turn, so serving one of those turns from another account fails that request:
//!
//! | what the history carries | what another account answers | what Claude Code does next |
//! |---|---|---|
//! | a `server_tool_use` id (`--advisor`) | `400 Advisor tool result content could not be processed` | strips the advisor blocks and retries (`retry:advisor-strip`) |
//! | a signed `thinking` block, or a `redacted_thinking` block's `data` | `400 thinking or redacted_thinking blocks in the latest assistant message cannot be modified` | strips every thinking block and retries (`retry:thinking-signature-strip`) |
//! | a `thread.previous_message_id` naming server-side thread state | `404 No thread state was found for the requested previous_message_id` (`thread_not_found`) | replays the full history as a new thread (`retry:tether-replay`) |
//!
//! Measured over 2026-09-20..22 on one fleet, 173k upstream calls: 8,322 of the first, 170 of
//! the second, 66 of the third — every cluster starting where a pinned conversation was
//! diverted onto another account (4,420 diverts in the same window). The third column was read
//! in the Claude Code 2.1.277..2.1.280 binaries on 2026-09-22: every rejection costs one extra
//! round trip and some context, never the turn. That is why the map holds a conversation to
//! its account only while that account can serve soon (`Manager::bound_account_holds`).
//!
//! This module is the file that carries the token → account map across a restart, which is
//! when a live conversation is most likely to be re-keyed. [`crate::manager::Manager`] owns the
//! live map; `src/proxy/mod.rs` records from responses and enforces on requests.
//!
//! Three properties, each a way the naive version silently does the wrong thing:
//!
//! 1. **A token is stored HASHED, never verbatim.** A thinking signature is Anthropic's
//!    attestation over model output and a message id names a conversation; neither belongs in a
//!    cache file on disk. Only equality is ever needed, so [`hash_token`] (the first 128 bits of
//!    SHA-256, hex) is enough, and the file then carries nothing that can be replayed anywhere.
//! 2. **It stores an account IDENTITY, never the index.** The live map is keyed on positions
//!    into the account list; a position restored against a reordered list names a DIFFERENT
//!    account — and here that is worse than a cold cache, because it pins the conversation to
//!    the one account guaranteed to reject it. Anything that does not resolve to exactly one
//!    account is DROPPED. Identities are written ONCE into [`BoundTokenFile::accounts`] and
//!    referenced by slot, which is also what keeps the file small at [`BOUND_TOKEN_CAP`].
//! 3. **It is written atomically and can never take the proxy down.** Every read failure —
//!    missing, truncated, corrupt, wrong version — degrades to "no pins" plus a log line. A
//!    forgotten token is today's behaviour (the request routes normally); a panic is not.
//!
//! The file keeps its original name, `server-tool-pins.json` ([`FILE_NAME`]), because a live
//! proxy already writes one: the name is on the wire, the contents are not. Its FORMAT VERSION
//! is bumped instead, so a file written by the advisor-only build is ignored wholesale rather
//! than read as though its verbatim ids were hashes.
//!
//! The map sits at [`BOUND_TOKEN_CAP`] on a busy proxy and the whole file is rewritten on every
//! checkpoint, so its bytes per token are the cost that matters. Measured on a live proxy
//! 2026-12-14: 65,536 tokens, 7,865,144 bytes, 4,194,304 of them the 64-character hashes and most
//! of the rest the field names repeated per token. Version 3 keys a token by 128 bits and writes
//! each account's tokens of one kind as `[hash, gap]` pairs, so a token costs about a third of
//! that. A version-2 file is still read, its hashes cut to the shorter key, so the restart that
//! installs this format keeps the pins it is there to keep.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};

use crate::base::config::{Account, ConfigError};
use crate::base::identity::{self, Resolved};
use crate::base::provider::Provider;
use crate::stores::cache_file::{CacheRead, Layout, read_cache, write_cache};

/// How old a bound-token pin may be and still be honoured: **24 hours** since the response that
/// minted it.
///
/// Not a bet about a cache being warm — a token is unusable off its minting account forever, so
/// the "correct" TTL is the life of the conversation. The bound exists to keep the map from
/// growing without end. A Claude Code conversation idle for a day is over in every practical
/// sense, and the cost of being wrong is one rejected turn on a resumed conversation: exactly
/// the behaviour of a proxy without this file.
pub const BOUND_TOKEN_TTL_MS: i64 = 24 * 60 * 60 * 1000;

/// Maximum tokens held in memory and written to disk.
///
/// 65,536, up from the advisor-only build's 4,096, because the token count per turn changed
/// shape: an advisor call is rare, while a signed `thinking` block comes back on nearly every
/// assistant turn — ~46k a day on this box. A cap below a day's mints would evict live
/// conversations while their TTL still had hours to run, which is the failure this map exists
/// to prevent. See the size measurement in this module's tests for what that costs on disk.
pub const BOUND_TOKEN_CAP: usize = 65_536;

/// File name, written beside the affinity pin file — see [`path_beside`]. Unchanged from the
/// advisor-only build on purpose: a live proxy already writes this path.
pub const FILE_NAME: &str = "server-tool-pins.json";

/// Bumped whenever the meaning of a field changes; a file written by a different version is
/// ignored wholesale rather than half-read. **2** since tokens are stored hashed, carry a
/// [`BoundTokenKind`], and reference their account by slot — a version-1 file's verbatim ids
/// would otherwise be compared against hashes and match nothing, silently. **3** since the key
/// is 128 bits and tokens are grouped ([`StoredGroup`]).
const FORMAT_VERSION: u32 = 3;

/// The format before [`FORMAT_VERSION`] 3, still read by [`load`]: its tokens carry the full
/// 64-character hash, whose first [`KEY_HEX_LEN`] characters are today's key.
const PREVIOUS_FORMAT_VERSION: u32 = 2;

/// Characters in a [`hash_token`] key: 128 bits of SHA-256 as hex.
///
/// 128 bits and not 256 because the file is rewritten whole and the hash was over half of it.
/// The map holds at most [`BOUND_TOKEN_CAP`] keys, about 2^16, so the chance of any two sharing a
/// 128-bit prefix is about 2^-97. A collision would hold one conversation to the account another
/// one's token names, which is a diverted turn, not a failure.
const KEY_HEX_LEN: usize = 32;

/// What kind of account-bound state a token is. Diagnostic rather than behavioural — every kind
/// pins identically — so a log line and a file can say WHICH binding held a conversation, and a
/// future kind can be added without guessing what the untyped entries were.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum BoundTokenKind {
    /// A `server_tool_use` block's id (`--advisor`; `web_search` is the next to add).
    #[serde(rename = "tool")]
    ServerToolUse,
    /// A `thinking` block's `signature`.
    #[serde(rename = "sig")]
    ThinkingSignature,
    /// A `redacted_thinking` block's `data`.
    #[serde(rename = "redacted")]
    RedactedThinking,
    /// A response `message.id` (`msg_…`), which a later request may name as
    /// `previous_message_id`.
    #[serde(rename = "msg")]
    MessageId,
}

impl BoundTokenKind {
    /// The word this kind is logged as.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ServerToolUse => "server-tool-id",
            Self::ThinkingSignature => "thinking-signature",
            Self::RedactedThinking => "redacted-thinking",
            Self::MessageId => "message-id",
        }
    }
}

/// The hash a token is keyed by, everywhere: the first [`KEY_HEX_LEN`] lowercase hex characters
/// of its SHA-256.
///
/// The live map uses it too, not only the file. A signature is several hundred bytes and there
/// is one per assistant turn, so hashing at the door bounds the map's memory at 32 bytes a key
/// — and means a heap dump of this process no longer carries Anthropic's attestations either.
pub fn hash_token(token: &str) -> String {
    let mut digest = Sha256::new();
    digest.update(token.as_bytes());
    let out = digest.finalize();
    let mut hex = String::with_capacity(KEY_HEX_LEN);
    for byte in out.iter().take(KEY_HEX_LEN / 2) {
        use crate::base::log_err::LogErr as _;
        use std::fmt::Write as _;
        // Infallible on a String; logged rather than dropped to satisfy the lint.
        write!(hex, "{byte:02x}").log_warn("formatting a token hash byte");
    }
    hex
}

/// One token: its hash, its kind, the slot of the account that minted it, and when. What a
/// [`Snapshot`] holds before [`prepare`] groups it, and what a version-2 file stored per token.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct StoredBoundToken {
    /// [`hash_token`] of the token as it appears in the conversation.
    pub hash: String,
    pub kind: BoundTokenKind,
    /// Index into [`BoundTokenFile::accounts`] — NOT into the live account list.
    pub account: usize,
    /// Epoch ms of the response that minted the token.
    pub ms: i64,
}

/// One account identity, written once and referenced by slot from every token it minted.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct StoredAccount {
    /// Display name — also the identity fallback for records with no `account_uuid`, exactly as
    /// [`identity::same_identity`] falls back.
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_uuid: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub org_uuid: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub org_name: Option<String>,
    /// The provider of the minting account: part of its identity, since
    /// [`identity::same_identity`] never matches records of different providers.
    /// Written only for a Codex account, the rule `config::Account::provider`
    /// follows, so a file written for an Anthropic-only fleet is exactly what it
    /// was. Absent reads as Anthropic, which is right for every record written
    /// before this field existed: every account was Anthropic then. Without it a
    /// Codex account's tokens would read back as Anthropic after a restart and
    /// match no row of their own provider.
    #[serde(default, skip_serializing_if = "Provider::is_anthropic")]
    pub provider: Provider,
}

impl StoredAccount {
    /// The identity probe this record resolves through.
    fn probe(&self) -> Account {
        identity::probe(
            self.provider,
            &self.name,
            self.account_uuid.clone(),
            self.org_uuid.clone(),
            self.org_name.clone(),
        )
    }
}

/// The file itself.
#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(rename_all = "camelCase")]
pub struct BoundTokenFile {
    pub version: u32,
    pub saved_at_ms: i64,
    /// Every account any token in this file was minted on, once each.
    pub accounts: Vec<StoredAccount>,
    pub groups: Vec<StoredGroup>,
}

/// Every token one account minted of one kind, oldest first.
///
/// Grouped so the account and kind are written once per group instead of once per token, and
/// each token is a `[hash, gap]` pair rather than an object repeating four field names.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct StoredGroup {
    /// Index into [`BoundTokenFile::accounts`].
    pub account: usize,
    pub kind: BoundTokenKind,
    /// `[hash, gap]`: the gap is the token's mint time in epoch ms minus the previous token's in
    /// this group, and the first token's is its mint time itself. A gap is a few digits where
    /// an epoch-ms stamp is thirteen.
    pub tokens: Vec<(String, i64)>,
}

/// A [`PREVIOUS_FORMAT_VERSION`] file: one object per token. Read only, by [`load`].
#[derive(Deserialize)]
struct PreviousFile {
    accounts: Vec<StoredAccount>,
    tokens: Vec<StoredBoundToken>,
}

/// What a [`load`] made of the file — every field except `tokens` exists so the caller can say
/// out loud what it threw away.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct LoadReport {
    /// Restored tokens, in the in-memory map's own shape: hash → (account index, kind, mint ms).
    pub tokens: HashMap<String, (usize, BoundTokenKind, i64)>,
    /// Dropped because they were minted longer ago than the TTL.
    pub expired: usize,
    /// Dropped because no live account carries that identity (removed, renamed), or because the
    /// entry named an account slot the file does not have.
    pub unresolved: usize,
    /// Dropped because two or more live accounts carry that identity. Refused, never guessed.
    pub ambiguous: usize,
    /// Set when the file was ignored ENTIRELY — unreadable, corrupt, truncated, or a version
    /// this build does not understand. `None` on a clean read and on "no file yet".
    pub degraded: Option<String>,
}

/// This file's path, given the session-affinity pin file's path: the same directory, a
/// different name.
///
/// Derived rather than resolved independently so the two caches can never land in different
/// places — and so an embedder that points `ServeOptions::affinity_path` at a disposable
/// directory (which the field's own doc tells it to do) gets this one redirected with it,
/// instead of quietly writing into the live proxy's cache dir.
pub fn path_beside(affinity_path: &Path) -> PathBuf {
    affinity_path.with_file_name(FILE_NAME)
}

/// A slot in a [`Snapshot`]'s account list. Only [`Snapshot::account_slot`] makes one, so a
/// token pushed with it always names an account the snapshot holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AccountSlot(usize);

/// What a flush hands [`save`]: each minting account once, and every token naming its account
/// by slot.
///
/// The shape this replaced carried a full [`StoredAccount`] (four strings) beside every token,
/// so a full map was 65,536 copies of a handful of identities, copied again inside `save` and
/// matched back to a table by string comparison, every 60 s. Here the identity is copied once
/// per account and each token carries a number.
#[derive(Debug, Default)]
pub struct Snapshot {
    accounts: Vec<StoredAccount>,
    tokens: Vec<StoredBoundToken>,
}

impl Snapshot {
    /// The slot for `account`, adding it on first sight. Equal identities share one slot, as
    /// the file's account table always has.
    pub fn account_slot(&mut self, account: StoredAccount) -> AccountSlot {
        if let Some(slot) = self.accounts.iter().position(|a| *a == account) {
            return AccountSlot(slot);
        }
        self.accounts.push(account);
        AccountSlot(self.accounts.len() - 1)
    }

    /// One token, minted at `ms` on the account at `slot`.
    pub fn push(&mut self, hash: String, kind: BoundTokenKind, slot: AccountSlot, ms: i64) {
        self.tokens.push(StoredBoundToken {
            hash,
            kind,
            account: slot.0,
            ms,
        });
    }
}

/// Write `snapshot` to `path` atomically at `0600`, keeping at most [`BOUND_TOKEN_CAP`] tokens
/// (the newest). Tokens are ordered by mint time, then hash; the account table and the groups
/// are in the order those tokens first name them, so the bytes do not depend on the order the
/// snapshot was built in.
///
/// Serialized COMPACT, not pretty: at the cap this file is megabytes, and pretty-printing it
/// roughly triples it for a file no one reads by eye. Returns how many tokens landed. The
/// caller decides what a failure means; it is never fatal here.
pub fn save(path: &Path, snapshot: Snapshot, now_ms: i64) -> Result<usize, ConfigError> {
    prepare(snapshot)?.write(path, now_ms)
}

/// What [`save`] writes, before the write: the kept tokens, grouped, and the account table they
/// name. Split from the write so a periodic save can hash it first and write nothing when it is
/// what the last write put on disk ([`crate::stores::save_gate`]).
#[derive(Debug)]
pub struct Prepared {
    accounts: Vec<StoredAccount>,
    groups: Vec<StoredGroup>,
    count: usize,
}

impl Prepared {
    /// The hash of everything [`Self::write`] puts in the file but its `savedAtMs`.
    pub fn content_hash(&self) -> Result<u64, serde_json::Error> {
        crate::stores::save_gate::content_hash(&(&self.accounts, &self.groups))
    }

    /// How many tokens the file will hold.
    pub const fn len(&self) -> usize {
        self.count
    }

    /// Whether the file will hold no token.
    pub const fn is_empty(&self) -> bool {
        self.count == 0
    }

    /// Write the file to `path`, stamped `now_ms`. Returns how many tokens landed.
    pub fn write(self, path: &Path, now_ms: i64) -> Result<usize, ConfigError> {
        let file = BoundTokenFile {
            version: FORMAT_VERSION,
            saved_at_ms: now_ms,
            accounts: self.accounts,
            groups: self.groups,
        };
        write_cache(path, &file, Layout::Compact)?;
        Ok(self.count)
    }
}

/// Cap, order and group `snapshot` as [`save`] writes it. See [`save`] for the rules.
pub fn prepare(snapshot: Snapshot) -> Result<Prepared, ConfigError> {
    let Snapshot {
        accounts,
        mut tokens,
    } = snapshot;
    // Oldest first, so the cap drops from the front and each group's gaps are never negative.
    // The hash breaks ties, which makes the order total and the write byte-identical when
    // nothing changed.
    tokens.sort_unstable_by(|a, b| a.ms.cmp(&b.ms).then_with(|| a.hash.cmp(&b.hash)));
    let excess = tokens.len().saturating_sub(BOUND_TOKEN_CAP);
    tokens.rotate_left(excess);
    tokens.truncate(tokens.len() - excess);
    let count = tokens.len();

    let mut unplaced: Vec<Option<StoredAccount>> = accounts.into_iter().map(Some).collect();
    let mut placed: Vec<Option<usize>> = vec![None; unplaced.len()];
    let mut table: Vec<StoredAccount> = Vec::new();
    // Each group with the mint time of the last token pushed to it, which the next gap is from.
    let mut groups: Vec<(StoredGroup, i64)> = Vec::new();
    for token in tokens {
        let from = token.account;
        let to = if let Some(to) = placed.get(from).copied().flatten() {
            to
        } else {
            let Some(account) = unplaced.get_mut(from).and_then(Option::take) else {
                return Err(ConfigError::Io(std::io::Error::other(format!(
                    "bound-token snapshot names account slot {from}, which it does not hold"
                ))));
            };
            table.push(account);
            let to = table.len() - 1;
            if let Some(cell) = placed.get_mut(from) {
                *cell = Some(to);
            }
            to
        };
        let at = if let Some(at) = groups
            .iter()
            .position(|(group, _)| group.account == to && group.kind == token.kind)
        {
            at
        } else {
            groups.push((
                StoredGroup {
                    account: to,
                    kind: token.kind,
                    tokens: Vec::new(),
                },
                0,
            ));
            groups.len() - 1
        };
        if let Some((group, last_ms)) = groups.get_mut(at) {
            group
                .tokens
                .push((token.hash, token.ms.saturating_sub(*last_ms)));
            *last_ms = token.ms;
        }
    }
    Ok(Prepared {
        accounts: table,
        groups: groups.into_iter().map(|(group, _)| group).collect(),
        count,
    })
}

/// The file at `path` as accounts and per-token records, whichever supported version wrote it.
///
/// A [`PREVIOUS_FORMAT_VERSION`] file is read only when the current one cannot be, and its
/// hashes are cut to [`KEY_HEX_LEN`]: the first 32 characters of a digest's hex are the hex of
/// its first 16 bytes, exactly what [`hash_token`] now makes. When neither version reads, the
/// reason given is the current version's, which names the version the file has.
fn read_tokens(path: &Path) -> CacheRead<(Vec<StoredAccount>, Vec<StoredBoundToken>)> {
    let reason = match read_cache::<BoundTokenFile>(path, FORMAT_VERSION) {
        CacheRead::Read(file) => {
            let mut tokens = Vec::new();
            for group in file.groups {
                let mut ms: i64 = 0;
                for (hash, gap) in group.tokens {
                    ms = ms.saturating_add(gap);
                    tokens.push(StoredBoundToken {
                        hash,
                        kind: group.kind,
                        account: group.account,
                        ms,
                    });
                }
            }
            return CacheRead::Read((file.accounts, tokens));
        }
        CacheRead::Missing => return CacheRead::Missing,
        CacheRead::Degraded(reason) => reason,
    };
    match read_cache::<PreviousFile>(path, PREVIOUS_FORMAT_VERSION) {
        CacheRead::Read(file) => {
            let mut tokens = file.tokens;
            for token in &mut tokens {
                // Never panics: a hash shorter than the key, or one that is not ASCII at the cut,
                // is kept whole and simply matches nothing.
                if token.hash.is_char_boundary(KEY_HEX_LEN) {
                    token.hash.truncate(KEY_HEX_LEN);
                }
            }
            CacheRead::Read((file.accounts, tokens))
        }
        CacheRead::Missing | CacheRead::Degraded(_) => CacheRead::Degraded(reason),
    }
}

/// Read `path` and resolve each token's account against `accounts`, dropping anything stale or
/// not resolvable to exactly one account.
///
/// Infallible by construction — every failure mode returns an empty map with `degraded` set.
pub fn load(path: &Path, accounts: &[Account], now_ms: i64, ttl_ms: i64) -> LoadReport {
    // The advisor-only build's file has neither `accounts` nor `tokens`; `read_cache` reads
    // the version first, so it is refused for its version and not as a missing field.
    let (stored_accounts, tokens) = match read_tokens(path) {
        CacheRead::Read(file) => file,
        CacheRead::Missing => return LoadReport::default(),
        CacheRead::Degraded(reason) => {
            return LoadReport {
                degraded: Some(reason),
                ..LoadReport::default()
            };
        }
    };

    // Resolve each identity in the file's table ONCE, however many tokens reference it.
    let resolved: Vec<Resolved> = stored_accounts
        .iter()
        .map(|stored| identity::resolve(accounts.iter().enumerate(), &stored.probe()))
        .collect();

    let mut report = LoadReport::default();
    for token in tokens {
        if now_ms.saturating_sub(token.ms) > ttl_ms {
            report.expired += 1;
            continue;
        }
        match resolved.get(token.account) {
            Some(Resolved::One(index)) => {
                report
                    .tokens
                    .insert(token.hash, (*index, token.kind, token.ms));
            }
            Some(Resolved::Many) => report.ambiguous += 1,
            // A slot the file does not have is as unresolvable as an account that is gone.
            Some(Resolved::None) | None => report.unresolved += 1,
        }
    }
    report
}

#[cfg(test)]
mod tests {
    use super::*;

    fn account(name: &str, uuid: &str) -> Account {
        identity::probe(
            Provider::Anthropic,
            name,
            Some(uuid.to_string()),
            Some("org-1".to_string()),
            None,
        )
    }

    fn stored_account(name: &str, uuid: &str) -> StoredAccount {
        StoredAccount {
            name: name.to_string(),
            account_uuid: Some(uuid.to_string()),
            org_uuid: Some("org-1".to_string()),
            org_name: None,
            provider: Provider::Anthropic,
        }
    }

    fn entry(
        token: &str,
        kind: BoundTokenKind,
        account: StoredAccount,
        ms: i64,
    ) -> (String, BoundTokenKind, StoredAccount, i64) {
        (hash_token(token), kind, account, ms)
    }

    /// A [`Snapshot`] built from records that each carry their account, in order, the way
    /// `Manager::bound_token_snapshot` builds one from the live map.
    fn records(entries: &[(String, BoundTokenKind, StoredAccount, i64)]) -> Snapshot {
        let mut snapshot = Snapshot::default();
        for (hash, kind, account, ms) in entries {
            let slot = snapshot.account_slot(account.clone());
            snapshot.push(hash.clone(), *kind, slot, *ms);
        }
        snapshot
    }

    /// The tests below predate [`Snapshot`] and state their input as records; this shadows the
    /// real [`super::save`] only to build the snapshot first, then calls it.
    fn save(
        path: &Path,
        entries: &[(String, BoundTokenKind, StoredAccount, i64)],
        now_ms: i64,
    ) -> Result<usize, ConfigError> {
        super::save(path, records(entries), now_ms)
    }

    /// The bytes depend on the map, not on the order a snapshot was built in, so the save gate's
    /// content hash sees an unchanged map as unchanged. Checked under the cap and over it, with
    /// two slots holding one identity, both kinds, and mint times that tie, including at the
    /// cap's edge, where which of two equal-aged tokens is kept must not depend on input order.
    #[test]
    fn the_order_a_snapshot_is_built_in_does_not_change_the_bytes() {
        let now = 1_000_000_000;
        let identities = [
            stored_account("a@example.com", "uuid-a"),
            stored_account("b@example.com", "uuid-b"),
            stored_account("a@example.com", "uuid-a"),
            stored_account("c@example.com", "uuid-c"),
        ];
        let mut seed: u64 = 0x2545_f491_4f6c_dd1d;
        let mut next = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        for count in [3_000, BOUND_TOKEN_CAP + 5] {
            let entries: Vec<(String, BoundTokenKind, StoredAccount, i64)> = (0..count)
                .map(|n| {
                    let kind = if next() % 2 == 0 {
                        BoundTokenKind::MessageId
                    } else {
                        BoundTokenKind::ThinkingSignature
                    };
                    entry(
                        &format!("tok_fake_{}", next()),
                        kind,
                        identities[n % identities.len()].clone(),
                        // About 65 tokens share each mint time.
                        now - (next() % 1_000) as i64,
                    )
                })
                .collect();
            let path = tmp("order");
            save(&path, &entries, now).expect("save");
            let first = std::fs::read_to_string(&path).expect("read the file");
            let mut reordered = entries;
            reordered.reverse();
            reordered.rotate_left(count / 3);
            save(&path, &reordered, now).expect("save reordered");
            assert_eq!(
                std::fs::read_to_string(&path).expect("read the file again"),
                first,
                "{count} tokens: the same map in another order must write the same bytes"
            );
        }
    }

    /// A unique path per test: the suite runs tests in parallel threads of ONE process, so a
    /// pid-only name collides between them.
    fn tmp(label: &str) -> PathBuf {
        static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let seq = SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "tcr-bound-tokens-{label}-{}-{seq}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).expect("create temp dir");
        dir.join(FILE_NAME)
    }

    /// The hash is the key everywhere, and the raw token must never be recoverable from what is
    /// written — the property that lets a thinking signature be remembered at all.
    #[test]
    fn a_token_is_written_hashed_and_never_verbatim() {
        let path = tmp("hashed");
        let now = 1_000_000;
        save(
            &path,
            &[entry(
                "sig_fake_1",
                BoundTokenKind::ThinkingSignature,
                stored_account("a@example.com", "uuid-a"),
                now,
            )],
            now,
        )
        .expect("save");
        let raw = std::fs::read_to_string(&path).expect("read");
        assert!(
            !raw.contains("sig_fake_1"),
            "the signature itself must not be on disk: {raw}"
        );
        assert!(
            raw.contains(&hash_token("sig_fake_1")),
            "its hash is what keys the entry: {raw}"
        );
        assert_eq!(
            hash_token("sig_fake_1"),
            hash_token("sig_fake_1"),
            "and the hash is stable, or nothing ever matches"
        );
        assert_ne!(hash_token("sig_fake_1"), hash_token("sig_fake_2"));
    }

    /// Every kind round-trips, against an account list reordered between boots — a restore by
    /// POSITION would answer the wrong account for all of them.
    #[test]
    fn every_kind_resolves_back_to_its_account_by_identity() {
        let path = tmp("round-trip");
        let now = 1_000_000;
        let b = stored_account("b@example.com", "uuid-b");
        save(
            &path,
            &[
                entry(
                    "srvtoolu_fake_1",
                    BoundTokenKind::ServerToolUse,
                    b.clone(),
                    now,
                ),
                entry(
                    "sig_fake_1",
                    BoundTokenKind::ThinkingSignature,
                    b.clone(),
                    now,
                ),
                entry(
                    "data_fake_1",
                    BoundTokenKind::RedactedThinking,
                    b.clone(),
                    now,
                ),
                entry("msg_fake_1", BoundTokenKind::MessageId, b, now),
            ],
            now,
        )
        .expect("save");

        // Next boot lists b FIRST, so a restore by position would answer 1, not 0.
        let accounts = [
            account("b@example.com", "uuid-b"),
            account("a@example.com", "uuid-a"),
        ];
        let report = load(&path, &accounts, now, BOUND_TOKEN_TTL_MS);
        assert_eq!(report.degraded, None);
        for (token, kind) in [
            ("srvtoolu_fake_1", BoundTokenKind::ServerToolUse),
            ("sig_fake_1", BoundTokenKind::ThinkingSignature),
            ("data_fake_1", BoundTokenKind::RedactedThinking),
            ("msg_fake_1", BoundTokenKind::MessageId),
        ] {
            assert_eq!(
                report.tokens.get(&hash_token(token)).copied(),
                Some((0, kind, now)),
                "{token} must follow b's identity to position 0, keeping its kind"
            );
        }
    }

    /// One identity, four tokens, ONE account record in the file: the de-duplication that keeps
    /// the file from carrying 65,536 copies of the same email and uuids.
    #[test]
    fn identities_are_written_once_and_referenced_by_slot() {
        let path = tmp("dedupe");
        let now = 1_000_000;
        let a = stored_account("a@example.com", "uuid-a");
        save(
            &path,
            &[
                entry("t1", BoundTokenKind::MessageId, a.clone(), now),
                entry("t2", BoundTokenKind::MessageId, a.clone(), now),
                entry("t3", BoundTokenKind::MessageId, a.clone(), now),
                entry("t4", BoundTokenKind::MessageId, a, now),
            ],
            now,
        )
        .expect("save");
        let raw = std::fs::read_to_string(&path).expect("read");
        assert_eq!(
            raw.matches("a@example.com").count(),
            1,
            "the identity belongs in the account table, once: {raw}"
        );
    }

    #[test]
    fn a_token_past_the_ttl_is_dropped() {
        let path = tmp("expiry");
        let now = BOUND_TOKEN_TTL_MS * 3;
        let a = stored_account("a@example.com", "uuid-a");
        save(
            &path,
            &[
                entry("fresh", BoundTokenKind::MessageId, a.clone(), now - 60_000),
                entry(
                    "stale",
                    BoundTokenKind::MessageId,
                    a,
                    now - BOUND_TOKEN_TTL_MS - 60_000,
                ),
            ],
            now,
        )
        .expect("save");

        let report = load(
            &path,
            &[account("a@example.com", "uuid-a")],
            now,
            BOUND_TOKEN_TTL_MS,
        );
        assert_eq!(report.expired, 1);
        assert!(report.tokens.contains_key(&hash_token("fresh")));
        assert!(!report.tokens.contains_key(&hash_token("stale")));
    }

    /// An account that is gone takes its tokens with it. Restoring them onto whoever now holds
    /// that slot would pin those conversations to an account guaranteed to reject them.
    #[test]
    fn a_removed_account_drops_its_tokens_instead_of_mis_resolving() {
        let path = tmp("removed");
        let now = 1_000_000;
        save(
            &path,
            &[entry(
                "t1",
                BoundTokenKind::ThinkingSignature,
                stored_account("gone@example.com", "uuid-gone"),
                now,
            )],
            now,
        )
        .expect("save");

        let report = load(
            &path,
            &[account("a@example.com", "uuid-a")],
            now,
            BOUND_TOKEN_TTL_MS,
        );
        assert_eq!(report.unresolved, 1);
        assert!(report.tokens.is_empty());
    }

    #[test]
    fn a_corrupt_file_degrades_to_no_tokens_without_panicking() {
        let path = tmp("corrupt");
        std::fs::write(&path, "{\"version\":2,\"tokens\":[{\"hash\":").expect("write truncated");
        let report = load(
            &path,
            &[account("a@example.com", "uuid-a")],
            1_000_000,
            BOUND_TOKEN_TTL_MS,
        );
        assert!(report.degraded.is_some());
        assert!(report.tokens.is_empty());
    }

    /// The advisor-only build's file stored VERBATIM ids under a different schema. Reading it
    /// as though those ids were hashes would match nothing while reporting a clean restore, so
    /// the version bump must reject it out loud.
    #[test]
    fn a_version_one_file_is_refused_rather_than_read_as_hashes() {
        let path = tmp("v1");
        std::fs::write(
            &path,
            r#"{"version":1,"savedAtMs":1,"pins":[{"id":"srvtoolu_fake_1","name":"a@example.com","mintedAtMs":1}]}"#,
        )
        .expect("write a v1 file");
        let report = load(
            &path,
            &[account("a@example.com", "uuid-a")],
            1_000_000,
            BOUND_TOKEN_TTL_MS,
        );
        assert!(
            report
                .degraded
                .as_deref()
                .is_some_and(|reason| reason.contains("format version 1")),
            "the reason must name the version: {:?}",
            report.degraded
        );
        assert!(report.tokens.is_empty());
    }

    #[test]
    fn a_missing_file_is_not_a_degradation() {
        let path = tmp("missing").with_file_name("no-such-file.json");
        let report = load(&path, &[], 1_000_000, BOUND_TOKEN_TTL_MS);
        assert_eq!(report, LoadReport::default());
    }

    #[test]
    fn the_file_sits_beside_the_affinity_pins() {
        let affinity = Path::new("/tmp/example/session-affinity.json");
        assert_eq!(
            path_beside(affinity),
            PathBuf::from("/tmp/example/server-tool-pins.json")
        );
    }

    /// What a FULL map costs on disk, measured rather than estimated — the number the cap has
    /// to be judged against, since this file is rewritten whole on every flush.
    ///
    /// The assertion is a ceiling with room in it, not the measurement: the exact size is
    /// printed so a reader can see it move. If a change pushes it past the ceiling, that is a
    /// decision about the cap and the flush interval, not a number to quietly raise.
    ///
    /// The map is shaped like the live one measured 2026-12-14 (4 accounts, about 61% message
    /// ids and 39% thinking signatures), with mint times spread over the whole TTL, which makes
    /// the gaps wider than the live file's 19 hours did. That live file was 7,865,144 bytes in
    /// format 2; the 3.5 MiB ceiling is what format 3 was built to stay under.
    #[test]
    fn a_full_map_is_measured_on_disk() {
        let path = tmp("at-cap");
        let now: i64 = 1_765_700_000_000;
        let mut seed: u64 = 0x9e37_79b9_7f4a_7c15;
        let mut next = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        let accounts: Vec<StoredAccount> = (0..4)
            .map(|n| stored_account(&format!("account{n}@example.com"), &format!("uuid-{n}")))
            .collect();
        let tokens: Vec<(String, BoundTokenKind, StoredAccount, i64)> = (0..BOUND_TOKEN_CAP)
            .map(|n| {
                let kind = if next() % 100 < 61 {
                    BoundTokenKind::MessageId
                } else {
                    BoundTokenKind::ThinkingSignature
                };
                entry(
                    &format!("tok_fake_{n}"),
                    kind,
                    accounts[(next() % 4) as usize].clone(),
                    now - (next() % BOUND_TOKEN_TTL_MS as u64) as i64,
                )
            })
            .collect();
        assert_eq!(save(&path, &tokens, now).expect("save"), BOUND_TOKEN_CAP);

        let bytes = std::fs::metadata(&path).expect("stat").len();
        println!("bound-token file at cap ({BOUND_TOKEN_CAP} tokens): {bytes} bytes");
        assert!(
            bytes < 3_670_016,
            "a full map is {bytes} bytes, past the 3.5 MiB format 3 was built to stay under"
        );

        // And it still reads back whole, every token at its own mint time.
        let live: Vec<Account> = (0..4)
            .map(|n| account(&format!("account{n}@example.com"), &format!("uuid-{n}")))
            .collect();
        let report = load(&path, &live, now, BOUND_TOKEN_TTL_MS);
        assert_eq!(report.degraded, None);
        assert_eq!(report.tokens.len(), BOUND_TOKEN_CAP);
        for (hash, kind, account, ms) in &tokens {
            let slot = accounts
                .iter()
                .position(|a| a == account)
                .expect("the token's account is in the list");
            assert_eq!(
                report.tokens.get(hash).copied(),
                Some((slot, *kind, *ms)),
                "every token must read back with its account, kind and mint time"
            );
        }
    }

    /// The restart that installs format 3 finds a format-2 file, with full 64-character hashes,
    /// on disk. Refusing it would drop every pin at exactly the restart the file exists for, so
    /// it is read and each hash cut to the shorter key, which then matches the same token.
    #[test]
    fn a_version_two_file_restores_under_the_shorter_key() {
        use sha2::Digest as _;
        use std::fmt::Write as _;

        let path = tmp("v2");
        let now = 1_000_000;
        let mut full = String::new();
        for byte in Sha256::digest(b"sig_fake_1").as_slice() {
            write!(full, "{byte:02x}").expect("format a byte");
        }
        assert_eq!(full.len(), 64);
        std::fs::write(
            &path,
            format!(
                r#"{{"version":2,"savedAtMs":{now},"accounts":[{{"name":"a@example.com","accountUuid":"uuid-a","orgUuid":"org-1"}}],"tokens":[{{"hash":"{full}","kind":"sig","account":0,"ms":{now}}}]}}"#
            ),
        )
        .expect("write a v2 file");

        let report = load(
            &path,
            &[account("a@example.com", "uuid-a")],
            now,
            BOUND_TOKEN_TTL_MS,
        );
        assert_eq!(report.degraded, None, "a version-2 file must be read");
        assert_eq!(hash_token("sig_fake_1").len(), 32, "the key is 128 bits");
        assert_eq!(
            report.tokens.get(&hash_token("sig_fake_1")).copied(),
            Some((0, BoundTokenKind::ThinkingSignature, now)),
            "the restored token must match under the key this build makes"
        );
    }

    /// Over the cap, the OLDEST mints are the ones that do not reach disk.
    #[test]
    fn saving_past_the_cap_keeps_the_newest() {
        let path = tmp("over-cap");
        let now = 1_000_000_000;
        let a = stored_account("a@example.com", "uuid-a");
        let tokens: Vec<(String, BoundTokenKind, StoredAccount, i64)> = (0..(BOUND_TOKEN_CAP + 2))
            .map(|n| {
                entry(
                    &format!("t{n}"),
                    BoundTokenKind::MessageId,
                    a.clone(),
                    now - (BOUND_TOKEN_CAP + 2 - n) as i64,
                )
            })
            .collect();
        assert_eq!(save(&path, &tokens, now).expect("save"), BOUND_TOKEN_CAP);
        let report = load(
            &path,
            &[account("a@example.com", "uuid-a")],
            now,
            BOUND_TOKEN_TTL_MS,
        );
        assert!(!report.tokens.contains_key(&hash_token("t0")));
        assert!(!report.tokens.contains_key(&hash_token("t1")));
        assert!(
            report
                .tokens
                .contains_key(&hash_token(&format!("t{}", BOUND_TOKEN_CAP + 1)))
        );
    }
}
