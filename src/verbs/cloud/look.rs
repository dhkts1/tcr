//! What a machine's newest events say that the session list does not: how many helpers still run,
//! the last thing it said, and whether its newest message was dropped. They also check what the
//! list does say, before a machine is called finished to `wait` or closed.
//!
//! `worker_status: idle` means only that the main thread rests. Subagents and background commands
//! go on without it, and it wakes when one reports. Claude Code logs a `system` event when such a
//! task starts (`task_started`) and when it ends (`task_notification`), and may log the whole set
//! of running ones (`background_tasks_changed`). A task that started and has not ended is a
//! running helper. That none run is known only from such a set or from the whole log, so a long
//! log read in part says "unknown" and never "none".
//!
//! The set is read by Claude Code's own description of it: each event replaces the one before; an
//! entry marked `ambient` is not work; and beside `tasks` there is a list of the ids of subagents
//! that wait for a command of their own and will be started again, where "absent means none".
//! That list's name is not public, so any other list in the event is taken for it.

use std::collections::HashSet;
use std::time::Duration;

use futures::future::join_all;
use serde_json::Value;

use super::launchers::PROMPT_START;
use super::log::{NoPlace, not_run, turn_end};
use super::machines::{Fleet, Machine, State};
use super::{Cloud, list, task_words};
use crate::clients::cloud::{CloudClient, CloudError, CloudId};

/// Event pages read for one row of a table: one, so the table stays cheap.
pub(super) const GLANCE: usize = 1;

/// Event pages read before a machine is called finished: 10,000 events.
pub(super) const THOROUGH: usize = 20;

/// Machines read at the same time.
pub(super) const AT_ONCE: usize = 8;

/// Machines read at the same time for a table: as many as an organization has at work.
const GLANCES_AT_ONCE: usize = 32;

/// Events of a glance, and of one that is to reach back to the task.
const GLANCE_EVENTS: usize = 100;
const TASK_EVENTS: usize = 1000;

/// The longest wait after a 429 before the reads go on.
const SLOW_DOWN: Duration = Duration::from_secs(5);

/// Where the newest turn stands.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Turn {
    Ended,
    /// A message is waiting for the machine, or it is on its way through one: the newest thing
    /// said is a question or an answer with no result after it.
    Asked,
    /// The events do not say.
    Unclear,
}

pub(super) struct Look {
    pub(super) turn: Turn,
    /// How many helpers run, or `None` when the events read do not settle it.
    pub(super) helpers: Option<usize>,
    /// The last text the machine wrote.
    pub(super) said: Option<String>,
    /// That the newest message was dropped for want of a place.
    pub(super) not_run: Option<NoPlace>,
    /// When the newest event was logged, by the main thread or by a helper.
    pub(super) last_event: Option<String>,
    /// The first words of its task, when the log was read back to its beginning.
    task: Option<String>,
    /// Whether it was.
    whole: bool,
}

impl Cloud {
    /// Look at each machine of `fleet` that `wanted` picks, up to `pages` deep, and settle its
    /// state. One that cannot be read keeps the state the list gave it, unless that is finished,
    /// and the fleet's notes and exit code say so.
    ///
    /// A glance at a machine at work also looks for its task, when all that is known is the title:
    /// that is its launcher's name. What it finds is kept, and so is the title when the log is too
    /// long, so no log is read for this twice. Finished machines can be hundreds, so they keep the
    /// title unless the task was learned while they worked.
    pub(super) async fn look_at(
        &self,
        fleet: &mut Fleet,
        pages: usize,
        wanted: impl Fn(&Machine) -> bool,
    ) {
        let mut tasks = Vec::new();
        let mut no_place = Vec::new();
        let mut machines: Vec<&mut Machine> =
            fleet.machines.iter_mut().filter(|m| wanted(m)).collect();
        let mut at_once = if pages == GLANCE {
            GLANCES_AT_ONCE
        } else {
            AT_ONCE
        };
        while !machines.is_empty() {
            let rest = machines.split_off(at_once.min(machines.len()));
            let some = std::mem::replace(&mut machines, rest);
            let looks = join_all(some.iter().map(|m| self.look(m, pages))).await;
            let mut again = Vec::new();
            let mut wait = Duration::ZERO;
            for (machine, look) in some.into_iter().zip(looks) {
                match look {
                    Ok(look) => {
                        let for_task = pages == GLANCE && wants_task(machine);
                        let title = || (for_task && !look.whole).then(|| machine.task.clone());
                        if let Some(task) = look.task.clone().or_else(title)
                            && machine.learn_task(&task)
                        {
                            tasks.push((machine.id.to_string(), task));
                        }
                        if let Some(refusal) = look.not_run {
                            no_place.push((machine.login.clone(), refusal));
                        }
                        machine.settle(look);
                    }
                    Err(why) => match slow_down(&why) {
                        Some(asked) if at_once > 1 => {
                            wait = wait.max(asked.unwrap_or(self.poll).min(SLOW_DOWN));
                            again.push(machine);
                        }
                        _ => {
                            machine.doubt();
                            fleet.unread.push((machine.named(), why));
                        }
                    },
                }
            }
            if !again.is_empty() {
                // Halved each time, so it ends: one at a time, a refusal is a failed read.
                at_once /= 2;
                tokio::time::sleep(wait).await;
                again.append(&mut machines);
                machines = again;
            }
        }
        self.remember(tasks, no_place).await;
    }

