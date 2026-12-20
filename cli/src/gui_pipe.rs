use std::{
    ffi::OsStr,
    fs::File,
    io,
    os::windows::{
        ffi::OsStrExt,
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
    },
    ptr::{null, null_mut},
    thread,
    time::{Duration, Instant},
};

use windows_sys::Win32::{
    Foundation::{
        ERROR_IO_PENDING, ERROR_PIPE_BUSY, ERROR_PIPE_CONNECTED, GENERIC_READ, GENERIC_WRITE,
        HANDLE, INVALID_HANDLE_VALUE, LocalFree, WAIT_TIMEOUT,
    },
    Security::{
        Authorization::{
            ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW,
            SDDL_REVISION_1,
        },
        GetTokenInformation, SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER, TokenUser,
    },
    Storage::FileSystem::{
        CreateFileW, FILE_FLAG_FIRST_PIPE_INSTANCE, FILE_FLAG_OVERLAPPED, OPEN_EXISTING,
        PIPE_ACCESS_DUPLEX, ReadFile, SECURITY_IDENTIFICATION, SECURITY_SQOS_PRESENT, WriteFile,
    },
    System::{
        IO::{CancelIoEx, GetOverlappedResult, GetOverlappedResultEx, OVERLAPPED},
        Pipes::{
            ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe, GetNamedPipeServerProcessId,
            PIPE_REJECT_REMOTE_CLIENTS,
        },
        Threading::{
            CreateEventW, GetCurrentProcess, INFINITE, OpenProcess, OpenProcessToken,
            PROCESS_QUERY_LIMITED_INFORMATION,
        },
    },
};

const FRAME_LIMIT: usize = 8 * 1024 * 1024;
const POLL: Duration = Duration::from_millis(20);

fn wide(text: &str) -> Vec<u16> {
    OsStr::new(text).encode_wide().chain(Some(0)).collect()
}

