//! `tcr cloud log`: one machine's events as lines, its final answer, and `--follow`.

use std::collections::HashSet;

use anyhow::Context as _;
use serde_json::Value;
use tokio::time::Instant;

use super::machines::{State, TOO_MANY_HELP};
use super::{
    AT_LIMIT, Cloud, GONE, MachineId, about_machine, coded, list, one_line, printable, time_at,
};
use crate::clients::cloud::CloudId;

/// The events one look asks for, and the default of `--limit`.
const EVENTS: u32 = 100;

/// The longest line an event becomes, its time and kind aside.
const LINE_CHARS: usize = 200;

/// Failed looks in a row before `--follow` gives up.
const MAX_FAILED_LOOKS: u32 = 5;

/// What the machine logs when it may not read the repository it was given.
const CLONE_REFUSED: &str = "Authentication failed while accessing the repository";

const CLONE_HELP: &str = "The machine could not clone the repository: connect GitHub at \
    https://claude.ai/code on that account. An organization with single sign-on needs a sign-in \
    there first.";

impl Cloud {
    /// Print a machine's newest events, oldest first, then its final answer if its turn has
    /// ended. With `follow`, keep printing new ones until it has.
    pub async fn log(
        &self,
        id: &MachineId,
        account: Option<&str>,
        limit: Option<u32>,
        follow: bool,
        json: bool,
        mut print: impl FnMut(&str),
    ) -> anyhow::Result<()> {
        let (login, id) = self.find_for_log(id, account).await?;
        let path = format!(
            "/v1/code/sessions/{id}/events?limit={}",
            limit.unwrap_or(EVENTS)
        );
        let client = self.client_for(&login).await?;
        let mut body = client.get(&path).await.map_err(about_machine)?;
        if json {
            print(&serde_json::to_string_pretty(&body)?);
            return Ok(());
        }
        if body["next_cursor"].is_string() {
            print("(older events are left out; --limit N shows more)");
        }
        let mut seen = HashSet::new();
        let mut failed_looks = 0;
        let mut helped = false;
        let mut watch = Watch {
            next: Instant::now(),
            failed: 0,
            over: None,
        };
        loop {
            let events = list(&body, "data");
            // The API sends the newest first.
            for event in events.iter().rev() {
                let key = event["event_id"].as_str().unwrap_or_default();
                if (key.is_empty() || seen.insert(key.to_string()))
                    && let Some(line) = event_line(event)
                {
                    print(&line);
                }
            }
            if !helped && events.iter().any(clone_refused) {
                print(&format!("\n{CLONE_HELP}"));
                helped = true;
            }
            if let Some(refusal) = not_run(events) {
                self.remember(Vec::new(), vec![(login, refusal)]).await;
                let why = format!("the newest message did not run: {TOO_MANY_HELP}");
                if follow {
                    return Err(coded(AT_LIMIT, why));
                }
                print(&format!("\n{why}"));
                return Ok(());
            }
            let ended = turn_end(events);
            if ended.is_none()
                && let Some(why) = watch.over.take()
            {
                return Err(why);
            }
            if !follow || ended.is_some() {
                print(&ended.map_or_else(|| "\nNo final answer yet.".to_string(), final_answer));
                return Ok(());
            }
            // Asked before the events are read again, so what the machine logged last is printed.
            self.watch(&mut watch, &login, &id).await;
            body = loop {
                tokio::time::sleep(self.poll).await;
                let client = self.client_for(&login).await?;
                match client.get(&path).await {
                    Ok(body) => {
                        failed_looks = 0;
                        break body;
                    }
                    Err(why) if failed_looks + 1 < MAX_FAILED_LOOKS => {
                        failed_looks += 1;
                        tracing::warn!(error = %why, "a look at the machine failed; trying again");
                    }
                    Err(why) => return Err(why).context("the machine stopped answering"),
                }
            };
        }
    }

    /// Look, now and then, whether the machine can still log anything. A closed or broken one
    /// leaves its turn without a result, and following it would never end.
    async fn watch(&self, watch: &mut Watch, login: &str, id: &CloudId) {
        if Instant::now() < watch.next {
            return;
        }
        watch.next = Instant::now() + self.wait_poll;
        // A failed look is no news of the machine; the reads of its events report that trouble.
        let Ok(machine) = self.machine_at(login, id).await else {
            return;
        };
        match machine.map(|m| m.state) {
            Some(State::Closed) => {
                watch.over = Some(coded(GONE, format!("{id} is closed")));
            }
            Some(State::Failed) => {
                watch.failed += 1;
                // Right after a message the list can still show the failure it is to recover from.
                if watch.failed >= 2 {
                    watch.over = Some(coded(1, format!("{id} failed")));
                }
            }
            None => {
                watch.over = Some(coded(GONE, format!("{id} is no longer there")));
            }
            Some(_) => watch.failed = 0,
        }
    }

