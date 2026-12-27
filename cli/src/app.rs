use std::time::Duration;

use serde_json::Value;

use crate::{
    App,
    protocol::{Response, Result},
};

pub fn status(mut data: Value) -> Result<Response> {
    #[cfg(windows)]
    {
        data["guiProcess"] = windows::status()?;
    }
    Ok(Response::item(data))
}

pub fn run(command: App, timeout: Duration) -> Result<Response> {
    #[cfg(windows)]
    {
        windows::run(command, timeout)
    }
    #[cfg(not(windows))]
    {
        let _ = (command, timeout);
        Err(crate::protocol::Error::new(
            "UNSUPPORTED",
            2,
            "Desktop process control requires Windows.",
        ))
    }
}

pub(crate) fn mcp_desktop(
    root: &crate::store::Root,
    executable: &std::path::Path,
    action: crate::mcp_contract::administration::DesktopAction,
    pid: Option<u32>,
    timeout: Duration,
    execute: bool,
) -> Result<Response> {
    #[cfg(windows)]
    return windows::mcp_desktop(root, executable, action, pid, timeout, execute);
    #[cfg(not(windows))]
    {
        let _ = (root, executable, action, pid, timeout, execute);
        Err(crate::protocol::Error::new(
            "UNSUPPORTED",
            2,
            "Desktop process control requires Windows.",
        ))
    }
}

#[cfg(windows)]
mod windows {
    use std::{
        env,
        ffi::{OsStr, OsString},
        fs, io,
        os::windows::{
            ffi::{OsStrExt, OsStringExt},
            io::{AsRawHandle, FromRawHandle, OwnedHandle},
        },
        path::{Path, PathBuf},
        ptr::null_mut,
        thread,
        time::{Duration, Instant},
    };

    use serde_json::{Value, json};
    use windows_sys::Win32::{
        Foundation::{ERROR_FILE_NOT_FOUND, HWND, WAIT_OBJECT_0, WAIT_TIMEOUT},
        Globalization::{CSTR_EQUAL, CompareStringOrdinal},
        System::{
            Registry::{HKEY_CURRENT_USER, RRF_RT_REG_SZ, RegGetValueW},
            Threading::{
                CreateProcessW, DETACHED_PROCESS, EVENT_MODIFY_STATE, GetCurrentProcess,
                OpenEventW, OpenMutexW, OpenProcess, PROCESS_INFORMATION,
                PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SYNCHRONIZE, QueryFullProcessImageNameW,
                STARTUPINFOW, SYNCHRONIZATION_SYNCHRONIZE, SetEvent, WaitForSingleObject,
            },
        },
        UI::WindowsAndMessaging::{
            AllowSetForegroundWindow, FindWindowW, GetWindowThreadProcessId, PostMessageW, WM_APP,
        },
    };

    use crate::{
        App,
        gui_pipe::user_sid,
        mcp_contract::administration::DesktopAction,
        protocol::{Error, Response, Result},
        store::{Root, shown_path},
    };

    const DESKTOP_EXE: &str = "streampath.exe";
    const WINDOW_CLASS: &str = "StreamPath.MainWindow";
    const ACTIVATION: &str = "Local\\StreamPath.Activate";
    const INSTANCE: &str = "Local\\StreamPath.SingleInstance";
    const UNINSTALL_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Uninstall\{B71DF9AF-23E5-4C52-9ADB-D465BE79F50E}_is1";
    // win32_window.h 中的显式退出消息。
    const EXPLICIT_CLOSE: u32 = WM_APP + 65;

    struct Desktop {
        window: HWND,
        pid: u32,
        process: OwnedHandle,
        exe: PathBuf,
    }

    pub fn status() -> Result<Value> {
        Ok(match desktop()? {
            Some(active) => json!({"state":"running","pid":active.pid,"executable":active.exe}),
            None => json!({"state":if instance_exists()? { "starting" } else { "stopped" }}),
        })
    }

