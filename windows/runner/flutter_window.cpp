#include "flutter_window.h"

#include <windows.h>
#include <commctrl.h>
#include <dwrite.h>
#include <dwmapi.h>
#include <optional>
#include <shellapi.h>
#include <shobjidl.h>
#include <windowsx.h>
#include <winternl.h>
#include <wrl/client.h>
#include <flutter/method_result_functions.h>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "utils.h"

namespace {

constexpr UINT kTrayCallback = WM_APP + 64;
constexpr UINT kCloseApproved = WM_APP + 61;
constexpr UINT kCloseFailed = WM_APP + 62;
constexpr UINT_PTR kCloseDeadlineTimer = 0x5350434C;
constexpr UINT kTrayIconId = 1;
constexpr UINT kTrayOpen = 1;
constexpr UINT kTrayScan = 2;
constexpr UINT kTrayExit = 3;
constexpr UINT kTrayFastScan = 4;
constexpr UINT kTraySettings = 5;
constexpr COLORREF kTrayMenuSurface = RGB(18, 25, 34);
constexpr COLORREF kTrayMenuHover = RGB(38, 49, 62);
constexpr COLORREF kTrayMenuText = RGB(231, 237, 245);
constexpr COLORREF kTrayMenuDisabledText = RGB(123, 134, 147);
constexpr UINT kTrayVisibilityFlags =
    SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE;

NOTIFYICONDATAW TrayIconData(HWND window) {
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window;
  data.uID = kTrayIconId;
  return data;
}

struct TrayMenuStyle {
  HFONT font;
  UINT dpi;
};

void FillTrayMenuFrame(HWND hwnd, HDC dc) {
  RECT bounds{}, client{};
  GetWindowRect(hwnd, &bounds);
  GetClientRect(hwnd, &client);
  MapWindowPoints(hwnd, nullptr, reinterpret_cast<POINT*>(&client), 2);
  OffsetRect(&client, -bounds.left, -bounds.top);
  OffsetRect(&bounds, -bounds.left, -bounds.top);
  const int saved = SaveDC(dc);
  ExcludeClipRect(dc, client.left, client.top, client.right, client.bottom);
  SetDCBrushColor(dc, kTrayMenuSurface);
  FillRect(dc, &bounds, static_cast<HBRUSH>(GetStockObject(DC_BRUSH)));
  RestoreDC(dc, saved);
}

LRESULT CALLBACK PaintTrayMenuFrame(HWND hwnd, UINT message, WPARAM wparam,
                                   LPARAM lparam, UINT_PTR id, DWORD_PTR) {
  if (message == WM_NCPAINT) {
    if (const HDC dc = GetWindowDC(hwnd)) {
      FillTrayMenuFrame(hwnd, dc);
      ReleaseDC(hwnd, dc);
      return 0;
    }
  } else if (message == WM_PRINT && (lparam & PRF_NONCLIENT)) {
    // 菜单展开动画会先在离屏设备上下文中绘制整窗。
    const LRESULT result = DefSubclassProc(hwnd, message, wparam, lparam);
    FillTrayMenuFrame(hwnd, reinterpret_cast<HDC>(wparam));
    return result;
  }
  if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, PaintTrayMenuFrame, id);
  }
  return DefSubclassProc(hwnd, message, wparam, lparam);
}

LRESULT CALLBACK AttachTrayMenuFrame(int code, WPARAM wparam, LPARAM lparam) {
  if (code == HCBT_CREATEWND) {
    const auto hwnd = reinterpret_cast<HWND>(wparam);
    constexpr ULONG_PTR kMenuWindowClass = 32768;
    if (GetClassLongPtrW(hwnd, GCW_ATOM) == kMenuWindowClass) {
      SetWindowSubclass(hwnd, PaintTrayMenuFrame, 1, 0);
    }
  }
  return CallNextHookEx(nullptr, code, wparam, lparam);
}

