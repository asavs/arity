//! Intent-only CLI and detached single-writer worker entrypoint for Arity v0.0.1.
//!
//! Invariant: ONLY `arity worker --thread <id> [--once]` invokes `runner::run_turn_once`.
//! Every other subcommand exclusively appends idempotent intents to SQLite and reads/tails state.

use std::fs::File;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, bail, ensure};
use std::collections::HashMap;

use arity_core::catalog;
use arity_core::codec::ModelClient;
use arity_core::ffi::ArityClient;
use arity_core::runner::{self, DEFAULT_SYSTEM_PROMPT};
use arity_core::secrets;
use arity_core::store::{LeaseRow, Store};
use arity_core::types::{
    AuthKind, CostTier, DeliveryMode, Entry, EntryKind, ProviderConfig, ThreadRow, ThreadStatus,
    WireCodec, now_ms,
};
use arity_core::workspace;
use serde_json::{Value, json};

const USAGE: &str = "\
arity v0.0.1

Usage:
  arity [--data-dir <path>] <command> [options]

Commands:
  create <thread> --model <spec|canonical> [--via <plan>] [--dir <path>] [--system <text>] [--req-id <id>] [--json]
  chat <thread> [--model <spec|canonical>] [--via <plan>] [--dir <path>] [--system <text>] [--mode steer|after_turn|inbox] [--req-id <id>] [--no-spawn] [--no-wait] <text...>
  steer <thread> [--model <spec|canonical>] [--via <plan>] [--req-id <id>] [--no-spawn] [--json] <text...>
  stop <thread> [--req-id <id>] [--json]
  fork <from_entry_id> <new_thread> [--model <spec|canonical>] [--via <plan>] [--req-id <id>] [--json]
  worker --thread <thread> [--once]
  log <thread> [--causal] [--json]
  status [<thread>] [--json]
  diff <thread> [--json]
  apply <thread> [--req-id <id>] [--json]
  replay-check [--json]
  accounts [--json]
  account add <label> --vendor <v> --auth api_key|codex_oauth|none [--slot <s>] [--plan <p>] [--plan-label <l>] [--url <u>] [--wire <w>] [--tier <t>] [--models <m1,m2>] [--json]
  account rename <account_id> <new_label>
  account rm <account_id> [--json]
  models [--json]
  providers [--refresh] [--json]
  provider set <name> <url> --wire chat_completions|responses|anthropic_messages|google_gemini [--account <id>] [--plan-label <l>] [--needs-key] [--key-name <k>] [--session-header <h>] [--models <m1,m2>] [--enabled true|false] [--priority <n>] [--tier local|free|promo|subscription|metered] [--json]
  provider rm <name> [--json]
  provider enable <name>
  provider disable <name>
  provider order <plan1> <plan2> ... [--json]
  limits [<provider>] [--json]
  key set <name> [<key>]
  key rm <name>
  login [--account <id|slot>]
  logout [--account <id|slot>]
  whoami [--account <id|slot>]";

fn main() {
    if let Err(err) = run() {
        eprintln!("error: {err:#}");
        std::process::exit(1);
    }
}

fn run() -> Result<()> {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        println!("{USAGE}");
        return Ok(());
    }

    let mut data_dir: Option<PathBuf> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--data-dir" => {
                let val = args
                    .get(i + 1)
                    .ok_or_else(|| anyhow!("--data-dir requires a path"))?;
                data_dir = Some(PathBuf::from(val));
                args.drain(i..=i + 1);
            }
            s if s.starts_with("--data-dir=") => {
                let val = s.trim_start_matches("--data-dir=");
                data_dir = Some(PathBuf::from(val));
                args.remove(i);
            }
            "--" => break,
            _ => i += 1,
        }
    }

    let data_dir = data_dir.unwrap_or_else(arity_core::default_data_dir);
    let Some((cmd, rest)) = args.split_first() else {
        println!("{USAGE}");
        return Ok(());
    };

    match cmd.as_str() {
        "-h" | "--help" | "help" => {
            println!("{USAGE}");
            Ok(())
        }
        "-V" | "--version" | "version" => {
            println!("arity {}", env!("CARGO_PKG_VERSION"));
            Ok(())
        }
        sub if matches!(
            sub,
            "create"
                | "chat"
                | "steer"
                | "stop"
                | "fork"
                | "worker"
                | "log"
                | "status"
                | "diff"
                | "apply"
                | "replay-check"
                | "accounts"
                | "account"
                | "models"
                | "providers"
                | "provider"
                | "limits"
                | "key"
                | "login"
                | "logout"
                | "whoami"
        ) && wants_help(rest) =>
        {
            println!("{USAGE}");
            Ok(())
        }
        "create" => cmd_create(&data_dir, rest),
        "chat" => cmd_chat(&data_dir, rest),
        "steer" => cmd_steer(&data_dir, rest),
        "stop" => cmd_stop(&data_dir, rest),
        "fork" => cmd_fork(&data_dir, rest),
        "worker" => cmd_worker(&data_dir, rest),
        "log" => cmd_log(&data_dir, rest),
        "status" => cmd_status(&data_dir, rest),
        "diff" => cmd_diff(&data_dir, rest),
        "apply" => cmd_apply(&data_dir, rest),
        "replay-check" => cmd_replay_check(&data_dir, rest),
        "accounts" => cmd_accounts(&data_dir, rest),
        "account" => cmd_account(&data_dir, rest),
        "models" => cmd_models(&data_dir, rest),
        "providers" => cmd_providers(&data_dir, rest),
        "provider" => cmd_provider(&data_dir, rest),
        "limits" => cmd_limits(&data_dir, rest),
        "key" => cmd_key(&data_dir, rest),
        "login" => cmd_login(&data_dir, rest),
        "logout" => cmd_logout(&data_dir, rest),
        "whoami" => cmd_whoami(&data_dir, rest),
        other => bail!("unknown command '{other}'\n\n{USAGE}"),
    }
}

// -----------------------------------------------------------------------------
// Utilities
// -----------------------------------------------------------------------------

fn wants_help(args: &[String]) -> bool {
    for arg in args {
        if arg == "--" {
            break;
        }
        if arg == "-h" || arg == "--help" {
            return true;
        }
    }
    false
}

fn take_flag_value(args: &[String], idx: &mut usize, flag: &str) -> Result<String> {
    let cur = &args[*idx];
    if let Some((_, v)) = cur.split_once('=') {
        return Ok(v.to_string());
    }
    *idx += 1;
    args.get(*idx)
        .cloned()
        .ok_or_else(|| anyhow!("{flag} requires a value"))
}

fn flag_name(arg: &str) -> &str {
    arg.split_once('=').map_or(arg, |(k, _)| k)
}