    pub fn run(command: App, timeout: Duration) -> Result<Response> {
        let (requested, stop, restart) = match command {
            App::Start { exe } => (exe, false, false),
            App::Stop { exe } => (exe, true, false),
            App::Restart { exe } => (exe, true, true),
            App::Status | App::Version => unreachable!("Non-lifecycle app command"),
        };
        let requested = requested.as_deref().map(explicit_exe).transpose()?;
        let deadline = Instant::now() + timeout;
        let active = wait_for_desktop(deadline)?;
        if let Some(active) = active {
            if let Some(path) = requested.as_deref()
                && !equal(path.as_os_str(), active.exe.as_os_str())
            {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "A different StreamPath desktop executable is running.",
                )
                .with_details(json!({"expected":path,"actual":active.exe})));
            }
            if !stop {
                activate(&active)?;
                return Ok(Response::item(
                    json!({"state":"activated","pid":active.pid,"executable":active.exe}),
                ));
            }
            close(&active, deadline)?;
            if restart {
                return launch(&active.exe, false);
            }
            return Ok(Response::item(
                json!({"state":"stopped","pid":active.pid,"executable":active.exe}),
            ));
        }
        if stop && !restart {
            return Ok(Response::item(json!({"state":"alreadyStopped"})));
        }
        let exe = match requested {
            Some(path) => path,
            None => locate_exe()?,
        };
        launch(&exe, false)
    }

    pub(super) fn mcp_desktop(
        root: &Root,
        executable: &Path,
        action: DesktopAction,
        pid: Option<u32>,
        timeout: Duration,
        execute: bool,
    ) -> Result<Response> {
        let exe = explicit_exe(executable)?;
        let parent = exe.parent().expect("desktop executable directory");
        let resolved = if parent.join("streampath-installed").is_file() {
            env::var_os("LOCALAPPDATA")
                .map(PathBuf::from)
                .filter(|path| path.is_absolute())
                .ok_or_else(|| Error::invalid("dataDir", "Windows LOCALAPPDATA is unavailable."))?
                .join("StreamPath")
                .join("stream_path_data")
        } else {
            let mut home = PathBuf::new();
            for component in parent.components() {
                if component.as_os_str().eq_ignore_ascii_case("build") && home.parent().is_some() {
                    break;
                }
                home.push(component);
            }
            home.join("stream_path_data")
        };
        if !equal(resolved.canonicalize()?.as_os_str(), root.path.as_os_str()) {
            return Err(Error::invalid(
                "dataDir",
                "The selected executable uses a different StreamPath directory.",
            ));
        }
        let deadline = Instant::now() + timeout;
        let active = desktop()?;
        if active.as_ref().map(|value| value.pid) != pid
            || active
                .as_ref()
                .is_some_and(|value| !equal(value.exe.as_os_str(), exe.as_os_str()))
            || (active.is_none() && instance_exists()?)
            || (active.is_none() && action != DesktopAction::Start)
        {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The desktop instance does not match the selected executable and process. Refresh get_context.",
            ));
        }
        if !execute {
            return Ok(Response::item(
                json!({"action":action,"pid":pid,"executable":shown_path(&exe)}),
            ));
        }
        match (action, active) {
            (DesktopAction::Start, Some(active)) => {
                activate(&active)?;
                Ok(Response::item(
                    json!({"state":"activated","pid":active.pid,"executable":shown_path(&active.exe)}),
                ))
            }
            (DesktopAction::Start, None) => {
                drop(root.lock()?);
                launch(&exe, true)
            }
            (DesktopAction::Stop | DesktopAction::Restart, Some(active)) => {
                close(&active, deadline)?;
                if action == DesktopAction::Restart {
                    if instance_exists()? {
                        return Err(Error::new(
                            "CONFLICT",
                            4,
                            "A desktop instance appeared before the restart.",
                        ));
                    }
                    drop(root.lock()?);
                    return launch(&exe, true);
                }
                Ok(Response::item(
                    json!({"state":"stopped","pid":active.pid,"executable":shown_path(&active.exe)}),
                ))
            }
            _ => unreachable!("shutdown requires a reviewed running instance"),
        }
    }

    fn desktop() -> Result<Option<Desktop>> {
        let window = unsafe { FindWindowW(wide(WINDOW_CLASS).as_ptr(), null_mut()) };
        if window.is_null() {
            return Ok(None);
        }
        let mut pid = 0;
        if unsafe { GetWindowThreadProcessId(window, &mut pid) } == 0 {
            return Ok(None);
        }
        let process = unsafe {
            OpenProcess(
                PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_SYNCHRONIZE,
                0,
                pid,
            )
        };
        if process.is_null() {
            return Err(io::Error::last_os_error().into());
        }
        let process = unsafe { OwnedHandle::from_raw_handle(process) };
        if user_sid(process.as_raw_handle())? != user_sid(unsafe { GetCurrentProcess() })? {
            return Err(Error::new(
                "PERMISSION_DENIED",
                7,
                "The StreamPath desktop window belongs to another user.",
            ));
        }
        let mut path = vec![0_u16; 32_768];
        let mut length = path.len() as u32;
        if unsafe {
            QueryFullProcessImageNameW(process.as_raw_handle(), 0, path.as_mut_ptr(), &mut length)
        } == 0
        {
            return Err(io::Error::last_os_error().into());
        }
        let exe = explicit_exe(Path::new(&OsString::from_wide(&path[..length as usize])))?;
        Ok(Some(Desktop {
            window,
            pid,
            process,
            exe,
        }))
    }

    fn explicit_exe(path: &Path) -> Result<PathBuf> {
        if !path.is_absolute()
            || !path
                .file_name()
                .is_some_and(|name| equal(name, OsStr::new(DESKTOP_EXE)))
        {
            return Err(Error::invalid(
                "exe",
                "Select an absolute path to streampath.exe.",
            ));
        }
        let path = fs::canonicalize(path)?;
        if !path.is_file()
            || !path
                .file_name()
                .is_some_and(|name| equal(name, OsStr::new(DESKTOP_EXE)))
        {
            return Err(Error::invalid(
                "exe",
                "The executable must be a streampath.exe file.",
            ));
        }
        Ok(path)
    }

    fn locate_exe() -> Result<PathBuf> {
        let bundled = env::current_exe()?.with_file_name(DESKTOP_EXE);
        if bundled.is_file() {
            return explicit_exe(&bundled);
        }
        let mut path = vec![0_u16; 32_768];
        let mut bytes = (path.len() * size_of::<u16>()) as u32;
        let result = unsafe {
            RegGetValueW(
                HKEY_CURRENT_USER,
                wide(UNINSTALL_KEY).as_ptr(),
                wide("InstallLocation").as_ptr(),
                RRF_RT_REG_SZ,
                null_mut(),
                path.as_mut_ptr().cast(),
                &mut bytes,
            )
        };
        if result == 0 {
            let units = (bytes as usize / size_of::<u16>()).saturating_sub(1);
            let path = PathBuf::from(OsString::from_wide(&path[..units])).join(DESKTOP_EXE);
            if path.is_file() {
                return explicit_exe(&path);
            }
        } else if result != ERROR_FILE_NOT_FOUND {
            return Err(io::Error::from_raw_os_error(result as i32).into());
        }
        Err(
            Error::not_found("The StreamPath desktop executable could not be found.")
                .with_hint("Use --exe with the absolute path to streampath.exe."),
        )
    }

    fn launch(exe: &Path, guarded: bool) -> Result<Response> {
        // 更新助手的 Windows PowerShell 文件系统提供程序需要普通路径。
        let launch_path = dunce::simplified(exe);
        let application: Vec<u16> = launch_path.as_os_str().encode_wide().chain([0]).collect();
        let directory: Vec<u16> = launch_path
            .parent()
            .expect("The executable has a parent directory.")
            .as_os_str()
            .encode_wide()
            .chain([0])
            .collect();
        let switches = if guarded {
            "\" --cli-launch --cli-start-new"
        } else {
            "\" --cli-launch"
        };
        let mut command: Vec<u16> = "\""
            .encode_utf16()
            .chain(launch_path.as_os_str().encode_wide())
            .chain(switches.encode_utf16())
            .chain([0])
            .collect();
        let startup = STARTUPINFOW {
            cb: size_of::<STARTUPINFOW>() as u32,
            ..Default::default()
        };
        let mut process = PROCESS_INFORMATION::default();
        // 禁止继承终端管道，GUI 存活期间 CLI 仍可正常结束输出。
        let started = unsafe {
            CreateProcessW(
                application.as_ptr(),
                command.as_mut_ptr(),
                null_mut(),
                null_mut(),
                0,
                DETACHED_PROCESS,
                null_mut(),
                directory.as_ptr(),
                &startup,
                &mut process,
            )
        };
        if started == 0 {
            return Err(io::Error::last_os_error().into());
        }
        drop(unsafe { OwnedHandle::from_raw_handle(process.hThread) });
        drop(unsafe { OwnedHandle::from_raw_handle(process.hProcess) });
        Ok(Response {
            status: "accepted",
            ..Response::item(json!({"state":"starting","pid":process.dwProcessId,"executable":exe}))
        })
    }

    fn instance_exists() -> Result<bool> {
        let handle = unsafe { OpenMutexW(SYNCHRONIZATION_SYNCHRONIZE, 0, wide(INSTANCE).as_ptr()) };
        if handle.is_null() {
            let error = io::Error::last_os_error();
            return if error.raw_os_error() == Some(ERROR_FILE_NOT_FOUND as i32) {
                Ok(false)
            } else {
                Err(error.into())
            };
        }
        drop(unsafe { OwnedHandle::from_raw_handle(handle) });
        Ok(true)
    }

    fn wait_for_desktop(deadline: Instant) -> Result<Option<Desktop>> {
        loop {
            if let Some(active) = desktop()? {
                return Ok(Some(active));
            }
            if !instance_exists()? {
                return Ok(None);
            }
            let wait = deadline.saturating_duration_since(Instant::now());
            if wait.is_zero() {
                return Err(Error::new(
                    "TIMEOUT",
                    5,
                    "The StreamPath desktop window is not yet available.",
                ));
            }
            thread::sleep(wait.min(Duration::from_millis(30)));
        }
    }

    fn activate(active: &Desktop) -> Result<()> {
        let event = unsafe { OpenEventW(EVENT_MODIFY_STATE, 0, wide(ACTIVATION).as_ptr()) };
        if event.is_null() {
            return Err(io::Error::last_os_error().into());
        }
        let event = unsafe { OwnedHandle::from_raw_handle(event) };
        unsafe { AllowSetForegroundWindow(active.pid) };
        if unsafe { SetEvent(event.as_raw_handle()) } == 0 {
            return Err(io::Error::last_os_error().into());
        }
        Ok(())
    }

    fn close(active: &Desktop, deadline: Instant) -> Result<()> {
        let mut pid = 0;
        if unsafe { GetWindowThreadProcessId(active.window, &mut pid) } == 0 || pid != active.pid {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The desktop window changed before the close request.",
            ));
        }
        if unsafe { PostMessageW(active.window, EXPLICIT_CLOSE, 0, 0) } == 0 {
            return Err(io::Error::last_os_error().into());
        }
        let remaining = deadline
            .saturating_duration_since(Instant::now())
            .as_millis() as u32;
        match unsafe { WaitForSingleObject(active.process.as_raw_handle(), remaining) } {
            WAIT_OBJECT_0 => Ok(()),
            WAIT_TIMEOUT => Err(Error::new(
                "TIMEOUT",
                5,
                "The StreamPath desktop process did not exit before the deadline.",
            )),
            _ => Err(io::Error::last_os_error().into()),
        }
    }

    fn wide(value: &str) -> Vec<u16> {
        value.encode_utf16().chain([0]).collect()
    }

    fn equal(left: &OsStr, right: &OsStr) -> bool {
        let left: Vec<_> = left.encode_wide().collect();
        let right: Vec<_> = right.encode_wide().collect();
        unsafe {
            CompareStringOrdinal(
                left.as_ptr(),
                left.len() as i32,
                right.as_ptr(),
                right.len() as i32,
                1,
            ) == CSTR_EQUAL
        }
    }
}