LRESULT CALLBACK DrawTrayMenu(HWND hwnd, UINT message, WPARAM wparam,
                             LPARAM lparam, UINT_PTR id, DWORD_PTR data) {
  const auto& style = *reinterpret_cast<const TrayMenuStyle*>(data);
  const int padding = MulDiv(14, style.dpi, 96);
  if (message == WM_MEASUREITEM) {
    auto* item = reinterpret_cast<MEASUREITEMSTRUCT*>(lparam);
    if (item->CtlType == ODT_MENU) {
      const auto* label = reinterpret_cast<const wchar_t*>(item->itemData);
      if (!label) {
        item->itemWidth = 0;
        item->itemHeight = MulDiv(8, style.dpi, 96);
      } else {
        const HDC dc = GetDC(hwnd);
        const HGDIOBJ old = SelectObject(dc, style.font);
        SIZE size{};
        GetTextExtentPoint32W(dc, label, lstrlenW(label), &size);
        SelectObject(dc, old);
        ReleaseDC(hwnd, dc);
        item->itemWidth = size.cx + padding * 2;
        item->itemHeight = std::max<int>(size.cy + MulDiv(8, style.dpi, 96),
                                         MulDiv(29, style.dpi, 96));
      }
      return TRUE;
    }
  } else if (message == WM_DRAWITEM) {
    const auto* item = reinterpret_cast<const DRAWITEMSTRUCT*>(lparam);
    if (item->CtlType == ODT_MENU) {
      const auto* label = reinterpret_cast<const wchar_t*>(item->itemData);
      const bool disabled = (item->itemState & (ODS_DISABLED | ODS_GRAYED)) != 0;
      const bool selected = label && !disabled && (item->itemState & ODS_SELECTED);
      const HDC dc = item->hDC;
      const int saved = SaveDC(dc);
      const auto brush = static_cast<HBRUSH>(GetStockObject(DC_BRUSH));
      RECT row = item->rcItem;
      SetDCBrushColor(dc, selected ? kTrayMenuHover : kTrayMenuSurface);
      FillRect(dc, &row, brush);
      row.left += padding;
      row.right -= padding;
      if (label) {
        SelectObject(dc, style.font);
        SetTextColor(dc, disabled ? kTrayMenuDisabledText : kTrayMenuText);
        SetBkMode(dc, TRANSPARENT);
        DrawTextW(dc, label, -1, &row, DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
      } else {
        row.top = (row.top + row.bottom) / 2;
        row.bottom = row.top + std::max(1, MulDiv(1, style.dpi, 96));
        SetDCBrushColor(dc, RGB(54, 65, 78));
        FillRect(dc, &row, brush);
      }
      RestoreDC(dc, saved);
      return TRUE;
    }
  }
  if (message == WM_NCDESTROY) RemoveWindowSubclass(hwnd, DrawTrayMenu, id);
  return DefSubclassProc(hwnd, message, wparam, lparam);
}

std::optional<std::string> ReadFontFamilyName(IDWriteFontFamily* family) {
  Microsoft::WRL::ComPtr<IDWriteLocalizedStrings> names;
  if (FAILED(family->GetFamilyNames(&names))) return std::nullopt;
  UINT32 index;
  BOOL has_english;
  if (FAILED(names->FindLocaleName(L"en-us", &index, &has_english))) {
    return std::nullopt;
  }
  if (!has_english) index = 0;
  UINT32 length;
  if (FAILED(names->GetStringLength(index, &length))) return std::nullopt;
  std::wstring name(length + 1, L'\0');
  if (FAILED(names->GetString(index, name.data(), length + 1))) {
    return std::nullopt;
  }
  return Utf8FromUtf16(name.c_str());
}

std::optional<flutter::EncodableList> ReadInstalledFontFamilies(
    IDWriteFontCollection* collection) {
  flutter::EncodableList families;
  const UINT32 count = collection->GetFontFamilyCount();
  families.reserve(count);
  for (UINT32 index = 0; index < count; ++index) {
    Microsoft::WRL::ComPtr<IDWriteFontFamily> family;
    if (FAILED(collection->GetFontFamily(index, &family))) return std::nullopt;
    const auto name = ReadFontFamilyName(family.Get());
    if (!name) return std::nullopt;
    families.emplace_back(*name);
  }
  return families;
}

HRESULT ResolveFontFamily(IDWriteFactory* factory,
                          IDWriteFontCollection* collection,
                          const std::wstring& name,
                          IDWriteFontFamily** family) {
  UINT32 index;
  BOOL exists;
  const HRESULT lookup = collection->FindFamilyName(name.c_str(), &index, &exists);
  if (FAILED(lookup)) return lookup;
  if (exists) return collection->GetFontFamily(index, family);
  if (name.size() >= LF_FACESIZE) return DWRITE_E_NOFONT;

  // 旧设置可存储 GDI 的字重名称，例如「苹方 常规」。
  LOGFONTW legacy{};
  legacy.lfCharSet = DEFAULT_CHARSET;
  wcscpy_s(legacy.lfFaceName, name.c_str());
  Microsoft::WRL::ComPtr<IDWriteGdiInterop> interop;
  const HRESULT setup = factory->GetGdiInterop(&interop);
  if (FAILED(setup)) return setup;
  Microsoft::WRL::ComPtr<IDWriteFont> font;
  const HRESULT match = interop->CreateFontFromLOGFONT(&legacy, &font);
  if (FAILED(match)) return match;
  return font->GetFontFamily(family);
}

struct WindowsVersion {
  DWORD major = 0;
  DWORD minor = 0;
  DWORD build = 0;
};

WindowsVersion ReadWindowsVersion() {
  RTL_OSVERSIONINFOW version = {};
  version.dwOSVersionInfoSize = sizeof(version);
  const HMODULE ntdll = ::GetModuleHandleW(L"ntdll.dll");
  if (ntdll == nullptr) {
    return {};
  }
  using RtlGetVersionFunction = LONG(WINAPI*)(RTL_OSVERSIONINFOW*);
  const auto rtl_get_version = reinterpret_cast<RtlGetVersionFunction>(
      ::GetProcAddress(ntdll, "RtlGetVersion"));
  if (rtl_get_version == nullptr || rtl_get_version(&version) != 0) {
    return {};
  }
  return {version.dwMajorVersion, version.dwMinorVersion,
          version.dwBuildNumber};
}

bool ReadTransparencyEnabled() {
  DWORD enabled = 1;
  DWORD size = sizeof(enabled);
  const LSTATUS status = ::RegGetValueW(
      HKEY_CURRENT_USER,
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
      L"EnableTransparency", RRF_RT_REG_DWORD, nullptr, &enabled, &size);
  return status == ERROR_SUCCESS ? enabled != 0 : true;
}

bool ReadHighContrastEnabled() {
  HIGHCONTRASTW high_contrast = {};
  high_contrast.cbSize = sizeof(high_contrast);
  if (!::SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(high_contrast),
                               &high_contrast, 0)) {
    return false;
  }
  return (high_contrast.dwFlags & HCF_HIGHCONTRASTON) != 0;
}

