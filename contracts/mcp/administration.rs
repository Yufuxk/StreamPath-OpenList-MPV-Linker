use std::path::PathBuf;

use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DesktopAction {
    Start,
    Stop,
    Restart,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccountField {
    Watched,
    Favorite,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(
    tag = "command",
    rename_all = "kebab-case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub enum Administration {
    Initialize,
    AddSource {
        kind: String,
        name: String,
        path: Option<PathBuf>,
        url: Option<String>,
        username: Option<String>,
    },
    AddRoot {
        source_id: String,
        path: String,
        name: String,
        kind: String,
    },
    SyncSource {
        source_id: String,
    },
    SetAccount {
        source_id: String,
        resource_id: i64,
        field: AccountField,
        value: bool,
    },
    SetCredential {
        scope: String,
    },
    ExportLibrary {
        source_id: Option<String>,
        root_id: Option<i64>,
        file: PathBuf,
    },
    CreateBackup {
        file: PathBuf,
    },
    Checkpoint {
        name: String,
    },
    PrepareRestore {
        file: PathBuf,
    },
    Restore {
        plan_id: String,
    },
    Recover,
    Desktop {
        action: DesktopAction,
        executable: PathBuf,
        pid: Option<u32>,
    },
}
