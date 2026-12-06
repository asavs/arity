//! A 0.0.1 database opens under 0.0.2, and `arity routes` writes the same entries the app does.

use std::path::{Path, PathBuf};
use std::process::Command;

use arity_core::ffi::ArityClient;
use arity_core::types::AllowanceSetting;
use serde_json::Value;

const ARITY_BIN: &str = env!("CARGO_BIN_EXE_arity");
const LEGACY_DB: &str = include_str!("fixtures/arity-0.0.1.sql");

struct TempHome(PathBuf);

impl TempHome {
    fn legacy(label: &str) -> Self {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("arity-{label}-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        rusqlite::Connection::open(dir.join("arity.db")).unwrap().execute_batch(LEGACY_DB).unwrap();
        Self(dir)
    }
}

impl Drop for TempHome {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn arity(dir: &Path, args: &[&str]) -> String {
    let out = Command::new(ARITY_BIN)
        .arg("--data-dir")
        .arg(dir)
        .args(args)
        .env("ARITY_HOME", dir)
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
    assert!(out.status.success(), "arity {args:?} failed:\n{stdout}\n{}", String::from_utf8_lossy(&out.stderr));
    stdout
}

fn arity_json(dir: &Path, args: &[&str]) -> Value {
    serde_json::from_str(&arity(dir, args)).unwrap()
}

fn add_providers(dir: &Path) {
    arity(dir, &["provider", "set", "work", "https://api.openai.com/v1", "--wire", "responses",
        "--needs-key", "--key-name", "work", "--models", "gpt-4.1"]);
    arity(dir, &["provider", "set", "router", "https://openrouter.ai/api/v1", "--wire", "chat_completions",
        "--needs-key", "--key-name", "router", "--models", "openai/gpt-4.1,openai/gpt-4.1:free"]);
}

fn spine(dir: &Path) -> Vec<(String, Option<String>, Value)> {
    let conn = rusqlite::Connection::open(dir.join("arity.db")).unwrap();
    let mut stmt = conn
        .prepare("SELECT kind, request_id, body FROM entries WHERE kind IN ('routes.ordered', 'allowance.configured') ORDER BY id")
        .unwrap();
    stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, serde_json::from_str(&r.get::<_, String>(2)?).unwrap())))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap()
}

#[test]
fn cli_route_writes_on_an_upgraded_0_0_1_database_match_the_app_and_replay() {
    let cli = TempHome::legacy("routes-cli");
    let check = arity_json(&cli.0, &["replay-check", "--json"]);
    assert_eq!((check["ok"].as_bool(), check["threads"].as_u64(), check["deliveries"].as_u64()), (Some(true), Some(1), Some(1)));

    add_providers(&cli.0);
    let before = arity_json(&cli.0, &["routes", "gpt-4.1", "--json"]);
    let titles = |v: &Value| -> Vec<String> {
        v[0]["routes"].as_array().unwrap().iter().map(|r| r["title"].as_str().unwrap().to_string()).collect()
    };
    assert_eq!(before[0]["model_id"], "gpt-4.1");
    assert_eq!(titles(&before).len(), 4, "router paid and :free fold onto gpt-4.1 beside both OpenAI keys");

    arity(&cli.0, &["routes", "order", "gpt-4.1", "router:openai/gpt-4.1:free", "work", "--req-id", "order-1"]);
    arity(&cli.0, &["routes", "disable", "gpt-4.1", "openai-chat", "--req-id", "off-1"]);
    arity(&cli.0, &["routes", "allowance", "openai", "daily-tier", "lower", "--req-id", "tier-1"]);
    arity(&cli.0, &["routes", "disable", "gpt-4.1", "openai", "--req-id", "off-again"]);

    let after = arity_json(&cli.0, &["routes", "gpt-4.1", "--json"]);
    let routes = after[0]["routes"].as_array().unwrap();
    assert_eq!(routes[0]["spec"], "router:openai/gpt-4.1:free");
    assert_eq!(routes[0]["allowance"], "Allowance unreported");
    assert_eq!(routes[1]["title"], "OpenAI API key · work");
    let api = routes.iter().find(|r| r["title"] == "OpenAI API key").unwrap();
    assert_eq!(api["enabled"], false);
    assert_eq!(api["complimentary_pool"], "standard");
    assert_eq!(api["meters"][0]["limit"], 250_000);
    assert_eq!(arity_json(&cli.0, &["replay-check", "--json"])["ok"], true);

    let app = TempHome::legacy("routes-app");
    add_providers(&app.0);
    let client = ArityClient::new(Some(app.0.to_string_lossy().into_owned()), None).unwrap();
    let catalog = client.route_catalog().unwrap();
    let entry = catalog.iter().find(|m| m.model_id == "gpt-4.1").unwrap();
    let key = |spec: &str| {
        entry.routes.iter().find(|r| r.endpoints.iter().any(|e| e.spec == spec)).unwrap().preference_key.clone()
    };
    client
        .save_route_order("gpt-4.1".into(), vec![key("router:openai/gpt-4.1:free"), key("work:gpt-4.1")], None, None, "order-1".into())
        .unwrap();
    client.save_route_order("gpt-4.1".into(), vec![], Some(key("openai:gpt-4.1")), None, "off-1".into()).unwrap();
    let plan = entry.routes.iter().find(|r| r.title == "OpenAI API key").unwrap().plan_id.clone();
    client
        .set_allowance(AllowanceSetting { account: plan, scope: "daily-tier".into(), value: "lower".into() }, "tier-1".into())
        .unwrap();

    let written = spine(&cli.0);
    assert_eq!(written.len(), 3, "disabling an already disabled route appends nothing");
    assert_eq!(written, spine(&app.0));
    assert!(client.replay_check().unwrap().ok);
}