fn random_req_id() -> String {
    let mut bytes = [0u8; 16];
    let filled = File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .is_ok();
    if !filled {
        static SEQ: AtomicU64 = AtomicU64::new(1);
        let t = now_ms() as u64;
        let pid = std::process::id() as u64;
        let seq = SEQ.fetch_add(1, Ordering::Relaxed);
        let a = t ^ (pid.rotate_left(17));
        let b = seq.wrapping_mul(0x9e3779b97f4a7c15) ^ t.rotate_right(13);
        bytes[..8].copy_from_slice(&a.to_le_bytes());
        bytes[8..].copy_from_slice(&b.to_le_bytes());
    }
    let mut hex = String::with_capacity(32);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

fn lease_is_live(lease: Option<&LeaseRow>) -> bool {
    lease.is_some_and(|l| l.lease_until_ms > now_ms() && Store::pid_is_alive(l.owner_pid))
}

fn spawn_detached_worker(data_dir: &Path, thread_id: &str) -> Result<()> {
    let exe = std::env::current_exe().context("failed to resolve current arity binary")?;
    let mut cmd = Command::new(exe);
    cmd.arg("--data-dir")
        .arg(data_dir)
        .args(["worker", "--thread", thread_id, "--once"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        cmd.process_group(0);
    }
    cmd.spawn().context("failed to spawn background worker")?;
    Ok(())
}

fn short_sha(sha: Option<&str>) -> &str {
    match sha {
        Some(s) if s.len() >= 12 => &s[..12],
        Some(s) if !s.is_empty() => s,
        _ => "-",
    }
}

fn read_text_or_stdin(parts: &[String]) -> Result<String> {
    if !parts.is_empty() {
        return Ok(parts.join(" "));
    }
    let is_tty = unsafe { libc::isatty(libc::STDIN_FILENO) } != 0;
    if is_tty {
        bail!("message text is required");
    }
    let mut buf = String::new();
    io::stdin().read_to_string(&mut buf)?;
    let trimmed = buf.trim_end_matches(['\r', '\n']).to_string();
    if trimmed.is_empty() {
        bail!("message text is required");
    }
    Ok(trimmed)
}

// -----------------------------------------------------------------------------
// Intent commands (never call runner directly)
// -----------------------------------------------------------------------------

fn cmd_create(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut thread_id: Option<String> = None;
    let mut model: Option<String> = None;
    let mut via: Option<String> = None;
    let mut dir: Option<String> = None;
    let mut system: Option<String> = None;
    let mut req_id: Option<String> = None;
    let mut as_json = false;

    let mut i = 0;
    while i < args.len() {
        match flag_name(&args[i]) {
            "--model" => model = Some(take_flag_value(args, &mut i, "--model")?),
            "--via" => via = Some(take_flag_value(args, &mut i, "--via")?),
            "--dir" => dir = Some(take_flag_value(args, &mut i, "--dir")?),
            "--system" => system = Some(take_flag_value(args, &mut i, "--system")?),
            "--req-id" => req_id = Some(take_flag_value(args, &mut i, "--req-id")?),
            "--json" => as_json = true,
            other if other.starts_with('-') => bail!("unknown flag '{other}' for create"),
            _ => {
                if thread_id.is_none() {
                    thread_id = Some(args[i].clone());
                } else {
                    bail!("unexpected positional argument '{}'", args[i]);
                }
            }
        }
        i += 1;
    }

    let thread_id = thread_id.ok_or_else(|| anyhow!("create requires <thread>"))?;
    let raw_model = model.ok_or_else(|| anyhow!("create requires --model <provider>:<model> or canonical id"))?;
    let system = system.unwrap_or_else(|| DEFAULT_SYSTEM_PROMPT.to_string());
    let req_id = req_id.unwrap_or_else(random_req_id);

    let mut store = Store::open(data_dir)?;
    if let Some(existing) = store.find_entry_by_request_id(&req_id)? {
        if as_json {
            println!("{}", serde_json::to_string_pretty(&existing)?);
        } else {
            println!(
                "created thread={} entry_id={} model={} base_tree_sha={} req_id={}",
                existing.thread_id,
                existing.id,
                existing.body["model"].as_str().unwrap_or(&raw_model),
                short_sha(existing.tree_sha.as_deref()),
                existing.request_id.as_deref().unwrap_or(&req_id),
            );
        }
        return Ok(());
    }
    let model = store.resolve_model_spec(&raw_model, via.as_deref())?;
    let already_exists = store.get_thread(&thread_id)?.is_some();

    let (source_dir, base_commit, base_tree_sha) = if !already_exists {
        if let Some(ref d) = dir {
            let ws = workspace::init_workspace(data_dir, &thread_id, Path::new(d))?;
            (
                Some(ws.source_dir),
                Some(ws.base_commit),
                Some(ws.base_tree_sha),
            )
        } else {
            (None, None, None)
        }
    } else {
        (None, None, None)
    };

    let entry = store.create_thread(
        &thread_id,
        &model,
        source_dir.as_deref(),
        base_commit.as_deref(),
        base_tree_sha.as_deref(),
        &system,
        &req_id,
    )?;

    if as_json {
        println!("{}", serde_json::to_string_pretty(&entry)?);
    } else {
        println!(
            "created thread={} entry_id={} model={} base_tree_sha={} req_id={}",
            entry.thread_id,
            entry.id,
            entry.body["model"].as_str().unwrap_or(&model),
            short_sha(entry.tree_sha.as_deref()),
            entry.request_id.as_deref().unwrap_or(&req_id),
        );
    }
    Ok(())
}

fn cmd_chat(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut thread_id: Option<String> = None;
    let mut model: Option<String> = None;
    let mut via: Option<String> = None;
    let mut dir: Option<String> = None;
    let mut system: Option<String> = None;
    let mut mode = DeliveryMode::Steer;
    let mut req_id: Option<String> = None;
    let mut no_spawn = false;
    let mut no_wait = false;
    let mut text_parts: Vec<String> = Vec::new();
    let mut after_sep = false;

    let mut i = 0;
    while i < args.len() {
        if !after_sep {
            match flag_name(&args[i]) {
                "--" => {
                    after_sep = true;
                    i += 1;
                    continue;
                }
                "--model" => {
                    model = Some(take_flag_value(args, &mut i, "--model")?);
                    i += 1;
                    continue;
                }
                "--via" => {
                    via = Some(take_flag_value(args, &mut i, "--via")?);
                    i += 1;
                    continue;
                }
                "--dir" => {
                    dir = Some(take_flag_value(args, &mut i, "--dir")?);
                    i += 1;
                    continue;
                }
                "--system" => {
                    system = Some(take_flag_value(args, &mut i, "--system")?);
                    i += 1;
                    continue;
                }
                "--mode" => {
                    let raw = take_flag_value(args, &mut i, "--mode")?;
                    mode = DeliveryMode::parse(&raw)?;
                    i += 1;
                    continue;
                }
                "--req-id" => {
                    req_id = Some(take_flag_value(args, &mut i, "--req-id")?);
                    i += 1;
                    continue;
                }
                "--no-spawn" => {
                    no_spawn = true;
                    i += 1;
                    continue;
                }
                "--no-wait" => {
                    no_wait = true;
                    i += 1;
                    continue;
                }
                other if other.starts_with('-') => bail!("unknown flag '{other}' for chat"),
                _ => {}
            }
        }
        if thread_id.is_none() {
            thread_id = Some(args[i].clone());
        } else {
            text_parts.push(args[i].clone());
        }
        i += 1;
    }

    let thread_id = thread_id.ok_or_else(|| anyhow!("chat requires <thread>"))?;
    let text = read_text_or_stdin(&text_parts)?;
    let req_id = req_id.unwrap_or_else(random_req_id);

    let mut store = Store::open(data_dir)?;
    let already_committed = store.find_entry_by_request_id(&req_id)?.is_some();
    let existing_thread = store.get_thread(&thread_id)?;
    let resolved_model = if already_committed {
        None
    } else if let Some(m) = model.as_deref() {
        Some(store.resolve_model_spec(m, via.as_deref())?)
    } else if let Some(vp) = via.as_deref() {
        let base_model = existing_thread
            .as_ref()
            .map(|t| t.model.as_str())
            .ok_or_else(|| anyhow!("--via requires --model when creating a new thread"))?;
        Some(store.resolve_model_spec(base_model, Some(vp))?)
    } else {
        None
    };
    let created_now = if existing_thread.is_none() {
        let model_spec = resolved_model.as_deref().ok_or_else(|| {
            anyhow!("thread '{thread_id}' does not exist; pass --model <provider>:<model> to create it")
        })?;
        let create_req_id = format!("{req_id}:create");
        let (source_dir, base_commit, base_tree_sha) = if let Some(ref d) = dir {
            let ws = workspace::init_workspace(data_dir, &thread_id, Path::new(d))?;
            (
                Some(ws.source_dir),
                Some(ws.base_commit),
                Some(ws.base_tree_sha),
            )
        } else {
            (None, None, None)
        };
        let sys = system.as_deref().unwrap_or(DEFAULT_SYSTEM_PROMPT);
        store.create_thread(
            &thread_id,
            model_spec,
            source_dir.as_deref(),
            base_commit.as_deref(),
            base_tree_sha.as_deref(),
            sys,
            &create_req_id,
        )?;
        true
    } else {
        false
    };

    let model_override = if created_now { None } else { resolved_model.as_deref() };
    let delivery = store.enqueue_delivery(&thread_id, mode, &text, model_override, &req_id)?;

    let should_spawn = !no_spawn && mode != DeliveryMode::Inbox;
    if should_spawn && !lease_is_live(store.read_lease(&thread_id)?.as_ref()) {
        spawn_detached_worker(data_dir, &thread_id)?;
    }

    if no_wait || mode == DeliveryMode::Inbox {
        println!(
            "queued thread={} entry_id={} mode={} req_id={}",
            delivery.thread_id,
            delivery.id,
            mode.as_str(),
            delivery.request_id.as_deref().unwrap_or(&req_id),
        );
        return Ok(());
    }

    tail_delivery(&store, data_dir, &thread_id, delivery.id, should_spawn)
}

fn tail_delivery(
    store: &Store,
    data_dir: &Path,
    thread_id: &str,
    delivery_id: i64,
    allow_respawn: bool,
) -> Result<()> {
    let mut last_entry_id = delivery_id;
    let mut printed_partial_len: usize = 0;
    let mut streamed_any = false;
    let mut accepted = false;
    let mut last_error: Option<String> = None;
    let mut respawned = false;
    let started = Instant::now();

    loop {
        let new_entries = store.thread_entries(thread_id, last_entry_id)?;
        for entry in new_entries {
            last_entry_id = entry.id;
            match entry.kind {
                EntryKind::DeliveryAccepted => {
                    if entry
                        .body
                        .get("delivery_ids")
                        .and_then(Value::as_array)
                        .is_some_and(|arr| arr.iter().any(|v| v.as_i64() == Some(delivery_id)))
                    {
                        accepted = true;
                    }
                }
                EntryKind::ModelCompleted => {
                    let text = entry.body["text"].as_str().unwrap_or("");
                    flush_remaining_text(text, &mut printed_partial_len, &mut streamed_any)?;
                }
                EntryKind::ModelInterrupted => {
                    let text = entry.body["text"].as_str().unwrap_or("");
                    flush_remaining_text(text, &mut printed_partial_len, &mut streamed_any)?;
                }
                EntryKind::ToolCall => {
                    let name = entry.body["name"].as_str().unwrap_or("");
                    eprintln!("[tool] {name}");
                }
                EntryKind::ToolResult => {
                    let name = entry.body["name"].as_str().unwrap_or("");
                    let status = entry.body["status"].as_str().unwrap_or("");
                    if status != "ok" {
                        eprintln!("[tool:{status}] {name}");
                    }
                }
                EntryKind::TurnFinished => {
                    if let Some(err) = entry.body["error"].as_str() {
                        last_error = Some(err.to_string());
                    }
                }
                _ => {}
            }
        }

        if !accepted {
            let still_queued = store
                .pending_deliveries(thread_id)?
                .iter()
                .any(|d| d.entry_id == delivery_id);
            if !still_queued {
                accepted = true;
            }
        }

        let lease = store.read_lease(thread_id)?;
        let live_lease = lease_is_live(lease.as_ref());
        if let Some(ref l) = lease {
            if l.partial_text.len() > printed_partial_len
                && l.partial_text.is_char_boundary(printed_partial_len)
            {
                let delta = &l.partial_text[printed_partial_len..];
                print!("{delta}");
                io::stdout().flush()?;
                printed_partial_len = l.partial_text.len();
                streamed_any = true;
            } else if l.partial_text.len() < printed_partial_len {
                printed_partial_len = 0;
            }
        }

        let thread = store
            .get_thread(thread_id)?
            .ok_or_else(|| anyhow!("thread '{thread_id}' not found"))?;

        if accepted
            && matches!(
                thread.status,
                ThreadStatus::Idle | ThreadStatus::Halted | ThreadStatus::Applied
            )
            && !live_lease
        {
            // One final drain in case TurnFinished / ModelCompleted committed right as lease cleared.
            for entry in store.thread_entries(thread_id, last_entry_id)? {
                match entry.kind {
                    EntryKind::ModelCompleted | EntryKind::ModelInterrupted => {
                        let text = entry.body["text"].as_str().unwrap_or("");
                        flush_remaining_text(text, &mut printed_partial_len, &mut streamed_any)?;
                    }
                    EntryKind::TurnFinished => {
                        if let Some(err) = entry.body["error"].as_str() {
                            last_error = Some(err.to_string());
                        }
                    }
                    _ => {}
                }
            }
            if thread.status == ThreadStatus::Halted
                && let Some(err) = last_error
            {
                bail!("{err}");
            }
            return Ok(());
        }

        // If a previous worker finished just before seeing our delivery, spawn once more.
        if !accepted
            && !live_lease
            && allow_respawn
            && !respawned
            && thread.status == ThreadStatus::Idle
            && started.elapsed() >= Duration::from_millis(300)
        {
            respawned = true;
            spawn_detached_worker(data_dir, thread_id)?;
        }

        // Guard against hanging if worker halted with an error before accepting the delivery.
        if !accepted
            && !live_lease
            && thread.status == ThreadStatus::Halted
            && started.elapsed() >= Duration::from_millis(500)
        {
            if let Some(err) = last_error {
                bail!("{err}");
            }
            bail!("thread '{thread_id}' halted before accepting delivery {delivery_id}");
        }

        std::thread::sleep(Duration::from_millis(30));
    }
}

fn flush_remaining_text(
    text: &str,
    printed_partial_len: &mut usize,
    streamed_any: &mut bool,
) -> Result<()> {
    if text.len() > *printed_partial_len && text.is_char_boundary(*printed_partial_len) {
        print!("{}", &text[*printed_partial_len..]);
        *streamed_any = true;
    }
    if *streamed_any && !text.ends_with('\n') {
        println!();
    }
    io::stdout().flush()?;
    *printed_partial_len = 0;
    *streamed_any = false;
    Ok(())
}

fn cmd_steer(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut thread_id: Option<String> = None;
    let mut model: Option<String> = None;
    let mut via: Option<String> = None;
    let mut req_id: Option<String> = None;
    let mut no_spawn = false;
    let mut as_json = false;
    let mut text_parts: Vec<String> = Vec::new();
    let mut after_sep = false;

    let mut i = 0;
    while i < args.len() {
        if !after_sep {
            match flag_name(&args[i]) {
                "--" => {
                    after_sep = true;
                    i += 1;
                    continue;
                }
                "--model" => {
                    model = Some(take_flag_value(args, &mut i, "--model")?);
                    i += 1;
                    continue;
                }
                "--via" => {
                    via = Some(take_flag_value(args, &mut i, "--via")?);
                    i += 1;
                    continue;
                }
                "--req-id" => {
                    req_id = Some(take_flag_value(args, &mut i, "--req-id")?);
                    i += 1;
                    continue;
                }
                "--no-spawn" => {
                    no_spawn = true;
                    i += 1;
                    continue;
                }
                "--json" => {
                    as_json = true;
                    i += 1;
                    continue;
                }
                other if other.starts_with('-') => bail!("unknown flag '{other}' for steer"),
                _ => {}
            }
        }
        if thread_id.is_none() {
            thread_id = Some(args[i].clone());
        } else {
            text_parts.push(args[i].clone());
        }
        i += 1;
    }

    let thread_id = thread_id.ok_or_else(|| anyhow!("steer requires <thread>"))?;
    let text = read_text_or_stdin(&text_parts)?;
    let req_id = req_id.unwrap_or_else(random_req_id);

    let mut store = Store::open(data_dir)?;
    let resolved_model = if store.find_entry_by_request_id(&req_id)?.is_some() {
        None
    } else if let Some(m) = model.as_deref() {
        Some(store.resolve_model_spec(m, via.as_deref())?)
    } else if let Some(vp) = via.as_deref() {
        let current = store
            .get_thread(&thread_id)?
            .ok_or_else(|| anyhow!("thread '{thread_id}' not found"))?;
        Some(store.resolve_model_spec(&current.model, Some(vp))?)
    } else {
        None
    };
    let entry = store.enqueue_delivery(
        &thread_id,
        DeliveryMode::Steer,
        &text,
        resolved_model.as_deref(),
        &req_id,
    )?;

    if !no_spawn && !lease_is_live(store.read_lease(&thread_id)?.as_ref()) {
        spawn_detached_worker(data_dir, &thread_id)?;
    }

    if as_json {
        println!("{}", serde_json::to_string_pretty(&entry)?);
    } else {
        println!(
            "steered thread={} entry_id={} req_id={}",
            entry.thread_id,
            entry.id,
            entry.request_id.as_deref().unwrap_or(&req_id),
        );
    }
    Ok(())
}

fn cmd_stop(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut thread_id: Option<String> = None;
    let mut req_id: Option<String> = None;
    let mut as_json = false;

    let mut i = 0;
    while i < args.len() {
        match flag_name(&args[i]) {
            "--req-id" => req_id = Some(take_flag_value(args, &mut i, "--req-id")?),
            "--json" => as_json = true,
            other if other.starts_with('-') => bail!("unknown flag '{other}' for stop"),
            _ => {
                if thread_id.is_none() {
                    thread_id = Some(args[i].clone());
                } else {
                    bail!("unexpected positional argument '{}'", args[i]);
                }
            }
        }
        i += 1;
    }

    let thread_id = thread_id.ok_or_else(|| anyhow!("stop requires <thread>"))?;
    let req_id = req_id.unwrap_or_else(random_req_id);

    let mut store = Store::open(data_dir)?;
    let entry = store.request_stop(&thread_id, "user", &req_id)?;

    if as_json {
        println!("{}", serde_json::to_string_pretty(&entry)?);
    } else {
        println!(
            "stop_requested thread={} entry_id={} req_id={}",
            entry.thread_id,
            entry.id,
            entry.request_id.as_deref().unwrap_or(&req_id),
        );
    }
    Ok(())
}

fn cmd_fork(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut from_entry_id: Option<i64> = None;
    let mut new_thread: Option<String> = None;
    let mut model: Option<String> = None;
    let mut via: Option<String> = None;
    let mut req_id: Option<String> = None;
    let mut as_json = false;

    let mut i = 0;
    while i < args.len() {
        match flag_name(&args[i]) {
            "--model" => model = Some(take_flag_value(args, &mut i, "--model")?),
            "--via" => via = Some(take_flag_value(args, &mut i, "--via")?),
            "--req-id" => req_id = Some(take_flag_value(args, &mut i, "--req-id")?),
            "--json" => as_json = true,
            other if other.starts_with('-') => bail!("unknown flag '{other}' for fork"),
            _ => {
                if from_entry_id.is_none() {
                    let parsed = args[i]
                        .parse::<i64>()
                        .with_context(|| format!("invalid entry id '{}'", args[i]))?;
                    from_entry_id = Some(parsed);
                } else if new_thread.is_none() {
                    new_thread = Some(args[i].clone());
                } else {
                    bail!("unexpected positional argument '{}'", args[i]);
                }
            }
        }
        i += 1;
    }

    let from_entry_id =
        from_entry_id.ok_or_else(|| anyhow!("fork requires <from_entry_id> <new_thread>"))?;
    let new_thread =
        new_thread.ok_or_else(|| anyhow!("fork requires <from_entry_id> <new_thread>"))?;
    let req_id = req_id.unwrap_or_else(random_req_id);

    let mut store = Store::open(data_dir)?;
    let resolved_model = if store.find_entry_by_request_id(&req_id)?.is_some() {
        None
    } else if let Some(m) = model.as_deref() {
        Some(store.resolve_model_spec(m, via.as_deref())?)
    } else if let Some(vp) = via.as_deref() {
        let src_entry = store
            .get_entry(from_entry_id)?
            .ok_or_else(|| anyhow!("entry {from_entry_id} not found"))?;
        let src_thread = store
            .get_thread(&src_entry.thread_id)?
            .ok_or_else(|| anyhow!("source thread '{}' not found", src_entry.thread_id))?;
        Some(store.resolve_model_spec(&src_thread.model, Some(vp))?)
    } else {
        None
    };
    let entry = store.fork_thread(&new_thread, from_entry_id, resolved_model.as_deref(), &req_id)?;

    if !lease_is_live(store.read_lease(&new_thread)?.as_ref())
        && let Some(thread) = store.get_thread(&new_thread)?
        && let (Some(src), Some(sha)) = (
            thread.source_dir.as_deref().filter(|s| !s.is_empty()),
            thread.last_tree_sha.as_deref().filter(|s| !s.is_empty()),
        )
    {
        workspace::materialize_workspace(data_dir, &new_thread, Path::new(src), sha)?;
    }

    if as_json {
        println!("{}", serde_json::to_string_pretty(&entry)?);
    } else {
        println!(
            "forked thread={} from_entry_id={} entry_id={} model={} tree_sha={} req_id={}",
            entry.thread_id,
            from_entry_id,
            entry.id,
            entry.body["model"].as_str().unwrap_or("-"),
            short_sha(entry.tree_sha.as_deref()),
            entry.request_id.as_deref().unwrap_or(&req_id),
        );
    }
    Ok(())
}

// -----------------------------------------------------------------------------
// Worker subcommand (the ONLY place that calls runner::run_turn_once)
// -----------------------------------------------------------------------------

fn cmd_worker(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut thread_id: Option<String> = None;
    let mut once = false;

    let mut i = 0;
    while i < args.len() {
        match flag_name(&args[i]) {
            "--thread" => thread_id = Some(take_flag_value(args, &mut i, "--thread")?),
            "--once" => once = true,
            other if other.starts_with('-') => bail!("unknown flag '{other}' for worker"),
            _ => {
                if thread_id.is_none() {
                    thread_id = Some(args[i].clone());
                } else {
                    bail!("unexpected positional argument '{}'", args[i]);
                }
            }
        }
        i += 1;
    }

    let thread_id = thread_id.ok_or_else(|| anyhow!("worker requires --thread <thread>"))?;
    let client = ModelClient::new();
    if once {
        runner::run_turn_once(data_dir, &thread_id, &client)?;
    } else {
        runner::run_worker_until_idle(data_dir, &thread_id, &client)?;
    }
    Ok(())
}

// -----------------------------------------------------------------------------
// Read / inspection / workspace / admin commands
// -----------------------------------------------------------------------------

fn cmd_log(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut thread_id: Option<String> = None;
    let mut causal = false;
    let mut as_json = false;

    let mut i = 0;
    while i < args.len() {
        match flag_name(&args[i]) {
            "--causal" => causal = true,
            "--json" => as_json = true,
            other if other.starts_with('-') => bail!("unknown flag '{other}' for log"),
            _ => {
                if thread_id.is_none() {
                    thread_id = Some(args[i].clone());
                } else {
                    bail!("unexpected positional argument '{}'", args[i]);
                }
            }
        }
        i += 1;
    }

    let thread_id = thread_id.ok_or_else(|| anyhow!("log requires <thread>"))?;
    let store = Store::open(data_dir)?;
    let thread = store
        .get_thread(&thread_id)?
        .ok_or_else(|| anyhow!("thread '{thread_id}' not found"))?;

    let entries = if causal {
        match thread.head_entry_id {
            Some(hid) => store.causal_chain(hid)?,
            None => Vec::new(),
        }
    } else {
        store.thread_entries(&thread_id, 0)?
    };

    if as_json {
        println!("{}", serde_json::to_string_pretty(&entries)?);
        return Ok(());
    }

    for entry in &entries {
        let req = entry.request_id.as_deref().unwrap_or("-");
        println!(
            "#{} e={} {:<18} tree={} req={} {}",
            entry.id,
            entry.epoch,
            entry.kind.as_str(),
            short_sha(entry.tree_sha.as_deref()),
            req,
            summarize_entry(entry),
        );
    }
    Ok(())
}

fn summarize_entry(entry: &Entry) -> String {
    match entry.kind {
        EntryKind::ThreadCreated => format!(
            "model={} dir={}",
            entry.body["model"].as_str().unwrap_or("-"),
            entry.body["source_dir"].as_str().unwrap_or("-"),
        ),
        EntryKind::ThreadForked => format!(
            "from=#{} model={}",
            entry.body["from_entry_id"].as_i64().unwrap_or(0),
            entry.body["model"].as_str().unwrap_or("-"),
        ),
        EntryKind::DeliveryQueued => format!(
            "mode={} text={:?}",
            entry.body["mode"].as_str().unwrap_or("-"),
            truncate_preview(entry.body["text"].as_str().unwrap_or(""), 80),
        ),
        EntryKind::DeliveryAccepted => format!(
            "ids={} text={:?}",
            entry.body["delivery_ids"],
            truncate_preview(entry.body["text"].as_str().unwrap_or(""), 80),
        ),
        EntryKind::ModelCompleted => {
            let calls = entry.body["tool_calls"]
                .as_array()
                .map_or(0, Vec::len);
            format!(
                "model={} calls={} text={:?}",
                entry.body["model"].as_str().unwrap_or("-"),
                calls,
                truncate_preview(entry.body["text"].as_str().unwrap_or(""), 80),
            )
        }
        EntryKind::ModelInterrupted => format!(
            "reason={} text={:?}",
            entry.body["reason"].as_str().unwrap_or("-"),
            truncate_preview(entry.body["text"].as_str().unwrap_or(""), 80),
        ),
        EntryKind::ToolCall => format!(
            "call_id={} name={} mutating={}",
            entry.body["call_id"].as_str().unwrap_or("-"),
            entry.body["name"].as_str().unwrap_or("-"),
            entry.body["mutating"].as_bool().unwrap_or(false),
        ),
        EntryKind::ToolResult => format!(
            "call_id={} name={} status={} output={:?}",
            entry.body["call_id"].as_str().unwrap_or("-"),
            entry.body["name"].as_str().unwrap_or("-"),
            entry.body["status"].as_str().unwrap_or("-"),
            truncate_preview(entry.body["output"].as_str().unwrap_or(""), 80),
        ),
        EntryKind::TurnClaimed => format!(
            "pid={} stale_pgid={}",
            entry.body["owner_pid"].as_i64().unwrap_or(0),
            entry.body["stale_pgid"],
        ),
        EntryKind::TurnFinished => format!(
            "status={} reason={} error={}",
            entry.body["status"].as_str().unwrap_or("-"),
            entry.body["reason"].as_str().unwrap_or("-"),
            entry.body["error"].as_str().unwrap_or("-"),
        ),
        EntryKind::ThreadStop => format!("reason={}", entry.body["reason"].as_str().unwrap_or("-")),
        EntryKind::WorkspaceApplied => format!(
            "files_applied={}",
            entry.body["files_applied"].as_u64().unwrap_or(0),
        ),
    }
}

fn truncate_preview(s: &str, max_chars: usize) -> String {
    let single: String = s
        .chars()
        .map(|c| if c == '\n' || c == '\r' { ' ' } else { c })
        .collect();
    if single.chars().count() <= max_chars {
        single
    } else {
        let cut: String = single.chars().take(max_chars).collect();
        format!("{cut}...")
    }
}

fn lease_to_json(lease: &LeaseRow) -> Value {
    json!({
        "thread_id": lease.thread_id,
        "epoch": lease.epoch,
        "owner_pid": lease.owner_pid,
        "lease_until_ms": lease.lease_until_ms,
        "live": lease_is_live(Some(lease)),
        "partial_text_len": lease.partial_text.len(),
        "active_pgid": lease.active_pgid,
    })
}

fn print_thread_status(thread: &ThreadRow, lease: Option<&LeaseRow>, pending: usize) {
    let lease_str = match lease {
        Some(l) if lease_is_live(Some(l)) => {
            format!("pid={} pgid={:?}", l.owner_pid, l.active_pgid)
        }
        Some(l) => format!("expired(pid={})", l.owner_pid),
        None => "-".into(),
    };
    println!(
        "{:<20} status={:<8} epoch={} head={:<5} model={} tree={} pending={} lease={}",
        thread.id,
        thread.status.as_str(),
        thread.epoch,
        thread
            .head_entry_id
            .map_or_else(|| "-".into(), |id| format!("#{id}")),
        thread.model,
        short_sha(thread.last_tree_sha.as_deref()),
        pending,
        lease_str,
    );
}

fn cmd_status(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut thread_id: Option<String> = None;
    let mut as_json = false;

    let mut i = 0;
    while i < args.len() {
        match flag_name(&args[i]) {
            "--json" => as_json = true,
            other if other.starts_with('-') => bail!("unknown flag '{other}' for status"),
            _ => {
                if thread_id.is_none() {
                    thread_id = Some(args[i].clone());
                } else {
                    bail!("unexpected positional argument '{}'", args[i]);
                }
            }
        }
        i += 1;
    }

    let store = Store::open(data_dir)?;
    if let Some(tid) = thread_id {
        let thread = store
            .get_thread(&tid)?
            .ok_or_else(|| anyhow!("thread '{tid}' not found"))?;
        let lease = store.read_lease(&tid)?;
        let pending = store.pending_deliveries(&tid)?;
        if as_json {
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({
                    "thread": thread,
                    "lease": lease.as_ref().map(lease_to_json),
                    "pending_deliveries": pending.len(),
                }))?
            );
        } else {
            print_thread_status(&thread, lease.as_ref(), pending.len());
        }
        return Ok(());
    }

    let threads = store.list_threads()?;
    if as_json {
        let mut items = Vec::with_capacity(threads.len());
        for t in threads {
            let lease = store.read_lease(&t.id)?;
            let pending = store.pending_deliveries(&t.id)?;
            items.push(json!({
                "thread": t,
                "lease": lease.as_ref().map(lease_to_json),
                "pending_deliveries": pending.len(),
            }));
        }
        println!("{}", serde_json::to_string_pretty(&items)?);
    } else if threads.is_empty() {
        println!("no threads");
    } else {
        for t in &threads {
            let lease = store.read_lease(&t.id)?;
            let pending = store.pending_deliveries(&t.id)?;
            print_thread_status(t, lease.as_ref(), pending.len());
        }
    }
    Ok(())
}

