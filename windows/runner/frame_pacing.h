#ifndef RUNNER_FRAME_PACING_H_
#define RUNNER_FRAME_PACING_H_

// 稳定 Flutter 的出帧节拍，并与显示器刷新对齐。须在创建 Flutter 引擎前调用一次。
//
// Flutter 3.44 的 Windows 引擎没有真正的垂直同步，而是在每一帧调用
// DwmGetCompositionTimingInfo 读取刷新周期，再用「开机至今的时间」对它取余来
// 推算下一帧的时刻。画面运动时系统上报的周期会有约百纳秒的波动，乘上开机以来的
// 上千万个周期后，每波动一次，节拍就整段错位数毫秒，屏幕因此重复旧帧或跳帧。
//
// 这里只替换 flutter_windows.dll 对该函数的引用：周期锁定后不再逐帧变化，并选取
// 与真实刷新时刻对齐的取值。失败时保持引擎原有行为。
void InstallStableFramePacing();

#endif  // RUNNER_FRAME_PACING_H_
