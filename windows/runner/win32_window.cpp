#include "win32_window.h"

#include <commctrl.h>
#include <dwmapi.h>
#include <flutter_windows.h>
#include <windowsx.h>

#include <algorithm>
#include <cstdlib>

#include "resource.h"

namespace {

/// Window attribute that enables dark mode window decorations.
///
/// Redefined in case the developer's machine has a Windows SDK older than
/// version 10.0.22000.0.
/// See: https://docs.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

// The number of Win32Window objects that currently exist.
static int g_active_window_count = 0;

using EnableNonClientDpiScaling = BOOL __stdcall(HWND hwnd);

// Scale helper to convert logical scaler values to physical using passed in
// scale factor
int Scale(int source, double scale_factor) {
  return static_cast<int>(source * scale_factor);
}

void DisableDwmBorder(HWND window) {
  // Numeric values keep this compatible with older Windows SDK headers.
  constexpr DWORD kWindowBorderColor = 34;
  constexpr COLORREF kColorNone = 0xFFFFFFFE;
  DwmSetWindowAttribute(
      window, static_cast<DWMWINDOWATTRIBUTE>(kWindowBorderColor),
      &kColorNone, sizeof(kColorNone));
}

int GetResizeMargin(HWND window) {
  const UINT dpi = FlutterDesktopGetDpiForHWND(window);
  return GetSystemMetricsForDpi(SM_CXSIZEFRAME, dpi) +
         GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
}

LRESULT HitTestCustomFrame(HWND window, LPARAM lparam, bool fullscreen) {
  if (fullscreen || GetProp(window, L"StreamPathTaskLocked")) return HTCLIENT;
  POINT point = {GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
  ScreenToClient(window, &point);
  RECT client_rect{};
  GetClientRect(window, &client_rect);

  if (!IsZoomed(window)) {
    const int margin = GetResizeMargin(window);
    const bool left = point.x < margin;
    const bool right = point.x >= client_rect.right - margin;
    const bool top = point.y < margin;
    const bool bottom = point.y >= client_rect.bottom - margin;
    if (top && left) return HTTOPLEFT;
    if (top && right) return HTTOPRIGHT;
    if (bottom && left) return HTBOTTOMLEFT;
    if (bottom && right) return HTBOTTOMRIGHT;
    if (top) return HTTOP;
    if (bottom) return HTBOTTOM;
    if (left) return HTLEFT;
    if (right) return HTRIGHT;
  }

  const UINT dpi = FlutterDesktopGetDpiForHWND(window);
  const int title_bar_height = MulDiv(32, dpi, 96);
  const int window_controls_width = MulDiv(46 * 4, dpi, 96);
  if (point.y < title_bar_height &&
      point.x < client_rect.right - window_controls_width) {
    return HTCAPTION;
  }
  return HTCLIENT;
}

constexpr UINT_PTR kFlutterViewSubclassId = 1;

bool IsAltF4(UINT message, WPARAM key, LPARAM flags) {
  return message == WM_SYSKEYDOWN && key == VK_F4 && (flags & (1L << 29));
}

void ShowWindowMenu(HWND window, POINT point) {
  const HMENU menu = GetSystemMenu(window, FALSE);
  const UINT command = TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, point.x, point.y, 0, window, nullptr);
  if (command == SC_CLOSE) {
    PostMessage(window, Win32Window::kExplicitClose, 0, 0);
  } else if (command != 0) {
    PostMessage(window, WM_SYSCOMMAND, command, 0);
  }
}

LRESULT CALLBACK FlutterViewSubclassProc(HWND window,
                                         UINT message,
                                         WPARAM wparam,
                                         LPARAM lparam,
                                         UINT_PTR subclass_id,
                                         DWORD_PTR ref_data) {
  auto* host = reinterpret_cast<Win32Window*>(ref_data);
  if (host != nullptr && IsAltF4(message, wparam, lparam)) {
    PostMessage(host->GetHandle(), Win32Window::kExplicitClose, 0, 0);
    return 0;
  }
  if (message == WM_SYSKEYDOWN && wparam == VK_SPACE && host != nullptr &&
      !host->IsFullscreen()) {
    SendMessage(host->GetHandle(), WM_SYSCOMMAND, SC_KEYMENU, VK_SPACE);
    return 0;
  } else if (message == WM_NCHITTEST && host != nullptr && host->GetHandle() != nullptr) {
    const LRESULT result = HitTestCustomFrame(host->GetHandle(), lparam, host->IsFullscreen());
    if (result != HTCLIENT) {
      return HTTRANSPARENT;
    }
  } else if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(window, FlutterViewSubclassProc, subclass_id);
  }
  return DefSubclassProc(window, message, wparam, lparam);
}

