//! Durable local storage. SQLite is the source of truth for the full history,
//! append-only context epochs, capsule revisions, tool execution journal,
//! routing quota ledger, usage records and lifecycle events.

use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};

use rusqlite::{params, Connection, OptionalExtension, Row};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::capsule::Capsule;
use crate::model::*;

#[derive(Clone)]
pub struct Store {
    conn: Arc<Mutex<Connection>>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct HistoryEntry {
    pub id: i64,
    pub session_id: String,
    pub seq: i64,
    pub kind: String,
    pub role: Option<String>,
    pub name: Option<String>,
    pub content: String,
    pub metadata: Value,
    pub created_at: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct HistoryHit {
    pub seq: i64,
    pub kind: String,
    pub role: Option<String>,
    pub name: Option<String>,
    pub excerpt: String,
    pub created_at: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ContextItem {
    pub seq: i64,
    pub epoch: i64,
    pub message: ChatMessage,
    pub created_at: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct ToolExecution {
    pub session_id: String,
    pub call_id: String,
    pub tool_name: String,
    pub args_json: String,
    pub args_hash: String,
    pub result: Option<String>,
    pub result_hash: Option<String>,
    pub status: String,
    pub side_effecting: bool,
    pub created_at: f64,
    pub updated_at: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct UsageRecord {
    pub id: i64,
    pub session_id: String,
    pub route: String,
    pub model: String,
    pub prompt_tokens: Option<i64>,
    pub completion_tokens: Option<i64>,
    pub total_tokens: Option<i64>,
    pub cached_tokens: Option<i64>,
    pub cache_creation_tokens: Option<i64>,
    pub uncached_prompt_tokens: Option<i64>,
    pub reported: bool,
    pub raw_usage: Option<Value>,
    pub prompt_estimate: usize,
    pub context_chars: usize,
    pub created_at: f64,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct QuotaUsage {
    pub requests: u64,
    pub tokens: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct RouteCooldown {
    pub route: String,
    pub cooldown_until: f64,
    pub last_error: Option<String>,
    pub updated_at: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Event {
    pub session_id: String,
    pub seq: i64,
    pub kind: String,
    pub data: Value,
    pub timestamp: f64,
}

impl Store {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                std::fs::create_dir_all(parent)?;
            }
        }
        let conn = Connection::open(path)?;
        let store = Self {
            conn: Arc::new(Mutex::new(conn)),
        };
        store.configure(false)?;
        Ok(store)
    }

    pub fn open_in_memory() -> Result<Self> {
        let conn = Connection::open_in_memory()?;
        let store = Self {
            conn: Arc::new(Mutex::new(conn)),
        };
        store.configure(true)?;
        Ok(store)
    }

    fn lock(&self) -> Result<MutexGuard<'_, Connection>> {
        self.conn
            .lock()
            .map_err(|_| CoreError::Invalid("database mutex was poisoned".into()))
    }

    fn configure(&self, memory: bool) -> Result<()> {
        let conn = self.lock()?;
        conn.busy_timeout(std::time::Duration::from_secs(5))?;
        if !memory {
            let _: String = conn.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0))?;
        }
        conn.execute_batch(
            "PRAGMA foreign_keys=ON;
             PRAGMA synchronous=NORMAL;
             CREATE TABLE IF NOT EXISTS sessions (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                workspace TEXT NOT NULL,
                status TEXT NOT NULL,
                capsule_json TEXT NOT NULL,
                capsule_revision INTEGER NOT NULL,
                epoch INTEGER NOT NULL,
                next_seq INTEGER NOT NULL,
                pending_state TEXT NOT NULL,
                working_set_json TEXT NOT NULL DEFAULT '[]',
                parent_id TEXT,
                salvaged_to TEXT,
                quarantined INTEGER NOT NULL DEFAULT 0,
                last_error TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
             );
             CREATE TABLE IF NOT EXISTS capsule_revisions (
                session_id TEXT NOT NULL,
                revision INTEGER NOT NULL,
                capsule_json TEXT NOT NULL,
                at_seq INTEGER NOT NULL,
                created_at REAL NOT NULL,
                PRIMARY KEY(session_id, revision)
             );
             CREATE TABLE IF NOT EXISTS history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                seq INTEGER NOT NULL,
                kind TEXT NOT NULL,
                role TEXT,
                name TEXT,
                content TEXT NOT NULL,
                metadata_json TEXT NOT NULL DEFAULT '{}',
                created_at REAL NOT NULL,
                UNIQUE(session_id, seq)
             );
             CREATE INDEX IF NOT EXISTS idx_history_session ON history(session_id, seq);
             CREATE VIRTUAL TABLE IF NOT EXISTS history_fts USING fts5(content, tokenize='unicode61');
             CREATE TABLE IF NOT EXISTS context_items (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                epoch INTEGER NOT NULL,
                seq INTEGER NOT NULL,
                message_json TEXT NOT NULL,
                created_at REAL NOT NULL,
                UNIQUE(session_id, epoch, seq)
             );
             CREATE TABLE IF NOT EXISTS tool_executions (
                session_id TEXT NOT NULL,
                call_id TEXT NOT NULL,
                tool_name TEXT NOT NULL,
                args_json TEXT NOT NULL,
                args_hash TEXT NOT NULL,
                result TEXT,
                result_hash TEXT,
                status TEXT NOT NULL,
                side_effecting INTEGER NOT NULL DEFAULT 0,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                PRIMARY KEY(session_id, call_id)
             );
             CREATE TABLE IF NOT EXISTS usage_records (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                route TEXT NOT NULL,
                model TEXT NOT NULL,
                prompt_tokens INTEGER,
                completion_tokens INTEGER,
                total_tokens INTEGER,
                cached_tokens INTEGER,
                cache_creation_tokens INTEGER,
                uncached_prompt_tokens INTEGER,
                reported INTEGER NOT NULL,
                raw_usage_json TEXT,
                prompt_estimate INTEGER NOT NULL,
                context_chars INTEGER NOT NULL,
                created_at REAL NOT NULL
             );
             CREATE INDEX IF NOT EXISTS idx_usage_session ON usage_records(session_id);
             CREATE TABLE IF NOT EXISTS quota_ledger (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                route TEXT NOT NULL,
                ts REAL NOT NULL,
                requests INTEGER NOT NULL DEFAULT 1,
                tokens INTEGER NOT NULL DEFAULT 0
             );
             CREATE INDEX IF NOT EXISTS idx_quota_route_ts ON quota_ledger(route, ts);
             CREATE TABLE IF NOT EXISTS route_state (
                route TEXT PRIMARY KEY,
                cooldown_until REAL NOT NULL,
                last_error TEXT,
                updated_at REAL NOT NULL
             );
             CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                seq INTEGER NOT NULL,
                kind TEXT NOT NULL,
                data_json TEXT NOT NULL,
                created_at REAL NOT NULL,
                UNIQUE(session_id, seq)
             );
             CREATE INDEX IF NOT EXISTS idx_events_session ON events(session_id, seq);
             CREATE TABLE IF NOT EXISTS verifications (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                run_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                passed INTEGER NOT NULL,
                details_json TEXT NOT NULL,
                created_at REAL NOT NULL
             );",
        )?;
        Ok(())
    }