    async fn look(&self, machine: &Machine, pages: usize) -> anyhow::Result<Look> {
        let client = self.client_for(&machine.login).await?;
        let size = match pages {
            GLANCE if wants_task(machine) => TASK_EVENTS,
            GLANCE => GLANCE_EVENTS,
            _ => 500,
        };
        Ok(read(&client, &machine.id, pages, size).await?)
    }
}

/// Whether a glance at `machine` is to find its task. Of those at rest only one whose task an older
/// tcr remembered as the prompt of its launcher.
pub(super) fn wants_task(machine: &Machine) -> bool {
    let holds_prompt = || machine.state != State::Closed && machine.task.starts_with(PROMPT_START);
    machine.lacks_task() && (machine.state.is_at_work() || holds_prompt())
}

/// Whether `why` is a 429, and the wait it asks for if it names one.
fn slow_down(why: &anyhow::Error) -> Option<Option<Duration>> {
    match why.downcast_ref()? {
        CloudError::Refused {
            status: 429,
            retry_after,
            ..
        } => Some(retry_after.map(|seconds| Duration::from_secs(seconds.max(0).unsigned_abs()))),
        _ => None,
    }
}

/// Up to `pages` pages of `size` events.
async fn read(
    client: &CloudClient,
    id: &CloudId,
    pages: usize,
    size: usize,
) -> Result<Look, CloudError> {
    let mut events: Vec<Value> = Vec::new();
    let mut cursor = String::new();
    let mut helpers = None;
    let mut whole = false;
    for _ in 0..pages {
        let path = format!("/v1/code/sessions/{id}/events?limit={size}{cursor}");
        let body = client.get(&path).await?;
        events.extend_from_slice(list(&body, "data"));
        let next = next_page(&body);
        whole = next.is_none();
        helpers = running_helpers(&events, whole);
        match next {
            Some(next) if helpers.is_none() => cursor = next,
            _ => break,
        }
    }
    let turn = if turn_end(&events).is_some() {
        Turn::Ended
    } else if matches!(newest_of_a_turn(&events), Some("user" | "assistant")) {
        Turn::Asked
    } else {
        Turn::Unclear
    };
    Ok(Look {
        turn,
        helpers,
        said: last_said(&events),
        not_run: not_run(&events),
        last_event: events
            .first()
            .and_then(|event| event["created_at"].as_str())
            .map(str::to_string),
        task: whole.then(|| task_of(&events)).flatten(),
        whole,
    })
}

/// The `&cursor=` of the page after `body`, or `None` at the end. Only a missing cursor ends a
/// list; a page can be empty.
pub(super) fn next_page(body: &Value) -> Option<String> {
    let next = body["next_cursor"]
        .as_str()
        .filter(|next| !next.is_empty())?;
    let next: String = form_urlencoded::byte_serialize(next.as_bytes()).collect();
    Some(format!("&cursor={next}"))
}

fn newest_of_a_turn(newest_first: &[Value]) -> Option<&str> {
    newest_first
        .iter()
        .filter_map(|event| event["event_type"].as_str())
        .find(|kind| matches!(*kind, "result" | "assistant" | "user"))
}

