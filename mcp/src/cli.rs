use std::{io, path::Path, process::Stdio, time::Duration};

use rmcp::model::CallToolResult;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    process::Command,
    time::timeout,
};

pub const API_VERSION: &str = "1";
const EXPECTED_VERSION: &str = match option_env!("STREAMPATH_CLI_VERSION") {
    Some(version) => version,
    None => "1.2.0",
};
const MAX_OUTPUT: u64 = 1024 * 1024;
const TIMEOUT: Duration = Duration::from_secs(10);

pub type Result<T> = std::result::Result<T, Failure>;

pub struct Failure {
    code: String,
    message: String,
    details: Option<Value>,
}

impl Failure {
    pub fn new(code: &str, message: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
            details: None,
        }
    }

    pub fn invalid(message: &str) -> Self {
        Self::new("INVALID_ARGUMENT", message)
    }

    pub fn response() -> Self {
        Self::new(
            "CLI_INVALID_RESPONSE",
            "The bundled CLI returned an invalid response.",
        )
    }

    pub fn incompatible() -> Self {
        Self::new(
            "CLI_VERSION_MISMATCH",
            format!("Use the bundled StreamPath CLI {EXPECTED_VERSION} with API {API_VERSION}."),
        )
    }

    pub fn rejected(code: &str) -> Self {
        let message = match code {
            "STALE_CURSOR" => {
                "Restart this query without a cursor using the intended data directory and filters."
            }
            "DATA_ROOT_NOT_FOUND" => {
                "Use get_context to locate an existing data directory and confirm it with the user."
            }
            "RECOVERY_REQUIRED" => {
                "The selected data directory requires recovery. Inspect it with get_context."
            }
            "NOT_FOUND" => {
                "The requested item or required file was not found. Check the data directory and stable ID."
            }
            "NETWORK_ERROR" | "AUTH_REQUIRED" | "AUTH_FAILED" | "SOURCE_DISABLED" => {
                "The source could not be checked. Verify its connection, enabled state and account in StreamPath."
            }
            _ => {
                "The bundled CLI rejected the request. Check the selected data directory and tool arguments."
            }
        };
        Self::new(code, message)
    }

    pub fn tool_result(self) -> CallToolResult {
        CallToolResult::structured_error(
            json!({"error":{"code":self.code,"message":self.message,"details":self.details}}),
        )
    }

    pub fn code(&self) -> &str {
        &self.code
    }

    pub(crate) fn with_details(mut self, details: Value) -> Self {
        self.details = Some(details);
        self
    }
}

