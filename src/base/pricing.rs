//! What a request would have cost at its model's own provider's API list price.
//!
//! # What the number means
//!
//! Every account in this fleet is a **subscription**, so no dollar here is ever
//! billed. The figure is the API list-price equivalent — "what this traffic
//! would have cost had it gone through the API" — which is the only comparable
//! unit across accounts, models and days. `docs/cli.md` says the same thing to
//! the operator; keep the two sentences in step.
//!
//! # Unknown models are `None`, never `0.0`
//!
//! A model id this table does not know is *unpriced*, not free. ccusage returns
//! `0.0` there and the zero then flows into a total that reads as measured. This
//! module returns `None` and the caller counts the request in
//! `unpriced_requests`, the same honest-null discipline `cacheHitRatio` follows
//! in `cli.rs`: a number nobody measured must never be published as one.
//!
//! # Longest prefix, so dated ids resolve
//!
//! Anthropic ships both `claude-haiku-4-5` and `claude-haiku-4-5-20251001`, and
//! the dated form is what actually arrives in request bodies. Matching is
//! longest-prefix so a dated id resolves to its family, and a future
//! `claude-opus-5-1` cannot be silently priced as `claude-opus-5` — a longer,
//! more specific entry always wins over a shorter one.
//!
//! # OpenAI models
//!
//! [`TABLE`] holds no OpenAI row, because no published, dated OpenAI rate is
//! sourced in this repo. A Codex model is therefore unpriced (`None`) unless a
//! `pricing` override names it. Such an override's cache writes default to its
//! input rate, for the reason [`OPENAI_CACHE_WRITE_MULTIPLIER`] gives: a Codex
//! turn reports the tokens it wrote to the cache inside its input tokens, and
//! OpenAI adds no write premium.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

/// USD per million tokens for one model family, all five billing dimensions
/// resolved. Built either from [`TABLE`] plus [`CACHE_READ_MULTIPLIER`] and
/// friends (or a row's own cache-read rate), or from a config override.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ModelPrice {
    /// Base (non-cached) input tokens.
    pub input: f64,
    pub output: f64,
    /// Writing the default 5-minute ephemeral cache.
    pub cache_write_5m: f64,
    /// Writing the extended 1-hour cache.
    pub cache_write_1h: f64,
    /// Reading either cache.
    pub cache_read: f64,
}

/// Cache reads bill at a tenth of base input.
const CACHE_READ_MULTIPLIER: f64 = 0.1;
/// A 5-minute cache write bills at 1.25x base input.
const CACHE_WRITE_5M_MULTIPLIER: f64 = 1.25;
/// A 1-hour cache write bills at 2x base input — which is why the ledger has to
/// keep the two cache-creation dimensions apart at all.
const CACHE_WRITE_1H_MULTIPLIER: f64 = 2.0;
/// An OpenAI model's cache write bills at its input rate: a Codex turn reports the tokens it
/// wrote to the cache inside `input_tokens`, and OpenAI adds no write premium. Applies to
/// both write dimensions of an OpenAI id ([`is_openai_model_id`]), for which no built-in
/// row exists, so it is the default an override falls back to.
const OPENAI_CACHE_WRITE_MULTIPLIER: f64 = 1.0;

/// Whether `model` is an OpenAI model id, `gpt-…` or `codex-…`: the ids Codex traffic is
/// served under. One test for every reader. Pricing uses it for the cache-write default,
/// and the usage ledger uses it to file a line written before the ledger recorded its
/// provider.
pub(crate) fn is_openai_model_id(model: &str) -> bool {
    model.starts_with("gpt-") || model.starts_with("codex-")
}