    pub fn quick_check(&self) -> Result<()> {
        let conn = self.lock()?;
        let result: String = conn.query_row("PRAGMA quick_check", [], |r| r.get(0))?;
        if result.eq_ignore_ascii_case("ok") {
            Ok(())
        } else {
            Err(CoreError::Invalid(format!(
                "SQLite quick_check failed: {result}"
            )))
        }
    }

    // ---------------------------------------------------------------- sessions

    pub fn create_session(
        &self,
        workspace: &str,
        title: &str,
        capsule: &Capsule,
        parent_id: Option<&str>,
    ) -> Result<Session> {
        let capsule = capsule.clone().normalized();
        capsule.validate()?;
        let id = new_id("s");
        let now = now_unix();
        let title = if title.trim().is_empty() {
            "Untitled session".to_string()
        } else {
            truncate_chars(&collapse_ws(title), 80)
        };
        let session = Session {
            id: id.clone(),
            title,
            workspace: workspace.to_string(),
            status: SessionStatus::Idle,
            capsule: capsule.clone(),
            capsule_revision: 1,
            epoch: 0,
            next_seq: 0,
            pending_state: PENDING_IDLE.into(),
            working_set: Vec::new(),
            parent_id: parent_id.map(str::to_string),
            salvaged_to: None,
            quarantined: false,
            last_error: None,
            created_at: now,
            updated_at: now,
        };
        let mut conn = self.lock()?;
        let tx = conn.transaction()?;
        tx.execute(
            "INSERT INTO sessions (id,title,workspace,status,capsule_json,capsule_revision,epoch,next_seq,pending_state,working_set_json,parent_id,salvaged_to,quarantined,last_error,created_at,updated_at)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,NULL,0,NULL,?12,?12)",
            params![
                session.id,
                session.title,
                session.workspace,
                session.status.as_str(),
                serde_json::to_string(&capsule)?,
                session.capsule_revision,
                session.epoch,
                session.next_seq,
                session.pending_state,
                serde_json::to_string(&session.working_set)?,
                session.parent_id,
                now
            ],
        )?;
        tx.execute(
            "INSERT INTO capsule_revisions (session_id,revision,capsule_json,at_seq,created_at) VALUES (?1,1,?2,0,?3)",
            params![session.id, serde_json::to_string(&capsule)?, now],
        )?;
        tx.commit()?;
        Ok(session)
    }

    /// Persist every mutable session field. Used for status/pending/working-set
    /// transitions; capsule changes should go through `update_capsule`.
    pub fn save_session(&self, session: &Session) -> Result<()> {
        let mut conn = self.lock()?;
        let tx = conn.transaction()?;
        let changed = tx.execute(
            "UPDATE sessions SET title=?2, workspace=?3, status=?4, capsule_json=?5,
                capsule_revision=?6, epoch=?7, next_seq=?8, pending_state=?9,
                working_set_json=?10, parent_id=?11, salvaged_to=?12, quarantined=?13,
                last_error=?14, updated_at=?15 WHERE id=?1",
            params![
                session.id,
                session.title,
                session.workspace,
                session.status.as_str(),
                serde_json::to_string(&session.capsule)?,
                session.capsule_revision,
                session.epoch,
                session.next_seq,
                session.pending_state,
                serde_json::to_string(&session.working_set)?,
                session.parent_id,
                session.salvaged_to,
                session.quarantined as i64,
                session.last_error,
                session.updated_at,
            ],
        )?;
        if changed == 0 {
            return Err(CoreError::NotFound(format!("session {}", session.id)));
        }
        tx.commit()?;
        Ok(())
    }

    fn session_from_row(
        row: &Row<'_>,
    ) -> rusqlite::Result<(
        String,
        String,
        String,
        String,
        String,
        u32,
        i64,
        i64,
        String,
        String,
        Option<String>,
        Option<String>,
        bool,
        Option<String>,
        f64,
        f64,
    )> {
        Ok((
            row.get(0)?,
            row.get(1)?,
            row.get(2)?,
            row.get(3)?,
            row.get(4)?,
            row.get(5)?,
            row.get(6)?,
            row.get(7)?,
            row.get(8)?,
            row.get(9)?,
            row.get(10)?,
            row.get(11)?,
            row.get::<_, i64>(12)? != 0,
            row.get(13)?,
            row.get(14)?,
            row.get(15)?,
        ))
    }

