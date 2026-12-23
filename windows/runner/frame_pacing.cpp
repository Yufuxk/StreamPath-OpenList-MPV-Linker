#include "frame_pacing.h"

#include <windows.h>

#include <dwmapi.h>
#include <dxgi.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <thread>

#pragma comment(lib, "dxgi.lib")

namespace {

// 出帧时刻设在显示器刷新之后 1 毫秒，把一个周期内尽量多的时间留给绘制。
constexpr double kStartAfterVblank = 1.0e6;
// 与目标时刻的偏差超过该值才重新对齐，单位均为纳秒。
constexpr double kTolerance = 1.5e6;
// 屏幕可能短暂提高刷新率，连续这么多次采样都不同才切换。
constexpr int kRateSamples = 3;
// 对齐前后两次采样显示器刷新时刻的间隔，单位毫秒。
constexpr ULONGLONG kFirstSamples = 250;
constexpr ULONGLONG kLaterSamples = 2000;

int64_t ToNanoseconds(int64_t ticks) {
  static const int64_t frequency = [] {
    LARGE_INTEGER value;
    QueryPerformanceFrequency(&value);
    return value.QuadPart;
  }();
  return ticks / frequency * 1000000000 +
         ticks % frequency * 1000000000 / frequency;
}

// 显示器真实刷新时刻的采样器。DWM_TIMING_INFO::qpcVBlank 在支持动态刷新率的
// 屏幕上会偏离半个周期，因此直接等待显示器的刷新信号。只有画面在运动、并且上次
// 结果已过期时才采样几次，空闲时线程一直休眠。
class VblankSampler {
 public:
  void Start() {
    window_thread_ = GetCurrentThreadId();
    request_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (request_) std::thread([this] { Run(); }).detach();
  }

  // 返回是否有新结果；时刻与显示器周期均为纳秒。
  bool Take(int64_t* vblank, int64_t* period, ULONGLONG max_age) {
    const ULONGLONG now = GetTickCount64();
    if (request_ && now - requested_ >= max_age) {
      requested_ = now;
      SetEvent(request_);
    }
    if (!ready_.exchange(false, std::memory_order_acquire)) return false;
    *vblank = vblank_;
    *period = period_;
    return true;
  }

 private:
  static BOOL CALLBACK FindWindowOfApp(HWND window, LPARAM result) {
    if (!IsWindowVisible(window)) return TRUE;
    *reinterpret_cast<HWND*>(result) = window;
    return FALSE;
  }

  // 窗口当前所在的显示器；移到其他显示器后下一次采样自动跟随。
  IDXGIOutput* OpenOutput() const {
    HWND window = nullptr;
    EnumThreadWindows(window_thread_, FindWindowOfApp,
                      reinterpret_cast<LPARAM>(&window));
    const HMONITOR monitor = MonitorFromWindow(window, MONITOR_DEFAULTTOPRIMARY);
    IDXGIFactory1* factory = nullptr;
    if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return nullptr;
    IDXGIOutput* found = nullptr;
    IDXGIAdapter* adapter = nullptr;
    for (UINT i = 0; !found && SUCCEEDED(factory->EnumAdapters(i, &adapter));
         i++) {
      IDXGIOutput* output = nullptr;
      for (UINT k = 0; !found && SUCCEEDED(adapter->EnumOutputs(k, &output));
           k++) {
        DXGI_OUTPUT_DESC description;
        if (SUCCEEDED(output->GetDesc(&description)) &&
            description.Monitor == monitor) {
          found = output;
        } else {
          output->Release();
        }
      }
      adapter->Release();
    }
    factory->Release();
    return found;
  }