fn cmd_diff(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut thread_id: Option<String> = None;
    let mut as_json = false;

    let mut i = 0;
    while i < args.len() {
        match flag_name(&args[i]) {
            "--json" => as_json = true,
            other if other.starts_with('-') => bail!("unknown flag '{other}' for diff"),
            _ => {
                if thread_id.is_none() {
                    thread_id = Some(args[i].clone());
                } else {
                    bail!("unexpected positional argument '{}'", args[i]);
                }
            }
        }
        i += 1;
    }

    let thread_id = thread_id.ok_or_else(|| anyhow!("diff requires <thread>"))?;
    let store = Store::open(data_dir)?;
    let thread = store
        .get_thread(&thread_id)?
        .ok_or_else(|| anyhow!("thread '{thread_id}' not found"))?;
    let src = thread
        .source_dir
        .as_deref()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("thread '{thread_id}' has no attached workspace"))?;
    let base_sha = thread
        .base_tree_sha
        .as_deref()
        .ok_or_else(|| anyhow!("thread '{thread_id}' has no base_tree_sha"))?;
    let last_sha = thread
        .last_tree_sha
        .as_deref()
        .ok_or_else(|| anyhow!("thread '{thread_id}' has no last_tree_sha"))?;

    let diff = workspace::diff_trees(Path::new(src), base_sha, last_sha)?;
    if as_json {
        println!("{}", serde_json::to_string_pretty(&diff)?);
        return Ok(());
    }

    if diff.files.is_empty() {
        println!("no changes");
        return Ok(());
    }
    for f in &diff.files {
        println!("{:<10} {}", f.status, f.path);
    }
    if !diff.patch.is_empty() {
        println!();
        print!("{}", diff.patch);
    }
    Ok(())
}