    fn decode_session(
        raw: (
            String,
            String,
            String,
            String,
            String,
            u32,
            i64,
            i64,
            String,
            String,
            Option<String>,
            Option<String>,
            bool,
            Option<String>,
            f64,
            f64,
        ),
    ) -> Result<Session> {
        let (
            id,
            title,
            workspace,
            status,
            capsule_json,
            capsule_revision,
            epoch,
            next_seq,
            pending_state,
            working_set_json,
            parent_id,
            salvaged_to,
            quarantined,
            last_error,
            created_at,
            updated_at,
        ) = raw;
        let capsule: Capsule = serde_json::from_str(&capsule_json).map_err(|e| {
            CoreError::Invalid(format!("session {id}: corrupted capsule JSON: {e}"))
        })?;
        capsule.validate()?;
        let working_set: Vec<WorkingItem> =
            serde_json::from_str(&working_set_json).map_err(|e| {
                CoreError::Invalid(format!("session {id}: corrupted working set JSON: {e}"))
            })?;
        Ok(Session {
            id,
            title,
            workspace,
            status: SessionStatus::parse(&status),
            capsule,
            capsule_revision,
            epoch,
            next_seq,
            pending_state,
            working_set,
            parent_id,
            salvaged_to,
            quarantined,
            last_error,
            created_at,
            updated_at,
        })
    }

    pub fn get_session(&self, id: &str) -> Result<Session> {
        let conn = self.lock()?;
        let raw = conn
            .query_row(
                "SELECT id,title,workspace,status,capsule_json,capsule_revision,epoch,next_seq,pending_state,working_set_json,parent_id,salvaged_to,quarantined,last_error,created_at,updated_at FROM sessions WHERE id=?1",
                params![id],
                Self::session_from_row,
            )
            .optional()?;
        match raw {
            Some(r) => Self::decode_session(r),
            None => Err(CoreError::NotFound(format!("session {id}"))),
        }
    }

    pub fn session_exists(&self, id: &str) -> Result<bool> {
        let conn = self.lock()?;
        let n: i64 = conn.query_row(
            "SELECT COUNT(*) FROM sessions WHERE id=?1",
            params![id],
            |r| r.get(0),
        )?;
        Ok(n > 0)
    }

    pub fn raw_session_capsule(&self, id: &str) -> Result<String> {
        let conn = self.lock()?;
        conn.query_row(
            "SELECT capsule_json FROM sessions WHERE id=?1",
            params![id],
            |r| r.get(0),
        )
        .optional()?
        .ok_or_else(|| CoreError::NotFound(format!("session {id}")))
    }

    pub fn raw_session_working_set(&self, id: &str) -> Result<String> {
        let conn = self.lock()?;
        conn.query_row(
            "SELECT working_set_json FROM sessions WHERE id=?1",
            params![id],
            |r| r.get(0),
        )
        .optional()?
        .ok_or_else(|| CoreError::NotFound(format!("session {id}")))
    }

    pub fn session_workspace(&self, id: &str) -> Result<String> {
        let conn = self.lock()?;
        conn.query_row(
            "SELECT workspace FROM sessions WHERE id=?1",
            params![id],
            |r| r.get(0),
        )
        .optional()?
        .ok_or_else(|| CoreError::NotFound(format!("session {id}")))
    }

    /// Mark a source session as quarantined without decoding its (possibly
    /// corrupt) capsule. Used by salvage so corrupted rows stay auditable.
    pub fn quarantine_session(&self, id: &str, salvaged_to: &str) -> Result<()> {
        let conn = self.lock()?;
        conn.execute(
            "UPDATE sessions SET quarantined=1, status='salvaged', salvaged_to=?2, updated_at=?3 WHERE id=?1",
            params![id, salvaged_to, now_unix()],
        )?;
        Ok(())
    }

    pub fn list_sessions(&self, limit: usize) -> Result<Vec<Session>> {
        let conn = self.lock()?;
        let mut stmt = conn.prepare(
            "SELECT id,title,workspace,status,capsule_json,capsule_revision,epoch,next_seq,pending_state,working_set_json,parent_id,salvaged_to,quarantined,last_error,created_at,updated_at FROM sessions ORDER BY updated_at DESC LIMIT ?1",
        )?;
        let rows = stmt.query_map(params![limit as i64], Self::session_from_row)?;
        let mut out = Vec::new();
        for row in rows {
            // Keep listing usable even if one unrelated row is corrupt.
            if let Ok(raw) = row {
                if let Ok(session) = Self::decode_session(raw) {
                    out.push(session);
                }
            }
        }
        Ok(out)
    }

    pub fn latest_session(&self) -> Result<Option<Session>> {
        Ok(self.list_sessions(1)?.into_iter().next())
    }

    /// Store a new immutable capsule revision. Returns false when unchanged.
    pub fn update_capsule(
        &self,
        session: &mut Session,
        new_capsule: &Capsule,
        at_seq: i64,
    ) -> Result<bool> {
        let new_capsule = new_capsule.clone().normalized();
        new_capsule.validate()?;
        if new_capsule == session.capsule.clone().normalized() {
            return Ok(false);
        }
        let revision = session.capsule_revision + 1;
        let now = now_unix();
        let json = serde_json::to_string(&new_capsule)?;
        let mut conn = self.lock()?;
        let tx = conn.transaction()?;
        tx.execute(
            "INSERT INTO capsule_revisions (session_id,revision,capsule_json,at_seq,created_at) VALUES (?1,?2,?3,?4,?5)",
            params![session.id, revision, json, at_seq, now],
        )?;
        let changed = tx.execute(
            "UPDATE sessions SET capsule_json=?2, capsule_revision=?3, updated_at=?4 WHERE id=?1",
            params![session.id, json, revision, now],
        )?;
        if changed == 0 {
            return Err(CoreError::NotFound(format!("session {}", session.id)));
        }
        tx.commit()?;
        session.capsule = new_capsule;
        session.capsule_revision = revision;
        session.updated_at = now;
        Ok(true)
    }