  void Run() {
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
    while (WaitForSingleObject(request_, INFINITE) == WAIT_OBJECT_0) {
      IDXGIOutput* output = OpenOutput();
      if (!output) continue;
      constexpr int kCount = 7;
      int64_t times[kCount] = {};
      bool valid = true;
      for (int i = 0; valid && i < kCount; i++) {
        valid = SUCCEEDED(output->WaitForVBlank());
        LARGE_INTEGER now;
        QueryPerformanceCounter(&now);
        times[i] = ToNanoseconds(now.QuadPart);
      }
      output->Release();
      if (!valid) continue;
      int64_t gaps[kCount - 1];
      for (int i = 1; i < kCount; i++) gaps[i - 1] = times[i] - times[i - 1];
      std::sort(gaps, gaps + kCount - 1);
      const int64_t period = gaps[(kCount - 1) / 2];
      // 线程唤醒只会偏晚，取最早的一次最接近真实时刻。
      int64_t best = times[0];
      for (int i = 1; i < kCount; i++) {
        const int64_t earlier = times[i] - (times[i] - best + period / 2) / period * period;
        best = std::min(best, earlier);
      }
      if (period < 1000000 || period > 100000000) continue;
      vblank_ = best;
      period_ = period;
      ready_.store(true, std::memory_order_release);
    }
  }

  DWORD window_thread_ = 0;
  HANDLE request_ = nullptr;
  ULONGLONG requested_ = 0;
  int64_t vblank_ = 0;
  int64_t period_ = 0;
  std::atomic<bool> ready_{false};
} g_sampler;

struct Pacing {
  int64_t interval = 0;  // 当前交给引擎的周期，锁定后保持不变
  bool aligned = false;
  double screen = 0;   // 实测的显示器周期，精度约千分之一
  double precise = 0;  // 与实测相符的系统上报周期，精度约十万分之一
  int drifted = 0;
  int rate_changed = 0;
} g_pacing;

// 偏移量折算到 (-interval/2, interval/2]。
double Wrap(double value, double interval) {
  value = std::fmod(value, interval);
  if (value > interval / 2) value -= interval;
  if (value <= -interval / 2) value += interval;
  return value;
}

// 引擎把节拍放在 interval 的整数倍上。开机时间很长时，interval 改变 1 纳秒就会让
// 当前节拍移动数毫秒，因此在真实周期附近找一个恰好对齐刷新时刻的整数值。
int64_t AlignedInterval(double period, int64_t target) {
  const int64_t center = std::llround(period);
  const double ticks = static_cast<double>(target) / period;
  const int64_t range = std::min<int64_t>(
      2000, std::max<int64_t>(24, std::llround(period / ticks) + 1));
  int64_t best = center;
  double best_error = period;
  for (int64_t step = 0; step <= range; step++) {
    for (const int64_t candidate : {center + step, center - step}) {
      const double error = std::abs(
          Wrap(static_cast<double>(target % candidate),
               static_cast<double>(candidate)));
      if (error < best_error) {
        best_error = error;
        best = candidate;
      }
    }
    if (best_error < 2.0e5) break;
  }
  return best;
}

HRESULT WINAPI StableTimingInfo(HWND window, DWM_TIMING_INFO* info) {
  const HRESULT result = DwmGetCompositionTimingInfo(window, info);
  if (FAILED(result) || !info || !info->rateRefresh.uiNumerator ||
      !info->rateRefresh.uiDenominator) {
    return result;
  }
  const double period = info->rateRefresh.uiDenominator * 1.0e9 /
                        info->rateRefresh.uiNumerator;
  if (period < 1.0e6 || period > 1.0e8) return result;
  if (g_pacing.interval == 0) g_pacing.interval = std::llround(period);

  // 系统上报的周期很精确，但会短暂跳变；只采用与实测刷新率相符的读数。
  if (g_pacing.screen > 0 &&
      std::abs(period - g_pacing.screen) < g_pacing.screen * .01) {
    g_pacing.precise = period;
  }

  const bool settled =
      g_pacing.aligned && !g_pacing.drifted && !g_pacing.rate_changed;
  int64_t vblank, screen;
  if (g_sampler.Take(&vblank, &screen,
                     settled ? kLaterSamples : kFirstSamples)) {
    const double interval = static_cast<double>(g_pacing.interval);
    g_pacing.screen = static_cast<double>(screen);
    if (std::abs(g_pacing.screen - interval) > interval * .05) {
      const bool known = std::abs(g_pacing.precise - g_pacing.screen) <
                         g_pacing.screen * .01;
      if (++g_pacing.rate_changed >= kRateSamples && known) {
        g_pacing.interval = std::llround(g_pacing.precise);
        g_pacing.aligned = false;
        g_pacing.rate_changed = 0;
      }
    } else {
      g_pacing.rate_changed = 0;
      const int64_t target = vblank + static_cast<int64_t>(kStartAfterVblank);
      const double error =
          Wrap(static_cast<double>(target % g_pacing.interval), interval);
      g_pacing.drifted =
          std::abs(error) > kTolerance ? g_pacing.drifted + 1 : 0;
      if (g_pacing.precise > 0 && (!g_pacing.aligned || g_pacing.drifted >= 2)) {
        g_pacing.interval = AlignedInterval(g_pacing.precise, target);
        g_pacing.aligned = true;
        g_pacing.drifted = 0;
      }
    }
  }
  info->rateRefresh.uiNumerator = 1000000000;
  info->rateRefresh.uiDenominator = static_cast<UINT32>(g_pacing.interval);
  return result;
}

// 在一组导入项中找到目标函数并改指向本文件的实现。
bool Redirect(BYTE* base, DWORD names_rva, DWORD slots_rva) {
  auto* names = reinterpret_cast<IMAGE_THUNK_DATA*>(base + names_rva);
  auto* slots = reinterpret_cast<IMAGE_THUNK_DATA*>(base + slots_rva);
  for (; names->u1.AddressOfData; names++, slots++) {
    if (IMAGE_SNAP_BY_ORDINAL(names->u1.Ordinal)) continue;
    const auto* name = reinterpret_cast<IMAGE_IMPORT_BY_NAME*>(
        base + names->u1.AddressOfData);
    if (std::strcmp(name->Name, "DwmGetCompositionTimingInfo")) continue;
    DWORD protection;
    if (!VirtualProtect(&slots->u1.Function, sizeof(slots->u1.Function),
                        PAGE_READWRITE, &protection)) {
      return false;
    }
    slots->u1.Function = reinterpret_cast<ULONGLONG>(&StableTimingInfo);
    VirtualProtect(&slots->u1.Function, sizeof(slots->u1.Function), protection,
                   &protection);
    g_sampler.Start();
    return true;
  }
  return false;
}

}  // namespace