flutter::EncodableValue ReadWindowCapabilities(HWND window) {
  const WindowsVersion version = ReadWindowsVersion();
  BOOL composition_enabled = FALSE;
  const bool composition_available =
      SUCCEEDED(::DwmIsCompositionEnabled(&composition_enabled)) &&
      composition_enabled != FALSE;

  constexpr DWORD kSystemBackdropType = 38;
  INT system_backdrop_type = 0;
  if (version.major >= 10 && version.build >= 22523) {
    ::DwmGetWindowAttribute(
        window, static_cast<DWMWINDOWATTRIBUTE>(kSystemBackdropType),
        &system_backdrop_type, sizeof(system_backdrop_type));
  }

  flutter::EncodableMap capabilities;
  capabilities[flutter::EncodableValue("platformSupported")] =
      flutter::EncodableValue(true);
  capabilities[flutter::EncodableValue("versionMajor")] =
      flutter::EncodableValue(static_cast<int32_t>(version.major));
  capabilities[flutter::EncodableValue("versionMinor")] =
      flutter::EncodableValue(static_cast<int32_t>(version.minor));
  capabilities[flutter::EncodableValue("buildNumber")] =
      flutter::EncodableValue(static_cast<int32_t>(version.build));
  capabilities[flutter::EncodableValue("compositionEnabled")] =
      flutter::EncodableValue(composition_available);
  capabilities[flutter::EncodableValue("transparencyEnabled")] =
      flutter::EncodableValue(ReadTransparencyEnabled());
  capabilities[flutter::EncodableValue("highContrast")] =
      flutter::EncodableValue(ReadHighContrastEnabled());
  capabilities[flutter::EncodableValue("remoteSession")] =
      flutter::EncodableValue(::GetSystemMetrics(SM_REMOTESESSION) != 0);
  capabilities[flutter::EncodableValue("supportsLegacyAcrylic")] =
      flutter::EncodableValue(version.major >= 10 && version.build >= 17134);
  capabilities[flutter::EncodableValue("supportsMica")] =
      flutter::EncodableValue(version.major >= 10 && version.build >= 22000);
  capabilities[flutter::EncodableValue("supportsSystemBackdrop")] =
      flutter::EncodableValue(version.major >= 10 && version.build >= 22523);
  capabilities[flutter::EncodableValue("systemBackdropType")] =
      flutter::EncodableValue(static_cast<int32_t>(system_backdrop_type));
  return flutter::EncodableValue(capabilities);
}

std::wstring Utf16FromUtf8(const std::string& value) {
  if (value.empty()) {
    return {};
  }
  const int length = ::MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
      static_cast<int>(value.size()), nullptr, 0);
  if (length <= 0) {
    return {};
  }
  std::wstring converted(length, L'\0');
  if (::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                            static_cast<int>(value.size()), converted.data(),
                            length) <= 0) {
    return {};
  }
  return converted;
}

enum class PickerKind {
  kDirectory, kImage, kArchive, kMpvScript, kMpvShader, kVideo
};