// Dynamically loads the |EnableNonClientDpiScaling| from the User32 module.
// This API is only needed for PerMonitor V1 awareness mode.
void EnableFullDpiSupportIfAvailable(HWND hwnd) {
  HMODULE user32_module = LoadLibraryA("User32.dll");
  if (!user32_module) {
    return;
  }
  auto enable_non_client_dpi_scaling =
      reinterpret_cast<EnableNonClientDpiScaling*>(
          GetProcAddress(user32_module, "EnableNonClientDpiScaling"));
  if (enable_non_client_dpi_scaling != nullptr) {
    enable_non_client_dpi_scaling(hwnd);
  }
  FreeLibrary(user32_module);
}

}  // namespace

// Manages the Win32Window's window class registration.
class WindowClassRegistrar {
 public:
  ~WindowClassRegistrar() = default;

  // Returns the singleton registrar instance.
  static WindowClassRegistrar* GetInstance() {
    if (!instance_) {
      instance_ = new WindowClassRegistrar();
    }
    return instance_;
  }

  // Returns the name of the window class, registering the class if it hasn't
  // previously been registered.
  const wchar_t* GetWindowClass();

  // Unregisters the window class. Should only be called if there are no
  // instances of the window.
  void UnregisterWindowClass();

 private:
  WindowClassRegistrar() = default;

  static WindowClassRegistrar* instance_;

  bool class_registered_ = false;
};

WindowClassRegistrar* WindowClassRegistrar::instance_ = nullptr;

const wchar_t* WindowClassRegistrar::GetWindowClass() {
  if (!class_registered_) {
    WNDCLASS window_class{};
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.lpszClassName = Win32Window::kWindowClassName;
    // 保留自绘窗口的系统阴影。
    window_class.style = CS_HREDRAW | CS_VREDRAW | CS_DROPSHADOW;
    window_class.cbClsExtra = 0;
    window_class.cbWndExtra = 0;
    window_class.hInstance = GetModuleHandle(nullptr);
    window_class.hIcon =
        LoadIcon(window_class.hInstance, MAKEINTRESOURCE(IDI_APP_ICON));
    window_class.hbrBackground = 0;
    window_class.lpszMenuName = nullptr;
    window_class.lpfnWndProc = Win32Window::WndProc;
    RegisterClass(&window_class);
    class_registered_ = true;
  }
  return Win32Window::kWindowClassName;
}

void WindowClassRegistrar::UnregisterWindowClass() {
  UnregisterClass(Win32Window::kWindowClassName, nullptr);
  class_registered_ = false;
}

Win32Window::Win32Window() {
  ++g_active_window_count;
}

Win32Window::~Win32Window() {
  --g_active_window_count;
  Destroy();
}

bool Win32Window::Create(const std::wstring& title,
                         const Point& origin,
                         const Size& size) {
  Destroy();

  const wchar_t* window_class =
      WindowClassRegistrar::GetInstance()->GetWindowClass();

  const POINT target_point = {static_cast<LONG>(origin.x),
                              static_cast<LONG>(origin.y)};
  HMONITOR monitor = MonitorFromPoint(target_point, MONITOR_DEFAULTTONEAREST);
  UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  double scale_factor = dpi / 96.0;
  MONITORINFO monitor_info{sizeof(MONITORINFO)};
  if (!GetMonitorInfo(monitor, &monitor_info)) return false;
  const RECT work = monitor_info.rcWork;
  const int width = std::min(Scale(size.width, scale_factor),
                            static_cast<int>(work.right - work.left));
  const int height = std::min(Scale(size.height, scale_factor),
                             static_cast<int>(work.bottom - work.top));
  const int x = work.left + (work.right - work.left - width) / 2;
  const int y = work.top + (work.bottom - work.top - height) / 2;

  // 保留标准窗口的合成动画，标题栏仍由 WM_NCCALCSIZE 与 Flutter 绘制。
  HWND window = CreateWindow(
      window_class, title.c_str(), WS_OVERLAPPEDWINDOW,
      x, y, width, height,
      nullptr, nullptr, GetModuleHandle(nullptr), this);

  if (!window) {
    return false;
  }

  // 系统菜单沿用原对象，Caption 样式保留合成动画，按钮由 Flutter 绘制。
  GetSystemMenu(window, FALSE);
  SetWindowLongPtr(window, GWL_STYLE,
                   GetWindowLongPtr(window, GWL_STYLE) & ~WS_SYSMENU);
  SetWindowPos(window, nullptr, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                   SWP_FRAMECHANGED);
  UpdateTheme(window);
  DisableDwmBorder(window);

  // Windows 11 does not round corners of caption-less windows by default;
  // request rounded corners explicitly. Older systems ignore this attribute.
  constexpr DWORD kWindowCornerPreference = 33;
  constexpr INT kCornerRound = 2;
  DwmSetWindowAttribute(window,
                        static_cast<DWMWINDOWATTRIBUTE>(kWindowCornerPreference),
                        &kCornerRound, sizeof(kCornerRound));

  return OnCreate();
}