void InstallStableFramePacing() {
  auto* base =
      reinterpret_cast<BYTE*>(GetModuleHandleW(L"flutter_windows.dll"));
  if (!base) return;
  const auto* dos = reinterpret_cast<IMAGE_DOS_HEADER*>(base);
  const auto* directories =
      reinterpret_cast<IMAGE_NT_HEADERS*>(base + dos->e_lfanew)
          ->OptionalHeader.DataDirectory;
  const auto is_dwm = [base](DWORD name) {
    return !_stricmp(reinterpret_cast<char*>(base + name), "dwmapi.dll");
  };
  // 官方引擎延迟加载 dwmapi.dll。
  if (const DWORD rva =
          directories[IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT].VirtualAddress) {
    auto* entry = reinterpret_cast<IMAGE_DELAYLOAD_DESCRIPTOR*>(base + rva);
    for (; entry->DllNameRVA; entry++) {
      if (is_dwm(entry->DllNameRVA) &&
          Redirect(base, entry->ImportNameTableRVA,
                   entry->ImportAddressTableRVA)) {
        return;
      }
    }
  }
  if (const DWORD rva =
          directories[IMAGE_DIRECTORY_ENTRY_IMPORT].VirtualAddress) {
    auto* entry = reinterpret_cast<IMAGE_IMPORT_DESCRIPTOR*>(base + rva);
    for (; entry->Name; entry++) {
      if (is_dwm(entry->Name) &&
          Redirect(base, entry->OriginalFirstThunk, entry->FirstThunk)) {
        return;
      }
    }
  }
}