fn cmd_apply(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut thread_id: Option<String> = None;
    let mut req_id: Option<String> = None;
    let mut as_json = false;

    let mut i = 0;
    while i < args.len() {
        match flag_name(&args[i]) {
            "--req-id" => req_id = Some(take_flag_value(args, &mut i, "--req-id")?),
            "--json" => as_json = true,
            other if other.starts_with('-') => bail!("unknown flag '{other}' for apply"),
            _ => {
                if thread_id.is_none() {
                    thread_id = Some(args[i].clone());
                } else {
                    bail!("unexpected positional argument '{}'", args[i]);
                }
            }
        }
        i += 1;
    }

    let thread_id = thread_id.ok_or_else(|| anyhow!("apply requires <thread>"))?;
    let req_id = req_id.unwrap_or_else(random_req_id);

    let mut store = Store::open(data_dir)?;
    if let Some(existing) = store.find_entry_by_request_id(&req_id)? {
        ensure!(
            existing.kind == EntryKind::WorkspaceApplied,
            "request_id '{req_id}' already belongs to {} entry #{}",
            existing.kind.as_str(),
            existing.id
        );
        let files_applied = existing.body["files_applied"]
            .as_u64()
            .unwrap_or(0)
            .try_into()
            .unwrap_or(u32::MAX);
        let summary = if files_applied == 0 {
            "No changes to apply".to_string()
        } else {
            format!("Applied {files_applied} changed file(s)")
        };
        let applied = workspace::ApplyResult {
            files_applied,
            summary,
        };
        if as_json {
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({
                    "entry": existing,
                    "result": applied,
                }))?
            );
        } else {
            println!(
                "{} (thread={} entry_id={} req_id={})",
                applied.summary,
                existing.thread_id,
                existing.id,
                existing.request_id.as_deref().unwrap_or(&req_id),
            );
        }
        return Ok(());
    }

    let thread = store
        .get_thread(&thread_id)?
        .ok_or_else(|| anyhow!("thread '{thread_id}' not found"))?;
    if lease_is_live(store.read_lease(&thread_id)?.as_ref()) {
        bail!("cannot apply thread '{thread_id}' while an active runner holds the lease");
    }

    let src = thread
        .source_dir
        .as_deref()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("thread '{thread_id}' has no attached workspace"))?;
    let base_sha = thread
        .base_tree_sha
        .as_deref()
        .ok_or_else(|| anyhow!("thread '{thread_id}' has no base_tree_sha"))?;
    let last_sha = thread
        .last_tree_sha
        .as_deref()
        .ok_or_else(|| anyhow!("thread '{thread_id}' has no last_tree_sha"))?;

    let applied = workspace::apply_tree(Path::new(src), base_sha, last_sha)?;
    let entry = store.record_workspace_applied(
        &thread_id,
        applied.files_applied,
        base_sha,
        last_sha,
        &req_id,
    )?;

    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&json!({
                "entry": entry,
                "result": applied,
            }))?
        );
    } else {
        println!(
            "{} (thread={} entry_id={} req_id={})",
            applied.summary,
            entry.thread_id,
            entry.id,
            entry.request_id.as_deref().unwrap_or(&req_id),
        );
    }
    Ok(())
}

