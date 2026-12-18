use std::{io, os::windows::ffi::OsStrExt, process::ExitCode, ptr};

use windows_sys::Win32::System::LibraryLoader::{
    GetProcAddress, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR, LOAD_LIBRARY_SEARCH_SYSTEM32, LoadLibraryExW,
};

fn invoke() -> io::Result<u8> {
    let path = std::env::current_exe()?.with_file_name("streampath_cli.dll");
    let path: Vec<u16> = path.as_os_str().encode_wide().chain([0]).collect();
    // 从入口同目录加载配套 DLL，依赖限定在该目录和系统目录。
    let module = unsafe {
        LoadLibraryExW(
            path.as_ptr(),
            ptr::null_mut(),
            LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32,
        )
    };
    if module.is_null() {
        return Err(io::Error::last_os_error());
    }
    let entry = unsafe { GetProcAddress(module, c"streampath_cli_command_v1".as_ptr().cast()) }
        .ok_or_else(io::Error::last_os_error)?;
    let run: unsafe extern "C" fn() -> u8 = unsafe { std::mem::transmute(entry) };
    Ok(unsafe { run() })
}

pub fn main() -> ExitCode {
    match invoke() {
        Ok(code) => ExitCode::from(code),
        Err(error) => {
            eprintln!(
                "Could not load the matching streampath_cli.dll beside this executable: {error}"
            );
            ExitCode::from(8)
        }
    }
}