/// `(model-id prefix, input USD/MTok, output USD/MTok, cache read USD/MTok)`,
/// transcribed from Anthropic's published first-party API rates (the
/// `claude-api` reference table, cached 2026-06-24; the Opus 5.5, Sonnet 5.5,
/// Fable 5.1 and Mythos 5.1 rows from the same table cached 2026-09-25; the
/// Opus 5.6, Sonnet 5.6, Haiku 5.5, Fable 5.2 and Mythos 5.2 rows, and the
/// Sonnet 5.5 cache read, from the one cached 2026-12-10). Order is
/// irrelevant: [`PricingTable::lookup`] takes the LONGEST matching prefix,
/// not the first.
///
/// The fourth field is `None` where the cache read is the usual tenth of input
/// ([`CACHE_READ_MULTIPLIER`]). The 5.5 and 5.6 Opus and Sonnet rows and Fable
/// and Mythos 5.1 and 5.2 publish their own read rate, a smaller fraction
/// ($0.20 on $4 input, $0.10 on $2). Deriving it would double the price of an
/// Opus 5.6 cache read, and cache reads are about half of what this fleet
/// spends. Cache writes keep the 1.25x and 2x multipliers on every row.
///
/// **Every row here has a source.** Models Anthropic still lists as active but
/// whose rates are not in that table — `claude-opus-4-5`, `claude-sonnet-4-5`
/// and the deprecated 4.0/3.x families — are deliberately ABSENT rather than
/// filled in from memory: they price as `None` and count as unpriced, which is
/// visible and correctable, whereas a guessed rate is a wrong number nobody can
/// tell from a right one. `docs/configuration.md` documents the `pricing`
/// override as the way to add one.
///
/// Three known under-counts. Two come from facts this proxy cannot see in a
/// response: Bedrock/Vertex are partner-operated at separate rates (irrelevant
/// here — the fleet is first-party), and Opus 5 **fast mode** bills at $10/$50
/// rather than $5/$25. Fast mode is reported in `usage.speed`, which nothing in
/// this crate parses yet, so a fast-mode request is priced as standard and reads
/// low. The third is a row holding one rate card: Haiku 5.5 bills $0.50/$2.50
/// for a prompt over 100K tokens, and its row is the $0.10/$0.50 card, so such a
/// request reads at a fifth of its price.
const TABLE: &[(&str, f64, f64, Option<f64>)] = &[
    ("claude-fable-5-2", 8.0, 40.0, Some(0.20)),
    ("claude-mythos-5-2", 8.0, 40.0, Some(0.20)),
    ("claude-fable-5-1", 10.0, 50.0, Some(0.25)),
    ("claude-fable-5", 10.0, 50.0, None),
    // Project Glasswing's Fable models: same capabilities, same pricing, different id.
    ("claude-mythos-5-1", 10.0, 50.0, Some(0.25)),
    ("claude-mythos-5", 10.0, 50.0, None),
    ("claude-opus-5-6", 4.0, 20.0, Some(0.20)),
    ("claude-opus-5-5", 4.0, 20.0, Some(0.20)),
    ("claude-opus-5", 5.0, 25.0, None),
    ("claude-opus-4-8", 5.0, 25.0, None),
    ("claude-opus-4-7", 5.0, 25.0, None),
    ("claude-opus-4-6", 5.0, 25.0, None),
    ("claude-sonnet-5-6", 2.0, 10.0, Some(0.10)),
    ("claude-sonnet-5-5", 2.0, 10.0, Some(0.10)),
    ("claude-sonnet-5", 2.0, 10.0, None),
    ("claude-sonnet-4-6", 3.0, 15.0, None),
    ("claude-haiku-5-5", 0.10, 0.50, None),
    ("claude-haiku-4-5", 1.0, 5.0, None),
];

/// A per-model pricing override from `~/.config/tcr.json`'s `pricing`
/// map. `input` and `output` are required (a half-specified price is a mistake,
/// not a default); the three cache dimensions fall back to the same multipliers
/// the built-in table uses, except that an OpenAI model's cache writes fall back
/// to its input rate ([`OPENAI_CACHE_WRITE_MULTIPLIER`]).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PricingOverride {
    pub input: f64,
    pub output: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_write_5m: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_write_1h: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_read: Option<f64>,
}

impl PricingOverride {
    /// This override's price for `model`, the id it matched. The model decides the
    /// cache-write defaults: an OpenAI id's are its input rate, every other id's are
    /// Anthropic's 1.25x and 2x.
    fn resolve(&self, model: &str) -> ModelPrice {
        let (write_5m, write_1h) = if is_openai_model_id(model) {
            (OPENAI_CACHE_WRITE_MULTIPLIER, OPENAI_CACHE_WRITE_MULTIPLIER)
        } else {
            (CACHE_WRITE_5M_MULTIPLIER, CACHE_WRITE_1H_MULTIPLIER)
        };
        ModelPrice {
            input: self.input,
            output: self.output,
            cache_write_5m: self.cache_write_5m.unwrap_or(self.input * write_5m),
            cache_write_1h: self.cache_write_1h.unwrap_or(self.input * write_1h),
            cache_read: self
                .cache_read
                .unwrap_or(self.input * CACHE_READ_MULTIPLIER),
        }
    }
}