HRESULT PickPath(HWND owner, const std::wstring& title, PickerKind kind,
                 std::string* selected_path) {
  Microsoft::WRL::ComPtr<IFileOpenDialog> dialog;
  HRESULT result = ::CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                      CLSCTX_INPROC_SERVER,
                                      IID_PPV_ARGS(&dialog));
  if (FAILED(result)) {
    return result;
  }

  FILEOPENDIALOGOPTIONS options = 0;
  result = dialog->GetOptions(&options);
  if (FAILED(result)) {
    return result;
  }
  result = dialog->SetOptions(options | FOS_FORCEFILESYSTEM |
                              FOS_PATHMUSTEXIST |
                              (kind == PickerKind::kDirectory
                                   ? FOS_PICKFOLDERS : FOS_FILEMUSTEXIST));
  if (FAILED(result)) {
    return result;
  }
  COMDLG_FILTERSPEC filter{};
  switch (kind) {
    case PickerKind::kDirectory:
      break;
    case PickerKind::kImage:
      filter = {L"JPG / PNG / WebP / BMP", L"*.jpg;*.jpeg;*.png;*.webp;*.bmp"};
      break;
    case PickerKind::kArchive:
      filter = {L"ZIP", L"*.zip"};
      break;
    case PickerKind::kMpvScript:
      filter = {L"MPV scripts", L"*.lua;*.js;*.lua.disable;*.js.disable"};
      break;
    case PickerKind::kMpvShader:
      filter = {L"MPV shaders", L"*.glsl"};
      break;
    case PickerKind::kVideo:
      filter = {L"Video",
                L"*.mp4;*.mkv;*.avi;*.mov;*.wmv;*.flv;*.webm;"
                L"*.ts;*.m2ts;*.rmvb;*.mpg;*.mpeg;*.3gp"};
      break;
  }
  if (filter.pszSpec != nullptr) {
    result = dialog->SetFileTypes(1, &filter);
    if (FAILED(result)) return result;
  }
  if (!title.empty()) {
    result = dialog->SetTitle(title.c_str());
    if (FAILED(result)) {
      return result;
    }
  }

  result = dialog->Show(owner);
  if (FAILED(result)) {
    return result;
  }

  Microsoft::WRL::ComPtr<IShellItem> item;
  result = dialog->GetResult(&item);
  if (FAILED(result)) {
    return result;
  }
  PWSTR display_name = nullptr;
  result = item->GetDisplayName(SIGDN_FILESYSPATH, &display_name);
  if (FAILED(result)) {
    return result;
  }
  *selected_path = Utf8FromUtf16(display_name);
  ::CoTaskMemFree(display_name);
  return S_OK;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }
  taskbar_created_message_ = RegisterWindowMessageW(L"TaskbarCreated");

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  const HWND flutter_view = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(flutter_view);
  mpv_window_ = std::make_unique<MpvWindowHost>(
      flutter_controller_->engine()->messenger(), GetHandle(), flutter_view,
      [this](bool enabled) { return SetFullscreen(enabled); },
      [this]() { return fullscreen_; });

  // Win+V clipboard history fallback: watch clipboard changes so the Dart
  // side can paste the content into the focused text field even when the
  // key sequence injected by Windows is swallowed by the Flutter engine.
  // (Clipboard history always writes the picked entry back to the clipboard,
  // which fires WM_CLIPBOARDUPDATE.)
  AddClipboardFormatListener(GetHandle());
  clipboard_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "streampath/clipboard",
      &flutter::StandardMethodCodec::GetInstance());
  appearance_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "streampath/appearance",
          &flutter::StandardMethodCodec::GetInstance());
  folder_picker_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "streampath/folder_picker",
          &flutter::StandardMethodCodec::GetInstance());
  folder_picker_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        const auto& method = call.method_name();
        PickerKind kind;
        if (method == "pickDirectory") {
          kind = PickerKind::kDirectory;
        } else if (method == "pickImage") {
          kind = PickerKind::kImage;
        } else if (method == "pickArchive") {
          kind = PickerKind::kArchive;
        } else if (method == "pickMpvScript") {
          kind = PickerKind::kMpvScript;
        } else if (method == "pickMpvShader") {
          kind = PickerKind::kMpvShader;
        } else if (method == "pickVideo") {
          kind = PickerKind::kVideo;
        } else {
          result->NotImplemented();
          return;
        }
        std::string title;
        const auto* arguments =
            std::get_if<flutter::EncodableMap>(call.arguments());
        if (arguments != nullptr) {
          const auto entry =
              arguments->find(flutter::EncodableValue("title"));
          if (entry != arguments->end()) {
            if (const auto* value = std::get_if<std::string>(&entry->second)) {
              title = *value;
            }
          }
        }
        std::string selected_path;
        const HRESULT picker_result =
            PickPath(GetHandle(), Utf16FromUtf8(title), kind, &selected_path);
        if (picker_result == HRESULT_FROM_WIN32(ERROR_CANCELLED)) {
          result->Success();
          return;
        }
        if (FAILED(picker_result)) {
          result->Error("folder_picker_failed",
                        "Windows folder picker failed",
                        flutter::EncodableValue(
                            static_cast<int64_t>(picker_result)));
          return;
        }
        result->Success(flutter::EncodableValue(selected_path));
      });
  appearance_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        const std::string method = call.method_name();

        if (method == "setTaskLocked") {
          const auto* locked = std::get_if<bool>(call.arguments());
          if (!locked) {
            result->Error("invalid_argument", "Expected task lock boolean");
            return;
          }
          if (*locked) SetProp(GetHandle(), L"StreamPathTaskLocked", reinterpret_cast<HANDLE>(1));
          else RemoveProp(GetHandle(), L"StreamPathTaskLocked");
          result->Success();
          return;
        }
        if (GetProp(GetHandle(), L"StreamPathTaskLocked") &&
            (method == "minimize" || method == "toggleMaximize" || method == "toggleFullscreen")) {
          result->Success();
          return;
        }
        // Window controls for the custom Flutter title bar.
        if (method == "activate") {
          RequestActivation();
          result->Success(flutter::EncodableValue(GetForegroundWindow() == GetHandle()));
          return;
        }
        if (method == "minimize") {
          ::ShowWindow(GetHandle(), SW_MINIMIZE);
          result->Success();
          return;
        }
        if (method == "toggleMaximize") {
          if (fullscreen_) SetFullscreen(false);
          const HWND window = GetHandle();
          ::ShowWindow(window, ::IsZoomed(window) ? SW_RESTORE : SW_MAXIMIZE);
          const auto maximized =
              flutter::EncodableValue(::IsZoomed(window) != FALSE);
          result->Success(maximized);
          return;
        }
        if (method == "isMaximized") {
          const auto maximized =
              flutter::EncodableValue(::IsZoomed(GetHandle()) != FALSE);
          result->Success(maximized);
          return;
        }
        if (method == "toggleFullscreen") {
          if (!SetFullscreen(!fullscreen_)) {
            result->Error("fullscreen_failed", "Unable to change fullscreen window state");
          } else {
            result->Success(flutter::EncodableValue(fullscreen_));
          }
          return;
        }
        if (method == "isFullscreen") {
          result->Success(flutter::EncodableValue(fullscreen_));
          return;
        }
        if (method == "close") {
          ::PostMessage(GetHandle(), kExplicitClose, 0, 0);
          result->Success();
          return;
        }
        if (method == "setCloseConfirmationPending") {
          const auto* pending = std::get_if<bool>(call.arguments());
          if (!pending || !close_requested_ || close_approved_) {
            result->Error("invalid_close_state", "No pending close request");
            return;
          }
          const HWND window = GetHandle();
          close_confirmation_pending_ = *pending;
          if (*pending) {
            KillTimer(window, kCloseDeadlineTimer);
            if (tray_hidden_ &&
                !SetWindowPos(window, nullptr, 0, 0, 0, 0,
                              kTrayVisibilityFlags | SWP_SHOWWINDOW)) {
              result->Error("show_failed", "Cannot show the close confirmation");
              return;
            }
            Win32Window::RequestActivation();
          } else {
            SetTimer(window, kCloseDeadlineTimer, 10000, nullptr);
          }
          result->Success();
          return;
        }
        if (method == "hideToTray") {
          if (const char* error = HideToTray(call.arguments())) {
            result->Error(error, "Cannot hide the main window to the tray");
          } else {
            result->Success();
          }
          return;
        }
        if (method == "setFrameColor") {
          // Keep the rounded fill aligned with Flutter, but always suppress
          // the native border. DWM cannot use an alpha caption color.
          const auto* arguments =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (arguments) {
            const auto r_entry = arguments->find(flutter::EncodableValue("r"));
            const auto g_entry = arguments->find(flutter::EncodableValue("g"));
            const auto b_entry = arguments->find(flutter::EncodableValue("b"));
            const auto a_entry = arguments->find(flutter::EncodableValue("a"));
            if (r_entry != arguments->end() && g_entry != arguments->end() &&
                b_entry != arguments->end()) {
              constexpr COLORREF kColorNone = 0xFFFFFFFE;
              const COLORREF caption_color =
                  a_entry != arguments->end() &&
                          std::get<int32_t>(a_entry->second) < 255
                      ? kColorNone
                      : RGB(std::get<int32_t>(r_entry->second),
                            std::get<int32_t>(g_entry->second),
                            std::get<int32_t>(b_entry->second));
              constexpr DWORD kFrameBorderColor = 34;
              constexpr DWORD kFrameCaptionColor = 35;
              const HWND window = GetHandle();
              ::DwmSetWindowAttribute(
                  window, static_cast<DWMWINDOWATTRIBUTE>(kFrameBorderColor),
                  &kColorNone, sizeof(kColorNone));
              ::DwmSetWindowAttribute(
                  window, static_cast<DWMWINDOWATTRIBUTE>(kFrameCaptionColor),
                  &caption_color, sizeof(caption_color));
            }
          }
          result->Success();
          return;
        }

        if (method == "getWindowCapabilities") {
          result->Success(ReadWindowCapabilities(GetHandle()));
          return;
        }

        if (method == "getInstalledFonts" || method == "resolveFontFamily") {
          Microsoft::WRL::ComPtr<IDWriteFactory> factory;
          Microsoft::WRL::ComPtr<IDWriteFontCollection> collection;
          if (FAILED(::DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED,
                                          __uuidof(IDWriteFactory), &factory)) ||
              FAILED(factory->GetSystemFontCollection(
                  &collection, method == "getInstalledFonts"))) {
            result->Error("font_query_failed", "Cannot read DirectWrite fonts");
            return;
          }
          if (method == "getInstalledFonts") {
            auto fonts = ReadInstalledFontFamilies(collection.Get());
            if (fonts) {
              result->Success(flutter::EncodableValue(std::move(*fonts)));
            } else {
              result->Error("font_query_failed", "Cannot enumerate font families");
            }
            return;
          }

          const auto* name = std::get_if<std::string>(call.arguments());
          if (name == nullptr || name->empty()) {
            result->Error("invalid_argument", "A font family name is required");
            return;
          }
          Microsoft::WRL::ComPtr<IDWriteFontFamily> family;
          const HRESULT resolved = ResolveFontFamily(
              factory.Get(), collection.Get(), Utf16FromUtf8(*name), &family);
          if (resolved == DWRITE_E_NOFONT) {
            result->Success();
            return;
          }
          if (SUCCEEDED(resolved)) {
            const auto canonical = ReadFontFamilyName(family.Get());
            if (canonical) {
              result->Success(flutter::EncodableValue(*canonical));
              return;
            }
          }
          result->Error("font_query_failed", "Cannot resolve font family");
          return;
        }

        if (method == "getSystemAccent") {
          DWORD color = 0;
          BOOL opaque = FALSE;
          if (SUCCEEDED(::DwmGetColorizationColor(&color, &opaque))) {
            result->Success(flutter::EncodableValue(static_cast<int64_t>(
                0xFF000000u | (color & 0x00FFFFFFu))));
          } else {
            result->Success();
          }
          return;
        }

        if (method != "resetWindowEffect") {
          result->NotImplemented();
          return;
        }

        bool dark = false;
        const auto* arguments =
            std::get_if<flutter::EncodableMap>(call.arguments());
        if (arguments) {
          const auto dark_entry =
              arguments->find(flutter::EncodableValue("dark"));
          if (dark_entry != arguments->end()) {
            dark = std::get<bool>(dark_entry->second);
          }
        }

        constexpr DWORD kUseImmersiveDarkMode = 20;
        constexpr DWORD kBorderColor = 34;
        constexpr DWORD kCaptionColor = 35;
        constexpr DWORD kSystemBackdropType = 38;
        constexpr INT kBackdropNone = 1;
        constexpr COLORREF kDefaultCaptionColor = 0xFFFFFFFF;
        constexpr COLORREF kColorNone = 0xFFFFFFFE;
        const BOOL dark_mode = dark ? TRUE : FALSE;
        const MARGINS margins = {0, 0, 1, 0};
        const HWND window = GetHandle();
        ::DwmExtendFrameIntoClientArea(window, &margins);
        ::DwmSetWindowAttribute(
            window, static_cast<DWMWINDOWATTRIBUTE>(kSystemBackdropType),
            &kBackdropNone, sizeof(kBackdropNone));
        ::DwmSetWindowAttribute(
            window, static_cast<DWMWINDOWATTRIBUTE>(kBorderColor),
            &kColorNone, sizeof(kColorNone));
        ::DwmSetWindowAttribute(
            window, static_cast<DWMWINDOWATTRIBUTE>(kCaptionColor),
            &kDefaultCaptionColor, sizeof(kDefaultCaptionColor));
        ::DwmSetWindowAttribute(
            window, static_cast<DWMWINDOWATTRIBUTE>(kUseImmersiveDarkMode),
            &dark_mode, sizeof(dark_mode));
        ::SetWindowPos(window, nullptr, 0, 0, 0, 0,
                       SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                           SWP_NOACTIVATE | SWP_FRAMECHANGED);
        result->Success();
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (GetHandle()) RemoveTrayIcon(GetHandle());
  mpv_window_.reset();
  RemoveClipboardFormatListener(GetHandle());
  folder_picker_channel_.reset();
  appearance_channel_.reset();
  clipboard_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