    /// All readable capsule revisions in ascending revision order. Corrupt
    /// rows are skipped; use `raw_session_capsule` to diagnose the live row.
    pub fn capsule_revisions(&self, session_id: &str) -> Result<Vec<CapsuleRevision>> {
        let conn = self.lock()?;
        let mut stmt = conn.prepare(
            "SELECT revision,capsule_json,at_seq,created_at FROM capsule_revisions WHERE session_id=?1 ORDER BY revision ASC",
        )?;
        let rows = stmt.query_map(params![session_id], |r| {
            Ok((
                r.get::<_, u32>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, f64>(3)?,
            ))
        })?;
        let mut out = Vec::new();
        for row in rows {
            let (revision, raw, at_seq, created_at) = row?;
            if let Ok(capsule) = serde_json::from_str::<Capsule>(&raw) {
                if capsule.validate().is_ok() {
                    out.push(CapsuleRevision {
                        revision,
                        capsule,
                        at_seq,
                        created_at,
                    });
                }
            }
        }
        Ok(out)
    }

    // ---------------------------------------------------------- history/context

    fn next_seq_tx(tx: &rusqlite::Transaction<'_>, session_id: &str, now: f64) -> Result<i64> {
        let seq: Option<i64> = tx
            .query_row(
                "UPDATE sessions SET next_seq=next_seq+1, updated_at=?2 WHERE id=?1 RETURNING next_seq",
                params![session_id, now],
                |r| r.get(0),
            )
            .optional()?;
        seq.ok_or_else(|| CoreError::NotFound(format!("session {session_id}")))
    }

    /// Append to full local history without adding it to the live model context.
    pub fn append_history(
        &self,
        session_id: &str,
        kind: &str,
        role: Option<&str>,
        name: Option<&str>,
        content: &str,
        metadata: &Value,
    ) -> Result<HistoryEntry> {
        let now = now_unix();
        let mut conn = self.lock()?;
        let tx = conn.transaction()?;
        let seq = Self::next_seq_tx(&tx, session_id, now)?;
        tx.execute(
            "INSERT INTO history (session_id,seq,kind,role,name,content,metadata_json,created_at) VALUES (?1,?2,?3,?4,?5,?6,?7,?8)",
            params![session_id, seq, kind, role, name, content, serde_json::to_string(metadata)?, now],
        )?;
        let id = tx.last_insert_rowid();
        tx.execute(
            "INSERT INTO history_fts (rowid, content) VALUES (?1, ?2)",
            params![id, content],
        )?;
        tx.commit()?;
        Ok(HistoryEntry {
            id,
            session_id: session_id.to_string(),
            seq,
            kind: kind.to_string(),
            role: role.map(str::to_string),
            name: name.map(str::to_string),
            content: content.to_string(),
            metadata: metadata.clone(),
            created_at: now,
        })
    }

    /// Atomically append a full-history record and its (possibly pruned) live
    /// context representation. `history_content` lets a pruned tool result
    /// retain the full output locally.
    pub fn append_context_message(
        &self,
        session: &mut Session,
        epoch: i64,
        kind: &str,
        message: &ChatMessage,
        history_content: Option<&str>,
        metadata: &Value,
    ) -> Result<HistoryEntry> {
        let now = now_unix();
        let full_content = history_content
            .map(str::to_string)
            .or_else(|| message.content.clone())
            .unwrap_or_default();
        let msg_json = serde_json::to_string(message)?;
        let meta_json = serde_json::to_string(metadata)?;
        let mut conn = self.lock()?;
        let tx = conn.transaction()?;
        let seq = Self::next_seq_tx(&tx, &session.id, now)?;
        tx.execute(
            "INSERT INTO history (session_id,seq,kind,role,name,content,metadata_json,created_at) VALUES (?1,?2,?3,?4,?5,?6,?7,?8)",
            params![session.id, seq, kind, message.role, message.name, full_content, meta_json, now],
        )?;
        let id = tx.last_insert_rowid();
        tx.execute(
            "INSERT INTO history_fts (rowid, content) VALUES (?1, ?2)",
            params![id, full_content],
        )?;
        tx.execute(
            "INSERT INTO context_items (session_id,epoch,seq,message_json,created_at) VALUES (?1,?2,?3,?4,?5)",
            params![session.id, epoch, seq, msg_json, now],
        )?;
        tx.commit()?;
        session.next_seq = seq;
        session.updated_at = now;
        Ok(HistoryEntry {
            id,
            session_id: session.id.clone(),
            seq,
            kind: kind.to_string(),
            role: Some(message.role.clone()),
            name: message.name.clone(),
            content: full_content,
            metadata: metadata.clone(),
            created_at: now,
        })
    }

