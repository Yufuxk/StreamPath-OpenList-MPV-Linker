use std::{
    fs,
    time::{Duration, Instant},
};

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{
    catalog::{Page, PageArgs},
    protocol::{Error, Response, Result, request_id},
    store::{Root, create_file, revision},
};

const COLUMNS: &[(&str, &str)] = &[
    ("id", "Job"),
    ("kind", "Kind"),
    ("state", "State"),
    ("rootId", "Root"),
];

#[derive(Clone, Copy, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub enum Work {
    Scan { root: i64 },
    Scrape { root: i64, limit: u32 },
}

impl Work {
    pub fn run(
        self,
        root: &Root,
        timeout: Duration,
        id: &str,
        resume: bool,
        started: impl FnOnce(),
    ) -> Result<Response> {
        match self {
            Self::Scan { root: target } => {
                crate::scan::scan(root, timeout, target, id, resume, started)
            }
            Self::Scrape {
                root: target,
                limit,
            } => crate::tmdb::scrape(root, timeout, target, limit, id, resume, started),
        }
    }
}

pub struct Lease<'a> {
    root: &'a Root,
    id: &'a str,
    _lock: fs::File,
}

pub struct Spec<'a> {
    pub id: &'a str,
    pub kind: &'static str,
    pub catalog_root: i64,
    pub limit: Option<u32>,
    pub resume: bool,
}

impl<'a> Lease<'a> {
    pub fn start(root: &'a Root, db: &Connection, spec: Spec<'a>) -> Result<Self> {
        let dir = root.control().join("jobs");
        fs::create_dir_all(&dir)?;
        let lock = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(dir.join(format!("{}.lock", spec.id)))?;
        lock.try_lock()
            .map_err(|_| Error::busy("The task is already active."))?;
        if let Some(previous) = row(db, spec.id)? {
            if previous["kind"] != spec.kind
                || previous["rootId"] != spec.catalog_root
                || previous["limit"] != json!(spec.limit)
            {
                return Err(Error::new(
                    "IDEMPOTENCY_CONFLICT",
                    4,
                    "This request ID belongs to a different task.",
                ));
            }
            if !spec.resume {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The task already exists. Inspect or resume the existing task.",
                ));
            }
        }
        let marker = dir.join(format!("{}.cancel", spec.id));
        if spec.resume && marker.exists() {
            fs::remove_file(&marker)?;
        }
        db.execute(
            "INSERT INTO cli_jobs (id,kind,root_id,limit_count,state)
             VALUES (?,?,?,?,'running') ON CONFLICT(id) DO UPDATE SET state='running',
             directories=0,files=0,result_json=NULL,error_json=NULL,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now')",
            params![spec.id,spec.kind,spec.catalog_root,spec.limit],
        )?;
        Ok(Self {
            root,
            id: spec.id,
            _lock: lock,
        })
    }

    pub fn check(&self) -> Result<()> {
        if self
            .root
            .control()
            .join("jobs")
            .join(format!("{}.cancel", self.id))
            .exists()
        {
            return Err(Error::new(
                "TASK_CANCELLED",
                10,
                "The task was cancelled before publishing this batch.",
            )
            .with_details(json!({"jobId":self.id})));
        }
        Ok(())
    }

    pub fn progress(&self, db: &Connection, directories: usize, files: usize) -> Result<()> {
        db.execute("UPDATE cli_jobs SET directories=?,files=?,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=?",
            params![directories as i64,files as i64,self.id])?;
        Ok(())
    }

    pub fn finish(&self, db: &Connection, result: Result<Response>) -> Result<Response> {
        match result {
            Ok(mut result) => {
                result.data["jobId"] = json!(self.id);
                db.execute(
                    "UPDATE cli_jobs SET state='completed',result_json=?,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=?",
                    params![result.data.to_string(),self.id],
                )?;
                Ok(result)
            }
            Err(error) => {
                let state = if error.code == "TASK_CANCELLED" {
                    "cancelled"
                } else {
                    "failed"
                };
                db.execute(
                    "UPDATE cli_jobs SET state=?,error_json=?,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=?",
                    params![state,error.data().to_string(),self.id],
                )?;
                Err(error)
            }
        }
    }
}

pub fn get(root: &Root, timeout: Duration, id: &str) -> Result<Response> {
    let id = request_id(Some(id))?;
    let db = root.catalog(timeout)?;
    let task = status(root, &db, &id)?;
    Ok(Response::item(task))
}