const char* FlutterWindow::HideToTray(const flutter::EncodableValue* arguments) {
  if (tray_hidden_ || close_requested_ || close_approved_) return nullptr;
  const auto* args = std::get_if<flutter::EncodableMap>(arguments);
  if (!args) return "invalid_argument";
  const auto label = [args](const char* key) -> std::wstring {
    const auto entry = args->find(flutter::EncodableValue(key));
    if (entry == args->end()) return {};
    const auto* text = std::get_if<std::string>(&entry->second);
    return text ? Utf16FromUtf8(*text) : std::wstring{};
  };
  tray_open_label_ = label("open");
  tray_scan_label_ = label("scan");
  tray_fast_scan_label_ = label("fastScan");
  tray_settings_label_ = label("settings");
  tray_exit_label_ = label("exit");
  if (tray_open_label_.empty() || tray_scan_label_.empty() ||
      tray_fast_scan_label_.empty() || tray_settings_label_.empty() ||
      tray_exit_label_.empty()) return "invalid_argument";
  if (!taskbar_created_message_ || !AddTrayIcon()) return "tray_registration_failed";
  tray_hidden_ = true;
  ShowWindow(GetHandle(), SW_HIDE);
  if (!IsWindowVisible(GetHandle())) return nullptr;
  RemoveTrayIcon(GetHandle());
  return "tray_hide_failed";
}

