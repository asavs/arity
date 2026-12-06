-- An arity 0.0.1 database after `create legacy` and `chat legacy --no-spawn`, from sqlite3 .dump.
PRAGMA foreign_keys=OFF;
BEGIN TRANSACTION;
CREATE TABLE entries (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    thread_id TEXT NOT NULL,
    parent_id INTEGER,
    epoch INTEGER NOT NULL DEFAULT 0,
    kind TEXT NOT NULL,
    request_id TEXT UNIQUE,
    actor TEXT NOT NULL,
    tree_sha TEXT,
    body TEXT NOT NULL,
    created_ms INTEGER NOT NULL
);
INSERT INTO entries VALUES(1,'legacy',NULL,0,'thread.created','legacy-create','client','0d8a474fc67971fb3dd7616e26323d3066442555','{"base_commit":"a7632fcb59ed77284f0a37cd36f3c57a1d80bfb3","base_tree_sha":"0d8a474fc67971fb3dd7616e26323d3066442555","model":"openai:gpt-4.1","source_dir":"/tmp/arity-legacy","system":"You are Arity, a concise and careful software engineering assistant.\nWhen a workspace folder is attached, you have access to workspace tools: list_files, read_file, search_files, write_file, edit_file, and bash.\nUse relative paths inside the attached folder, inspect files before editing, keep changes focused, and verify your work before finishing."}',1796532989315);
INSERT INTO entries VALUES(2,'legacy',NULL,0,'delivery.queued','legacy-chat','client',NULL,'{"mode":"steer","model_override":null,"text":"hello from 0.0.1"}',1796532989320);
CREATE TABLE threads (
    id TEXT PRIMARY KEY,
    epoch INTEGER NOT NULL DEFAULT 0,
    head_entry_id INTEGER,
    model TEXT NOT NULL,
    source_dir TEXT,
    base_commit TEXT,
    base_tree_sha TEXT,
    last_tree_sha TEXT,
    status TEXT NOT NULL,
    stop_requested INTEGER NOT NULL DEFAULT 0,
    updated_ms INTEGER NOT NULL
);
INSERT INTO threads VALUES('legacy',0,1,'openai:gpt-4.1','/tmp/arity-legacy','a7632fcb59ed77284f0a37cd36f3c57a1d80bfb3','0d8a474fc67971fb3dd7616e26323d3066442555','0d8a474fc67971fb3dd7616e26323d3066442555','idle',2,1796532989320);
CREATE TABLE deliveries (
    entry_id INTEGER PRIMARY KEY,
    thread_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    mode TEXT NOT NULL,
    text TEXT NOT NULL,
    model_override TEXT,
    state TEXT NOT NULL,
    accepted_by INTEGER,
    created_ms INTEGER NOT NULL
);
INSERT INTO deliveries VALUES(2,'legacy','legacy-chat','steer','hello from 0.0.1',NULL,'queued',NULL,1796532989320);
CREATE TABLE runner_leases (
    thread_id TEXT PRIMARY KEY,
    epoch INTEGER NOT NULL,
    owner_pid INTEGER NOT NULL,
    lease_until_ms INTEGER NOT NULL,
    partial_text TEXT NOT NULL DEFAULT '',
    active_pgid INTEGER
);
CREATE TABLE providers (
    name TEXT PRIMARY KEY,
    url TEXT NOT NULL,
    wire TEXT NOT NULL,
    needs_key INTEGER NOT NULL,
    key_name TEXT NOT NULL,
    session_header TEXT,
    models TEXT NOT NULL
);
INSERT INTO providers VALUES('mlx','http://127.0.0.1:8080/v1','chat_completions',0,'mlx',NULL,'["mlx-community/Qwen3.5-4B-MLX-4bit","mlx-community/gemma-4-e4b-it-4bit"]');
INSERT INTO providers VALUES('openai','https://api.openai.com/v1','responses',1,'openai',NULL,'["gpt-4.1","gpt-4.1-mini","o4-mini"]');
INSERT INTO providers VALUES('openai-chat','https://api.openai.com/v1','chat_completions',1,'openai',NULL,'["gpt-4.1","gpt-4.1-mini"]');
INSERT INTO providers VALUES('codex','https://api.openai.com/v1','responses',0,'codex',NULL,'["gpt-6.1-terra","gpt-6.2-sol"]');
INSERT INTO providers VALUES('nous','https://inference-api.nousresearch.com/v1','chat_completions',1,'nous',NULL,'["Hermes-4-70B","Hermes-4-405B","Hermes-4.3-36B"]');
INSERT INTO providers VALUES('opencode','https://opencode.ai/inference/openai/v1','chat_completions',1,'opencode',NULL,'[]');
INSERT INTO providers VALUES('opencode-go','https://opencode.ai/inference/go/openai/v1','chat_completions',1,'opencode','x-opencode-session','[]');
CREATE TABLE rate_limits (
    provider TEXT NOT NULL,
    limit_name TEXT NOT NULL,
    limit_val INTEGER NOT NULL,
    remaining INTEGER NOT NULL,
    reset_secs INTEGER,
    observed_ms INTEGER NOT NULL,
    PRIMARY KEY (provider, limit_name)
);
CREATE INDEX idx_entries_thread_id ON entries(thread_id, id);
CREATE INDEX idx_entries_parent_id ON entries(parent_id);
CREATE INDEX idx_deliveries_thread_state ON deliveries(thread_id, state, entry_id);
COMMIT;