pub fn list(root: &Root, timeout: Duration, args: &PageArgs) -> Result<Response> {
    let mut db = root.catalog(timeout)?;
    let db = db.transaction()?;
    if revision(&db)?.is_none() {
        return Err(Error::new(
            "ADOPTION_REQUIRED",
            8,
            "This catalog has no CLI task records.",
        ));
    }
    let page = Page::start(root, &db, "task list", Value::Null, args)?;
    let mut query = db.prepare("SELECT id FROM cli_jobs WHERE id>? ORDER BY id LIMIT ?")?;
    let rows = query
        .query_map(params![page.after_text()?, page.limit()], |row| {
            row.get::<_, String>(0)
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let tasks = rows
        .into_iter()
        .map(|id| status(root, &db, &id))
        .collect::<Result<_>>()?;
    page.finish(tasks, "id", COLUMNS)
}

pub fn cancel(root: &Root, timeout: Duration, id: &str) -> Result<Response> {
    let id = request_id(Some(id))?;
    let job = get(root, timeout, &id)?;
    if job.data["state"] != "running" {
        return Err(Error::new(
            "CONFLICT",
            4,
            "Only an actively running task can be cancelled.",
        ));
    }
    let marker = root.control().join("jobs").join(format!("{id}.cancel"));
    if let Err(error) = create_file(&marker, b"cancel\n")
        && !marker.exists()
    {
        return Err(error);
    }
    Ok(Response {
        status: "accepted",
        ..Response::item(json!({"jobId":id,"state":"cancellation_requested"}))
    })
}

pub fn wait(root: &Root, timeout: Duration, id: &str) -> Result<Response> {
    let start = Instant::now();
    loop {
        let task = get(root, timeout, id)?;
        let state = task.data["state"].as_str().unwrap_or_default();
        match state {
            "completed" => return Ok(task),
            "cancelled" => {
                return Err(Error::new("TASK_CANCELLED", 10, "The task was cancelled.")
                    .with_details(task.data));
            }
            "failed" | "interrupted" => {
                return Err(
                    Error::new("PARTIAL_FAILURE", 10, "The task ended before completion.")
                        .with_details(task.data),
                );
            }
            _ => {}
        }
        if start.elapsed() >= timeout {
            return Err(Error::new("TIMEOUT", 5, "The task is still running.")
                .with_details(json!({"jobId":id})));
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn status(root: &Root, db: &Connection, id: &str) -> Result<Value> {
    if revision(db)?.is_none() {
        return Err(Error::new(
            "ADOPTION_REQUIRED",
            8,
            "This catalog has no CLI task records.",
        ));
    }
    let mut task = row(db, id)?.ok_or_else(|| Error::not_found("The task does not exist."))?;
    if task["state"] == "running" {
        let receipt: Option<String> = db
            .query_row(
                "SELECT result_json FROM cli_commits WHERE request_id=? AND kind=?",
                params![id, task["kind"].as_str()],
                |row| row.get(0),
            )
            .optional()?;
        if let Some(receipt) = receipt {
            task["state"] = json!("completed");
            task["result"] = serde_json::from_str(&receipt)
                .map_err(|_| Error::integrity("The task receipt is invalid."))?;
        } else {
            let path = root.control().join("jobs").join(format!("{id}.lock"));
            match fs::OpenOptions::new().read(true).write(true).open(path) {
                Ok(lock) => match lock.try_lock() {
                    Ok(()) => task["state"] = json!("interrupted"),
                    Err(fs::TryLockError::WouldBlock) => {}
                    Err(fs::TryLockError::Error(error)) => return Err(error.into()),
                },
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                    task["state"] = json!("interrupted")
                }
                Err(error) => return Err(error.into()),
            }
        }
    }
    Ok(task)
}

fn row(db: &Connection, id: &str) -> Result<Option<Value>> {
    let values=db.query_row(
        "SELECT kind,root_id,limit_count,state,directories,files,created_at,updated_at,result_json,error_json FROM cli_jobs WHERE id=?",
        [id],|row|{
            let data=json!({"id":id,"kind":row.get::<_,String>(0)?,"rootId":row.get::<_,i64>(1)?,
            "limit":row.get::<_,Option<u32>>(2)?,"state":row.get::<_,String>(3)?,"directories":row.get::<_,i64>(4)?,
            "files":row.get::<_,i64>(5)?,"createdAt":row.get::<_,String>(6)?,"updatedAt":row.get::<_,String>(7)?});
            Ok((data,row.get::<_,Option<String>>(8)?,row.get::<_,Option<String>>(9)?))
        }
    ).optional()?;
    values
        .map(|(mut data, result, error)| {
            let decode = |value: Option<String>| {
                value
                    .map(|value| serde_json::from_str::<Value>(&value))
                    .transpose()
                    .map(|value| value.unwrap_or_default())
                    .map_err(|_| Error::integrity("The task contains invalid structured data."))
            };
            data["result"] = decode(result)?;
            data["error"] = decode(error)?;
            Ok(data)
        })
        .transpose()
}