bool FlutterWindow::AddTrayIcon() {
  auto data = TrayIconData(GetHandle());
  const HINSTANCE instance = GetModuleHandleW(nullptr);
  data.hIcon = static_cast<HICON>(LoadImageW(
      instance, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
      GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), 0));
  if (!data.hIcon) return false;
  data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
  data.uCallbackMessage = kTrayCallback;
  wcscpy_s(data.szTip, L"StreamPath");
  const bool added = Shell_NotifyIconW(NIM_ADD, &data) != FALSE;
  DestroyIcon(data.hIcon);
  if (!added) return false;
  data.uVersion = NOTIFYICON_VERSION_4;
  if (Shell_NotifyIconW(NIM_SETVERSION, &data)) return true;
  Shell_NotifyIconW(NIM_DELETE, &data);
  return false;
}

void FlutterWindow::RemoveTrayIcon(HWND window) {
  if (!tray_hidden_) return;
  tray_hidden_ = false;
  auto data = TrayIconData(window);
  Shell_NotifyIconW(NIM_DELETE, &data);
}

void FlutterWindow::RequestActivation() {
  if (tray_hidden_) {
    if (close_requested_) return;
    const HWND window = GetHandle();
    if (!SetWindowPos(window, nullptr, 0, 0, 0, 0,
                      kTrayVisibilityFlags | SWP_SHOWWINDOW)) return;
  }
  Win32Window::RequestActivation();
}