    pub fn load_context(&self, session_id: &str, epoch: i64) -> Result<Vec<ContextItem>> {
        let conn = self.lock()?;
        let mut stmt = conn.prepare(
            "SELECT seq,epoch,message_json,created_at FROM context_items WHERE session_id=?1 AND epoch=?2 ORDER BY seq ASC",
        )?;
        let rows = stmt.query_map(params![session_id, epoch], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, f64>(3)?,
            ))
        })?;
        let mut out = Vec::new();
        for row in rows {
            let (seq, epoch, raw, created_at) = row?;
            let message: ChatMessage = serde_json::from_str(&raw).map_err(|e| {
                CoreError::Invalid(format!("context seq {seq}: corrupted message JSON: {e}"))
            })?;
            out.push(ContextItem {
                seq,
                epoch,
                message,
                created_at,
            });
        }
        Ok(out)
    }

    pub fn all_history(&self, session_id: &str) -> Result<Vec<HistoryEntry>> {
        let conn = self.lock()?;
        let mut stmt = conn.prepare(
            "SELECT id,session_id,seq,kind,role,name,content,metadata_json,created_at FROM history WHERE session_id=?1 ORDER BY seq ASC",
        )?;
        let rows = stmt.query_map(params![session_id], Self::history_from_row)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row??);
        }
        Ok(out)
    }

    fn history_from_row(row: &Row<'_>) -> rusqlite::Result<Result<HistoryEntry>> {
        let metadata_json: String = row.get(7)?;
        let metadata = serde_json::from_str(&metadata_json)
            .unwrap_or_else(|_| Value::Object(Default::default()));
        Ok(Ok(HistoryEntry {
            id: row.get(0)?,
            session_id: row.get(1)?,
            seq: row.get(2)?,
            kind: row.get(3)?,
            role: row.get(4)?,
            name: row.get(5)?,
            content: row.get(6)?,
            metadata,
            created_at: row.get(8)?,
        }))
    }

    pub fn recent_history(&self, session_id: &str, limit: usize) -> Result<Vec<HistoryEntry>> {
        let mut entries = self.history_tail(session_id, limit)?;
        entries.reverse();
        Ok(entries)
    }

    fn history_tail(&self, session_id: &str, limit: usize) -> Result<Vec<HistoryEntry>> {
        let conn = self.lock()?;
        let mut stmt = conn.prepare(
            "SELECT id,session_id,seq,kind,role,name,content,metadata_json,created_at FROM history WHERE session_id=?1 ORDER BY seq DESC LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![session_id, limit as i64], Self::history_from_row)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row??);
        }
        Ok(out)
    }

    pub fn history_at(&self, session_id: &str, seq: i64) -> Result<Option<HistoryEntry>> {
        let conn = self.lock()?;
        let raw = conn
            .query_row(
                "SELECT id,session_id,seq,kind,role,name,content,metadata_json,created_at FROM history WHERE session_id=?1 AND seq=?2",
                params![session_id, seq],
                Self::history_from_row,
            )
            .optional()?;
        match raw {
            Some(r) => Ok(Some(r?)),
            None => Ok(None),
        }
    }

    pub fn history_count(&self, session_id: &str) -> Result<u64> {
        let conn = self.lock()?;
        let n: i64 = conn.query_row(
            "SELECT COUNT(*) FROM history WHERE session_id=?1",
            params![session_id],
            |r| r.get(0),
        )?;
        Ok(n as u64)
    }

    /// Bounded, local full-text search. FTS5 ordering is used first; punctuation
    /// or substring queries that FTS cannot tokenise fall back to a LIKE scan.
    /// Excerpts are capped at `max_chars` characters (plus ellipses).
    pub fn search_history(
        &self,
        session_id: &str,
        query: &str,
        limit: usize,
        max_chars: usize,
    ) -> Result<Vec<HistoryHit>> {
        let query = query.trim();
        if query.is_empty() || limit == 0 {
            return Ok(Vec::new());
        }
        let limit = limit.min(50);
        let max_chars = max_chars.max(64);
        let conn = self.lock()?;
        let fts_query = query
            .split_whitespace()
            .filter(|t| !t.is_empty())
            .map(|t| format!("\"{}\"*", t.replace('"', "\"\"")))
            .collect::<Vec<_>>()
            .join(" AND ");
        let mut rows: Vec<(i64, String, Option<String>, Option<String>, String, f64)> = Vec::new();
        if !fts_query.is_empty() {
            if let Ok(mut stmt) = conn.prepare(
                "SELECT h.seq,h.kind,h.role,h.name,h.content,h.created_at FROM history_fts f JOIN history h ON h.id=f.rowid WHERE f.content MATCH ?1 AND h.session_id=?2 ORDER BY h.seq DESC LIMIT ?3",
            ) {
                if let Ok(mapped) = stmt.query_map(params![fts_query, session_id, limit as i64], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?))
                }) {
                    for row in mapped.flatten() {
                        rows.push(row);
                    }
                }
            }
        }
        if rows.is_empty() {
            // LIKE fallback, escaping wildcard characters.
            let escaped = query
                .replace('\\', "\\\\")
                .replace('%', "\\%")
                .replace('_', "\\_");
            let pattern = format!("%{escaped}%");
            let mut stmt = conn.prepare(
                "SELECT seq,kind,role,name,content,created_at FROM history WHERE session_id=?1 AND content LIKE ?2 ESCAPE '\\' COLLATE NOCASE ORDER BY seq DESC LIMIT ?3",
            )?;
            let mapped = stmt.query_map(params![session_id, pattern, limit as i64], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                ))
            })?;
            for row in mapped.flatten() {
                rows.push(row);
            }
        }
        let terms: Vec<String> = query.split_whitespace().map(|s| s.to_lowercase()).collect();
        Ok(rows
            .into_iter()
            .map(|(seq, kind, role, name, content, created_at)| HistoryHit {
                seq,
                kind,
                role,
                name,
                excerpt: make_excerpt(&content, &terms, max_chars),
                created_at,
            })
            .collect())
    }

    /// Copy all history records into a new (salvaged) session, assigning fresh
    /// sequence numbers. The original session is never modified.
    pub fn clone_history(&self, from_session: &str, to_session: &str) -> Result<usize> {
        let entries = self.all_history(from_session)?;
        let now = now_unix();
        let mut conn = self.lock()?;
        let tx = conn.transaction()?;
        let mut seq: i64 = tx
            .query_row(
                "SELECT next_seq FROM sessions WHERE id=?1",
                params![to_session],
                |r| r.get(0),
            )
            .optional()?
            .ok_or_else(|| CoreError::NotFound(format!("session {to_session}")))?;
        let mut count = 0usize;
        for e in entries {
            seq += 1;
            tx.execute(
                "INSERT INTO history (session_id,seq,kind,role,name,content,metadata_json,created_at) VALUES (?1,?2,?3,?4,?5,?6,?7,?8)",
                params![to_session, seq, e.kind, e.role, e.name, e.content, serde_json::to_string(&e.metadata)?, now],
            )?;
            let id = tx.last_insert_rowid();
            tx.execute(
                "INSERT INTO history_fts (rowid, content) VALUES (?1, ?2)",
                params![id, e.content],
            )?;
            count += 1;
        }
        tx.execute(
            "UPDATE sessions SET next_seq=?2, updated_at=?3 WHERE id=?1",
            params![to_session, seq, now],
        )?;
        tx.commit()?;
        Ok(count)
    }

    // ------------------------------------------------------------- tool journal

    pub fn tool_execution(&self, session_id: &str, call_id: &str) -> Result<Option<ToolExecution>> {
        let conn = self.lock()?;
        conn.query_row(
            "SELECT session_id,call_id,tool_name,args_json,args_hash,result,result_hash,status,side_effecting,created_at,updated_at FROM tool_executions WHERE session_id=?1 AND call_id=?2",
            params![session_id, call_id],
            Self::tool_execution_from_row,
        )
        .optional()
        .map_err(CoreError::from)
    }

    fn tool_execution_from_row(row: &Row<'_>) -> rusqlite::Result<ToolExecution> {
        Ok(ToolExecution {
            session_id: row.get(0)?,
            call_id: row.get(1)?,
            tool_name: row.get(2)?,
            args_json: row.get(3)?,
            args_hash: row.get(4)?,
            result: row.get(5)?,
            result_hash: row.get(6)?,
            status: row.get(7)?,
            side_effecting: row.get::<_, i64>(8)? != 0,
            created_at: row.get(9)?,
            updated_at: row.get(10)?,
        })
    }

    /// Insert a pending journal row if this call has not been seen. If it
    /// exists, return the existing durable state so resume is idempotent.
    pub fn begin_tool_execution(
        &self,
        session_id: &str,
        call_id: &str,
        tool_name: &str,
        args_json: &str,
        side_effecting: bool,
    ) -> Result<ToolExecution> {
        let now = now_unix();
        let args_hash = sha256_hex(args_json.as_bytes());
        {
            let conn = self.lock()?;
            conn.execute(
                "INSERT OR IGNORE INTO tool_executions (session_id,call_id,tool_name,args_json,args_hash,status,side_effecting,created_at,updated_at) VALUES (?1,?2,?3,?4,?5,'pending',?6,?7,?7)",
                params![session_id, call_id, tool_name, args_json, args_hash, side_effecting as i64, now],
            )?;
        }
        self.tool_execution(session_id, call_id)?
            .ok_or_else(|| CoreError::Invalid(format!("failed to create tool execution {call_id}")))
    }

    /// Transition pending -> running. Returns the number of rows changed.
    pub fn mark_tool_running(&self, session_id: &str, call_id: &str) -> Result<usize> {
        let now = now_unix();
        let conn = self.lock()?;
        Ok(conn.execute(
            "UPDATE tool_executions SET status='running', updated_at=?3 WHERE session_id=?1 AND call_id=?2 AND status='pending'",
            params![session_id, call_id, now],
        )?)
    }

    /// Persist the durable outcome. Resume appends this exact result rather
    /// than re-running the tool.
    pub fn finish_tool_execution(
        &self,
        session_id: &str,
        call_id: &str,
        result: &str,
        status: &str,
    ) -> Result<()> {
        let now = now_unix();
        let hash = sha256_hex(result.as_bytes());
        let conn = self.lock()?;
        let changed = conn.execute(
            "UPDATE tool_executions SET result=?3,result_hash=?4,status=?5,updated_at=?6 WHERE session_id=?1 AND call_id=?2",
            params![session_id, call_id, result, hash, status, now],
        )?;
        if changed == 0 {
            return Err(CoreError::NotFound(format!("tool execution {call_id}")));
        }
        Ok(())
    }

    pub fn tool_executions(
        &self,
        session_id: &str,
        limit: Option<usize>,
    ) -> Result<Vec<ToolExecution>> {
        let conn = self.lock()?;
        let limit = limit.unwrap_or(100_000).min(100_000) as i64;
        let mut stmt = conn.prepare(
            "SELECT session_id,call_id,tool_name,args_json,args_hash,result,result_hash,status,side_effecting,created_at,updated_at
             FROM tool_executions WHERE session_id=?1 ORDER BY created_at DESC, rowid DESC LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![session_id, limit], Self::tool_execution_from_row)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        out.reverse();
        Ok(out)
    }

    // ------------------------------------------------------------------ usage

    #[allow(clippy::too_many_arguments)]
    pub fn record_usage(
        &self,
        session_id: &str,
        route: &str,
        model: &str,
        usage: &Usage,
        raw_usage: Option<&Value>,
        prompt_estimate: usize,
        context_chars: usize,
    ) -> Result<i64> {
        let conn = self.lock()?;
        let raw = raw_usage.map(|v| v.to_string());
        let as_i = |v: Option<u64>| v.map(|x| x.min(i64::MAX as u64) as i64);
        conn.execute(
            "INSERT INTO usage_records (session_id,route,model,prompt_tokens,completion_tokens,total_tokens,cached_tokens,cache_creation_tokens,uncached_prompt_tokens,reported,raw_usage_json,prompt_estimate,context_chars,created_at)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14)",
            params![
                session_id, route, model,
                as_i(usage.prompt_tokens), as_i(usage.completion_tokens), as_i(usage.total_tokens),
                as_i(usage.cached_tokens), as_i(usage.cache_creation_tokens), as_i(usage.uncached_prompt_tokens),
                usage.has_any() as i64, raw, prompt_estimate as i64, context_chars as i64, now_unix(),
            ],
        )?;
        Ok(conn.last_insert_rowid())
    }

    pub fn usage_records(&self, session_id: &str) -> Result<Vec<UsageRecord>> {
        let conn = self.lock()?;
        let mut stmt = conn.prepare(
            "SELECT id,session_id,route,model,prompt_tokens,completion_tokens,total_tokens,cached_tokens,cache_creation_tokens,uncached_prompt_tokens,reported,raw_usage_json,prompt_estimate,context_chars,created_at
             FROM usage_records WHERE session_id=?1 ORDER BY id ASC",
        )?;
        let rows = stmt.query_map(params![session_id], |row| {
            let raw: Option<String> = row.get(11)?;
            Ok(UsageRecord {
                id: row.get(0)?,
                session_id: row.get(1)?,
                route: row.get(2)?,
                model: row.get(3)?,
                prompt_tokens: row.get(4)?,
                completion_tokens: row.get(5)?,
                total_tokens: row.get(6)?,
                cached_tokens: row.get(7)?,
                cache_creation_tokens: row.get(8)?,
                uncached_prompt_tokens: row.get(9)?,
                reported: row.get::<_, i64>(10)? != 0,
                raw_usage: raw.and_then(|s| serde_json::from_str(&s).ok()),
                prompt_estimate: row.get::<_, i64>(12)? as usize,
                context_chars: row.get::<_, i64>(13)? as usize,
                created_at: row.get(14)?,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    // --------------------------------------------------------- quotas/cooldowns

    pub fn add_quota_usage(&self, route: &str, requests: u32, tokens: u64, at: f64) -> Result<()> {
        let conn = self.lock()?;
        conn.execute(
            "INSERT INTO quota_ledger (route,ts,requests,tokens) VALUES (?1,?2,?3,?4)",
            params![
                route,
                at,
                requests as i64,
                tokens.min(i64::MAX as u64) as i64
            ],
        )?;
        Ok(())
    }

    /// Sum local ledger activity for a route at or after `since_ts`.
    pub fn quota_usage(&self, route: &str, since_ts: f64) -> Result<QuotaUsage> {
        let conn = self.lock()?;
        let (requests, tokens): (i64, i64) = conn.query_row(
            "SELECT COALESCE(SUM(requests),0), COALESCE(SUM(tokens),0) FROM quota_ledger WHERE route=?1 AND ts>=?2",
            params![route, since_ts],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        Ok(QuotaUsage {
            requests: requests.max(0) as u64,
            tokens: tokens.max(0) as u64,
        })
    }

    pub fn prune_quota_ledger(&self, older_than: f64) -> Result<usize> {
        let conn = self.lock()?;
        Ok(conn.execute(
            "DELETE FROM quota_ledger WHERE ts < ?1",
            params![older_than],
        )?)
    }

    pub fn set_route_cooldown(
        &self,
        route: &str,
        cooldown_until: f64,
        last_error: Option<&str>,
    ) -> Result<()> {
        let conn = self.lock()?;
        conn.execute(
            "INSERT INTO route_state (route,cooldown_until,last_error,updated_at) VALUES (?1,?2,?3,?4)
             ON CONFLICT(route) DO UPDATE SET cooldown_until=excluded.cooldown_until,last_error=excluded.last_error,updated_at=excluded.updated_at",
            params![route, cooldown_until, last_error, now_unix()],
        )?;
        Ok(())
    }

    pub fn route_cooldowns(&self) -> Result<Vec<RouteCooldown>> {
        let conn = self.lock()?;
        let mut stmt = conn.prepare(
            "SELECT route,cooldown_until,last_error,updated_at FROM route_state ORDER BY route ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(RouteCooldown {
                route: r.get(0)?,
                cooldown_until: r.get(1)?,
                last_error: r.get(2)?,
                updated_at: r.get(3)?,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    // -------------------------------------------------------- events/verifications

    pub fn append_event(&self, session_id: &str, kind: &str, data: &Value) -> Result<Event> {
        let now = now_unix();
        let mut conn = self.lock()?;
        let tx = conn.transaction()?;
        let next: i64 = tx.query_row(
            "SELECT COALESCE(MAX(seq),0)+1 FROM events WHERE session_id=?1",
            params![session_id],
            |r| r.get(0),
        )?;
        tx.execute(
            "INSERT INTO events (session_id,seq,kind,data_json,created_at) VALUES (?1,?2,?3,?4,?5)",
            params![session_id, next, kind, serde_json::to_string(data)?, now],
        )?;
        tx.commit()?;
        Ok(Event {
            session_id: session_id.to_string(),
            seq: next,
            kind: kind.to_string(),
            data: data.clone(),
            timestamp: now,
        })
    }

    pub fn events(&self, session_id: &str, after_seq: i64, limit: usize) -> Result<Vec<Event>> {
        let conn = self.lock()?;
        let mut stmt = conn.prepare(
            "SELECT session_id,seq,kind,data_json,created_at FROM events WHERE session_id=?1 AND seq>?2 ORDER BY seq ASC LIMIT ?3",
        )?;
        let rows = stmt.query_map(params![session_id, after_seq, limit as i64], |r| {
            let raw: String = r.get(3)?;
            Ok(Event {
                session_id: r.get(0)?,
                seq: r.get(1)?,
                kind: r.get(2)?,
                data: serde_json::from_str(&raw).unwrap_or(Value::Null),
                timestamp: r.get(4)?,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    pub fn record_verification(
        &self,
        session_id: &str,
        run_id: &str,
        kind: &str,
        passed: bool,
        details: &Value,
    ) -> Result<()> {
        let conn = self.lock()?;
        conn.execute(
            "INSERT INTO verifications (session_id,run_id,kind,passed,details_json,created_at) VALUES (?1,?2,?3,?4,?5,?6)",
            params![session_id, run_id, kind, passed as i64, serde_json::to_string(details)?, now_unix()],
        )?;
        Ok(())
    }
}

fn make_excerpt(content: &str, terms: &[String], max_chars: usize) -> String {
    let total_chars = content.chars().count();
    if total_chars <= max_chars {
        return content.to_string();
    }
    let lower = content.to_lowercase();
    let first_hit_byte = terms
        .iter()
        .filter(|t| !t.is_empty())
        .filter_map(|t| lower.find(t))
        .min();
    let hit_char = first_hit_byte
        .map(|byte_idx| content[..byte_idx.min(content.len())].chars().count())
        .unwrap_or(0);
    let start_char = hit_char.saturating_sub(max_chars / 3);
    let snippet: String = content.chars().skip(start_char).take(max_chars).collect();
    let suffix = if start_char + max_chars < total_chars {
        "…"
    } else {
        ""
    };
    if start_char > 0 {
        format!("…{snippet}{suffix}")
    } else {
        format!("{snippet}{suffix}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn store() -> Store {
        let s = Store::open_in_memory().unwrap();
        s.quick_check().unwrap();
        s
    }

    #[test]
    fn history_context_search_and_bounds() {
        let s = store();
        let mut sess = s
            .create_session("C:/work", "task", &Capsule::new("fix bug"), None)
            .unwrap();
        let entry = s
            .append_context_message(
                &mut sess,
                0,
                "user",
                &ChatMessage::user("the needle is alpha-omega here"),
                None,
                &json!({}),
            )
            .unwrap();
        assert_eq!(entry.seq, 1);
        s.append_history(&sess.id, "note", None, None, &"x".repeat(5000), &json!({}))
            .unwrap();
        let hits = s.search_history(&sess.id, "alpha-omega", 5, 80).unwrap();
        assert_eq!(hits.len(), 1);
        assert!(hits[0].excerpt.chars().count() <= 82);
        assert!(hits[0].excerpt.contains("needle"));
        let fallback = s.search_history(&sess.id, "xxxx", 5, 80).unwrap();
        assert_eq!(fallback.len(), 1);
        assert!(s.recent_history(&sess.id, 10).unwrap().len() == 2);
        let ctx = s.load_context(&sess.id, 0).unwrap();
        assert_eq!(ctx.len(), 1);
        assert_eq!(ctx[0].seq, 1);
    }

    #[test]
    fn capsule_revisions_and_corruption_detection() {
        let s = store();
        let mut sess = s
            .create_session("C:/work", "task", &Capsule::new("g"), None)
            .unwrap();
        let mut c = sess.capsule.clone();
        c.current_step = "two".into();
        assert!(s.update_capsule(&mut sess, &c, 4).unwrap());
        assert_eq!(s.capsule_revisions(&sess.id).unwrap().len(), 2);
        assert_eq!(s.get_session(&sess.id).unwrap().capsule.current_step, "two");
        // Simulate external corruption of the live row.
        s.conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE sessions SET capsule_json='{bad' WHERE id=?1",
                params![sess.id],
            )
            .unwrap();
        assert!(s.get_session(&sess.id).is_err());
        assert_eq!(s.capsule_revisions(&sess.id).unwrap().len(), 2);
    }

    #[test]
    fn tool_journal_is_idempotent() {
        let s = store();
        let sess = s
            .create_session("C:/work", "task", &Capsule::new("g"), None)
            .unwrap();
        let a = s
            .begin_tool_execution(&sess.id, "call_1", "read_file", "{}", false)
            .unwrap();
        let b = s
            .begin_tool_execution(&sess.id, "call_1", "read_file", "{}", false)
            .unwrap();
        assert_eq!(a.created_at, b.created_at);
        assert_eq!(s.mark_tool_running(&sess.id, "call_1").unwrap(), 1);
        assert_eq!(s.mark_tool_running(&sess.id, "call_1").unwrap(), 0);
        s.finish_tool_execution(&sess.id, "call_1", "ok", "completed")
            .unwrap();
        let e = s.tool_execution(&sess.id, "call_1").unwrap().unwrap();
        assert_eq!(e.status, "completed");
        assert_eq!(e.result.as_deref(), Some("ok"));
    }

    #[test]
    fn usage_distinguishes_missing_from_zero() {
        let s = store();
        let sess = s
            .create_session("C:/work", "task", &Capsule::new("g"), None)
            .unwrap();
        s.record_usage(&sess.id, "r", "m", &Usage::default(), None, 123, 456)
            .unwrap();
        s.record_usage(
            &sess.id,
            "r",
            "m",
            &Usage {
                prompt_tokens: Some(100),
                completion_tokens: Some(7),
                total_tokens: Some(107),
                cached_tokens: Some(80),
                ..Default::default()
            },
            Some(&json!({"prompt_tokens":100})),
            100,
            400,
        )
        .unwrap();
        let recs = s.usage_records(&sess.id).unwrap();
        assert!(!recs[0].reported);
        assert!(recs[0].prompt_tokens.is_none());
        assert_eq!(recs[1].cached_tokens, Some(80));
        assert!(recs[1].reported);
    }

    #[test]
    fn clone_history_preserves_search_without_touching_origin() {
        let s = store();
        let src = s
            .create_session("C:/work", "src", &Capsule::new("g"), None)
            .unwrap();
        s.append_history(
            &src.id,
            "note",
            None,
            None,
            "remember the secret word pineapple",
            &json!({}),
        )
        .unwrap();
        let dst = s
            .create_session("C:/work", "dst", &Capsule::new("g"), Some(&src.id))
            .unwrap();
        assert_eq!(s.clone_history(&src.id, &dst.id).unwrap(), 1);
        let hits = s.search_history(&dst.id, "pineapple", 5, 100).unwrap();
        assert_eq!(hits.len(), 1);
        let src_hits = s.search_history(&src.id, "pineapple", 5, 100).unwrap();
        assert_eq!(src_hits.len(), 1);
    }
}