    /// Whose machine `id` is, and its full id. One this tcr started is known without asking.
    async fn find_for_log(
        &self,
        id: &MachineId,
        account: Option<&str>,
    ) -> anyhow::Result<(String, CloudId)> {
        let file = self.store.read()?;
        let known = id.as_api_id();
        if account.is_none()
            && let Some(machine) = file.machines.get(&known)
            && let Ok(login) = file.login(&machine.login)
            && let Ok(id) = known.parse()
        {
            return Ok((login.name.clone(), id));
        }
        let fleet = self.fleet_for(std::slice::from_ref(id), account).await?;
        let machine = fleet.pick(id)?;
        Ok((machine.login.clone(), machine.id.clone()))
    }
}

/// What `--follow` knows of the machine beside its events.
struct Watch {
    /// When to ask next.
    next: Instant,
    /// Times in a row Anthropic said that it failed.
    failed: u32,
    /// Why it will log nothing more.
    over: Option<anyhow::Error>,
}

/// The result that ended the newest turn: the newest of the events that belong to a turn, when
/// it is a result. A message sent after it starts a turn that has not ended.
pub(super) fn turn_end(newest_first: &[Value]) -> Option<&Value> {
    newest_first
        .iter()
        .find(|event| {
            matches!(
                event["event_type"].as_str(),
                Some("result" | "assistant" | "user")
            )
        })
        .filter(|event| event["event_type"] == "result")
}

/// A machine was refused a place, so its newest message did not run.
#[derive(Clone, Copy)]
pub(super) struct NoPlace {
    pub(super) at_ms: Option<i64>,
    /// Whether it is the organization that has too many machines at work.
    pub(super) organization: bool,
}

/// That the newest message was dropped, which the machine logs in place of running it. Known by
/// the fields of that entry: its words can change, and a log can quote them. Anything the model
/// wrote after the message means that it ran.
pub(super) fn not_run(newest_first: &[Value]) -> Option<NoPlace> {
    newest_first
        .iter()
        .take_while(|event| !matches!(event["event_type"].as_str(), Some("user" | "assistant")))
        .find_map(|event| {
            let data = &event["payload"]["data"];
            let extra = &data["extra"];
            let refused = event["event_type"] == "env_manager_log"
                && data["level"] == "error"
                && extra["provision_error_category"] == "rate_limited";
            refused.then(|| NoPlace {
                at_ms: time_at(event, "created_at"),
                organization: extra["provision_limit_category"] == "org_container_limit",
            })
        })
}

/// The answer in a `result` event, with its line breaks and no other control characters.
fn final_answer(result: &Value) -> String {
    let payload = &result["payload"];
    let text = payload["result"]
        .as_str()
        .or_else(|| payload["subtype"].as_str())
        .unwrap_or("(no text)");
    let text = printable(text);
    let heading = if payload["is_error"] == true {
        "Failed:"
    } else {
        "Final answer:"
    };
    format!("\n{heading}\n{text}")
}

/// Whether the machine itself logged [`CLONE_REFUSED`]. What the model wrote or a command
/// printed does not count: a task can be about that very message.
fn clone_refused(event: &Value) -> bool {
    !matches!(event["event_type"].as_str(), Some("assistant" | "user"))
        && event["payload"].to_string().contains(CLONE_REFUSED)
}

/// `14:03:07 assistant  text`, or nothing for an event with nothing to read.
fn event_line(event: &Value) -> Option<String> {
    let payload = &event["payload"];
    let kind = event["event_type"].as_str().unwrap_or("event");
    let text = match kind {
        "assistant" | "user" => match &payload["message"]["content"] {
            Value::String(text) => text.clone(),
            content => content
                .as_array()?
                .iter()
                .filter_map(block_text)
                .collect::<Vec<_>>()
                .join(" | "),
        },
        "env_manager_log" => payload["data"]["content"].as_str()?.to_string(),
        "result" if payload["is_error"] == true => "the turn failed".to_string(),
        "result" => "the turn ended".to_string(),
        _ => ["subtype", "status"]
            .iter()
            .filter_map(|key| payload[*key].as_str())
            .collect::<Vec<_>>()
            .join(" "),
    };
    let text = one_line(&text, LINE_CHARS);
    if text.is_empty() {
        return None;
    }
    let time = event["created_at"]
        .as_str()
        .and_then(|at| at.get(11..19))
        .unwrap_or("--:--:--");
    Some(one_line(&format!("{time} {kind} {text}"), LINE_CHARS + 60))
}

/// One content block of a message, in a few words.
fn block_text(block: &Value) -> Option<String> {
    match block["type"].as_str()? {
        "text" => block["text"].as_str().map(str::to_string),
        "tool_use" => Some(format!(
            "{} {}",
            block["name"].as_str().unwrap_or("tool"),
            block["input"]
        )),
        "tool_result" => Some(match &block["content"] {
            Value::String(text) => text.clone(),
            other => list_text(other),
        }),
        _ => None,
    }
}

/// The text blocks of a tool result that came as a list.
fn list_text(content: &Value) -> String {
    content
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|block| block["text"].as_str())
        .collect::<Vec<_>>()
        .join(" ")
}