bool Win32Window::Show() {
  first_frame_ready_ = true;
  // 系统 Acrylic 在窗口入场动画期间会短暂透出未模糊的桌面。
  constexpr auto kBackdropType = static_cast<DWMWINDOWATTRIBUTE>(38);
  constexpr int kAcrylic = 3;
  int backdrop = 0;
  BOOL disable = TRUE;
  const bool restore_transitions =
      SUCCEEDED(DwmGetWindowAttribute(window_handle_, kBackdropType,
                                      &backdrop, sizeof(backdrop))) &&
      backdrop == kAcrylic &&
      SUCCEEDED(DwmSetWindowAttribute(window_handle_, DWMWA_TRANSITIONS_FORCEDISABLED,
                                      &disable, sizeof(disable)));
  const bool shown = ShowWindow(window_handle_, SW_SHOWNORMAL);
  if (restore_transitions) {
    disable = FALSE;
    DwmSetWindowAttribute(window_handle_, DWMWA_TRANSITIONS_FORCEDISABLED,
                          &disable, sizeof(disable));
  }
  if (activation_pending_) RequestActivation();
  return shown;
}

void Win32Window::RequestActivation() {
  if (!first_frame_ready_) {
    activation_pending_ = true;
    return;
  }
  activation_pending_ = false;
  if (IsIconic(window_handle_)) ShowWindow(window_handle_, SW_RESTORE);
  if (!IsWindowVisible(window_handle_)) ShowWindow(window_handle_, SW_SHOWNORMAL);
  constexpr UINT flags = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE;
  SetWindowPos(window_handle_, HWND_TOPMOST, 0, 0, 0, 0, flags);
  SetForegroundWindow(window_handle_);
  SetWindowPos(window_handle_, HWND_NOTOPMOST, 0, 0, 0, 0, flags);
}

// static
LRESULT CALLBACK Win32Window::WndProc(HWND const window,
                                      UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto window_struct = reinterpret_cast<CREATESTRUCT*>(lparam);
    SetWindowLongPtr(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(window_struct->lpCreateParams));

    auto that = static_cast<Win32Window*>(window_struct->lpCreateParams);
    EnableFullDpiSupportIfAvailable(window);
    that->window_handle_ = window;
  } else if (Win32Window* that = GetThisFromHandle(window)) {
    return that->MessageHandler(window, message, wparam, lparam);
  }

  return DefWindowProc(window, message, wparam, lparam);
}

namespace {

bool IsResizeHitCode(int hit_code) {
  switch (hit_code) {
    case HTLEFT:
    case HTRIGHT:
    case HTTOP:
    case HTBOTTOM:
    case HTTOPLEFT:
    case HTTOPRIGHT:
    case HTBOTTOMLEFT:
    case HTBOTTOMRIGHT:
      return true;
    default:
      return false;
  }
}

}  // namespace

