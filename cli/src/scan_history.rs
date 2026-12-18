use std::collections::BTreeSet;

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{
    protocol::{Error, Result},
    store::{ROOT_ENABLED, Root},
    task,
};

pub const BATCH: usize = 256;
pub const KIND: &str = "library.scan";
pub const BATCH_KIND: &str = "library.scan.batch";
pub const REVERT_KIND: &str = "library.scan.revert";

#[derive(Clone, PartialEq, Serialize, Deserialize)]
pub struct RootState {
    pub source: String,
    pub kind: String,
    pub path: String,
    pub mode: String,
    pub name: String,
    pub generation: i64,
    pub status: String,
    pub enabled: bool,
    pub last_success: Option<i64>,
    pub last_error: Option<String>,
}

impl RootState {
    pub fn read(db: &Connection, id: i64) -> Result<Self> {
        db.query_row(
            &format!(
                "SELECT c.source_id,c.source_kind,c.root_path,c.media_type,c.display_name,
                c.scan_generation,c.scan_status,({ROOT_ENABLED}),c.last_success_at,c.last_error
                FROM catalog_roots c WHERE c.id=?"
            ),
            [id],
            |row| {
                Ok(Self {
                    source: row.get(0)?,
                    kind: row.get(1)?,
                    path: row.get(2)?,
                    mode: row.get(3)?,
                    name: row.get(4)?,
                    generation: row.get(5)?,
                    status: row.get(6)?,
                    enabled: row.get(7)?,
                    last_success: row.get(8)?,
                    last_error: row.get(9)?,
                })
            },
        )
        .optional()?
        .ok_or_else(|| Error::not_found("The catalog root does not exist."))
    }

    pub fn next_generation(&self) -> Result<i64> {
        self.generation
            .checked_add(1)
            .ok_or_else(|| Error::integrity("The scan generation is exhausted."))
    }

    pub fn write_scan_state(&self, db: &Connection, id: i64) -> Result<()> {
        db.execute(
            "UPDATE catalog_roots SET scan_generation=?,scan_status=?,last_success_at=?,last_error=? WHERE id=?",
            params![self.generation,self.status,self.last_success,self.last_error,id],
        )?;
        Ok(())
    }

    fn same_scan_state(&self, other: &Self) -> bool {
        self.source == other.source
            && self.kind == other.kind
            && self.path == other.path
            && self.mode == other.mode
            && self.generation == other.generation
            && self.status == other.status
            && self.last_success == other.last_success
            && self.last_error == other.last_error
    }
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
pub struct FileState {
    pub id: i64,
    pub path: String,
    pub key: String,
    pub parent: String,
    pub name: String,
    pub kind: String,
    pub generation: i64,
    pub availability: String,
}

impl FileState {
    fn from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            id: row.get(0)?,
            path: row.get(1)?,
            key: row.get(2)?,
            parent: row.get(3)?,
            name: row.get(4)?,
            kind: row.get(5)?,
            generation: row.get(6)?,
            availability: row.get(7)?,
        })
    }

    pub fn at_key(db: &Connection, root_id: i64, key: &str) -> Result<Option<Self>> {
        Ok(db.prepare_cached(
            "SELECT id,relative_path,path_key,parent_path,name,media_kind,last_seen_generation,availability
             FROM resources WHERE root_id=? AND path_key=?",
        )?.query_row(params![root_id,key], Self::from_row).optional()?)
    }

    pub fn unseen(
        db: &Connection,
        root_id: i64,
        generation: i64,
        limit: usize,
    ) -> Result<Vec<Self>> {
        let mut query = db.prepare(
            "SELECT id,relative_path,path_key,parent_path,name,media_kind,last_seen_generation,availability
             FROM resources WHERE root_id=? AND availability='present' AND last_seen_generation<>?
             ORDER BY id LIMIT ?",
        )?;
        Ok(query
            .query_map(params![root_id, generation, limit as i64], Self::from_row)?
            .collect::<rusqlite::Result<_>>()?)
    }

    fn restore(&self, db: &Connection, root_id: i64) -> Result<()> {
        db.prepare_cached(
            "UPDATE resources SET relative_path=?,parent_path=?,name=?,media_kind=?,last_seen_generation=?,availability=?
             WHERE root_id=? AND id=? AND path_key=?",
        )?.execute(params![self.path,self.parent,self.name,self.kind,self.generation,self.availability,root_id,self.id,self.key])?;
        Ok(())
    }
}

#[derive(Serialize, Deserialize)]
pub struct Delta {
    pub before: Option<FileState>,
    pub after: FileState,
}

#[derive(Serialize, Deserialize)]
pub struct Batch {
    pub prior_root: RootState,
    pub root: RootState,
    pub files: Vec<Delta>,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Progress {
    pub job_id: String,
    pub root_id: i64,
    pub generation: i64,
    pub directories: usize,
    pub files: usize,
    pub published_files: usize,
    pub newly_missing: usize,
    pub batches: usize,
    pub inventory: String,
    pub state: String,
}

pub fn latest(db: &Connection, job: &str) -> Result<Option<(Progress, Batch)>> {
    let row: Option<(String,String)> = db.query_row(
        "SELECT result_json,before_json FROM cli_commits
         WHERE kind IN ('library.scan.batch','library.scan')
           AND json_extract(result_json,'$.jobId')=? AND json_extract(result_json,'$.inventory') IS NOT NULL
         ORDER BY revision DESC LIMIT 1",
        [job], |row| Ok((row.get(0)?,row.get(1)?)),
    ).optional()?;
    row.map(|(progress, batch)| Ok((decode(&progress)?, decode(&batch)?)))
        .transpose()
}

pub fn is_reverted(db: &Connection, job: &str) -> Result<bool> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM cli_commits WHERE kind=? AND json_extract(result_json,'$.jobId')=?)",
        params![REVERT_KIND,job], |row| row.get(0),
    )?)
}