fn cmd_replay_check(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut as_json = false;
    for arg in args {
        match arg.as_str() {
            "--json" => as_json = true,
            other => bail!("unknown argument '{other}' for replay-check"),
        }
    }

    let mut store = Store::open(data_dir)?;
    let threads_before = store.list_threads()?;
    let deliveries_before = store.list_deliveries()?;

    store.rebuild_projections()?;

    let threads_after = store.list_threads()?;
    let deliveries_after = store.list_deliveries()?;

    ensure!(
        threads_before == threads_after,
        "replay mismatch in threads table"
    );
    ensure!(
        deliveries_before == deliveries_after,
        "replay mismatch in deliveries table"
    );

    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&json!({
                "ok": true,
                "threads": threads_after.len(),
                "deliveries": deliveries_after.len(),
            }))?
        );
    } else {
        println!(
            "replay-check ok: verified {} thread(s) and {} delivery(ies)",
            threads_after.len(),
            deliveries_after.len(),
        );
    }
    Ok(())
}

fn cmd_accounts(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut as_json = false;
    for arg in args {
        match arg.as_str() {
            "--json" => as_json = true,
            other => bail!("unknown argument '{other}' for accounts"),
        }
    }

    let client = ArityClient::new(Some(data_dir.to_string_lossy().into_owned()), None)
        .map_err(|e| anyhow!("{e}"))?;
    let cards = client.list_accounts().map_err(|e| anyhow!("{e}"))?;

    if as_json {
        let json_cards: Vec<Value> = cards
            .iter()
            .map(|c| {
                json!({
                    "account_id": c.account_id,
                    "vendor": c.vendor,
                    "label": c.label,
                    "auth_kind": c.auth_kind,
                    "secret_slot": c.secret_slot,
                    "auth_configured": c.auth_configured,
                    "auth_identity": c.auth_identity,
                    "ready": c.ready,
                    "reachable": c.reachable,
                    "reachable_model_count": c.reachable_model_count,
                    "plans": c.plans.iter().map(|p| json!({
                        "name": p.name,
                        "plan_label": p.plan_label,
                        "wire": p.wire,
                        "wire_supported": p.wire_supported,
                        "enabled": p.enabled,
                        "priority": p.priority,
                        "cost_tier": p.cost_tier,
                        "ready": p.ready,
                        "local": p.local,
                        "reachable": p.reachable,
                        "daily_usage": {
                            "utc_date": p.daily_usage.utc_date,
                            "input_tokens": p.daily_usage.input_tokens,
                            "cached_tokens": p.daily_usage.cached_tokens,
                            "output_tokens": p.daily_usage.output_tokens,
                            "total_tokens": p.daily_usage.total_tokens,
                            "turns": p.daily_usage.turns,
                        },
                        "quota_windows": p.quota_windows.iter().map(|q| json!({
                            "limit_name": q.limit_name,
                            "remaining": q.remaining,
                            "limit_val": q.limit_val,
                            "seconds_until_reset": q.seconds_until_reset,
                            "refilled": q.refilled,
                        })).collect::<Vec<_>>(),
                    })).collect::<Vec<_>>(),
                })
            })
            .collect();
        println!("{}", serde_json::to_string_pretty(&json_cards)?);
    } else {
        for c in &cards {
            let status = if c.ready {
                "ready"
            } else if c.auth_kind == "codex_oauth" && !c.auth_configured {
                "signed-out"
            } else if c.auth_kind == "api_key" && !c.auth_configured {
                "key-needed"
            } else if c.reachable == Some(false) {
                "offline"
            } else {
                "not-ready"
            };
            let identity = c
                .auth_identity
                .as_deref()
                .map(|id| format!(" ({id})"))
                .unwrap_or_default();
            println!(
                "{:<18} {:<20} auth={:<11} slot={:<14} status={:<10} models={}{}",
                c.account_id,
                c.label,
                c.auth_kind,
                c.secret_slot,
                status,
                c.reachable_model_count,
                identity,
            );
            for p in &c.plans {
                let pstatus = if !p.enabled {
                    "disabled"
                } else if !p.wire_supported {
                    "0.0.4-wire"
                } else if p.ready {
                    "ready"
                } else {
                    "not-ready"
                };
                println!(
                    "  - {:<14} [{:<12}] prio={:<3} wire={:<18} {:<10} today_utc={}tok",
                    p.name,
                    p.cost_tier,
                    p.priority,
                    p.wire,
                    pstatus,
                    p.daily_usage.total_tokens,
                );
            }
        }
    }
    Ok(())
}

