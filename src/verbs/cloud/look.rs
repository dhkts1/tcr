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

use futures::future::join_all;
use serde_json::Value;

use super::log::{NoPlace, not_run, turn_end};
use super::machines::{Fleet, Machine};
use super::{Cloud, TASK_CHARS, list, one_line};
use crate::clients::cloud::{CloudClient, CloudError, CloudId};

/// Event pages read for one row of a table: one, so the table stays cheap.
pub(super) const GLANCE: usize = 1;

/// Event pages read before a machine is called finished: 10,000 events.
pub(super) const THOROUGH: usize = 20;

/// Event pages of 1,000 read to find the task of one machine.
const TASK_PAGES: usize = 5;

/// Machines read at the same time.
pub(super) const AT_ONCE: usize = 8;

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
    pub(super) task: Option<String>,
}

impl Cloud {
    /// Look at each machine of `fleet` that `wanted` picks, up to `pages` deep, and settle its
    /// state. One that cannot be read keeps the state the list gave it, unless that is finished,
    /// and the fleet's notes and exit code say so.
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
        for some in machines.chunks_mut(AT_ONCE) {
            let looks = join_all(some.iter().map(|m| self.look(&m.login, &m.id, pages))).await;
            for (machine, look) in some.iter_mut().zip(looks) {
                match look {
                    Ok(look) => {
                        if let Some(task) = look.task.clone()
                            && machine.learn_task(&task)
                        {
                            tasks.push((machine.id.to_string(), task));
                        }
                        if let Some(refusal) = look.not_run {
                            no_place.push((machine.login.clone(), refusal));
                        }
                        machine.settle(look);
                    }
                    Err(why) => {
                        machine.doubt();
                        fleet.unread.push((machine.named(), why));
                    }
                }
            }
        }
        self.remember(tasks, no_place).await;
    }

    /// Find the tasks of the machines at work whose title is only their launcher's name. Each is
    /// kept, so its log is read for this once. There can be hundreds of finished ones, so those
    /// keep the title unless the task was learned while they worked.
    pub(super) async fn learn_tasks(&self, fleet: &mut Fleet) {
        let mut tasks = Vec::new();
        let mut machines: Vec<&mut Machine> = fleet
            .machines
            .iter_mut()
            .filter(|m| m.lacks_task() && m.state.is_at_work())
            .collect();
        for some in machines.chunks_mut(AT_ONCE) {
            let found = join_all(some.iter().map(|m| self.find_task(&m.login, &m.id))).await;
            for (machine, task) in some.iter_mut().zip(found) {
                match task {
                    Ok(Some(task)) => {
                        if machine.learn_task(&task) {
                            tasks.push((machine.id.to_string(), task));
                        }
                    }
                    Ok(None) => {}
                    Err(why) => tracing::warn!(
                        error = %why, machine = %machine.id, "its task could not be read"
                    ),
                }
            }
        }
        self.remember(tasks, Vec::new()).await;
    }

    async fn find_task(&self, login: &str, id: &CloudId) -> anyhow::Result<Option<String>> {
        let client = self.client_for(login).await?;
        let mut events: Vec<Value> = Vec::new();
        let mut cursor = String::new();
        for _ in 0..TASK_PAGES {
            let path = format!("/v1/code/sessions/{id}/events?limit=1000{cursor}");
            let body = client.get(&path).await?;
            events.extend_from_slice(list(&body, "data"));
            match next_page(&body) {
                Some(next) => cursor = next,
                None => return Ok(task_of(&events)),
            }
        }
        Ok(None)
    }

    async fn look(&self, login: &str, id: &CloudId, pages: usize) -> anyhow::Result<Look> {
        let client = self.client_for(login).await?;
        Ok(read(&client, id, pages).await?)
    }
}

async fn read(client: &CloudClient, id: &CloudId, pages: usize) -> Result<Look, CloudError> {
    // Deep reads take bigger pages than a glance, which wants only the last few lines.
    let size = if pages == GLANCE { 100 } else { 500 };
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

/// The first words of the task, from a whole log. A launcher sends its standing prompt and then the
/// text of the run, so the task is the last message before the model wrote anything.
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
            let text = one_line(&text, TASK_CHARS);
            (!text.is_empty()).then_some(text)
        })
        .last()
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
