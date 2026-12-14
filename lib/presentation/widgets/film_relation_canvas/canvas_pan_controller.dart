import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// 画布视角控制器：统一处理拖动惯性、滚轮平滑位移与选中定位动画。
///
/// [position] 表示世界坐标原点在视口中的位置。所有动画都在同一 Ticker 中
/// 推进，拖动时直接位移，不产生额外布局或重建。
class CanvasPanController extends ChangeNotifier {
  CanvasPanController({
    required TickerProvider vsync,
    Offset initial = Offset.zero,
  }) : _position = initial {
    _ticker = vsync.createTicker(_tick);
  }

  static const double _wheelTau = 0.055;
  static const double _glideTau = 0.23;
  static const double _focusDuration = 0.36;
  static const double _minGlideSpeed = 24;

  late final Ticker _ticker;
  Offset _position;
  Offset _target = Offset.zero;
  Offset _dragTarget = Offset.zero;
  Offset _velocity = Offset.zero;
  Offset _focusStart = Offset.zero;
  Offset _focusTarget = Offset.zero;
  double _focusElapsed = 0;
  Duration _lastElapsed = Duration.zero;
  _PanMode _mode = _PanMode.idle;
  Offset _min = Offset.zero;
  Offset _max = Offset.zero;
  bool _bounded = false;
  final List<_DragSample> _dragSamples = [];
  Duration _eventClockOffset = Duration.zero;
  static const Duration _dragLatency = Duration(milliseconds: 16);

  Offset get position => _position;
  bool get isAnimating => _mode != _PanMode.idle;
  bool get isFocusing => _mode == _PanMode.focus;

  Offset get debugTarget => _target;
  Offset get debugDragTarget => _dragTarget;
  String get debugMode => _mode.name;

  /// 拖动与惯性结束后才按设备像素取整；运动中使用精确位移，避免慢速拖动
  /// 被整像素吸附出一格一格的抖动感。
  bool get isSettled => _mode == _PanMode.idle;

  /// 限制平移范围；上下左右由调用方按内容尺寸与固定空档计算。
  void setBounds({
    required Offset min,
    required Offset max,
    bool animateCorrection = false,
  }) {
    _min = min;
    _max = max;
    _bounded = true;
    final clamped = _clamp(_position);
    _target = _clamp(_target);
    _dragTarget = _clamp(_dragTarget);
    if (clamped == _position) return;
    if (animateCorrection && (clamped - _position).distance >= .5) {
      focusTo(clamped);
      return;
    }
    _position = clamped;
    notifyListeners();
  }

  Offset _clamp(Offset value) => _bounded
      ? Offset(
          value.dx.clamp(_min.dx, _max.dx),
          value.dy.clamp(_min.dy, _max.dy),
        )
      : value;

  void dragStart({Duration? eventTime}) {
    _stopTicker();
    _mode = _PanMode.drag;
    _dragTarget = _position;
    _velocity = Offset.zero;
    _startTicker();
    final startTime = eventTime ?? Duration.zero;
    _eventClockOffset = -startTime;
    _dragSamples
      ..clear()
      ..add(_DragSample(Duration.zero, _position));
  }

  void dragBy(Offset delta, {Duration? eventTime}) {
    if (delta == Offset.zero) return;
    final next = _clamp(_dragTarget + delta);
    if (next == _dragTarget) return;
    _dragTarget = next;
    final sampleTime = eventTime == null
        ? _lastElapsed
        : eventTime + _eventClockOffset;
    _dragSamples.add(_DragSample(sampleTime, next));
    if (_dragSamples.length > 10) _dragSamples.removeAt(0);
    if (!_ticker.isActive) _startTicker();
  }

  void dragEnd(Offset velocity) {
    final speed = velocity.distance;
    if (speed < _minGlideSpeed) {
      // 让镜头在几百毫秒内追上最后的指针位置，避免松手瞬间跳一下。
      _target = _dragTarget;
      _mode = _PanMode.wheel;
      _startTicker();
      return;
    }
    final limit = speed > 7000 ? velocity * (7000 / speed) : velocity;
    _velocity = limit;
    _mode = _PanMode.glide;
    _startTicker();
  }

  void cancelDrag() {
    if (_mode != _PanMode.drag) return;
    _target = _dragTarget;
    _mode = _PanMode.wheel;
    _startTicker();
  }