fn cmd_account(data_dir: &Path, args: &[String]) -> Result<()> {
    let Some((sub, rest)) = args.split_first() else {
        bail!("usage: arity account add <label> --vendor <v> --auth api_key|codex_oauth|none [...] | arity account rm <account_id>");
    };
    let client = ArityClient::new(Some(data_dir.to_string_lossy().into_owned()), None)
        .map_err(|e| anyhow!("{e}"))?;

    match sub.as_str() {
        "add" => {
            let mut label: Option<String> = None;
            let mut vendor = "custom".to_string();
            let mut auth = "api_key".to_string();
            let mut slot: Option<String> = None;
            let mut plan_name: Option<String> = None;
            let mut plan_label: Option<String> = None;
            let mut url: Option<String> = None;
            let mut wire: Option<String> = None;
            let mut tier: Option<String> = None;
            let mut models: Vec<String> = Vec::new();
            let mut as_json = false;

            let mut i = 0;
            while i < rest.len() {
                match flag_name(&rest[i]) {
                    "--vendor" => vendor = take_flag_value(rest, &mut i, "--vendor")?,
                    "--auth" => auth = take_flag_value(rest, &mut i, "--auth")?,
                    "--slot" => slot = Some(take_flag_value(rest, &mut i, "--slot")?),
                    "--plan" => plan_name = Some(take_flag_value(rest, &mut i, "--plan")?),
                    "--plan-label" => plan_label = Some(take_flag_value(rest, &mut i, "--plan-label")?),
                    "--url" => url = Some(take_flag_value(rest, &mut i, "--url")?),
                    "--wire" => wire = Some(take_flag_value(rest, &mut i, "--wire")?),
                    "--tier" => tier = Some(take_flag_value(rest, &mut i, "--tier")?),
                    "--models" => {
                        let raw = take_flag_value(rest, &mut i, "--models")?;
                        models = raw
                            .split(',')
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(str::to_string)
                            .collect();
                    }
                    "--json" => as_json = true,
                    other if other.starts_with('-') => bail!("unknown flag '{other}' for account add"),
                    _ => {
                        if label.is_none() {
                            label = Some(rest[i].clone());
                        } else {
                            bail!("unexpected positional argument '{}'", rest[i]);
                        }
                    }
                }
                i += 1;
            }
            let label = label.ok_or_else(|| anyhow!("account add requires <label>"))?;
            let card = client
                .add_account_with_plan(
                    vendor, label, auth, slot, plan_name, plan_label, url, wire, tier, models,
                )
                .map_err(|e| anyhow!("{e}"))?;
            if as_json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&json!({
                        "account_id": card.account_id,
                        "vendor": card.vendor,
                        "label": card.label,
                        "auth_kind": card.auth_kind,
                        "secret_slot": card.secret_slot,
                        "plans": card.plans.iter().map(|p| &p.name).collect::<Vec<_>>(),
                    }))?
                );
            } else {
                let plans: Vec<&str> = card.plans.iter().map(|p| p.name.as_str()).collect();
                println!(
                    "added account={} label='{}' auth={} slot={} plans=[{}]",
                    card.account_id,
                    card.label,
                    card.auth_kind,
                    card.secret_slot,
                    plans.join(", "),
                );
            }
            Ok(())
        }
        "rename" => {
            let account_id = rest
                .first()
                .ok_or_else(|| anyhow!("account rename requires <account_id> <new_label>"))?;
            let new_label = rest
                .get(1..)
                .filter(|s| !s.is_empty())
                .map(|s| s.join(" "))
                .ok_or_else(|| anyhow!("account rename requires <account_id> <new_label>"))?;
            client
                .rename_account(account_id.clone(), new_label.clone())
                .map_err(|e| anyhow!("{e}"))?;
            println!("renamed account '{account_id}' to '{new_label}'");
            Ok(())
        }
        "rm" => {
            let mut account_id: Option<String> = None;
            let mut as_json = false;
            for arg in rest {
                match arg.as_str() {
                    "--json" => as_json = true,
                    other if other.starts_with('-') => bail!("unknown flag '{other}' for account rm"),
                    _ => {
                        if account_id.is_none() {
                            account_id = Some(arg.clone());
                        } else {
                            bail!("unexpected positional argument '{arg}'");
                        }
                    }
                }
            }
            let account_id = account_id.ok_or_else(|| anyhow!("account rm requires <account_id>"))?;
            client
                .delete_account(account_id.clone())
                .map_err(|e| anyhow!("{e}"))?;
            if as_json {
                println!("{}", serde_json::to_string_pretty(&json!({ "deleted": account_id }))?);
            } else {
                println!("removed account '{account_id}'");
            }
            Ok(())
        }
        other => bail!("unknown account subcommand '{other}'; expected 'add' or 'rm'"),
    }
}

fn cmd_models(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut as_json = false;
    for arg in args {
        match arg.as_str() {
            "--json" => as_json = true,
            other => bail!("unknown argument '{other}' for models"),
        }
    }

    let client = ArityClient::new(Some(data_dir.to_string_lossy().into_owned()), None)
        .map_err(|e| anyhow!("{e}"))?;
    let models = client.list_canonical_models().map_err(|e| anyhow!("{e}"))?;
    if as_json {
        let out: Vec<Value> = models
            .iter()
            .map(|m| {
                json!({
                    "canonical_id": m.canonical_id,
                    "display_name": m.display_name,
                    "family": m.family,
                    "benchmark_rank": m.benchmark_rank,
                    "default_spec": m.default_spec,
                    "default_plan": m.default_plan,
                    "ready": m.ready,
                    "ready_route_count": m.ready_route_count,
                    "routes": m.routes.iter().map(|r| json!({
                        "spec": r.spec,
                        "provider": r.provider,
                        "account_label": r.account_label,
                        "plan_label": r.plan_label,
                        "priority": r.priority,
                        "cost_tier": r.cost_tier,
                        "ready": r.ready,
                    })).collect::<Vec<_>>(),
                })
            })
            .collect();
        println!("{}", serde_json::to_string_pretty(&out)?);
    } else {
        for m in &models {
            let routes: Vec<String> = m
                .routes
                .iter()
                .map(|r| {
                    if r.ready {
                        format!("{}*", r.provider)
                    } else {
                        r.provider.clone()
                    }
                })
                .collect();
            println!(
                "{:<22} rank={:<4} ready={:<5} default={:<32} routes=[{}]",
                m.canonical_id,
                m.benchmark_rank,
                m.ready,
                m.default_spec,
                routes.join(", "),
            );
        }
    }
    Ok(())
}