void Win32Window::BeginDrag(HWND window, int hit_code, POINT screen_point) {
  const DWORD now = GetTickCount();
  if (hit_code == HTCAPTION && last_click_time_ != 0 &&
      now - last_click_time_ <= GetDoubleClickTime()) {
    const int dx = screen_point.x - last_click_point_.x;
    const int dy = screen_point.y - last_click_point_.y;
    if (std::abs(dx) <= GetSystemMetrics(SM_CXDOUBLECLK) / 2 &&
        std::abs(dy) <= GetSystemMetrics(SM_CYDOUBLECLK) / 2) {
      last_click_time_ = 0;
      SendMessage(window, WM_SYSCOMMAND,
                  IsZoomed(window) ? SC_RESTORE : SC_MAXIMIZE, 0);
      return;
    }
  }
  last_click_time_ = hit_code == HTCAPTION ? now : 0;
  last_click_point_ = screen_point;

  // 拖动最大化窗口时先还原，指针保持在标题栏位置。
  if (hit_code == HTCAPTION && IsZoomed(window)) {
    SendMessage(window, WM_SYSCOMMAND, SC_RESTORE, 0);
    const UINT dpi = FlutterDesktopGetDpiForHWND(window);
    GetWindowRect(window, &drag_bounds_);
    drag_origin_.x =
        drag_bounds_.left + (drag_bounds_.right - drag_bounds_.left) / 2;
    drag_origin_.y = drag_bounds_.top + MulDiv(16, dpi, 96);
  } else {
    GetWindowRect(window, &drag_bounds_);
    drag_origin_ = screen_point;
  }
  drag_hit_ = hit_code;
  drag_moved_ = false;
  drag_active_ = true;
  SetCapture(window);
}