  /// 滚轮位移：目标位置立即累加，当前位置逐帧逼近，避免滚轮步进感。
  void wheelBy(Offset delta) {
    if (delta == Offset.zero) return;
    if (_mode == _PanMode.focus) _mode = _PanMode.idle;
    final base = _mode == _PanMode.wheel ? _target : _position;
    final next = _clamp(base + delta);
    if (next == _position && next == _target) return;
    _target = next;
    _mode = _PanMode.wheel;
    _startTicker();
  }

  /// 选中作品后把卡片移到可用视口中心。
  void focusTo(Offset target) {
    final next = _clamp(target);
    if ((next - _position).distance < 0.5) return;
    _focusStart = _position;
    _focusTarget = next;
    _focusElapsed = 0;
    _mode = _PanMode.focus;
    _startTicker();
  }

  void jumpTo(Offset position) {
    _stopTicker();
    _mode = _PanMode.idle;
    _position = _clamp(position);
    _target = _position;
    _dragTarget = _position;
    notifyListeners();
  }

  void _startTicker() {
    if (_ticker.isActive) return;
    _lastElapsed = Duration.zero;
    _ticker.start();
  }

  void _stopTicker() {
    if (_ticker.isActive) _ticker.stop();
  }

  void _tick(Duration elapsed) {
    final double dt;
    if (_lastElapsed == Duration.zero) {
      dt = (elapsed.inMicroseconds / 1e6).clamp(1 / 240, 1 / 30);
    } else {
      dt = ((elapsed - _lastElapsed).inMicroseconds / 1e6).clamp(0, 1 / 30);
    }
    _lastElapsed = elapsed;
    if (_mode == _PanMode.idle) {
      _stopTicker();
      return;
    }
    if (_mode == _PanMode.drag) {
      final sampleTime = elapsed - _dragLatency;
      final target = _interpolateDrag(sampleTime);
      if ((target - _position).distance > 0.0001) _position = target;
      final last = _dragSamples.isEmpty ? null : _dragSamples.last;
      if (last != null &&
          (last.target - _position).distance < 0.01 &&
          elapsed - last.time > _dragLatency) {
        _position = last.target;
        _stopTicker();
      }
      notifyListeners();
      return;
    }
    // 拖动结束切到惯性时可能落在同一帧，dt 为 0；此时不要误判为撞到边界。
    if (dt <= 0) return;
    switch (_mode) {
      case _PanMode.idle:
      case _PanMode.drag:
        _stopTicker();
        return;
      case _PanMode.wheel:
        final factor = 1 - math.exp(-dt / _wheelTau);
        final next = _clamp(_position + (_target - _position) * factor);
        if ((_target - next).distance < 0.4) {
          _position = _target;
          _mode = _PanMode.idle;
          _stopTicker();
        } else {
          _position = next;
        }
      case _PanMode.glide:
        final next = _clamp(_position + _velocity * dt);
        if (next == _position) {
          _velocity = Offset.zero;
          _mode = _PanMode.idle;
          _stopTicker();
        } else {
          _position = next;
          _velocity *= math.exp(-dt / _glideTau);
          if (_velocity.distance < _minGlideSpeed) {
            _mode = _PanMode.idle;
            _stopTicker();
          }
        }
      case _PanMode.focus:
        _focusElapsed += dt;
        final t = (_focusElapsed / _focusDuration).clamp(0.0, 1.0);
        final eased = Curves.easeOutCubic.transform(t);
        _position = Offset.lerp(_focusStart, _focusTarget, eased)!;
        if (t >= 1) {
          _position = _focusTarget;
          _mode = _PanMode.idle;
          _stopTicker();
        }
    }
    notifyListeners();
  }

  Offset _interpolateDrag(Duration sampleTime) {
    final samples = _dragSamples;
    if (samples.isEmpty) return _position;
    if (sampleTime <= samples.first.time) return samples.first.target;
    for (var i = samples.length - 1; i >= 0; i--) {
      final current = samples[i];
      if (current.time > sampleTime) continue;
      if (i == samples.length - 1) return current.target;
      final next = samples[i + 1];
      final span = (next.time - current.time).inMicroseconds;
      if (span <= 0) return next.target;
      final t =
          (sampleTime - current.time).inMicroseconds / span;
      return Offset.lerp(
        current.target,
        next.target,
        t.clamp(0.0, 1.0),
      )!;
    }
    return samples.first.target;
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }
}

class _DragSample {
  const _DragSample(this.time, this.target);

  final Duration time;
  final Offset target;
}

enum _PanMode { idle, drag, glide, wheel, focus }