/// The built-in table plus whatever the config overrides.
#[derive(Debug, Clone, Default)]
pub struct PricingTable {
    overrides: BTreeMap<String, PricingOverride>,
}

impl PricingTable {
    pub const fn new(overrides: BTreeMap<String, PricingOverride>) -> Self {
        Self { overrides }
    }

    /// The price for `model`, or `None` when nothing matches — see the module
    /// docs on why that is not a zero.
    ///
    /// An override is consulted FIRST and wins outright when any of its keys is
    /// a prefix of `model`, even a shorter one than a built-in entry would
    /// match: an operator who writes a price into their config is stating what
    /// this proxy should believe, and a table baked into the binary must not
    /// out-vote it on specificity.
    pub fn lookup(&self, model: &str) -> Option<ModelPrice> {
        let over = self
            .overrides
            .iter()
            .filter(|(prefix, _)| model.starts_with(prefix.as_str()))
            .max_by_key(|(prefix, _)| prefix.len());
        if let Some((_, price)) = over {
            return Some(price.resolve(model));
        }
        let (_, input, output, cache_read) = TABLE
            .iter()
            .filter(|(prefix, _, _, _)| model.starts_with(prefix))
            .max_by_key(|(prefix, _, _, _)| prefix.len())?;
        Some(ModelPrice {
            input: *input,
            output: *output,
            cache_write_5m: input * CACHE_WRITE_5M_MULTIPLIER,
            cache_write_1h: input * CACHE_WRITE_1H_MULTIPLIER,
            cache_read: cache_read.unwrap_or(input * CACHE_READ_MULTIPLIER),
        })
    }
}