fn cmd_providers(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut as_json = false;
    let mut refresh = false;
    for arg in args {
        match arg.as_str() {
            "--json" => as_json = true,
            "--refresh" => refresh = true,
            other => bail!("unknown argument '{other}' for providers"),
        }
    }

    if refresh {
        let client = ArityClient::new(Some(data_dir.to_string_lossy().into_owned()), None)
            .map_err(|e| anyhow!("{e}"))?;
        let _ = client.refresh_local_models().map_err(|e| anyhow!("{e}"))?;
    }

    let store = Store::open(data_dir)?;
    let now = now_ms();
    let providers = store.list_providers()?;
    let probes: HashMap<String, _> = store
        .list_plan_probes()?
        .into_iter()
        .map(|p| (p.provider.clone(), p))
        .collect();
    let quotas = store.list_quota_windows(None, now)?;
    let daily: HashMap<String, _> = store
        .list_daily_usage(now)?
        .into_iter()
        .map(|d| (d.provider.clone(), d))
        .collect();

    if as_json {
        let out: Vec<Value> = providers
            .iter()
            .map(|p| {
                let ready = store.provider_is_ready(p, &probes);
                let p_quotas: Vec<_> = quotas.iter().filter(|q| q.provider == p.name).collect();
                let p_daily = daily.get(&p.name);
                json!({
                    "name": p.name,
                    "account_id": p.account_id,
                    "plan_label": p.plan_label,
                    "url": p.url,
                    "wire": p.wire.as_str(),
                    "wire_supported": p.wire.is_supported(),
                    "needs_key": p.needs_key,
                    "key_name": p.key_name,
                    "session_header": p.session_header,
                    "models": p.models,
                    "enabled": p.enabled,
                    "priority": p.priority,
                    "cost_tier": p.cost_tier.as_str(),
                    "auth_kind": p.auth_kind.as_str(),
                    "ready": ready,
                    "quota_windows": p_quotas,
                    "daily_usage": p_daily,
                })
            })
            .collect();
        println!("{}", serde_json::to_string_pretty(&out)?);
    } else {
        for p in &providers {
            let ready = store.provider_is_ready(p, &probes);
            let today_tok = daily.get(&p.name).map_or(0, |d| d.total_tokens);
            let quota_str: String = quotas
                .iter()
                .filter(|q| q.provider == p.name)
                .map(|q| {
                    if q.refilled {
                        format!("{}:{}/{}(refilled)", q.limit_name, q.remaining, q.limit_val)
                    } else if let Some(s) = q.seconds_until_reset {
                        format!("{}:{}/{}(reset={}s)", q.limit_name, q.remaining, q.limit_val, s)
                    } else {
                        format!("{}:{}/{}", q.limit_name, q.remaining, q.limit_val)
                    }
                })
                .collect::<Vec<_>>()
                .join(",");
            println!(
                "{:<14} acct={:<14} prio={:<3} tier={:<12} enabled={:<5} ready={:<5} wire={:<18} today_utc={}tok{}",
                p.name,
                p.account_id,
                p.priority,
                p.cost_tier.as_str(),
                p.enabled,
                ready,
                p.wire.as_str(),
                today_tok,
                if quota_str.is_empty() {
                    String::new()
                } else {
                    format!(" limits=[{quota_str}]")
                },
            );
        }
    }
    Ok(())
}

fn cmd_provider(data_dir: &Path, args: &[String]) -> Result<()> {
    let Some((sub, rest)) = args.split_first() else {
        bail!("usage: arity provider set|rm|enable|disable|order ...");
    };

    match sub.as_str() {
        "set" => {
            let mut name: Option<String> = None;
            let mut url: Option<String> = None;
            let mut wire: Option<WireCodec> = None;
            let mut account_id: Option<String> = None;
            let mut plan_label: Option<String> = None;
            let mut needs_key: Option<bool> = None;
            let mut key_name: Option<String> = None;
            let mut session_header: Option<Option<String>> = None;
            let mut models: Option<Vec<String>> = None;
            let mut enabled: Option<bool> = None;
            let mut priority: Option<i32> = None;
            let mut cost_tier: Option<CostTier> = None;
            let mut as_json = false;

            let mut i = 0;
            while i < rest.len() {
                match flag_name(&rest[i]) {
                    "--wire" => {
                        let raw = take_flag_value(rest, &mut i, "--wire")?;
                        wire = Some(WireCodec::parse(&raw)?);
                    }
                    "--account" => account_id = Some(take_flag_value(rest, &mut i, "--account")?),
                    "--plan-label" => {
                        plan_label = Some(take_flag_value(rest, &mut i, "--plan-label")?)
                    }
                    "--needs-key" => needs_key = Some(true),
                    "--no-key" => needs_key = Some(false),
                    "--key-name" => key_name = Some(take_flag_value(rest, &mut i, "--key-name")?),
                    "--session-header" => {
                        let raw = take_flag_value(rest, &mut i, "--session-header")?;
                        let trimmed = raw.trim();
                        session_header = Some((!trimmed.is_empty()).then(|| trimmed.to_string()));
                    }
                    "--models" => {
                        let raw = take_flag_value(rest, &mut i, "--models")?;
                        models = Some(
                            raw.split(',')
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(str::to_string)
                                .collect(),
                        );
                    }
                    "--enabled" => {
                        let raw = take_flag_value(rest, &mut i, "--enabled")?;
                        enabled = Some(match raw.trim() {
                            "true" | "1" | "yes" => true,
                            "false" | "0" | "no" => false,
                            other => bail!("invalid --enabled value '{other}'; expected true or false"),
                        });
                    }
                    "--priority" => {
                        let raw = take_flag_value(rest, &mut i, "--priority")?;
                        priority = Some(
                            raw.parse::<i32>()
                                .with_context(|| format!("invalid --priority '{raw}'"))?,
                        );
                    }
                    "--tier" => {
                        let raw = take_flag_value(rest, &mut i, "--tier")?;
                        cost_tier = Some(CostTier::parse(&raw)?);
                    }
                    "--json" => as_json = true,
                    other if other.starts_with('-') => {
                        bail!("unknown flag '{other}' for provider set")
                    }
                    _ => {
                        if name.is_none() {
                            name = Some(rest[i].clone());
                        } else if url.is_none() {
                            url = Some(rest[i].clone());
                        } else {
                            bail!("unexpected positional argument '{}'", rest[i]);
                        }
                    }
                }
                i += 1;
            }

            let name =
                name.ok_or_else(|| anyhow!("provider set requires <name> <url> --wire <codec>"))?;
            let url =
                url.ok_or_else(|| anyhow!("provider set requires <name> <url> --wire <codec>"))?;
            let wire = wire.ok_or_else(|| {
                anyhow!("provider set requires --wire chat_completions|responses|anthropic_messages|google_gemini")
            })?;

            let mut store = Store::open(data_dir)?;
            let existing = store.get_provider(&name)?;
            let explicit_account = match account_id.as_deref() {
                Some(acc_id) => Some(
                    store
                        .get_account(acc_id)?
                        .ok_or_else(|| anyhow!("unknown account '{acc_id}'; run 'arity accounts'"))?,
                ),
                None => None,
            };
            let local = catalog::is_local_url(&url);
            let final_tier = cost_tier
                .or_else(|| existing.as_ref().map(|e| e.cost_tier))
                .unwrap_or(if local {
                    CostTier::Local
                } else {
                    CostTier::Metered
                });
            let final_priority = priority
                .or_else(|| existing.as_ref().map(|e| e.priority))
                .unwrap_or_else(|| final_tier.default_priority());
            let final_account = explicit_account
                .as_ref()
                .map(|a| a.account_id.clone())
                .or_else(|| existing.as_ref().map(|e| e.account_id.clone()))
                .unwrap_or_default();
            let final_plan_label = plan_label
                .or_else(|| existing.as_ref().map(|e| e.plan_label.clone()))
                .unwrap_or_else(|| name.clone());
            let final_enabled =
                enabled.unwrap_or_else(|| existing.as_ref().is_none_or(|e| e.enabled));
            let final_needs_key = needs_key
                .or_else(|| explicit_account.as_ref().map(|a| a.auth_kind == AuthKind::ApiKey))
                .or_else(|| existing.as_ref().map(|e| e.needs_key))
                .unwrap_or(false);
            let final_auth_kind = explicit_account
                .as_ref()
                .map(|a| a.auth_kind)
                .or_else(|| existing.as_ref().map(|e| e.auth_kind))
                .unwrap_or(if final_needs_key {
                    AuthKind::ApiKey
                } else {
                    AuthKind::None
                });
            let final_key_name = key_name
                .or_else(|| explicit_account.as_ref().map(|a| a.secret_slot.clone()))
                .or_else(|| existing.as_ref().map(|e| e.key_name.clone()))
                .unwrap_or_else(|| {
                    if final_auth_kind == AuthKind::None && !final_needs_key {
                        String::new()
                    } else {
                        name.clone()
                    }
                });
            let final_session_header = session_header
                .unwrap_or_else(|| existing.as_ref().and_then(|e| e.session_header.clone()));
            let final_models = models
                .unwrap_or_else(|| existing.as_ref().map(|e| e.models.clone()).unwrap_or_default());

            let config = ProviderConfig {
                key_name: final_key_name,
                name,
                url,
                wire,
                needs_key: final_needs_key,
                session_header: final_session_header,
                models: final_models,
                account_id: final_account,
                plan_label: final_plan_label,
                enabled: final_enabled,
                priority: final_priority,
                cost_tier: final_tier,
                auth_kind: final_auth_kind,
            };

            store.upsert_provider(&config)?;

            if as_json {
                println!("{}", serde_json::to_string_pretty(&config)?);
            } else {
                println!(
                    "saved provider={} wire={} url={} needs_key={} key_name={} priority={} tier={}",
                    config.name,
                    config.wire.as_str(),
                    config.url,
                    config.needs_key,
                    config.key_name,
                    config.priority,
                    config.cost_tier.as_str(),
                );
            }
            Ok(())
        }
        "rm" => {
            let mut name: Option<String> = None;
            let mut as_json = false;
            for arg in rest {
                match arg.as_str() {
                    "--json" => as_json = true,
                    other if other.starts_with('-') => bail!("unknown flag '{other}' for provider rm"),
                    _ => {
                        if name.is_none() {
                            name = Some(arg.clone());
                        } else {
                            bail!("unexpected positional argument '{arg}'");
                        }
                    }
                }
            }
            let name = name.ok_or_else(|| anyhow!("provider rm requires <name>"))?;
            let mut store = Store::open(data_dir)?;
            ensure!(store.delete_provider(&name)?, "provider '{name}' not found");
            if as_json {
                println!("{}", serde_json::to_string_pretty(&json!({ "deleted": name }))?);
            } else {
                println!("removed provider '{name}'");
            }
            Ok(())
        }
        "enable" | "disable" => {
            let name = rest
                .first()
                .ok_or_else(|| anyhow!("provider {sub} requires <name>"))?;
            let enabled = sub == "enable";
            let mut store = Store::open(data_dir)?;
            ensure!(store.set_plan_enabled(name, enabled)?, "provider '{name}' not found");
            println!("provider '{name}' {}", if enabled { "enabled" } else { "disabled" });
            Ok(())
        }
        "order" => {
            let mut ordered: Vec<String> = Vec::new();
            let mut as_json = false;
            for arg in rest {
                match arg.as_str() {
                    "--json" => as_json = true,
                    other if other.starts_with('-') => {
                        bail!("unknown flag '{other}' for provider order")
                    }
                    _ => ordered.push(arg.clone()),
                }
            }
            ensure!(!ordered.is_empty(), "provider order requires at least one <plan> name");
            let mut store = Store::open(data_dir)?;
            let known: std::collections::HashSet<String> = store
                .list_providers()?
                .into_iter()
                .map(|p| p.name)
                .collect();
            for name in &ordered {
                ensure!(
                    known.contains(name.trim()),
                    "unknown plan '{name}'; run 'arity providers' to list configured plans"
                );
            }
            store.set_plan_priorities(&ordered)?;
            let updated = store.list_providers()?;
            if as_json {
                let out: Vec<Value> = updated
                    .iter()
                    .map(|p| json!({ "name": p.name, "priority": p.priority }))
                    .collect();
                println!("{}", serde_json::to_string_pretty(&out)?);
            } else {
                for p in &updated {
                    println!("{:>3}  {}", p.priority, p.name);
                }
            }
            Ok(())
        }
        other => bail!("unknown provider subcommand '{other}'; expected set, rm, enable, disable, or order"),
    }
}