#[derive(Deserialize)]
pub struct Diagnostic {
    pub code: String,
    pub details: Option<Value>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Reply {
    api_version: String,
    ok: bool,
    pub status: String,
    error: Option<Diagnostic>,
    pub data: Value,
    pub revision: Option<i64>,
    pub request_id: Option<String>,
    pub commit_id: Option<String>,
    pub gui_sync: Option<Value>,
    pub warnings: Vec<String>,
}

pub async fn version(exe: &Path) -> Result<Reply> {
    let reply = query(exe, &["app", "version"], None).await?;
    if reply.data["apiVersion"] != API_VERSION || reply.data["version"] != EXPECTED_VERSION {
        return Err(Failure::incompatible());
    }
    Ok(reply)
}

pub async fn query(exe: &Path, args: &[&str], root: Option<&Path>) -> Result<Reply> {
    request(exe, args, root, None, &["ok"], TIMEOUT).await
}

pub async fn change_read(exe: &Path, args: &[&str], root: &Path) -> Result<Reply> {
    request(exe, args, Some(root), None, &["ok", "planned"], TIMEOUT).await
}

pub async fn archive_check(exe: &Path, file: &str) -> Result<Reply> {
    request(
        exe,
        &["backup", "verify", file],
        None,
        None,
        &["ok"],
        Duration::from_secs(120),
    )
    .await
}

pub async fn guarded(
    exe: &Path,
    root: &Path,
    mode: &str,
    payload: &impl serde::Serialize,
    request_id: Option<&str>,
) -> Result<Reply> {
    let bytes = serde_json::to_vec(payload)
        .map_err(|_| Failure::invalid("The guarded request cannot be serialized."))?;
    let mut args = vec!["mcp", mode];
    if let Some(id) = request_id {
        args.extend(["--request-id", id]);
    }
    request(
        exe,
        &args,
        Some(root),
        Some(&bytes),
        &["ok", "validated", "planned", "committed", "accepted"],
        if mode == "execute" {
            TIMEOUT
        } else {
            Duration::from_secs(120)
        },
    )
    .await
}

pub(crate) async fn guarded_execution(
    exe: &Path,
    root: &Path,
    invocation: &crate::mcp_contract::Invocation,
    request_id: &str,
) -> Result<Reply> {
    let managed_offline_task = invocation.proposal.route
        == crate::mcp_policy::Route::OfflineExclusive
        && invocation.proposal.operation.is_task();
    let admin = matches!(
        invocation.proposal.operation,
        crate::mcp_contract::Operation::Manage { .. }
    );
    if !managed_offline_task && !admin {
        return guarded(exe, root, "execute", invocation, Some(request_id)).await;
    }
    let bytes = serde_json::to_vec(invocation)
        .map_err(|_| Failure::invalid("The guarded request cannot be serialized."))?;
    request(
        exe,
        &["mcp", "execute", "--request-id", request_id],
        Some(root),
        Some(&bytes),
        &["ok", "planned", "committed", "accepted"],
        if managed_offline_task {
            Duration::from_secs(3600)
        } else {
            Duration::from_secs(180)
        },
    )
    .await
}

async fn request(
    exe: &Path,
    args: &[&str],
    root: Option<&Path>,
    input: Option<&[u8]>,
    statuses: &[&str],
    deadline: Duration,
) -> Result<Reply> {
    let cli_timeout = if deadline.as_secs() >= 180 && args.starts_with(&["mcp", "execute"]) {
        "30"
    } else {
        "5"
    };
    let (status, bytes) = timeout(deadline, run(exe, args, root, input, cli_timeout))
        .await
        .map_err(|_| {
            Failure::new(
                "CLI_TIMEOUT",
                format!(
                    "The bundled CLI did not respond within {} seconds.",
                    deadline.as_secs()
                ),
            )
        })??;
    let reply: Reply = serde_json::from_slice(&bytes).map_err(|_| Failure::response())?;
    if reply.api_version != API_VERSION {
        return Err(Failure::incompatible());
    }
    if status == Some(0)
        && reply.ok
        && statuses.contains(&reply.status.as_str())
        && reply.error.is_none()
        && reply.data.is_object()
    {
        return Ok(reply);
    }
    if status.is_some_and(|code| code != 0)
        && !reply.ok
        && reply.status == "rejected"
        && let Some(error) = reply.error
    {
        let failure = Failure::rejected(&error.code);
        // 只转发恢复本次操作所需的保存计划标识。
        return Err(
            match error
                .details
                .as_ref()
                .and_then(|details| details["savedPlanId"].as_str())
                .filter(|id| uuid::Uuid::parse_str(id).is_ok())
            {
                Some(id) => {
                    failure.with_details(json!({"savedPlanId":id,"requestId":reply.request_id}))
                }
                None => failure,
            },
        );
    }
    Err(Failure::response())
}

async fn run(
    exe: &Path,
    args: &[&str],
    root: Option<&Path>,
    input: Option<&[u8]>,
    cli_timeout: &str,
) -> Result<(Option<i32>, Vec<u8>)> {
    let mut command = Command::new(exe);
    command
        .args([
            "--json",
            "--non-interactive",
            "--no-color",
            "--timeout",
            cli_timeout,
        ])
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    if let Some(root) = root {
        command.arg("--data-dir").arg(root);
    }
    #[cfg(windows)]
    command.creation_flags(0x08000000); // CREATE_NO_WINDOW

    let mut child = command.args(args).spawn().map_err(|error| {
        if error.kind() == io::ErrorKind::NotFound {
            return Failure::new(
                "CLI_NOT_FOUND",
                "Place the bundled spc.exe beside streampath-mcp.exe.",
            );
        }
        Failure::new("CLI_START_FAILED", "Could not start the bundled spc.exe.")
    })?;
    if let Some(input) = input {
        let mut stdin = child.stdin.take().expect("piped stdin");
        stdin
            .write_all(input)
            .await
            .map_err(|_| Failure::response())?;
    }
    let mut bytes = Vec::new();
    child
        .stdout
        .take()
        .expect("piped stdout")
        .take(MAX_OUTPUT + 1)
        .read_to_end(&mut bytes)
        .await
        .map_err(|_| Failure::response())?;
    if bytes.len() as u64 > MAX_OUTPUT {
        return Err(Failure::response());
    }
    let status = child.wait().await.map_err(|_| Failure::response())?;
    if bytes.is_empty() && status.code() == Some(8) {
        return Err(Failure::new(
            "CLI_PAYLOAD_UNAVAILABLE",
            "The bundled CLI loader reported a missing or incompatible DLL. Check the package contents.",
        ));
    }
    Ok((status.code(), bytes))
}