void Win32Window::UpdateDrag(HWND window, POINT screen_point) {
  if (!drag_active_) return;
  const int dx = screen_point.x - drag_origin_.x;
  const int dy = screen_point.y - drag_origin_.y;
  if (dx != 0 || dy != 0) drag_moved_ = true;
  if (drag_hit_ == HTCAPTION) {
    SetWindowPos(window, nullptr, drag_bounds_.left + dx, drag_bounds_.top + dy,
                 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
    return;
  }
  RECT bounds = drag_bounds_;
  if (drag_hit_ == HTLEFT || drag_hit_ == HTTOPLEFT ||
      drag_hit_ == HTBOTTOMLEFT) {
    bounds.left += dx;
  }
  if (drag_hit_ == HTRIGHT || drag_hit_ == HTTOPRIGHT ||
      drag_hit_ == HTBOTTOMRIGHT) {
    bounds.right += dx;
  }
  if (drag_hit_ == HTTOP || drag_hit_ == HTTOPLEFT ||
      drag_hit_ == HTTOPRIGHT) {
    bounds.top += dy;
  }
  if (drag_hit_ == HTBOTTOM || drag_hit_ == HTBOTTOMLEFT ||
      drag_hit_ == HTBOTTOMRIGHT) {
    bounds.bottom += dy;
  }
  const UINT dpi = FlutterDesktopGetDpiForHWND(window);
  const int min_width = GetSystemMetricsForDpi(SM_CXMINTRACK, dpi);
  const int min_height = GetSystemMetricsForDpi(SM_CYMINTRACK, dpi);
  if (bounds.right - bounds.left < min_width) {
    if (drag_hit_ == HTLEFT || drag_hit_ == HTTOPLEFT ||
        drag_hit_ == HTBOTTOMLEFT) {
      bounds.left = bounds.right - min_width;
    } else {
      bounds.right = bounds.left + min_width;
    }
  }
  if (bounds.bottom - bounds.top < min_height) {
    if (drag_hit_ == HTTOP || drag_hit_ == HTTOPLEFT ||
        drag_hit_ == HTTOPRIGHT) {
      bounds.top = bounds.bottom - min_height;
    } else {
      bounds.bottom = bounds.top + min_height;
    }
  }
  SetWindowPos(window, nullptr, bounds.left, bounds.top,
               bounds.right - bounds.left, bounds.bottom - bounds.top,
               SWP_NOZORDER | SWP_NOACTIVATE);
}

void Win32Window::EndDrag(HWND window) {
  if (!drag_active_) return;
  drag_active_ = false;
  drag_hit_ = 0;
  if (drag_moved_) last_click_time_ = 0;
  drag_moved_ = false;
  if (GetCapture() == window) ReleaseCapture();
}

LRESULT
Win32Window::MessageHandler(HWND hwnd,
                            UINT const message,
                            WPARAM const wparam,
                            LPARAM const lparam) noexcept {
  if (GetProp(hwnd, L"StreamPathTaskLocked")) {
    if (message == WM_WINDOWPOSCHANGING) {
      auto* position = reinterpret_cast<WINDOWPOS*>(lparam);
      position->flags |= SWP_NOMOVE | SWP_NOSIZE;
    }
    if (message == WM_SYSCOMMAND) {
      const WPARAM command = wparam & 0xFFF0;
      if (command == SC_MOVE || command == SC_SIZE || command == SC_MINIMIZE ||
          command == SC_MAXIMIZE || command == SC_RESTORE || command == SC_KEYMENU) return 0;
    }
    if (message == WM_NCHITTEST) return HTCLIENT;
    if (message == WM_NCLBUTTONDBLCLK || message == WM_NCRBUTTONUP) return 0;
  }
  switch (message) {
    case WM_SYSKEYDOWN:
      if (IsAltF4(message, wparam, lparam)) {
        PostMessage(hwnd, kExplicitClose, 0, 0);
        return 0;
      }
      break;

    case WM_NCCALCSIZE:
      // 最大化的系统边框位于屏幕外，客户区只覆盖可见区域。
      if (wparam && IsZoomed(hwnd)) {
        MONITORINFO monitor{sizeof(MONITORINFO)};
        if (GetMonitorInfo(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
                           &monitor)) {
          auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
          params->rgrc[0] = IsFullscreen() ? monitor.rcMonitor : monitor.rcWork;
        }
      }
      return 0;

    case WM_NCPAINT:
      // 非客户区由自绘框架与 DWM 合成，避免默认框架参与重绘。
      return 0;

    case WM_NCACTIVATE: {
      // WM_SETREDRAW(TRUE) 会让隐藏窗口重新可见。
      if (!IsWindowVisible(hwnd)) {
        return DefWindowProc(hwnd, message, wparam, static_cast<LPARAM>(-1));
      }
      // 暂停窗口绘制，让默认过程更新 DWM 激活状态但不把默认框架画到窗口上。
      SendMessage(hwnd, WM_SETREDRAW, FALSE, 0);
      DisableDwmBorder(hwnd);
      const LRESULT nc_activate_result =
          DefWindowProc(hwnd, message, wparam, static_cast<LPARAM>(-1));
      SendMessage(hwnd, WM_SETREDRAW, TRUE, 0);
      RedrawWindow(hwnd, nullptr, nullptr,
                   RDW_INVALIDATE | RDW_UPDATENOW | RDW_ALLCHILDREN);
      return nc_activate_result;
    }

    case WM_NCHITTEST:
      // Preserve native resize, drag and double-click maximize semantics.
      return HitTestCustomFrame(hwnd, lparam, IsFullscreen());

    case WM_NCLBUTTONDOWN: {
      // 自接管拖动／缩放，避免系统 move/size 循环绘制默认非客户区框架。
      const int hit_code = static_cast<int>(wparam);
      if (hit_code == HTCAPTION || IsResizeHitCode(hit_code)) {
        POINT point{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
        BeginDrag(hwnd, hit_code, point);
        return 0;
      }
      break;
    }

    case WM_MOUSEMOVE:
      if (drag_active_) {
        POINT point{};
        GetCursorPos(&point);
        UpdateDrag(hwnd, point);
        return 0;
      }
      break;

    case WM_LBUTTONUP:
      if (drag_active_) {
        EndDrag(hwnd);
        return 0;
      }
      break;

    case WM_CAPTURECHANGED:
      if (drag_active_) {
        drag_active_ = false;
        drag_hit_ = 0;
        drag_moved_ = false;
      }
      break;

    case WM_NCLBUTTONDBLCLK:
      // 双击标题栏切换最大化／还原，阻止系统再次进入 move 循环。
      if (wparam == HTCAPTION) {
        SendMessage(hwnd, WM_SYSCOMMAND,
                    IsZoomed(hwnd) ? SC_RESTORE : SC_MAXIMIZE, 0);
        return 0;
      }
      break;

    case WM_SYSCOMMAND:
      if (!IsFullscreen() && (wparam & 0xFFF0) == SC_KEYMENU &&
          lparam == VK_SPACE) {
        RECT bounds{};
        GetWindowRect(hwnd, &bounds);
        const int title_height = MulDiv(32, FlutterDesktopGetDpiForHWND(hwnd), 96);
        ShowWindowMenu(hwnd, {bounds.left, bounds.top + title_height});
        return 0;
      }
      break;

    case WM_NCRBUTTONUP:
      if (!IsFullscreen() && (wparam == HTCAPTION ||
          (GetPropW(hwnd, L"StreamPathMpvActive") &&
           (wparam == HTTOP || wparam == HTTOPLEFT || wparam == HTTOPRIGHT)))) {
        ShowWindowMenu(hwnd, {GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)});
        return 0;
      }
      break;

    case WM_DESTROY:
      window_handle_ = nullptr;
      Destroy();
      if (quit_on_close_) {
        PostQuitMessage(0);
      }
      return 0;

    case WM_DPICHANGED: {
      auto newRectSize = reinterpret_cast<RECT*>(lparam);
      MONITORINFO monitor{sizeof(MONITORINFO)};
      if (IsFullscreen() && GetMonitorInfo(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &monitor)) {
        newRectSize = &monitor.rcMonitor;
      }
      LONG newWidth = newRectSize->right - newRectSize->left;
      LONG newHeight = newRectSize->bottom - newRectSize->top;

      SetWindowPos(hwnd, nullptr, newRectSize->left, newRectSize->top, newWidth,
                   newHeight, SWP_NOZORDER | SWP_NOACTIVATE);

      return 0;
    }
    case WM_GETMINMAXINFO: {
      // 最大化使用工作区，全屏使用整个显示器。
      auto* min_max_info = reinterpret_cast<MINMAXINFO*>(lparam);
      MONITORINFO monitor_info{};
      monitor_info.cbSize = sizeof(MONITORINFO);
      if (::GetMonitorInfo(
              ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
              &monitor_info)) {
        const RECT bounds = IsFullscreen() ? monitor_info.rcMonitor : monitor_info.rcWork;
        min_max_info->ptMaxPosition.x = bounds.left - monitor_info.rcMonitor.left;
        min_max_info->ptMaxPosition.y = bounds.top - monitor_info.rcMonitor.top;
        min_max_info->ptMaxSize.x = bounds.right - bounds.left;
        min_max_info->ptMaxSize.y = bounds.bottom - bounds.top;
      }
      return 0;
    }
    case WM_SIZE: {
      // 最小化时保留内容尺寸，恢复后再同步客户区。
      if (wparam == SIZE_MINIMIZED) return 0;
      RECT rect = GetClientArea();
      if (child_content_ != nullptr) {
        // Size and position the child window.
        MoveWindow(child_content_, rect.left, rect.top, rect.right - rect.left,
                   rect.bottom - rect.top, TRUE);
      }
      return 0;
    }

    case WM_ACTIVATE:
      if (LOWORD(wparam) != WA_INACTIVE && child_content_ != nullptr) {
        SetFocus(child_content_);
      }
      return 0;

    case WM_DWMCOLORIZATIONCOLORCHANGED:
      UpdateTheme(hwnd);
      return 0;
  }

  return DefWindowProc(window_handle_, message, wparam, lparam);
}

void Win32Window::Destroy() {
  OnDestroy();

  if (window_handle_) {
    DestroyWindow(window_handle_);
    window_handle_ = nullptr;
  }
  if (g_active_window_count == 0) {
    WindowClassRegistrar::GetInstance()->UnregisterWindowClass();
  }
}

Win32Window* Win32Window::GetThisFromHandle(HWND const window) noexcept {
  return reinterpret_cast<Win32Window*>(
      GetWindowLongPtr(window, GWLP_USERDATA));
}

void Win32Window::SetChildContent(HWND content) {
  child_content_ = content;
  SetParent(content, window_handle_);
  SetWindowSubclass(content, FlutterViewSubclassProc, kFlutterViewSubclassId,
                    reinterpret_cast<DWORD_PTR>(this));
  RECT frame = GetClientArea();

  MoveWindow(content, frame.left, frame.top, frame.right - frame.left,
             frame.bottom - frame.top, true);

  SetFocus(child_content_);
}

RECT Win32Window::GetClientArea() {
  RECT frame;
  GetClientRect(window_handle_, &frame);
  return frame;
}

HWND Win32Window::GetHandle() {
  return window_handle_;
}

void Win32Window::SetQuitOnClose(bool quit_on_close) {
  quit_on_close_ = quit_on_close;
}

bool Win32Window::OnCreate() {
  // No-op; provided for subclasses.
  return true;
}

void Win32Window::OnDestroy() {
  // No-op; provided for subclasses.
}

void Win32Window::UpdateTheme(HWND const window) {
  // 界面固定使用深色主题，原生窗口装饰不跟随系统明暗模式。
  BOOL enable_dark_mode = TRUE;
  DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                        &enable_dark_mode, sizeof(enable_dark_mode));
}