pub fn user_sid(process: HANDLE) -> io::Result<String> {
    let mut token = null_mut();
    if unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let token = unsafe { OwnedHandle::from_raw_handle(token) };
    let mut needed = 0;
    unsafe { GetTokenInformation(token.as_raw_handle(), TokenUser, null_mut(), 0, &mut needed) };
    if needed == 0 {
        return Err(io::Error::last_os_error());
    }
    let mut buffer = vec![0usize; (needed as usize).div_ceil(size_of::<usize>())];
    if unsafe {
        GetTokenInformation(
            token.as_raw_handle(),
            TokenUser,
            buffer.as_mut_ptr().cast(),
            needed,
            &mut needed,
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    let user = unsafe { &*buffer.as_ptr().cast::<TOKEN_USER>() };
    let mut sid = null_mut();
    if unsafe { ConvertSidToStringSidW(user.User.Sid, &mut sid) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let mut len = 0;
    while unsafe { *sid.add(len) } != 0 {
        len += 1;
    }
    let result = String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(sid, len) });
    unsafe { LocalFree(sid.cast()) };
    Ok(result)
}

pub fn create(name: &str) -> io::Result<File> {
    let sid = user_sid(unsafe { GetCurrentProcess() })?;
    let name = wide(name);
    let descriptor = wide(&format!("D:P(A;;GA;;;{sid})"));
    let mut security = SECURITY_ATTRIBUTES {
        nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: null_mut(),
        bInheritHandle: 0,
    };
    if unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            descriptor.as_ptr(),
            SDDL_REVISION_1,
            &mut security.lpSecurityDescriptor,
            null_mut(),
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    let handle = unsafe {
        CreateNamedPipeW(
            name.as_ptr(),
            PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE | FILE_FLAG_OVERLAPPED,
            PIPE_REJECT_REMOTE_CLIENTS,
            1,
            64 * 1024,
            64 * 1024,
            0,
            &security,
        )
    };
    let error = io::Error::last_os_error();
    unsafe { LocalFree(security.lpSecurityDescriptor) };
    if handle == INVALID_HANDLE_VALUE {
        return Err(error);
    }
    Ok(unsafe { File::from_raw_handle(handle) })
}

fn overlapped(
    pipe: &File,
    deadline: Option<Instant>,
    start: impl FnOnce(HANDLE, &mut OVERLAPPED, &mut u32) -> i32,
) -> io::Result<u32> {
    let wait = match deadline {
        Some(deadline) => {
            let time = deadline.saturating_duration_since(Instant::now());
            if time.is_zero() {
                return Err(io::ErrorKind::TimedOut.into());
            }
            time.as_millis().clamp(1, u128::from(INFINITE - 1)) as u32
        }
        None => INFINITE,
    };
    let event = unsafe { CreateEventW(null(), 1, 0, null()) };
    if event.is_null() {
        return Err(io::Error::last_os_error());
    }
    let event = unsafe { OwnedHandle::from_raw_handle(event) };
    let mut operation = OVERLAPPED {
        hEvent: event.as_raw_handle(),
        ..OVERLAPPED::default()
    };
    let pipe = pipe.as_raw_handle();
    let mut count = 0;
    if start(pipe, &mut operation, &mut count) != 0 {
        return Ok(count);
    }
    let error = io::Error::last_os_error();
    if error.raw_os_error() != Some(ERROR_IO_PENDING as i32) {
        return Err(error);
    }
    if unsafe { GetOverlappedResultEx(pipe, &operation, &mut count, wait, 0) } != 0 {
        return Ok(count);
    }
    let error = io::Error::last_os_error();
    if error.raw_os_error() == Some(WAIT_TIMEOUT as i32) {
        // 内核结束 I/O 后才能释放 OVERLAPPED 和缓冲区。
        unsafe {
            CancelIoEx(pipe, &operation);
            GetOverlappedResult(pipe, &operation, &mut count, 1);
        }
        return Err(io::ErrorKind::TimedOut.into());
    }
    Err(error)
}

pub fn accept(pipe: &File) -> io::Result<()> {
    match overlapped(pipe, None, |pipe, operation, _| unsafe {
        ConnectNamedPipe(pipe, operation)
    }) {
        Ok(_) => Ok(()),
        Err(error) if error.raw_os_error() == Some(ERROR_PIPE_CONNECTED as i32) => Ok(()),
        Err(error) => Err(error),
    }
}

pub fn disconnect(pipe: &File) {
    unsafe { DisconnectNamedPipe(pipe.as_raw_handle()) };
}

pub fn connect(name: &str, deadline: Instant) -> io::Result<File> {
    let name = wide(name);
    let pipe = loop {
        let pipe = unsafe {
            CreateFileW(
                name.as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                0,
                null(),
                OPEN_EXISTING,
                FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
                null_mut(),
            )
        };
        if pipe != INVALID_HANDLE_VALUE {
            break unsafe { File::from_raw_handle(pipe) };
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(ERROR_PIPE_BUSY as i32) {
            return Err(error);
        }
        pause(deadline)?;
    };
    let mut pid = 0;
    if unsafe { GetNamedPipeServerProcessId(pipe.as_raw_handle(), &mut pid) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let process = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if process.is_null() {
        return Err(io::Error::last_os_error());
    }
    let process = unsafe { OwnedHandle::from_raw_handle(process) };
    if user_sid(process.as_raw_handle())? != user_sid(unsafe { GetCurrentProcess() })? {
        return Err(io::Error::from(io::ErrorKind::PermissionDenied));
    }
    Ok(pipe)
}

fn pause(deadline: Instant) -> io::Result<()> {
    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        return Err(io::Error::from(io::ErrorKind::TimedOut));
    }
    thread::sleep(POLL.min(remaining));
    Ok(())
}

fn read_exact(pipe: &File, mut output: &mut [u8], deadline: Instant) -> io::Result<()> {
    while !output.is_empty() {
        let read = overlapped(pipe, Some(deadline), |handle, operation, count| unsafe {
            ReadFile(
                handle,
                output.as_mut_ptr(),
                output.len() as u32,
                count,
                operation,
            )
        })? as usize;
        if read == 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        output = &mut output[read..];
    }
    Ok(())
}

fn write_all(pipe: &File, mut input: &[u8], deadline: Instant) -> io::Result<()> {
    while !input.is_empty() {
        let written = overlapped(pipe, Some(deadline), |handle, operation, count| unsafe {
            WriteFile(handle, input.as_ptr(), input.len() as u32, count, operation)
        })? as usize;
        if written == 0 {
            return Err(io::ErrorKind::WriteZero.into());
        }
        input = &input[written..];
    }
    Ok(())
}

pub fn read_frame(pipe: &File, deadline: Instant) -> io::Result<Vec<u8>> {
    let mut length = [0; 4];
    read_exact(pipe, &mut length, deadline)?;
    let length = u32::from_le_bytes(length) as usize;
    if length == 0 || length > FRAME_LIMIT {
        return Err(io::Error::from(io::ErrorKind::InvalidData));
    }
    let mut body = vec![0; length];
    read_exact(pipe, &mut body, deadline)?;
    Ok(body)
}

pub fn write_frame(pipe: &File, body: &[u8], deadline: Instant) -> io::Result<()> {
    if body.len() > FRAME_LIMIT {
        return Err(io::Error::from(io::ErrorKind::InvalidData));
    }
    write_all(pipe, &(body.len() as u32).to_le_bytes(), deadline)?;
    write_all(pipe, body, deadline)
}

pub fn acknowledge(pipe: &File, deadline: Instant) -> io::Result<()> {
    write_all(pipe, &[1], deadline)
}

pub fn wait_for_ack(pipe: &File, deadline: Instant) -> io::Result<()> {
    read_exact(pipe, &mut [0], deadline)
}
