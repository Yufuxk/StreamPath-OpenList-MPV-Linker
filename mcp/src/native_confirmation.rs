use std::time::Duration;

use crate::{
    approval::Prompt,
    cli::{Failure, Result},
};

fn unavailable() -> Failure {
    Failure::new(
        "APPROVAL_WINDOW_UNAVAILABLE",
        "The local confirmation window could not be displayed.",
    )
}

pub(crate) async fn ask(prompt: Prompt, timeout: Duration) -> Result<()> {
    #[cfg(windows)]
    {
        let (send, receive) = tokio::sync::oneshot::channel();
        std::thread::Builder::new()
            .name("streampath-mcp-confirmation".into())
            .spawn(move || {
                let result = windows::show(prompt, timeout, || send.is_closed());
                let _ = send.send(result);
            })
            .map_err(|_| unavailable())?;
        receive.await.map_err(|_| unavailable())?
    }
    #[cfg(not(windows))]
    {
        let _ = (prompt, timeout);
        Err(unavailable())
    }
}

#[cfg(windows)]
mod windows {
    use std::{
        ptr::{null, null_mut},
        sync::OnceLock,
        time::{Duration, Instant},
    };

    use windows_sys::Win32::{
        Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM},
        Graphics::Gdi::{COLOR_WINDOW, DEFAULT_GUI_FONT, GetStockObject, HBRUSH},
        System::LibraryLoader::GetModuleHandleW,
        UI::WindowsAndMessaging::*,
    };

    use super::{Prompt, Result, unavailable};
    use crate::{approval::cancelled, cli::Failure};

    const APPROVE: usize = 1;
    const CANCEL: usize = 2;

    fn wide(value: &str) -> Vec<u16> {
        value.encode_utf16().chain([0]).collect()
    }

    unsafe extern "system" fn dispatch(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        unsafe {
            if msg == WM_NCCREATE {
                let create = &*(lparam as *const CREATESTRUCTW);
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, create.lpCreateParams as isize);
            } else if msg == WM_COMMAND && matches!(wparam & 0xffff, APPROVE | CANCEL) {
                let decision = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut Option<bool>;
                if !decision.is_null() {
                    *decision = Some((wparam & 0xffff) == APPROVE);
                    DestroyWindow(hwnd);
                }
                return 0;
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
    }

    pub(super) fn show(
        prompt: Prompt,
        timeout: Duration,
        disconnected: impl Fn() -> bool,
    ) -> Result<()> {
        static REGISTERED: OnceLock<bool> = OnceLock::new();
        let class = wide("StreamPath.Mcp.Confirmation");
        // 独立窗口始终由当前线程创建、处理消息并销毁。
        unsafe {
            let instance = GetModuleHandleW(null());
            if instance.is_null() {
                return Err(unavailable());
            }
            if !REGISTERED.get_or_init(|| {
                RegisterClassW(&WNDCLASSW {
                    lpfnWndProc: Some(dispatch),
                    hInstance: instance,
                    hCursor: LoadCursorW(null_mut(), IDC_ARROW),
                    hbrBackground: (COLOR_WINDOW + 1) as HBRUSH,
                    lpszClassName: class.as_ptr(),
                    ..Default::default()
                }) != 0
            }) {
                return Err(unavailable());
            }
            let mut work = RECT::default();
            if SystemParametersInfoW(SPI_GETWORKAREA, 0, (&mut work as *mut RECT).cast(), 0) == 0 {
                return Err(unavailable());
            }
            let (width, height) = (
                (work.right - work.left).min(680),
                (work.bottom - work.top).min(420),
            );
            if width < 360 || height < 250 {
                return Err(unavailable());
            }
            let mut decision: Option<bool> = None;
            let window = CreateWindowExW(
                WS_EX_APPWINDOW | WS_EX_CONTROLPARENT,
                class.as_ptr(),
                wide(prompt.title).as_ptr(),
                WS_CAPTION | WS_SYSMENU,
                work.left + (work.right - work.left - width) / 2,
                work.top + (work.bottom - work.top - height) / 2,
                width,
                height,
                null_mut(),
                null_mut(),
                instance,
                (&mut decision as *mut Option<bool>).cast(),
            );
            if window.is_null() {
                return Err(unavailable());
            }
            let mut bounds = RECT::default();
            GetClientRect(window, &mut bounds);
            let body = prompt.body.replace('\n', "\r\n");
            let text = control(
                window,
                instance,
                "EDIT",
                &body,
                12,
                12,
                bounds.right - 24,
                bounds.bottom - 72,
                0,
                WS_BORDER | WS_VSCROLL | WS_TABSTOP | ES_MULTILINE as u32 | ES_READONLY as u32,
            );
            let deny = control(
                window,
                instance,
                "BUTTON",
                prompt.cancel,
                bounds.right - 118,
                bounds.bottom - 48,
                104,
                32,
                CANCEL,
                WS_TABSTOP,
            );
            let allow = control(
                window,
                instance,
                "BUTTON",
                prompt.approve,
                bounds.right - 302,
                bounds.bottom - 48,
                168,
                32,
                APPROVE,
                WS_TABSTOP,
            );
            if [text, deny, allow].iter().any(|control| control.is_null()) {
                DestroyWindow(window);
                return Err(unavailable());
            }
            ShowWindow(window, SW_SHOWNOACTIVATE);
            let end = Instant::now() + timeout;
            let mut message = MSG::default();
            while IsWindow(window) != 0 && !disconnected() && Instant::now() < end {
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
            if disconnected() {
                return Err(cancelled());
            }
            match decision {
                Some(true) => Ok(()),
                Some(false) => Err(Failure::new(
                    "APPROVAL_DECLINED",
                    "The user did not authorize the operation.",
                )),
                None if Instant::now() >= end => Err(Failure::new(
                    "APPROVAL_EXPIRED",
                    "The confirmation expired. Review the operation again.",
                )),
                None => Err(cancelled()),
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    unsafe fn control(
        window: HWND,
        instance: HINSTANCE,
        class: &str,
        caption: &str,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        id: usize,
        style: u32,
    ) -> HWND {
        unsafe {
            let child = CreateWindowExW(
                0,
                wide(class).as_ptr(),
                wide(caption).as_ptr(),
                WS_CHILD | WS_VISIBLE | style,
                x,
                y,
                width,
                height,
                window,
                id as HMENU,
                instance,
                null(),
            );
            if !child.is_null() {
                SendMessageW(
                    child,
                    WM_SETFONT,
                    GetStockObject(DEFAULT_GUI_FONT) as usize,
                    1,
                );
            }
            child
        }
    }
}