/// Cost in **nanodollars** (1e-9 USD) for one request's five token dimensions.
///
/// Nanodollars, not micros: a single cache-read token on Haiku costs 1e-7 USD,
/// which rounds to zero in micros. At ~17k requests a day that rounding is a
/// visible drift in the daily total, and the whole point of this ledger is that
/// the number is trustworthy. `u64` nanodollars tops out around $1.8e10, which
/// no personal fleet will reach.
pub fn cost_nanos(
    price: &ModelPrice,
    input: u64,
    cache_5m: u64,
    cache_1h: u64,
    cache_read: u64,
    output: u64,
) -> u64 {
    // USD/MTok x tokens = USD/1e6; x 1e9 nanodollars/USD = x 1e3.
    let dim = |tokens: u64, usd_per_mtok: f64| (tokens as f64 * usd_per_mtok * 1_000.0).round();
    let total = dim(input, price.input)
        + dim(cache_5m, price.cache_write_5m)
        + dim(cache_1h, price.cache_write_1h)
        + dim(cache_read, price.cache_read)
        + dim(output, price.output);
    if total <= 0.0 { 0 } else { total as u64 }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn table() -> PricingTable {
        PricingTable::default()
    }

    /// The anchor figure: a million base input tokens on Opus 5 is $5.00 exactly.
    #[test]
    fn one_million_opus_input_tokens_costs_five_dollars() {
        let price = table()
            .lookup("claude-opus-5")
            .expect("opus-5 is in the table");
        let nanos = cost_nanos(&price, 1_000_000, 0, 0, 0, 0);
        assert_eq!(nanos, 5_000_000_000, "1M opus-5 input tokens = $5.00");
    }

    /// The reason the ledger splits cache creation at all: a 1h write is twice
    /// base input, a 5m write is 1.25x, so the same token count costs different
    /// money depending on which TTL the client asked for.
    #[test]
    fn a_one_hour_cache_write_bills_at_twice_input() {
        let price = table()
            .lookup("claude-opus-5")
            .expect("opus-5 is in the table");
        let one_hour = cost_nanos(&price, 0, 0, 1_000_000, 0, 0);
        let five_minute = cost_nanos(&price, 0, 1_000_000, 0, 0, 0);
        let base = cost_nanos(&price, 1_000_000, 0, 0, 0, 0);
        assert_eq!(one_hour, base * 2, "1h cache write = 2x input");
        assert_eq!(five_minute, base * 5 / 4, "5m cache write = 1.25x input");
    }

    /// A dated model id — the form that actually arrives in request bodies —
    /// resolves to its family by longest prefix.
    #[test]
    fn a_dated_model_id_resolves_by_prefix() {
        let price = table()
            .lookup("claude-haiku-4-5-20251001")
            .expect("a dated haiku id resolves to the haiku family");
        assert_eq!(price.input, 1.0);
        assert_eq!(price.output, 5.0);
    }

    /// An unknown model is unpriced, never free. This is the case ccusage gets
    /// wrong by returning `0.0`.
    #[test]
    fn an_unknown_model_has_no_price() {
        assert!(table().lookup("gpt-9").is_none());
        assert!(table().lookup("").is_none());
    }

    /// A config override wins over the built-in table for the same model.
    #[test]
    fn a_config_override_beats_the_table() {
        let mut overrides = BTreeMap::new();
        overrides.insert(
            "claude-opus-5".to_string(),
            PricingOverride {
                input: 1.0,
                output: 2.0,
                cache_write_5m: None,
                cache_write_1h: None,
                cache_read: None,
            },
        );
        let price = PricingTable::new(overrides)
            .lookup("claude-opus-5-20260101")
            .expect("the override matches by prefix too");
        assert_eq!(price.input, 1.0, "the override's input price, not $5");
        assert_eq!(price.output, 2.0);
        assert_eq!(price.cache_write_1h, 2.0, "derived from the override, 2x");
    }

    /// A longer built-in prefix beats a shorter one, so a family that shares a
    /// stem with another cannot inherit the wrong price.
    #[test]
    fn a_longer_prefix_wins_over_a_shorter_one() {
        let sonnet_5 = table().lookup("claude-sonnet-5").expect("in the table");
        let sonnet_4_6 = table().lookup("claude-sonnet-4-6").expect("in the table");
        assert_eq!(sonnet_5.input, 2.0);
        assert_eq!(sonnet_4_6.input, 3.0, "4-6 is its own row, not sonnet-5's");
    }

    /// Opus 5.5 is its own row, not priced off Opus 5 by the shorter prefix.
    /// Until 2026-10-06 it was: every Opus 5.5 request read as $5/$25 with
    /// cache reads at $0.50, and `tcr wrap` showed $66,044 for a week that
    /// cost $36,916 at the published rates.
    #[test]
    fn opus_5_5_is_not_priced_off_opus_5() {
        let price = table().lookup("claude-opus-5-5").expect("in the table");
        assert_eq!(price.input, 4.0);
        assert_eq!(price.output, 20.0);
        assert_eq!(
            price.cache_read, 0.20,
            "published read rate, not 0.1x input"
        );
        assert_eq!(price.cache_write_5m, 5.0, "writes keep 1.25x input");
        let opus_5 = table().lookup("claude-opus-5").expect("in the table");
        assert_eq!(opus_5.input, 5.0, "opus-5 itself is unchanged");
        assert_eq!(opus_5.cache_read, 0.5);
    }

    /// The cache-read rate a row publishes is the one a read is billed at:
    /// a million Opus 5.5 cache-read tokens is $0.20, a million Fable 5.1
    /// ones $0.25.
    #[test]
    fn a_published_cache_read_rate_is_what_a_read_costs() {
        let opus = table().lookup("claude-opus-5-5").expect("in the table");
        assert_eq!(cost_nanos(&opus, 0, 0, 0, 1_000_000, 0), 200_000_000);
        let fable = table().lookup("claude-fable-5-1").expect("in the table");
        assert_eq!(cost_nanos(&fable, 0, 0, 0, 1_000_000, 0), 250_000_000);
        let fable_5 = table().lookup("claude-fable-5").expect("in the table");
        assert_eq!(fable_5.cache_read, 1.0, "fable-5 keeps 0.1x input");
    }

    /// The 5.6, Haiku 5.5 and Fable 5.2 rows, read rate included. Each id is one
    /// a shorter prefix (`claude-opus-5`, `claude-sonnet-5`, `claude-fable-5`)
    /// would otherwise price, or nothing would.
    #[test]
    fn the_newest_models_are_priced_by_their_own_rows() {
        let expected = [
            ("claude-opus-5-6", 4.0, 20.0, 0.20),
            ("claude-sonnet-5-6", 2.0, 10.0, 0.10),
            ("claude-sonnet-5-5", 2.0, 10.0, 0.10),
            ("claude-haiku-5-5", 0.10, 0.50, 0.01),
            ("claude-fable-5-2", 8.0, 40.0, 0.20),
            ("claude-mythos-5-2", 8.0, 40.0, 0.20),
        ];
        for (model, input, output, cache_read) in expected {
            let price = table()
                .lookup(model)
                .unwrap_or_else(|| panic!("{model} must be priced"));
            assert_eq!(price.input, input, "{model} input rate");
            assert_eq!(price.output, output, "{model} output rate");
            assert!(
                (price.cache_read - cache_read).abs() < 1e-12,
                "{model} cache read rate: {}",
                price.cache_read
            );
        }
    }

    /// Every model id the cached Anthropic reference prices is priced here, at
    /// that reference's numbers. A drift in either direction is a wrong dollar
    /// figure on an operator's screen, which is worse than no figure.
    #[test]
    fn the_table_matches_the_published_rates() {
        let expected = [
            ("claude-fable-5-1", 10.0, 50.0),
            ("claude-fable-5", 10.0, 50.0),
            ("claude-mythos-5-1", 10.0, 50.0),
            ("claude-mythos-5", 10.0, 50.0),
            ("claude-opus-5-5", 4.0, 20.0),
            ("claude-opus-5", 5.0, 25.0),
            ("claude-opus-4-8", 5.0, 25.0),
            ("claude-opus-4-7", 5.0, 25.0),
            ("claude-opus-4-6", 5.0, 25.0),
            ("claude-sonnet-5-5", 2.0, 10.0),
            ("claude-sonnet-5", 2.0, 10.0),
            ("claude-sonnet-4-6", 3.0, 15.0),
            ("claude-haiku-4-5", 1.0, 5.0),
        ];
        for (model, input, output) in expected {
            let price = table()
                .lookup(model)
                .unwrap_or_else(|| panic!("{model} must be priced"));
            assert_eq!(price.input, input, "{model} input rate");
            assert_eq!(price.output, output, "{model} output rate");
        }
    }

    /// A model Anthropic lists as active but whose rate this table has no source
    /// for is UNPRICED, not guessed. It is the config override's job to add one.
    #[test]
    fn an_unsourced_active_model_is_left_unpriced() {
        assert!(
            table().lookup("claude-sonnet-4-5-20250929").is_none(),
            "no published rate was read for sonnet 4.5, so it must not carry one"
        );
    }

    /// An OpenAI model is priced only by a `pricing` override, and its cache writes default to
    /// its input rate, because a Codex turn reports a cache write inside its input tokens and
    /// OpenAI adds no write premium. Cache reads keep the tenth, and a rate the override names
    /// wins as always. A Claude override keeps Anthropic's 1.25x and 2x: that is the control.
    #[test]
    fn a_gpt_price_override_bills_cache_writes_at_the_input_rate() {
        let price = |input: f64, cache_write_5m: Option<f64>| PricingOverride {
            input,
            output: 10.0,
            cache_write_5m,
            cache_write_1h: None,
            cache_read: None,
        };
        let table = PricingTable::new(BTreeMap::from([
            ("gpt-5.1-codex".to_string(), price(1.25, None)),
            ("codex-mini".to_string(), price(1.5, None)),
            ("gpt-5-mini".to_string(), price(0.25, Some(0.5))),
            ("claude-opus-5".to_string(), price(1.25, None)),
        ]));
        let gpt = table
            .lookup("gpt-5.1-codex-max")
            .expect("the override matches by prefix");
        assert_eq!(
            (gpt.cache_write_5m, gpt.cache_write_1h, gpt.cache_read),
            (1.25, 1.25, 0.125)
        );
        let codex = table
            .lookup("codex-mini-latest")
            .expect("a codex- id is an OpenAI id too");
        assert_eq!((codex.cache_write_5m, codex.cache_write_1h), (1.5, 1.5));
        assert_eq!(
            table.lookup("gpt-5-mini").expect("named").cache_write_5m,
            0.5,
            "a named rate wins"
        );
        let claude = table.lookup("claude-opus-5").expect("the control");
        assert_eq!(
            (claude.cache_write_5m, claude.cache_write_1h),
            (1.5625, 2.5)
        );
        assert!(
            PricingTable::default().lookup("gpt-5.1-codex").is_none(),
            "no built-in OpenAI price"
        );
    }
}
