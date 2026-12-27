use std::{
    ptr::{null, null_mut},
    time::{Duration, Instant},
};

use windows_sys::Win32::{
    Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM},
    Graphics::Gdi::COLOR_WINDOW,
    System::{LibraryLoader::GetModuleHandleW, Threading::GetCurrentThreadId},
    UI::Controls::EM_SETLIMITTEXT,
    UI::WindowsAndMessaging::*,
};

use crate::protocol::{Error, Result};

const SECRET: i32 = 100;
const ACCEPT: usize = 1;
const CANCEL: usize = 2;

fn wide(value: &str) -> Vec<u16> {
    value.encode_utf16().chain([0]).collect()
}

fn unavailable() -> Error {
    Error::new(
        "APPROVAL_WINDOW_UNAVAILABLE",
        7,
        "The local credential entry window is unavailable.",
    )
}

unsafe extern "system" fn window_proc(
    window: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    unsafe {
        if message == WM_NCCREATE {
            let create = &*(lparam as *const CREATESTRUCTW);
            SetWindowLongPtrW(window, GWLP_USERDATA, create.lpCreateParams as isize);
        } else if message == WM_COMMAND && matches!(wparam & 0xffff, ACCEPT | CANCEL) {
            if wparam & 0xffff == ACCEPT {
                let edit = GetDlgItem(window, SECRET);
                let length = GetWindowTextLengthW(edit);
                if length == 0 {
                    return 0;
                }
                let mut input = vec![0_u16; length as usize + 1];
                let size = GetWindowTextW(edit, input.as_mut_ptr(), length + 1);
                let secret = String::from_utf16(&input[..size as usize]).map(String::into_bytes);
                input.fill(0);
                SetWindowTextW(edit, [0_u16].as_ptr());
                let result =
                    GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Option<Result<Vec<u8>>>;
                *result = Some(secret.map_err(|_| {
                    Error::invalid(
                        "credential",
                        "Enter a valid credential in the local window.",
                    )
                }));
            }
            DestroyWindow(window);
            return 0;
        }
        DefWindowProcW(window, message, wparam, lparam)
    }
}

pub(crate) fn read(language: &str, target: &str) -> Result<Vec<u8>> {
    let index = match language {
        "zh-TW" => 1,
        "ja" => 2,
        "en" => 3,
        _ => 0,
    };
    let title = [
        "StreamPath 本机凭据录入",
        "StreamPath 本機憑證輸入",
        "StreamPath ローカル認証情報の入力",
        "StreamPath local credential entry",
    ][index];
    let label = [
        "要保存的凭据",
        "要儲存的憑證",
        "保存する認証情報",
        "Credential to store",
    ][index];
    let approve = ["保存凭据", "儲存憑證", "認証情報を保存", "Store credential"][index];
    let cancel = ["取消", "取消", "キャンセル", "Cancel"][index];
    let target: String = target.chars().filter(|ch| !ch.is_control()).collect();
    unsafe {
        let instance = GetModuleHandleW(null());
        let class = wide(&format!(
            "StreamPath.Mcp.Credential.{}",
            GetCurrentThreadId()
        ));
        let descriptor = WNDCLASSW {
            lpfnWndProc: Some(window_proc),
            hInstance: instance,
            lpszClassName: class.as_ptr(),
            hbrBackground: (COLOR_WINDOW + 1) as _,
            ..Default::default()
        };
        if RegisterClassW(&descriptor) == 0 {
            return Err(unavailable());
        }
        let mut frame = RECT::default();
        if SystemParametersInfoW(SPI_GETWORKAREA, 0, (&mut frame as *mut RECT).cast(), 0) == 0 {
            UnregisterClassW(class.as_ptr(), instance);
            return Err(unavailable());
        }
        let mut result: Option<Result<Vec<u8>>> = None;
        let width = 550;
        let height = 225;
        let window = CreateWindowExW(
            WS_EX_APPWINDOW | WS_EX_CONTROLPARENT,
            class.as_ptr(),
            wide(title).as_ptr(),
            WS_CAPTION | WS_SYSMENU,
            frame.left + (frame.right - frame.left - width) / 2,
            frame.top + (frame.bottom - frame.top - height) / 2,
            width,
            height,
            null_mut(),
            null_mut(),
            instance,
            (&mut result as *mut Option<Result<Vec<u8>>>).cast(),
        );
        if window.is_null() {
            UnregisterClassW(class.as_ptr(), instance);
            return Err(unavailable());
        }
        let label = format!("{label}\r\n{target}");
        let label = control(window, instance, "STATIC", &label, 0, 12, 12, 510, 64, 0);
        let secret = control(
            window,
            instance,
            "EDIT",
            "",
            SECRET as usize,
            12,
            84,
            510,
            28,
            WS_BORDER | WS_TABSTOP | ES_PASSWORD as u32 | ES_AUTOHSCROLL as u32,
        );
        let accept = control(
            window, instance, "BUTTON", approve, ACCEPT, 224, 142, 174, 32, WS_TABSTOP,
        );
        let cancel = control(
            window, instance, "BUTTON", cancel, CANCEL, 412, 142, 110, 32, WS_TABSTOP,
        );
        if [label, secret, accept, cancel]
            .iter()
            .any(|control| control.is_null())
        {
            DestroyWindow(window);
            UnregisterClassW(class.as_ptr(), instance);
            return Err(unavailable());
        }
        SendMessageW(secret, EM_SETLIMITTEXT, 1024, 0);
        ShowWindow(window, SW_SHOWNOACTIVATE);
        let end = Instant::now() + Duration::from_secs(60);
        let mut message = MSG::default();
        while IsWindow(window) != 0 && Instant::now() < end {
            while IsWindow(window) != 0
                && PeekMessageW(&mut message, null_mut(), 0, 0, PM_REMOVE) != 0
            {
                if message.message == WM_QUIT
                    || (message.message == WM_KEYDOWN && message.wParam == 27)
                {
                    DestroyWindow(window);
                    break;
                }
                if IsDialogMessageW(window, &message) == 0 {
                    TranslateMessage(&message);
                    DispatchMessageW(&message);
                }
            }
            if IsWindow(window) != 0 {
                MsgWaitForMultipleObjectsEx(0, null(), 50, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
            }
        }
        if IsWindow(window) != 0 {
            DestroyWindow(window);
        }
        UnregisterClassW(class.as_ptr(), instance);
        result.unwrap_or_else(|| {
            Err(if Instant::now() >= end {
                Error::new("APPROVAL_EXPIRED", 7, "The local credential entry expired.")
            } else {
                Error::new(
                    "APPROVAL_CANCELLED",
                    7,
                    "The local credential entry was cancelled.",
                )
            })
        })
    }
}

#[allow(clippy::too_many_arguments)]
unsafe fn control(
    window: HWND,
    instance: HINSTANCE,
    class: &str,
    label: &str,
    id: usize,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    style: u32,
) -> HWND {
    unsafe {
        CreateWindowExW(
            0,
            wide(class).as_ptr(),
            wide(label).as_ptr(),
            WS_CHILD | WS_VISIBLE | style,
            x,
            y,
            width,
            height,
            window,
            id as HMENU,
            instance,
            null(),
        )
    }
}
