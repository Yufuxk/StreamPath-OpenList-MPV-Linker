import 'dart:async';

import 'package:flutter/material.dart';

import '../localization/app_text.dart';
import '../theme/glass_tokens.dart';
import '../widgets/glass_surface.dart';

final _activeNotices = Expando<VoidCallback>();

void showPlaybackRequestNotice(BuildContext context) {
  final overlay = Overlay.of(context, rootOverlay: true);
  _activeNotices[overlay]?.call();
  final content = InheritedTheme.captureAll(
    context,
    IgnorePointer(
      child: GlassSurface(
        level: GlassSurfaceLevel.floating,
        borderRadius: const BorderRadius.all(Radius.circular(10)),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Semantics(liveRegion: true, child: const AppText('正在准备播放…')),
      ),
    ),
  );
  late final OverlayEntry entry;
  void dismiss() {
    if (!identical(_activeNotices[overlay], dismiss)) return;
    entry.remove();
    entry.dispose();
    _activeNotices[overlay] = null;
  }

  entry = OverlayEntry(
    builder: (_) => Positioned(
      left: 16,
      right: 16,
      bottom: 24,
      child: _PlaybackNoticeLifetime(
        dismiss: dismiss,
        child: Center(child: content),
      ),
    ),
  );
  _activeNotices[overlay] = dismiss;
  overlay.insert(entry);
}

class _PlaybackNoticeLifetime extends StatefulWidget {
  const _PlaybackNoticeLifetime({required this.dismiss, required this.child});

  final VoidCallback dismiss;
  final Widget child;

  @override
  State<_PlaybackNoticeLifetime> createState() =>
      _PlaybackNoticeLifetimeState();
}

class _PlaybackNoticeLifetimeState extends State<_PlaybackNoticeLifetime> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 800), widget.dismiss);
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
