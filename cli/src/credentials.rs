use serde_json::Value;

use crate::protocol::{Error, Result};

pub fn webdav_password(profile: &str) -> Result<Option<String>> {
    credential(&format!("StreamPath/server-profile/{profile}"))?
        .map(|bytes| {
            let value: Value = serde_json::from_slice(&bytes)
                .map_err(|_| Error::integrity("The saved WebDAV credential is invalid."))?;
            value
                .get("webDavPassword")
                .and_then(Value::as_str)
                .map(str::to_owned)
                .ok_or_else(|| {
                    Error::integrity("The saved WebDAV credential has no password field.")
                })
        })
        .transpose()
}

#[cfg(windows)]
pub fn credential(target: &str) -> Result<Option<Vec<u8>>> {
    use std::{ffi::OsStr, os::windows::ffi::OsStrExt, ptr};
    use windows_sys::Win32::{
        Foundation::{ERROR_NOT_FOUND, GetLastError},
        Security::Credentials::{CRED_TYPE_GENERIC, CredFree, CredReadW},
    };
    let target: Vec<u16> = OsStr::new(target)
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    let mut value = ptr::null_mut();
    // CredReadW 返回的缓冲区由 CredFree 释放。
    if unsafe { CredReadW(target.as_ptr(), CRED_TYPE_GENERIC, 0, &mut value) } == 0 {
        return match unsafe { GetLastError() } {
            ERROR_NOT_FOUND => Ok(None),
            _ => Err(Error::new(
                "PERMISSION_DENIED",
                7,
                "Windows Credential Manager could not read this credential.",
            )),
        };
    }
    let bytes = unsafe {
        let credential = &*value;
        let bytes = if credential.CredentialBlobSize == 0 {
            Vec::new()
        } else {
            std::slice::from_raw_parts(
                credential.CredentialBlob,
                credential.CredentialBlobSize as usize,
            )
            .to_vec()
        };
        CredFree(value.cast());
        bytes
    };
    Ok(Some(bytes))
}

#[cfg(not(windows))]
pub fn credential(_: &str) -> Result<Option<Vec<u8>>> {
    Err(Error::new(
        "UNSUPPORTED",
        2,
        "Windows Credential Manager is required for WebDAV credentials.",
    ))
}
