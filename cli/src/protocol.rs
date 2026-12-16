use std::{borrow::Cow, fmt, io};

use clap::ValueEnum;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

pub type Result<T> = std::result::Result<T, Error>;

#[derive(Clone, Copy, PartialEq, ValueEnum)]
pub enum Output {
    Text,
    Table,
    Json,
}

#[derive(Debug, Deserialize, Serialize)]
pub struct Error {
    pub code: Cow<'static, str>,
    pub message: String,
    pub field: Option<Cow<'static, str>>,
    pub details: Option<Box<Value>>,
    pub hint: Option<Cow<'static, str>>,
    pub exit: u8,
}

impl Error {
    pub fn new(code: &'static str, exit: u8, message: impl Into<String>) -> Self {
        Self {
            code: Cow::Borrowed(code),
            message: message.into(),
            field: None,
            details: None,
            hint: None,
            exit,
        }
    }

    pub fn invalid(field: &'static str, message: impl Into<String>) -> Self {
        Self::new("INVALID_ARGUMENT", 2, message).with_field(field)
    }

    pub fn not_found(message: &'static str) -> Self {
        Self::new("NOT_FOUND", 3, message)
    }

    pub fn busy(message: &'static str) -> Self {
        Self::new("DATA_BUSY", 5, message)
    }

    pub fn integrity(message: &'static str) -> Self {
        Self::new("INTEGRITY_ERROR", 9, message)
    }

    pub fn with_field(mut self, field: &'static str) -> Self {
        self.field = Some(Cow::Borrowed(field));
        self
    }

    pub fn with_details(mut self, details: Value) -> Self {
        self.details = Some(Box::new(details));
        self
    }

    pub fn with_hint(mut self, hint: &'static str) -> Self {
        self.hint = Some(Cow::Borrowed(hint));
        self
    }

    pub fn data(&self) -> Value {
        json!({
            "code": self.code, "message": self.message, "field": self.field,
            "details": self.details, "retryable": matches!(self.exit, 5 | 6), "hint": self.hint,
        })
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for Error {}

impl From<io::Error> for Error {
    fn from(error: io::Error) -> Self {
        match error.kind() {
            io::ErrorKind::PermissionDenied => Self::new(
                "PERMISSION_DENIED",
                7,
                "Access to the selected file was denied.",
            ),
            io::ErrorKind::NotFound => Self::not_found("The selected file does not exist."),
            io::ErrorKind::AlreadyExists => {
                Self::new("CONFLICT", 4, "The selected file already exists.")
            }
            _ => Self::new(
                "INTERNAL_ERROR",
                1,
                format!(
                    "A filesystem operation failed (OS error {}).",
                    error.raw_os_error().unwrap_or(0)
                ),
            ),
        }
    }
}

impl From<rusqlite::Error> for Error {
    fn from(error: rusqlite::Error) -> Self {
        use rusqlite::ErrorCode::*;
        match error.sqlite_error_code() {
            Some(DatabaseBusy | DatabaseLocked) => Self::busy("The catalog is busy."),
            Some(ReadOnly | PermissionDenied | AuthorizationForStatementDenied) => {
                Self::new("READ_ONLY", 7, "The operation is read-only.")
            }
            Some(DatabaseCorrupt | NotADatabase | ConstraintViolation) => {
                Self::integrity("The catalog failed an integrity check.")
            }
            _ => Self::new(
                "INTERNAL_ERROR",
                1,
                format!(
                    "The catalog operation failed (SQLite error {}).",
                    error
                        .sqlite_error()
                        .map_or(0, |detail| detail.extended_code.get())
                ),
            ),
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Envelope {
    api_version: &'static str,
    request_id: String,
    ok: bool,
    status: &'static str,
    pub data: Value,
    revision: Option<i64>,
    commit_id: Option<String>,
    warnings: Vec<&'static str>,
    gui_sync: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<Value>,
}

pub struct Response {
    pub data: Value,
    pub revision: Option<i64>,
    pub commit_id: Option<String>,
    pub status: &'static str,
    pub warnings: Vec<&'static str>,
    pub gui_sync: &'static str,
    pub columns: &'static [(&'static str, &'static str)],
}

impl Response {
    pub fn item(data: Value) -> Self {
        Self {
            data,
            revision: None,
            commit_id: None,
            status: "ok",
            warnings: Vec::new(),
            gui_sync: "not_applicable",
            columns: &[],
        }
    }

    pub fn rows(data: Value, columns: &'static [(&'static str, &'static str)]) -> Self {
        Self {
            columns,
            ..Self::item(data)
        }
    }
}

impl Envelope {
    pub fn success(request_id: String, response: Response) -> Self {
        Self {
            api_version: "1",
            request_id,
            ok: true,
            status: response.status,
            data: response.data,
            revision: response.revision,
            commit_id: response.commit_id,
            warnings: response.warnings,
            gui_sync: json!({"state": response.gui_sync}),
            error: None,
        }
    }

    pub fn failure(request_id: String, error: &Error) -> Self {
        Self {
            api_version: "1",
            request_id,
            ok: false,
            status: if error.code == "COMMIT_UNKNOWN" {
                "unknown"
            } else {
                "rejected"
            },
            data: Value::Null,
            revision: None,
            commit_id: None,
            warnings: Vec::new(),
            gui_sync: json!({"state": "not_applicable"}),
            error: Some(error.data()),
        }
    }
}

pub fn request_id(value: Option<&str>) -> Result<String> {
    if let Some(value) = value {
        let is_uuid = value.len() == 36
            && value.bytes().enumerate().all(|(index, byte)| {
                if matches!(index, 8 | 13 | 18 | 23) {
                    byte == b'-'
                } else {
                    byte.is_ascii_hexdigit()
                }
            });
        return if is_uuid {
            Ok(value.to_ascii_lowercase())
        } else {
            Err(Error::invalid(
                "requestId",
                "The request ID must be a UUID.",
            ))
        };
    }
    let mut random = [0u8; 16];
    getrandom::getrandom(&mut random)
        .map_err(|_| Error::new("INTERNAL_ERROR", 1, "Could not allocate a request ID."))?;
    random[6] = (random[6] & 0x0f) | 0x40;
    random[8] = (random[8] & 0x3f) | 0x80;
    Ok(format!(
        "{:08x}-{:04x}-{:04x}-{:04x}-{:012x}",
        u32::from_be_bytes(random[0..4].try_into().unwrap()),
        u16::from_be_bytes(random[4..6].try_into().unwrap()),
        u16::from_be_bytes(random[6..8].try_into().unwrap()),
        u16::from_be_bytes(random[8..10].try_into().unwrap()),
        u64::from_be_bytes(random[8..16].try_into().unwrap()) & 0x0000_ffff_ffff_ffff,
    ))
}
