use std::path::PathBuf;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::mcp_policy::{Autonomy, Risk, Route};

#[path = "administration.rs"]
pub mod administration;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(
    tag = "operation",
    rename_all = "kebab-case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub enum Operation {
    SavePlaylistPlan {
        draft: Value,
    },
    CommitPlaylistChange {
        draft: Value,
    },
    #[serde(alias = "apply-playlist-plan")]
    ApplyPlan {
        plan_id: String,
    },
    SaveDomainPlan {
        draft: Value,
    },
    CommitDomainChange {
        draft: Value,
    },
    CreateManualWork {
        draft: Value,
    },
    PrepareRevert {
        commit_id: String,
    },
    ExportPlaylist {
        playlist_id: String,
        file: PathBuf,
    },
    ScanRoot {
        root_id: i64,
    },
    ScrapeRoot {
        root_id: i64,
        limit: u32,
    },
    CancelTask {
        job_id: String,
    },
    ResumeTask {
        job_id: String,
    },
    Manage {
        command: administration::Administration,
    },
}

impl Operation {
    pub fn is_task(&self) -> bool {
        matches!(
            self,
            Self::ScanRoot { .. }
                | Self::ScrapeRoot { .. }
                | Self::CancelTask { .. }
                | Self::ResumeTask { .. }
        )
    }

    pub fn job_id<'a>(&'a self, request_id: &'a str) -> &'a str {
        match self {
            Self::CancelTask { job_id } | Self::ResumeTask { job_id } => job_id,
            _ => request_id,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Proposal {
    pub route: Route,
    pub operation: Operation,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Review {
    pub data_dir: String,
    pub root_id: String,
    pub revision: i64,
    pub language: String,
    pub autonomy: Autonomy,
    pub route: Route,
    pub risk: Risk,
    pub kind: String,
    pub impact: Value,
    pub binding: String,
}

impl Review {
    pub fn needs_confirmation(&self) -> bool {
        self.autonomy.requires_confirmation(self.risk, self.route)
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Invocation {
    pub proposal: Proposal,
    pub binding: String,
    pub user_confirmed: bool,
}
