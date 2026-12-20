use std::{
    ffi::{CStr, CString, c_char, c_void},
    os::windows::ffi::OsStrExt,
    ptr::null_mut,
};

use serde::Deserialize;
use serde_json::Value;
use windows_sys::Win32::{
    Foundation::{FreeLibrary, HMODULE},
    System::LibraryLoader::{
        GetProcAddress, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR, LOAD_LIBRARY_SEARCH_SYSTEM32,
        LoadLibraryExW,
    },
};

use crate::{
    media_sources,
    protocol::{Error, Result},
    webdav::Entry,
};

type Connect = unsafe extern "C" fn(
    i32,
    *const c_char,
    *const c_char,
    *const c_char,
    *const c_char,
    i32,
    i32,
    i32,
    i32,
) -> *mut c_void;
type List = unsafe extern "C" fn(*mut c_void, *const c_char) -> *mut c_char;
type Free = unsafe extern "C" fn(*mut c_char);
type Close = unsafe extern "C" fn(*mut c_void);

struct Library(HMODULE);

impl Drop for Library {
    fn drop(&mut self) {
        unsafe { FreeLibrary(self.0) };
    }
}

pub struct Storage {
    _library: Library,
    context: *mut c_void,
    list: List,
    free: Free,
    close: Close,
}

impl Drop for Storage {
    fn drop(&mut self) {
        unsafe { (self.close)(self.context) };
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Directory {
    Entries(Vec<StorageEntry>),
    Failed { error: i32 },
}

#[derive(Deserialize)]
struct StorageEntry {
    name: String,
    directory: bool,
}

impl Storage {
    pub fn open(connection: &Value) -> Result<Self> {
        let kind = match connection["kind"].as_str() {
            Some("smb") => 0,
            Some("ftp") => 1,
            Some("nfs") => 2,
            _ => {
                return Err(Error::invalid(
                    "kind",
                    "The source is not native file storage.",
                ));
            }
        };
        let id = connection["id"]
            .as_str()
            .ok_or_else(|| Error::integrity("Missing media source ID."))?;
        let secrets = media_sources::secret(id)?;
        let url = text(&connection["url"])?;
        let username = text(&connection["username"])?;
        let password = text(&secrets["password"])?;
        let domain = text(&connection["domain"])?;
        let number = |key: &str| {
            connection[key]
                .as_i64()
                .and_then(|value| i32::try_from(value).ok())
                .filter(|value| *value >= 0)
                .ok_or_else(|| Error::integrity("Invalid numeric storage setting."))
        };
        let (version, uid, gid) = (number("nfsVersion")?, number("uid")?, number("gid")?);
        if !matches!(version, 3 | 4) {
            return Err(Error::integrity("The NFS version must be 3 or 4."));
        }
        let path = std::env::current_exe()?.with_file_name("streampath_storage.dll");
        let path: Vec<_> = path.as_os_str().encode_wide().chain([0]).collect();
        let module = unsafe {
            LoadLibraryExW(
                path.as_ptr(),
                null_mut(),
                LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32,
            )
        };
        if module.is_null() {
            return Err(Error::new(
                "UNSUPPORTED",
                2,
                "The StreamPath native storage library or a dependency is missing.",
            ));
        }
        let library = Library(module);
        let function = |name: &CStr| {
            unsafe { GetProcAddress(module, name.as_ptr().cast()) }.ok_or_else(|| {
                Error::new(
                    "INCOMPATIBLE_PROTOCOL",
                    8,
                    "The native storage library is incompatible.",
                )
            })
        };
        let connect: Connect = unsafe { std::mem::transmute(function(c"sp_storage_connect")?) };
        let list: List = unsafe { std::mem::transmute(function(c"sp_storage_list")?) };
        let free: Free = unsafe { std::mem::transmute(function(c"sp_storage_free")?) };
        let close: Close = unsafe { std::mem::transmute(function(c"sp_storage_close")?) };
        let context = unsafe {
            connect(
                kind,
                url.as_ptr(),
                username.as_ptr(),
                password.as_ptr(),
                domain.as_ptr(),
                version,
                uid,
                gid,
                i32::from(connection["passive"] != false),
            )
        };
        if context.is_null() {
            return Err(Error::new(
                "NETWORK_ERROR",
                6,
                "The native media source could not be connected.",
            ));
        }
        Ok(Self {
            _library: library,
            context,
            list,
            free,
            close,
        })
    }

    pub fn list(&self, directory: &str) -> Result<Vec<Entry>> {
        let path = CString::new(directory)
            .map_err(|_| Error::invalid("path", "The storage path contains a NUL character."))?;
        let result = unsafe { (self.list)(self.context, path.as_ptr()) };
        if result.is_null() {
            return Err(Error::integrity(
                "The native storage library did not return a directory response.",
            ));
        }
        let decoded: serde_json::Result<Directory> =
            unsafe { serde_json::from_slice(CStr::from_ptr(result).to_bytes()) };
        unsafe { (self.free)(result) };
        match decoded.map_err(|_| {
            Error::integrity("The native storage library returned invalid directory data.")
        })? {
            Directory::Entries(entries) => entries
                .into_iter()
                .map(|entry| {
                    if entry.name.is_empty()
                        || entry.name.contains(['/', '\\', '\0'])
                        || matches!(entry.name.as_str(), "." | "..")
                    {
                        return Err(Error::integrity(
                            "The native storage response contains an invalid entry name.",
                        ));
                    }
                    Ok(Entry {
                        name: entry.name,
                        directory: entry.directory,
                    })
                })
                .collect(),
            Directory::Failed { error: -10 } => Err(Error::new(
                "AUTH_FAILED",
                6,
                "The native media source denied authentication.",
            )),
            Directory::Failed { error: -7 } => Err(Error::invalid(
                "path",
                "The native media source rejected the directory path.",
            )),
            Directory::Failed { error } => Err(Error::new(
                "NETWORK_ERROR",
                6,
                "The native media source did not return a complete directory.",
            )
            .with_details(serde_json::json!({"storageCode":error}))),
        }
    }
}

fn text(value: &Value) -> Result<CString> {
    CString::new(value.as_str().unwrap_or_default())
        .map_err(|_| Error::integrity("A media connection field contains a NUL character."))
}