/// How many helpers run. `whole` says that `newest_first` is the whole log. A count above zero is
/// certain and may be low; zero is given only when it is certain.
fn running_helpers(newest_first: &[Value], whole: bool) -> Option<usize> {
    let mut ended: HashSet<&str> = HashSet::new();
    let mut running: HashSet<&str> = HashSet::new();
    let mut certain = whole;
    for event in newest_first {
        let payload = &event["payload"];
        let task = payload["task_id"].as_str();
        match (payload["subtype"].as_str(), task) {
            (Some("task_notification"), Some(task)) => {
                ended.insert(task);
            }
            (Some("task_started"), Some(task)) if !ended.contains(task) => {
                running.insert(task);
            }
            (Some("background_tasks_changed"), _) => {
                // A set that does not read settles nothing, and hides what an older one said.
                let Some(set) = TaskSet::read(payload) else {
                    return (!running.is_empty()).then_some(running.len());
                };
                running.extend(set.live.iter().filter(|task| !ended.contains(*task)));
                running.retain(|task| !set.ambient.contains(task));
                certain = true;
                break;
            }
            _ => {}
        }
    }
    (certain || !running.is_empty()).then_some(running.len())
}

/// One `background_tasks_changed` event.
struct TaskSet<'a> {
    live: HashSet<&'a str>,
    /// Tasks that run beside the work and are no part of it.
    ambient: HashSet<&'a str>,
}

impl<'a> TaskSet<'a> {
    /// `None` when `tasks` is missing, or any list in it has an entry that does not read.
    fn read(payload: &'a Value) -> Option<Self> {
        let mut set = Self {
            live: HashSet::new(),
            ambient: HashSet::new(),
        };
        for task in payload["tasks"].as_array()? {
            let id = task["task_id"].as_str()?;
            if task["ambient"] == true {
                set.ambient.insert(id);
            } else {
                set.live.insert(id);
            }
        }
        for (key, value) in payload.as_object()? {
            // The messages a `system` event belongs to are ids too, and no helpers.
            if matches!(key.as_str(), "tasks" | "user_message_uuids") {
                continue;
            }
            match value {
                Value::Array(waiting) => {
                    for id in waiting {
                        set.live.insert(id.as_str()?);
                    }
                }
                Value::Object(_) => return None,
                _ => {}
            }
        }
        Some(set)
    }
}

/// The first words of the task, from a whole log. A launcher sends its standing prompt and the text
/// of the run, in one message ([`text_of_run`]) or one after the other, so the task is in the last
/// message before the model wrote anything.
fn task_of(newest_first: &[Value]) -> Option<String> {
    newest_first
        .iter()
        .rev()
        .take_while(|event| event["event_type"] != "assistant")
        .filter(|event| event["event_type"] == "user")
        .filter_map(|event| {
            let content = &event["payload"]["message"]["content"];
            let text = content.as_str().map_or_else(
                || {
                    let blocks = content.as_array().into_iter().flatten();
                    let texts: Vec<&str> = blocks.filter_map(|b| b["text"].as_str()).collect();
                    texts.join(" ")
                },
                str::to_string,
            );
            let text = task_words(text_of_run(&text));
            (!text.is_empty()).then_some(text)
        })
        .last()
}

/// What came with a run, out of a message that begins with the launcher's own prompt. Anthropic
/// puts it in a block of its own, after a few words on who supplied it. Another message is all text.
fn text_of_run(message: &str) -> &str {
    let Some((_, block)) = message.split_once("<routine-fire-payload>") else {
        return message;
    };
    // The text may hold the closing mark too.
    let block = block
        .rsplit_once("</routine-fire-payload>")
        .map_or(block, |(text, _)| text);
    block
        .split_once("own prompt says to.")
        .map_or(block, |(_, text)| text)
}

/// The newest text in a result or an assistant message.
fn last_said(newest_first: &[Value]) -> Option<String> {
    newest_first.iter().find_map(|event| {
        let payload = &event["payload"];
        match event["event_type"].as_str()? {
            "result" => payload["result"].as_str().map(str::to_string),
            "assistant" => {
                let texts: Vec<&str> = list(&payload["message"], "content")
                    .iter()
                    .filter_map(|block| block["text"].as_str())
                    .collect();
                (!texts.is_empty()).then(|| texts.join("\n"))
            }
            _ => None,
        }
        .filter(|text| !text.trim().is_empty())
    })
}