void FlutterWindow::ShowTrayMenu(POINT anchor) {
  const HWND window = GetHandle();
  const HMENU menu = CreatePopupMenu();
  if (!menu) return;
  const HBRUSH background = CreateSolidBrush(kTrayMenuSurface);
  MENUINFO menu_info{sizeof(menu_info)};
  menu_info.fMask = MIM_BACKGROUND;
  menu_info.hbrBack = background;
  SetMenuInfo(menu, &menu_info);
  const bool task_locked = GetPropW(window, L"StreamPathTaskLocked") != nullptr;
  const auto append = [menu](UINT id, const std::wstring& label, bool disabled = false) {
    if (!AppendMenuW(menu, MF_STRING | (disabled ? MF_GRAYED : MF_ENABLED),
                     id, label.c_str())) return false;
    MENUITEMINFOW item{sizeof(item)};
    item.fMask = MIIM_FTYPE | MIIM_DATA;
    item.fType = MFT_OWNERDRAW;
    item.dwItemData = reinterpret_cast<ULONG_PTR>(label.c_str());
    return SetMenuItemInfoW(menu, id, FALSE, &item) != FALSE;
  };
  UINT command = 0;
  if (append(kTrayOpen, tray_open_label_) &&
      append(kTrayScan, tray_scan_label_) &&
      append(kTrayFastScan, tray_fast_scan_label_, task_locked) &&
      append(kTraySettings, tray_settings_label_, task_locked) &&
      AppendMenuW(menu, MF_OWNERDRAW | MF_GRAYED, 0, nullptr) &&
      append(kTrayExit, tray_exit_label_)) {
    SetMenuDefaultItem(menu, kTrayOpen, FALSE);
    // 菜单关闭时 Windows 会激活其所有者，使用独立工具窗口保留主窗隐藏状态。
    const HWND owner = CreateWindowExW(
        WS_EX_TOOLWINDOW, L"STATIC", nullptr, WS_POPUP, anchor.x, anchor.y, 0,
        0, nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
    if (owner) {
      const UINT dpi = GetDpiForWindow(owner);
      NONCLIENTMETRICSW metrics{sizeof(metrics)};
      const HFONT font = SystemParametersInfoForDpi(SPI_GETNONCLIENTMETRICS,
          sizeof(metrics), &metrics, 0, dpi) ? CreateFontIndirectW(&metrics.lfMenuFont) : nullptr;
      const TrayMenuStyle style{font ? font : static_cast<HFONT>(GetStockObject(DEFAULT_GUI_FONT)), dpi};
      SetWindowSubclass(owner, DrawTrayMenu, 1, reinterpret_cast<DWORD_PTR>(&style));
      ShowWindow(owner, SW_SHOWNOACTIVATE);
      SetForegroundWindow(owner);
      // 弹出菜单窗口首次绘制前接管系统非客户区边框。
      const HHOOK menu_hook = SetWindowsHookExW(
          WH_CBT, AttachTrayMenuFrame, nullptr, GetCurrentThreadId());
      command = TrackPopupMenu(menu,
                               TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
                               anchor.x, anchor.y, 0, owner, nullptr);
      if (menu_hook) UnhookWindowsHookEx(menu_hook);
      DestroyWindow(owner);
      if (font) DeleteObject(font);
      PostMessageW(window, WM_NULL, 0, 0);
    }
  }
  DestroyMenu(menu);
  DeleteObject(background);
  if (!tray_hidden_ || close_requested_) return;
  if (command == kTrayOpen) {
    RequestActivation();
  } else if (command == kTraySettings) {
    if (GetPropW(window, L"StreamPathTaskLocked")) return;
    // Flutter 在隐藏状态切页并绘制后再显示窗口。
    appearance_channel_->InvokeMethod(
        "traySettingsRequested", nullptr,
        std::make_unique<flutter::MethodResultFunctions<flutter::EncodableValue>>(
            [this](const auto*) { RequestActivation(); },
            [this](const auto&, const auto&, const auto*) { RequestActivation(); },
            [this]() { RequestActivation(); }));
  } else if (command == kTrayFastScan) {
    if (GetPropW(window, L"StreamPathTaskLocked")) return;
    RequestActivation();
    if (!tray_hidden_) {
      appearance_channel_->InvokeMethod("trayFastScanRequested", nullptr);
    }
  } else if (command == kTrayExit) {
    PostMessageW(window, kExplicitClose, 0, 0);
  } else {
    auto data = TrayIconData(window);
    Shell_NotifyIconW(NIM_SETFOCUS, &data);
    if (command == kTrayScan) ScanFromTray();
  }
}

void FlutterWindow::ScanFromTray() {
  appearance_channel_->InvokeMethod(
      "trayScanRequested", nullptr,
      std::make_unique<flutter::MethodResultFunctions<flutter::EncodableValue>>(
          [this](const flutter::EncodableValue* result) {
            if (!tray_hidden_ || close_requested_ || !result) return;
            const auto* message = std::get_if<std::string>(result);
            if (!message || message->empty()) return;
            auto data = TrayIconData(GetHandle());
            data.uFlags = NIF_INFO;
            data.dwInfoFlags = NIIF_INFO | NIIF_RESPECT_QUIET_TIME;
            wcscpy_s(data.szInfoTitle, L"StreamPath");
            wcsncpy_s(data.szInfo, Utf16FromUtf8(*message).c_str(), _TRUNCATE);
            Shell_NotifyIconW(NIM_MODIFY, &data);
          }, nullptr, nullptr));
}

bool FlutterWindow::SetFullscreen(bool enabled) {
  const HWND window = GetHandle();
  MONITORINFO monitor{sizeof(MONITORINFO)};
  if (!GetMonitorInfo(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST),
                      &monitor)) {
    return false;
  }
  if (enabled) {
    if (!fullscreen_) {
      if (!GetWindowPlacement(window, &windowed_placement_)) return false;
      windowed_style_ = GetWindowLongPtr(window, GWL_STYLE);
      fullscreen_ = true;
      if (!IsZoomed(window)) ShowWindow(window, SW_MAXIMIZE);
    }
    // 保留系统最大化状态，客户区覆盖整个显示器。
    SetWindowLongPtr(window, GWL_STYLE,
                     (windowed_style_ & ~WS_OVERLAPPEDWINDOW) |
                         WS_POPUP | WS_MAXIMIZE);
    SetWindowPos(window, nullptr, monitor.rcMonitor.left, monitor.rcMonitor.top,
                 monitor.rcMonitor.right - monitor.rcMonitor.left,
                 monitor.rcMonitor.bottom - monitor.rcMonitor.top,
                 SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
  } else if (fullscreen_) {
    fullscreen_ = false;
    // 触发原生状态恢复，并重新计算最大化工作区。
    const LONG_PTR restore_style =
        windowed_placement_.showCmd == SW_SHOWMAXIMIZED
            ? windowed_style_ & ~WS_MAXIMIZE
            : windowed_style_ | WS_MAXIMIZE;
    SetWindowLongPtr(window, GWL_STYLE, restore_style);
    SetWindowPlacement(window, &windowed_placement_);
  }
  constexpr DWORD kCornerPreference = 33;
  const DWORD corner = fullscreen_ ? 1 : 2;
  DwmSetWindowAttribute(window,
                        static_cast<DWMWINDOWATTRIBUTE>(kCornerPreference),
                        &corner, sizeof(corner));
  if (appearance_channel_) {
    appearance_channel_->InvokeMethod(
        "fullscreenChanged",
        std::make_unique<flutter::EncodableValue>(fullscreen_));
  }
  if (mpv_window_) mpv_window_->NotifyWindowState();
  return true;
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_WINDOWPOSCHANGED && tray_hidden_ && IsWindowVisible(hwnd)) {
    // 系统和播放器也能显示主窗口，统一在可见后撤下托盘图标。
    RemoveTrayIcon(hwnd);
  }
  if (message == WM_NCACTIVATE && tray_hidden_) {
    // 收起期间窗口样式尚可能可见，跳过会重设 WS_VISIBLE 的边框重绘。
    return DefWindowProcW(hwnd, message, wparam, static_cast<LPARAM>(-1));
  }
  if (message == WM_SYSCOMMAND && mpv_window_ &&
      mpv_window_->HandleSystemCommand(wparam)) return 0;
  const bool system_close = message == WM_SYSCOMMAND && (wparam & 0xfff0) == SC_CLOSE;
  if (tray_hidden_ && message == taskbar_created_message_) {
    auto data = TrayIconData(hwnd);
    Shell_NotifyIconW(NIM_DELETE, &data);
    if (!AddTrayIcon()) RequestActivation();
    return 0;
  }
  if (message == kTrayCallback) {
    if (!tray_hidden_ || close_requested_ || HIWORD(lparam) != kTrayIconId) return 0;
    switch (LOWORD(lparam)) {
      case WM_CONTEXTMENU:
        ShowTrayMenu({GET_X_LPARAM(wparam), GET_Y_LPARAM(wparam)});
        break;
      case WM_LBUTTONDBLCLK:
      case NIN_KEYSELECT:
        RequestActivation();
        break;
    }
    return 0;
  }
  if (message == kCloseApproved ||
      (message == WM_TIMER && wparam == kCloseDeadlineTimer && close_requested_ &&
       !close_confirmation_pending_)) {
    KillTimer(hwnd, kCloseDeadlineTimer);
    close_approved_ = true;
    PostMessage(hwnd, WM_CLOSE, 0, 0);
    return 0;
  }
  if (message == kCloseFailed) {
    KillTimer(hwnd, kCloseDeadlineTimer);
    close_requested_ = false;
    close_confirmation_pending_ = false;
    if (tray_hidden_) RequestActivation();
    return 0;
  }
  if (message == WM_DESTROY) RemoveTrayIcon(hwnd);
  if ((message == WM_CLOSE || message == kExplicitClose || system_close) &&
      appearance_channel_ && !close_approved_) {
    if (!close_requested_) {
      close_requested_ = true;
      SetTimer(hwnd, kCloseDeadlineTimer, 10000, nullptr);
      // 先等待 Dart 停止扫描和同步，再销毁窗口与引擎。
      appearance_channel_->InvokeMethod("closeRequested",
          std::make_unique<flutter::EncodableValue>(message != kExplicitClose),
          std::make_unique<flutter::MethodResultFunctions<flutter::EncodableValue>>(
              [this, hwnd](const flutter::EncodableValue* value) {
                if (value && std::get_if<bool>(value) && !std::get<bool>(*value)) {
                  PostMessage(hwnd, kCloseFailed, 0, 0);
                  return;
                }
                if (value && std::holds_alternative<flutter::EncodableMap>(*value)) {
                  KillTimer(hwnd, kCloseDeadlineTimer);
                  close_requested_ = false;
                  if (const char* error = HideToTray(value)) {
                    appearance_channel_->InvokeMethod("trayHideFailed",
                        std::make_unique<flutter::EncodableValue>(error));
                  }
                  return;
                }
                PostMessage(hwnd, kCloseApproved, 0, 0);
              },
              [hwnd](const auto&, const auto&, const auto*) { PostMessage(hwnd, kCloseFailed, 0, 0); },
              [hwnd]() { PostMessage(hwnd, kCloseApproved, 0, 0); }));
    }
    return 0;
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_ACTIVATE:
      if (LOWORD(wparam) != WA_INACTIVE && mpv_window_ && mpv_window_->Focus()) return 0;
      break;
    case WM_DISPLAYCHANGE:
      if (fullscreen_) SetFullscreen(true);
      break;
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_DWMCOLORIZATIONCOLORCHANGED:
      if (appearance_channel_) {
        appearance_channel_->InvokeMethod("accentChanged", nullptr);
      }
      break;
    case WM_SIZE: {
      if (mpv_window_) mpv_window_->NotifyWindowState();
      // Keep the Dart-side title bar in sync with the maximize state
      // (switches between the maximize and restore icons).
      if (appearance_channel_) {
        const bool maximized = wparam == SIZE_MAXIMIZED;
        if (maximized != last_maximize_state_) {
          last_maximize_state_ = maximized;
          appearance_channel_->InvokeMethod(
              "maximizeChanged",
              std::make_unique<flutter::EncodableValue>(maximized));
        }
      }
      break;
    }
    case WM_CLIPBOARDUPDATE: {
      // Clipboard content changed. Notify Dart (which reads the text via
      // super_clipboard): it keeps an in-app clipboard history (right-click
      // menu of text fields) and auto-pastes when the change matches the
      // clipboard-history pick signature.
      if (clipboard_channel_) {
        clipboard_channel_->InvokeMethod("clipboardChanged", nullptr);
      }
      return 0;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