fn cmd_limits(data_dir: &Path, args: &[String]) -> Result<()> {
    let mut provider: Option<String> = None;
    let mut as_json = false;

    for arg in args {
        match arg.as_str() {
            "--json" => as_json = true,
            other if other.starts_with('-') => bail!("unknown flag '{other}' for limits"),
            _ => {
                if provider.is_none() {
                    provider = Some(arg.clone());
                } else {
                    bail!("unexpected positional argument '{arg}'");
                }
            }
        }
    }

    let store = Store::open(data_dir)?;
    let now = now_ms();
    let windows = store.list_quota_windows(provider.as_deref(), now)?;
    let daily: Vec<_> = store
        .list_daily_usage(now)?
        .into_iter()
        .filter(|d| provider.as_deref().is_none_or(|p| d.provider == p))
        .collect();

    if as_json {
        println!("{}", serde_json::to_string_pretty(&windows)?);
    } else if windows.is_empty() && daily.is_empty() {
        println!("no rate limits or daily token usage recorded");
    } else {
        for r in &windows {
            let reset = if r.refilled {
                "refilled".to_string()
            } else {
                r.seconds_until_reset
                    .map_or_else(|| "-".into(), |s| format!("{s}s"))
            };
            println!(
                "{:<14} {:<18} remaining={}/{} ({:.0}%) reset={} observed_ms={}",
                r.provider,
                r.limit_name,
                r.remaining,
                r.limit_val,
                r.remaining_fraction * 100.0,
                reset,
                r.observed_ms,
            );
        }
        for d in &daily {
            println!(
                "{:<14} daily_utc={} total={} (in={} cached={} out={} turns={})",
                d.provider,
                d.utc_date,
                d.total_tokens,
                d.input_tokens,
                d.cached_tokens,
                d.output_tokens,
                d.turns,
            );
        }
    }
    Ok(())
}

fn resolve_codex_slot_flag(data_dir: &Path, args: &[String], cmd_name: &str) -> Result<Option<String>> {
    let mut account: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match flag_name(&args[i]) {
            "--account" | "--slot" => {
                account = Some(take_flag_value(args, &mut i, "--account")?);
            }
            other => bail!("unknown argument '{other}' for {cmd_name}"),
        }
        i += 1;
    }
    let Some(id_or_slot) = account else {
        return Ok(None);
    };
    let store = Store::open(data_dir)?;
    if let Some(acc) = store.get_account(&id_or_slot)? {
        ensure!(
            acc.auth_kind == AuthKind::CodexOauth,
            "account '{}' uses '{}' auth, not ChatGPT OAuth",
            acc.account_id,
            acc.auth_kind.as_str()
        );
        return Ok(Some(acc.secret_slot));
    }
    Ok(Some(id_or_slot))
}

fn cmd_login(data_dir: &Path, args: &[String]) -> Result<()> {
    let slot = resolve_codex_slot_flag(data_dir, args, "login")?
        .unwrap_or_else(|| "codex".to_string());
    let who = secrets::codex_auth::login_slot(data_dir, &slot)?;
    println!("signed in as {who} (slot={slot})");
    Ok(())
}

fn cmd_logout(data_dir: &Path, args: &[String]) -> Result<()> {
    let slot = resolve_codex_slot_flag(data_dir, args, "logout")?
        .unwrap_or_else(|| "codex".to_string());
    secrets::codex_auth::logout_slot(data_dir, &slot)?;
    println!("signed out (slot={slot})");
    Ok(())
}

fn cmd_whoami(data_dir: &Path, args: &[String]) -> Result<()> {
    if let Some(slot) = resolve_codex_slot_flag(data_dir, args, "whoami")? {
        match secrets::codex_auth::account_slot(data_dir, &slot) {
            Some(who) => println!("{who} (slot={slot})"),
            None => println!("not signed in (slot={slot})"),
        }
        return Ok(());
    }
    let store = Store::open(data_dir)?;
    let oauth_accounts: Vec<_> = store
        .list_accounts()?
        .into_iter()
        .filter(|a| a.auth_kind == AuthKind::CodexOauth)
        .collect();
    if oauth_accounts.is_empty() {
        match secrets::codex_auth::account(data_dir) {
            Some(who) => println!("{who}"),
            None => println!("not signed in"),
        }
    } else if oauth_accounts.len() == 1 {
        match secrets::codex_auth::account_slot(data_dir, &oauth_accounts[0].secret_slot) {
            Some(who) => println!("{who}"),
            None => println!("not signed in"),
        }
    } else {
        for acc in oauth_accounts {
            let status = secrets::codex_auth::account_slot(data_dir, &acc.secret_slot)
                .unwrap_or_else(|| "not signed in".into());
            println!("{:<22} {:<24} {}", acc.account_id, acc.label, status);
        }
    }
    Ok(())
}

fn cmd_key(data_dir: &Path, args: &[String]) -> Result<()> {
    let Some((sub, rest)) = args.split_first() else {
        bail!("usage: arity key set <name> [<key>] | arity key rm <name>");
    };
    match sub.as_str() {
        "set" => {
            let name = rest
                .first()
                .ok_or_else(|| anyhow!("key set requires <name> [<key>]"))?;
            let key = if let Some(k) = rest.get(1) {
                k.clone()
            } else {
                let mut line = String::new();
                io::stdin().read_line(&mut line)?;
                line.trim().to_string()
            };
            ensure!(!key.is_empty(), "key must not be empty; use `arity key rm {name}` to remove");
            secrets::keys::set(data_dir, name, &key)?;
            println!("saved key '{name}'");
            Ok(())
        }
        "rm" => {
            let name = rest
                .first()
                .ok_or_else(|| anyhow!("key rm requires <name>"))?;
            secrets::keys::set(data_dir, name, "")?;
            println!("removed key '{name}'");
            Ok(())
        }
        other => bail!("unknown key subcommand '{other}'; expected 'set' or 'rm'"),
    }
}