#[derive(Serialize, Deserialize)]
pub struct Revert {
    pub job_id: String,
    pub root_id: i64,
    pub batches: usize,
    pub changed: usize,
    pub retained: usize,
}

impl Revert {
    pub fn prepare(root: &Root, db: &Connection, job: &str) -> Result<Self> {
        let status = task::status(root, db, job)?;
        if status["state"] == "running" {
            return Err(Error::busy(
                "Cancel or wait for the scan before reverting its published batches.",
            ));
        }
        let (progress, batch) = latest(db, job)?.ok_or_else(|| {
            Error::new(
                "UNSUPPORTED",
                2,
                "This task has no published scan batches that can be reverted.",
            )
        })?;
        let mut plan = Self {
            job_id: job.to_owned(),
            root_id: progress.root_id,
            batches: progress.batches,
            changed: 0,
            retained: 0,
        };
        plan.check_root(db, &batch.root)?;
        let (changed, retained) = plan.changes(db, false, &batch.root.source)?;
        plan.changed = changed;
        plan.retained = retained;
        Ok(plan)
    }

    fn check_root(&self, db: &Connection, expected: &RootState) -> Result<RootState> {
        let live = RootState::read(db, self.root_id)?;
        if is_reverted(db, &self.job_id)? || !live.same_scan_state(expected) {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The scan has been reverted or superseded by another scan or root edit.",
            ));
        }
        Ok(live)
    }

    pub fn apply(&self, root: &Root, db: &Connection) -> Result<(Value, Value, Value)> {
        if task::status(root, db, &self.job_id)?["state"] == "running" {
            return Err(Error::busy(
                "The scan resumed after its revert plan was prepared.",
            ));
        }
        let (progress, batch) = latest(db, &self.job_id)?
            .ok_or_else(|| Error::integrity("The scan journal is missing."))?;
        let live = self.check_root(db, &batch.root)?;
        if self.batches != progress.batches {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The number of published batches changed.",
            ));
        }
        let (changed, retained) = self.changes(db, true, &live.source)?;
        if (changed, retained) != (self.changed, self.retained) {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The resource dependencies changed. Review a new revert plan.",
            ));
        }
        let mut restored = batch.prior_root;
        restored.generation = live.next_generation()?;
        restored.write_scan_state(db, self.root_id)?;
        db.execute(
            "UPDATE cli_jobs SET state=CASE WHEN state='running' THEN 'cancelled' ELSE state END,
             result_json=json_set(coalesce(result_json,'{}'),'$.reverted',json('true')),
             updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=?",
            [&self.job_id],
        )?;
        let result = json!({"jobId":self.job_id,"rootId":self.root_id,"batches":self.batches,
            "resourcesRestored":changed,"resourcesRetained":retained,"generation":restored.generation});
        Ok((json!(live), json!(restored), result))
    }

    fn changes(&self, db: &Connection, write: bool, source: &str) -> Result<(usize, usize)> {
        let mut pins = db.prepare(
            "SELECT DISTINCT i.pinned_path FROM film_playlist_items i JOIN film_playlists p ON p.id=i.playlist_id
              WHERE p.source_id=? AND i.pinned_path IS NOT NULL AND i.excluded=0",
        )?;
        let pinned = pins
            .query_map([source], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<BTreeSet<_>>>()?;
        let mut query = db.prepare(
            "SELECT before_json FROM cli_commits WHERE kind IN ('library.scan.batch','library.scan')
             AND json_extract(result_json,'$.jobId')=? AND json_extract(result_json,'$.inventory') IS NOT NULL
             ORDER BY revision DESC",
        )?;
        let mut rows = query.query([&self.job_id])?;
        let mut changed = 0;
        let mut retained = 0;
        while let Some(row) = rows.next()? {
            let raw: String = row.get(0)?;
            for delta in decode::<Batch>(&raw)?.files {
                let after = delta.after;
                if FileState::at_key(db, self.root_id, &after.key)?.as_ref() != Some(&after) {
                    return Err(Error::new(
                        "CONFLICT",
                        4,
                        "A scanned file changed after publication.",
                    )
                    .with_details(json!({"resourceId":after.id})));
                }
                let before = match delta.before {
                    Some(before) => before,
                    None if pinned.contains(&after.path) || has_edited_binding(db, after.id)? => {
                        retained += 1;
                        continue;
                    }
                    None => FileState {
                        availability: "missing".to_owned(),
                        ..after
                    },
                };
                if write {
                    before.restore(db, self.root_id)?;
                }
                changed += 1;
            }
        }
        Ok((changed, retained))
    }
}

fn has_edited_binding(db: &Connection, id: i64) -> Result<bool> {
    Ok(db
        .prepare_cached(
            "SELECT binding_version<>0 OR work_id IS NOT NULL OR extra_origin='manual'
          OR metadata_override_json<>'{}' FROM resources WHERE id=?",
        )?
        .query_row([id], |row| row.get(0))?)
}

fn decode<T: serde::de::DeserializeOwned>(data: &str) -> Result<T> {
    serde_json::from_str(data).map_err(|_| Error::integrity("The scan batch journal is invalid."))
}
