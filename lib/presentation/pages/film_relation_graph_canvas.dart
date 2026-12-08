part of 'film_relation_graph_page.dart';

class _GraphCanvas extends StatefulWidget {
  const _GraphCanvas({
    super.key,
    required this.catalog,
    required this.nodes,
    required this.positions,
    required this.edges,
    required this.wallAreas,
    required this.onViewport,
    required this.folders,
    required this.motion,
    required this.selected,
    required this.anchor,
    required this.sources,
    required this.revision,
    required this.blocked,
    required this.flying,
    required this.onSelected,
    required this.onOpen,
    required this.onMenu,
    required this.onIdle,
    this.searchMatches = const {},
  });

  final FilmCatalogController catalog;
  final Map<String, FilmGraphNode> nodes;
  final Map<String, Offset> positions;
  final List<FilmGraphEdge> edges;
  final List<Rect> wallAreas;
  final ValueChanged<Rect> onViewport;
  final List<FilmGraphFolder> folders;
  final _GraphMotion motion;
  final String? selected, anchor;
  final Set<String>? sources;
  final int revision;
  final bool blocked;
  final String? flying;
  final ValueChanged<String?> onSelected;
  final ValueChanged<String> onOpen;
  final void Function(String, Offset) onMenu;
  final VoidCallback onIdle;
  final Set<String> searchMatches;

  @override
  State<_GraphCanvas> createState() => _GraphCanvasState();
}

class _GraphCanvasState extends State<_GraphCanvas>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  _GraphMotion get _motion => widget.motion;
  final _focus = FocusNode();
  ui.Image? _posterShadow;
  static const _shadowPadding = 56.0;

  /// 未悬停、未选中的卡片压暗程度。
  static const _cardDim = .42;
  static const _posterShadows = [
    BoxShadow(color: Color(0xAA000000), blurRadius: 32, offset: Offset(0, 14)),
    BoxShadow(color: Color(0x44000000), blurRadius: 6, offset: Offset(0, 2)),
  ];
  late final _focusFade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 155),
    value: widget.selected == null ? 0 : 1,
  );
  final _visible = <String>{};
  final _watch = ValueNotifier(<int, FilmWatchState>{});
  final _watchKnown = <int>{};
  int _watchGeneration = 0;
  bool _watchReading = false;
  Timer? _watchTimer;
  Timer? _artworkTimer;
  final _artwork = <String, ValueNotifier<bool>>{};
  final _emptyCover = ValueNotifier<ui.Image?>(null);
  final _wallCovers = <String, ValueListenable<ui.Image?>>{};
  final _wallTitles = <String, ({Object key, ui.Image image, Size size})>{};
  final _titleDims = <String, double>{};
  final _coverBlends = <String, double>{};
  final _badgeImages = <String, ({ui.Image image, Size size})>{};
  bool _wallRepaintScheduled = false;
  final _hovered = ValueNotifier<String?>(null);
  Offset? _hoverPoint;
  bool _hoverSuppressed = false;
  bool _coverRetainScheduled = false;
  double _textureBand = -.1;
  final _titleTextures = FilmGraphTitleTextureCache();
  late final _covers = FilmGraphCoverStore(widget.catalog.images);
  static const _decodeWidths = [96, 144, 192, 256, 342];
  int? _decodeWidth;
  final _labels = <(String, bool), TextPainter>{};
  final _labelImages = <(String, bool), ({ui.Image image, Size size})>{};
  int _geometryRevision = 0, _visibleRevision = 0;
  int _boundsRevision = -1;
  Rect? _cachedLocalBounds;
  ({SpringSimulation x, SpringSimulation y, Offset target, double start})?
  _cameraSpring;
  FilmGraphInertia? _inertia;
  double _inertiaStart = 0;
  Duration _lastMoveAt = Duration.zero;
  Offset _lastMovePoint = Offset.zero;
  Offset _moveVelocity = Offset.zero;
  Offset _rawPan = Offset.zero;
  late final Ticker _ticker = createTicker(_tick);
  late Map<String, Offset> positions = Map.of(widget.positions);
  Offset _camera = Offset.zero;
  double _scale = 1.08, _elapsed = 0;
  Rect? _reportedViewport;
  Size _size = Size.zero;
  int? _pointer;
  String? _click;
  Offset _down = Offset.zero, _clickPoint = Offset.zero;
  bool _primary = false;
  Offset _appliedPointer = Offset.zero;
  Offset? _pendingPointer;
  final _trackpadUpdates = <PointerPanZoomUpdateEvent>[];
  Offset _wheelPending = Offset.zero;
  Duration _clickTime = Duration.zero;
  bool _moved = false, _right = false, _initialCenter = true;
  VelocityTracker? _velocity;
  double? _trackpad;
  ThemeData? _theme;
  Locale? _locale;

  bool get moving =>
      _pointer != null ||
      _trackpad != null ||
      _wheelPending != Offset.zero ||
      _cameraSpring != null ||
      _inertia != null;

  static double _fixedScaleForWidth(double width) {
    if (width < 700) return .86;
    if (width < 1000) return .94;
    if (width < 1400) return 1.04;
    if (width < 1800) return 1.12;
    if (width < 2400) return 1.18;
    return 1.28;
  }

  Offset _screen(Offset point) => point * _scale + _camera;
  Offset _world(Offset point) => (point - _camera) / _scale;
  Rect _rect(String id) =>
      _screen(filmGraphPosterRect(positions[id]!).topLeft) &
      (filmGraphPosterSize * _scale);
  Rect _visualRect(String id) =>
      _rect(id).translate(0, -4 * _scale * (_coverBlends[id] ?? 0));
  bool get _reduced => MediaQuery.disableAnimationsOf(context);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.catalog.store.watchChanges.addListener(_watchChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_preparePosterShadow());
    });
  }

  Future<void> _preparePosterShadow() async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final poster =
        const Offset(_shadowPadding, _shadowPadding) & filmGraphPosterSize;
    for (final shade in _posterShadows) {
      final paint = shade.toPaint()
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, shade.blurRadius * .5);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          poster.shift(shade.offset),
          const Radius.circular(8),
        ),
        paint,
      );
    }
    final picture = recorder.endRecording();
    try {
      final image = await picture.toImage(
        (filmGraphPosterSize.width + _shadowPadding * 2).round(),
        (filmGraphPosterSize.height + _shadowPadding * 2).round(),
      );
      if (mounted) {
        setState(() => _posterShadow = image);
      } else {
        image.dispose();
      }
    } on Exception catch (error) {
      debugPrint('Film graph shadow preparation failed: ${error.runtimeType}');
    } finally {
      picture.dispose();
    }
  }

  @override
  void didUpdateWidget(_GraphCanvas old) {
    super.didUpdateWidget(old);
    if ((old.selected == null) != (widget.selected == null)) {
      _focusFade.animateTo(
        widget.selected == null ? 0 : 1,
        duration: _reduced ? Duration.zero : null,
        curve: Curves.easeOut,
      );
    }
    if (old.revision != widget.revision ||
        !setEquals(old.sources, widget.sources)) {
      _watchGeneration++;
      _clearLabels();
      _watchKnown.clear();
      _watch.value = {};
    }
    if (old.revision != widget.revision || old.positions.isEmpty) {
      _cancel(notify: false);
      if (_ticker.isActive) _ticker.stop();
      positions = Map.of(widget.positions);
      _initialCenter = true;
      _reportedViewport = null;
      _geometryRevision++;
    } else if (!mapEquals(old.positions, widget.positions)) {
      positions.removeWhere((id, _) => !widget.positions.containsKey(id));
      for (final entry in widget.positions.entries) {
        if (old.positions[entry.key] != entry.value) {
          positions[entry.key] = entry.value;
        }
      }
      final activeWorks = widget.nodes.values
          .map((node) => node.work?.id)
          .toSet();
      _watchKnown.removeWhere((id) => !activeWorks.contains(id));
      if (_watch.value.keys.any((id) => !activeWorks.contains(id))) {
        _watch.value = Map.of(_watch.value)
          ..removeWhere((id, _) => !activeWorks.contains(id));
      }
      _geometryRevision++;
    }
    if (!identical(old.folders, widget.folders)) _boundsRevision = -1;
    for (final id
        in _artwork.keys
            .where((id) => !widget.nodes.containsKey(id))
            .toList()) {
      _artwork.remove(id)!.dispose();
    }
    if (old.blocked != widget.blocked) {
      if (widget.blocked) {
        _cancel(notify: false);
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _updateHover();
        });
      }
    }
    if (_pointer == null &&
        _trackpad == null &&
        !listEquals(old.wallAreas, widget.wallAreas) &&
        _boundedCamera(_camera) != _camera) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            _pointer == null &&
            _trackpad == null &&
            !widget.blocked) {
          _settleCamera(Offset.zero);
          _motion.changed();
        }
      });
    }
  }

  @override
  void didChangeViewFocus(ViewFocusEvent event) {
    if (event.state == ViewFocusState.unfocused) {
      _hoverPoint = null;
      _cancel();
      _updateHover();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.catalog.store.watchChanges.removeListener(_watchChanged);
    _watchTimer?.cancel();
    _artworkTimer?.cancel();
    _watch.dispose();
    _hovered.dispose();
    _emptyCover.dispose();
    for (final texture in _wallCovers.values) {
      texture.removeListener(_wallCoverChanged);
    }
    _wallCovers.clear();
    _posterShadow?.dispose();
    for (final admitted in _artwork.values) {
      admitted.dispose();
    }
    _ticker.dispose();
    _focusFade.dispose();
    _focus.dispose();
    _clearLabels();
    for (final title in _wallTitles.values) {
      _titleTextures.releaseTitle(title.key);
    }
    _wallTitles.clear();
    _titleDims.clear();
    _coverBlends.clear();
    for (final badge in _badgeImages.values) {
      badge.image.dispose();
    }
    _badgeImages.clear();
    _titleTextures.clear();
    _covers.dispose();
    super.dispose();
  }

  Set<int> get _watchIds => {
    for (final id in _visible)
      if (widget.nodes[id] case final node?)
        if (node.target.available)
          if (node.work case final work?) work.id,
  };

  void _scheduleArtwork() {
    if (_artworkTimer?.isActive == true ||
        !_visible.any(
          (id) =>
              _artwork[id]?.value != true &&
              widget.nodes[id]?.work?.posterPath != null,
        )) {
      return;
    }
    _artworkTimer = Timer(const Duration(milliseconds: 30), () {
      if (!mounted) return;
      final center = _size.center(Offset.zero);
      final waiting =
          _visible
              .where(
                (id) =>
                    _artwork[id]?.value != true &&
                    widget.nodes[id]?.work?.posterPath != null,
              )
              .toList()
            ..sort(
              (a, b) => (_rect(a).center - center).distanceSquared.compareTo(
                (_rect(b).center - center).distanceSquared,
              ),
            );
      if (waiting.isEmpty) return;
      for (final id in waiting.take(6)) {
        _artwork.putIfAbsent(id, () => ValueNotifier(false)).value = true;
      }
      _motion.changed();
      _scheduleArtwork();
    });
  }

  void _watchChanged() {
    final store = widget.catalog.store;
    _watchGeneration++;
    _watchKnown.removeWhere((id) => store.watchChangeAffects(workId: id));
    _scheduleWatch();
  }

  void _scheduleWatch() {
    if (_watchReading ||
        _watchTimer?.isActive == true ||
        !_watchIds.any((id) => !_watchKnown.contains(id))) {
      return;
    }
    _watchTimer = Timer(const Duration(milliseconds: 45), _readWatch);
  }

  Future<void> _readWatch() async {
    final ids = _watchIds.difference(_watchKnown);
    if (ids.isEmpty) return;
    _watchReading = true;
    final generation = _watchGeneration;
    final scope = widget.catalog.sourceId;
    try {
      final states = await widget.catalog.store.workWatchStates(
        ids.toList(growable: false),
        sourceIds: scope == null ? widget.sources : {scope},
      );
      if (mounted && generation == _watchGeneration) {
        _watchKnown.addAll(ids);
        _watch.value = Map<int, FilmWatchState>.of(_watch.value)
          ..removeWhere((id, _) => ids.contains(id))
          ..addAll(states);
      }
    } on Exception catch (error) {
      debugPrint('Film graph badge query failed: ${error.runtimeType}');
      return;
    } finally {
      _watchReading = false;
    }
    if (mounted) _scheduleWatch();
  }

  void _clearLabels() {
    for (final label in _labels.values) {
      label.dispose();
    }
    _labels.clear();
    for (final texture in _labelImages.values) {
      texture.image.dispose();
    }
    _labelImages.clear();
  }

  ({ui.Image image, Size size}) _labelImage(
    String text,
    bool hot,
    TextPainter label,
  ) => _labelImages.putIfAbsent((text, hot), () {
    const density = 2.0;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..scale(density);
    label.paint(canvas, Offset.zero);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(
      (label.width * density).ceil(),
      (label.height * density).ceil(),
    );
    picture.dispose();
    return (image: image, size: Size(label.width, label.height));
  });

  int _decodeWidthFor(double scale, double dpr) {
    final desired = filmGraphPosterSize.width * scale * dpr * 1.5;
    for (final candidate in _decodeWidths) {
      if (candidate >= desired) return candidate;
    }
    return _decodeWidths.last;
  }

  static const _coverOversample = 1.35;

  /// 固定尺度下纹理始终按当前档生成，不再随缩放切换。
  double get _textureScale => _scale;

  ({ui.Image image, Size size}) _badgeTexture(String text) =>
      _badgeImages.putIfAbsent(text, () {
        final label = TextPainter(
          text: TextSpan(
            text: text,
            style: Theme.of(
              context,
            ).textTheme.labelSmall?.copyWith(color: Colors.white),
          ),
          maxLines: 1,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        const density = 2.0;
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder)..scale(density);
        label.paint(canvas, Offset.zero);
        final picture = recorder.endRecording();
        final image = picture.toImageSync(
          (label.width * density).ceil(),
          (label.height * density).ceil(),
        );
        picture.dispose();
        final size = Size(label.width, label.height);
        label.dispose();
        return (image: image, size: size);
      });

  Rect _folderScreenRect(FilmGraphFolder folder) =>
      _screen(folder.bounds.topLeft) & (folder.bounds.size * _scale);

  Widget _folder(FilmGraphFolder folder, ThemeData theme) {
    final box = _folderScreenRect(folder);
    final title = folder.series.name;
    return Positioned.fromRect(
      key: ValueKey((
        'film-graph-folder',
        '${folder.series.id}:${folder.bounds.topLeft}',
      )),
      rect: box,
      child: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Colors.white.withValues(alpha: .045),
                Colors.white.withValues(alpha: .012),
              ],
            ),
            borderRadius: BorderRadius.circular(20 * _scale),
            border: Border.all(color: Colors.white.withValues(alpha: .06)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: .18),
                blurRadius: 24 * _scale,
                offset: Offset(0, 10 * _scale),
              ),
            ],
          ),
          child: Align(
            alignment: Alignment.topLeft,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                20 * _scale,
                13 * _scale,
                16 * _scale,
                0,
              ),
              child: Transform.scale(
                scale: (16 * _scale).clamp(9, 23) / 16,
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 280,
                  child: FilmGraphTitleTexture(
                    title: title,
                    year: null,
                    maxLines: 1,
                    density: 1.5,
                    cache: _titleTextures,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: Colors.white.withValues(alpha: .64),
                      letterSpacing: .8,
                    ),
                    yearStyle: null,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Rect? get _localBounds {
    if (_boundsRevision == _geometryRevision) return _cachedLocalBounds;
    Rect? bounds;
    for (final point in positions.values) {
      final rect = filmGraphPosterRect(point);
      bounds = bounds?.expandToInclude(rect) ?? rect;
    }
    for (final folder in widget.folders) {
      bounds = bounds?.expandToInclude(folder.bounds) ?? folder.bounds;
    }
    _boundsRevision = _geometryRevision;
    return _cachedLocalBounds = bounds;
  }

  ui.Image? coverImage(String id) => _covers.image(id);

  Rect? posterBounds(String id) {
    if (!positions.containsKey(id) || _size.isEmpty) return null;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null) return null;
    final rect = _rect(id);
    return box.localToGlobal(rect.topLeft) & rect.size;
  }

  void center(String id) {
    if (!positions.containsKey(id)) return;
    _stopCamera();
    _camera = _boundedCamera(
      _size.center(Offset.zero) - positions[id]! * _scale,
    );
    _motion.changed();
  }

  void centerWorld(Offset world, {bool clamp = true}) {
    if (_size.isEmpty) return;
    _stopCamera();
    final target = _size.center(Offset.zero) - world * _scale;
    _camera = clamp ? _boundedCamera(target) : target;
    _motion.changed();
  }

  void _wheelScroll(PointerScrollEvent event) {
    if (widget.blocked || _pointer != null || _trackpad != null) return;
    final keys = HardwareKeyboard.instance;
    if (keys.isControlPressed || keys.isMetaPressed) return;
    var delta = event.scrollDelta;
    if (keys.isShiftPressed && delta.dx == 0) {
      delta = Offset(delta.dy, 0);
    }
    if (delta == Offset.zero) return;
    _cameraSpring = null;
    _inertia = null;
    _wheelPending += delta;
    _startTicker();
  }

  Offset _boundedCamera(Offset requested) {
    if (positions.isEmpty || _size.isEmpty) return requested;
    final horizontal = math.min(128.0, _size.width * .10);
    final vertical = math.min(112.0, _size.height * .13);
    double onAxis(
      double value,
      double start,
      double end,
      double viewport,
      double margin,
    ) {
      final startLimit = viewport - margin - end * _scale;
      final endLimit = margin - start * _scale;
      if (startLimit > endLimit) return (viewport - (start + end) * _scale) / 2;
      return value.clamp(startLimit, endLimit);
    }

    final areas = widget.wallAreas.isEmpty ? [_localBounds!] : widget.wallAreas;
    var nearest = requested;
    var distance = double.infinity;
    for (final area in areas) {
      final candidate = Offset(
        onAxis(requested.dx, area.left, area.right, _size.width, horizontal),
        onAxis(requested.dy, area.top, area.bottom, _size.height, vertical),
      );
      final offset = (candidate - requested).distanceSquared;
      if (offset == 0) return requested;
      if (offset < distance) {
        nearest = candidate;
        distance = offset;
      }
    }
    return nearest;
  }

  void _pan(Offset delta) {
    _rawPan += delta;
    final limit = _boundedCamera(_rawPan);
    final excess = _rawPan - limit;
    if (_reduced || excess == Offset.zero) {
      _camera = limit;
    } else {
      final distance = excess.distance;
      if (distance > 220) _rawPan = limit + excess * (220 / distance);
      _camera = limit + excess * (38 / (38 + distance));
    }
  }

  void _stopCamera() {
    _cameraSpring = null;
    _inertia = null;
    _wheelPending = Offset.zero;
  }

  void _wheelPan(Offset delta) {
    _rawPan = _camera + delta;
    _camera = _boundedCamera(_rawPan);
  }

  void _scheduleCoverRetain() {
    if (_coverRetainScheduled) return;
    _coverRetainScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _coverRetainScheduled = false;
      if (mounted) _covers.retain(_visible);
    });
  }

  void _wallCoverChanged() => _motion.changed();

  void _scheduleWallRepaint() {
    if (_wallRepaintScheduled) return;
    _wallRepaintScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _wallRepaintScheduled = false;
      if (mounted) _motion.changed();
    });
  }

  void _syncWallTitles() {
    final defaults = DefaultTextStyle.of(context);
    final theme = Theme.of(context);
    final bold = MediaQuery.boldTextOf(context);
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final heightBehavior =
        defaults.textHeightBehavior ??
        DefaultTextHeightBehavior.maybeOf(context);
    final width = filmGraphPosterSize.width - 14;
    final density = 2.0 * dpr;
    final titleStyle = _effectiveTitleStyle(
      defaults.style,
      theme.textTheme.titleSmall?.copyWith(
        color: Colors.white.withValues(alpha: .92),
        fontWeight: FontWeight.w600,
      ),
      bold,
    );
    final yearStyle = _effectiveTitleStyle(
      defaults.style,
      theme.textTheme.labelSmall?.copyWith(
        color: Colors.white.withValues(alpha: .65),
      ),
      bold,
    );
    for (final id in _visible) {
      final node = widget.nodes[id];
      final title = node?.work?.title ?? context.l10n.text('作品不可用');
      final year = node?.work?.year;
      final key = _titleTextures.titleKey(
        title: title,
        year: year,
        titleStyle: titleStyle,
        yearStyle: yearStyle,
        width: width,
        density: density,
        maxLines: 2,
        scaler: scaler,
        direction: direction,
        heightBehavior: heightBehavior,
        widthBasis: defaults.textWidthBasis,
        align: defaults.textAlign ?? TextAlign.start,
      );
      final existing = _wallTitles[id];
      if (existing?.key == key) continue;
      if (existing != null) _titleTextures.releaseTitle(existing.key);
      final resolved = _titleTextures.resolveTitle(
        title: title,
        year: year,
        titleStyle: titleStyle,
        yearStyle: yearStyle,
        width: width,
        density: density,
        maxLines: 2,
        scaler: scaler,
        direction: direction,
        heightBehavior: heightBehavior,
        widthBasis: defaults.textWidthBasis,
        align: defaults.textAlign ?? TextAlign.start,
      );
      _wallTitles[id] = resolved;
      _titleDims.putIfAbsent(id, () => _cardDim);
    }
    for (final id in _wallTitles.keys.toList()) {
      if (_visible.contains(id)) continue;
      _titleTextures.releaseTitle(_wallTitles.remove(id)!.key);
      _titleDims.remove(id);
    }
  }

  TextStyle _effectiveTitleStyle(TextStyle base, TextStyle? style, bool bold) {
    final effective = style == null || style.inherit
        ? base.merge(style)
        : style;
    return bold
        ? effective.merge(const TextStyle(fontWeight: FontWeight.bold))
        : effective;
  }

  void _syncWallCovers() {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final width = (filmGraphPosterSize.width * _textureScale * dpr).ceil();
    final oversampled = (width * _coverOversample).ceil();
    for (final id in _visible) {
      if (_artwork[id]?.value != true) continue;
      final node = widget.nodes[id];
      if (node == null) continue;
      final texture = _covers.ensure(
        id,
        node.work?.posterPath,
        _decodeWidth ?? 342,
        oversampled,
      );
      final existing = _wallCovers[id];
      if (identical(existing, texture)) continue;
      existing?.removeListener(_wallCoverChanged);
      texture.addListener(_wallCoverChanged);
      _wallCovers[id] = texture;
    }
    for (final id in _wallCovers.keys.toList()) {
      if (_visible.contains(id)) continue;
      _wallCovers.remove(id)?.removeListener(_wallCoverChanged);
    }
  }

  void _startTicker() {
    if (_ticker.isActive) return;
    _elapsed = 0;
    _ticker.start();
  }

  void _settleCamera(Offset velocity) {
    final legal = _boundedCamera(_camera);
    final speed = Offset(
      velocity.dx.clamp(-1100, 1100),
      velocity.dy.clamp(-1100, 1100),
    );
    final target = (_camera - legal).distance > 1
        ? legal
        : _boundedCamera(_camera + speed * .075);
    if (_reduced || (_camera - target).distance < 1) {
      _camera = legal;
      return;
    }
    _startTicker();
    final spring = SpringDescription.withDampingRatio(
      mass: 1,
      stiffness: 265,
      ratio: .85,
    );
    final seed = legal == target && (_camera - legal).distance > 1
        ? Offset.zero
        : speed;
    _cameraSpring = (
      x: SpringSimulation(spring, _camera.dx, target.dx, seed.dx),
      y: SpringSimulation(spring, _camera.dy, target.dy, seed.dy),
      target: target,
      start: _elapsed,
    );
  }

  void _startInertia(Offset direction, double amplitude) {
    _startTicker();
    _inertiaStart = _elapsed;
    _inertia = FilmGraphInertia(
      from: _camera,
      direction: direction,
      amplitude: amplitude,
    );
  }

  String? _hit(Offset point) {
    final world = _world(point);
    for (final id in _visible.toList().reversed) {
      if (filmGraphPosterRect(positions[id]!).contains(world)) return id;
    }
    return null;
  }

  void _updateHover() {
    if (_hoverSuppressed || widget.blocked || moving) {
      return;
    }
    final point = _hoverPoint;
    if (point == null) {
      _hovered.value = null;
      return;
    }
    final hit = _hit(point);
    final previous = _hovered.value;
    final atPreviousEdge =
        previous != null &&
        positions.containsKey(previous) &&
        _rect(previous).inflate(4).contains(point);
    if (hit != previous && (hit != null || !atPreviousEdge)) {
      _hovered.value = hit;
    }
  }

  void _press(PointerDownEvent event) {
    if (_pointer != null ||
        _trackpad != null ||
        widget.blocked ||
        (event.buttons &
                (kPrimaryButton | kSecondaryButton | kMiddleMouseButton)) ==
            0) {
      return;
    }
    _stopCamera();
    _rawPan = _camera;
    _focus.requestFocus();
    _pointer = event.pointer;
    _down = event.localPosition;
    _appliedPointer = _down;
    _lastMoveAt = event.timeStamp;
    _lastMovePoint = _down;
    _moveVelocity = Offset.zero;
    if (event.kind == PointerDeviceKind.mouse) _hoverPoint = _down;
    _moved = false;
    _right = (event.buttons & kSecondaryButton) != 0;
    _primary = (event.buttons & kPrimaryButton) != 0 && !_right;
    if (!_right) {
      _velocity = VelocityTracker.withKind(event.kind)
        ..addPosition(event.timeStamp, _down);
    }
  }

  void _move(PointerMoveEvent event) {
    if (_pointer != event.pointer || _right) return;
    final elapsed = event.timeStamp - _lastMoveAt;
    if (elapsed > Duration.zero) {
      _moveVelocity =
          (event.localPosition - _lastMovePoint) /
          (elapsed.inMicroseconds / Duration.microsecondsPerSecond);
    }
    _lastMoveAt = event.timeStamp;
    _lastMovePoint = event.localPosition;
    if (event.kind == PointerDeviceKind.mouse) {
      _hoverPoint = event.localPosition;
    }
    if (!_moved) {
      if ((event.localPosition - _down).distance < 5) return;
      _moved = true;
      // 拖动画布期间不把按下的封面当作悬停目标；松开后等下一次真实移动再恢复。
      _hoverSuppressed = true;
      _hoverPoint = null;
      _hovered.value = null;
    }
    _click = null;
    _velocity?.addPosition(event.timeStamp, event.localPosition);
    _pendingPointer = event.localPosition;
    _startTicker();
  }

  void _applyPointer(Offset point) {
    _pendingPointer = null;
    final delta = point - _appliedPointer;
    _appliedPointer = point;
    if (delta == Offset.zero) return;
    _pan(delta);
  }

  void _applyTrackpad() {
    for (final event in _trackpadUpdates) {
      _pan(event.panDelta);
    }
    _trackpadUpdates.clear();
  }

  void _up(PointerUpEvent event) {
    if (_pointer != event.pointer) return;
    if (event.kind == PointerDeviceKind.mouse) {
      _hoverPoint = event.localPosition;
    }
    if (_moved) _applyPointer(event.localPosition);
    _velocity?.addPosition(event.timeStamp, event.localPosition);
    final pixelVelocity =
        _velocity?.getVelocity().pixelsPerSecond ?? Offset.zero;
    _pointer = null;
    _velocity = null;
    if (_moved) {
      final fresh =
          event.timeStamp - _lastMoveAt <= FilmGraphInertia.staleRelease;
      final speed = _moveVelocity.distance;
      final legal = _boundedCamera(_camera);
      final canCoast = (legal - _camera).distance <= .01;
      if (!_reduced &&
          _primary &&
          fresh &&
          canCoast &&
          speed >= FilmGraphInertia.minSpeed) {
        final capped = math.min(speed, FilmGraphInertia.maxSpeed);
        _startInertia(_moveVelocity / speed, capped * FilmGraphInertia.power);
        _motion.changed();
        widget.onIdle();
        return;
      }
      _settleCamera(fresh ? pixelVelocity : Offset.zero);
      _motion.changed();
      widget.onIdle();
      return;
    }
    if (!_moved) _hoverSuppressed = false;
    final id = _hit(event.localPosition);
    if (id == null) {
      if (!_right) widget.onSelected(null);
      _updateHover();
      widget.onIdle();
      return;
    }
    widget.onSelected(id);
    _updateHover();
    if (_right) {
      _click = null;
      widget.onMenu(id, event.position);
    } else if (_click == id &&
        event.timeStamp - _clickTime <= kDoubleTapTimeout &&
        (event.localPosition - _clickPoint).distance < 18) {
      _click = null;
      widget.onOpen(id);
    } else {
      _click = id;
      _clickTime = event.timeStamp;
      _clickPoint = event.localPosition;
      widget.onIdle();
    }
  }

  void cancel() {
    _cancel();
  }

  void _cancel({bool notify = true}) {
    final panning =
        _cameraSpring != null ||
        _inertia != null ||
        _trackpad != null ||
        (_pointer != null && _moved);
    _pointer = null;
    _trackpad = null;
    _trackpadUpdates.clear();
    _pendingPointer = null;
    _velocity = null;
    _click = null;
    _stopCamera();
    if (panning) _camera = _boundedCamera(_camera);
    if (_ticker.isActive) _ticker.stop();
    if (notify) _motion.changed();
  }

  void _tick(Duration duration) {
    final previous = _elapsed;
    _elapsed = duration.inMicroseconds / Duration.microsecondsPerSecond;
    var changed = false;
    if (_pendingPointer case final point?) {
      _applyPointer(point);
      changed = true;
    }
    if (_trackpadUpdates.isNotEmpty) {
      _applyTrackpad();
      changed = true;
    }
    if (_wheelPending != Offset.zero) {
      final dt = ((_elapsed - previous) * 1000).clamp(0.0, 50.0);
      final factor = _reduced ? 1.0 : 1 - math.exp(-dt / 80);
      var step = _wheelPending * factor;
      final rest = _wheelPending - step;
      if (rest.distance < .5) {
        step = _wheelPending;
        _wheelPending = Offset.zero;
      } else {
        _wheelPending = rest;
      }
      _wheelPan(-step);
      changed = true;
    }
    if (_inertia case final inertia?) {
      final t = _elapsed - _inertiaStart;
      final requested = inertia.positionAt(t);
      final legal = _boundedCamera(requested);
      _camera = legal;
      changed = true;
      if (inertia.doneAt(t) || (legal - requested).distance > .01) {
        _inertia = null;
      }
    }
    if (_cameraSpring case final spring?) {
      final t = _elapsed - spring.start;
      if (_springSettled(spring.x, spring.y, spring.target, t, 1)) {
        _camera = spring.target;
        _cameraSpring = null;
      } else {
        _camera = Offset(spring.x.x(t), spring.y.x(t));
      }
      changed = true;
    }
    if (changed) _motion.changed();
    if (_cameraSpring == null &&
        _wheelPending == Offset.zero &&
        _inertia == null) {
      _ticker.stop();
      if (!moving) {
        _updateHover();
        widget.onIdle();
      }
    }
  }

  bool _springSettled(
    SpringSimulation x,
    SpringSimulation y,
    Offset target,
    double time,
    double scale,
  ) {
    final rest = (Offset(x.x(time), y.x(time)) - target).distance * scale;
    final speed = Offset(x.dx(time), y.dx(time)).distance * scale;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return rest * dpr < .25 && speed * dpr < 4;
  }

  KeyEventResult _key(FocusNode _, KeyEvent event) {
    if (widget.blocked || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final select = widget.selected;
    if (key == LogicalKeyboardKey.escape && moving) {
      _cancel();
      widget.onIdle();
    } else if (key == LogicalKeyboardKey.enter && select != null) {
      widget.onOpen(select);
    } else if (key == LogicalKeyboardKey.home && select != null) {
      center(select);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  Widget _face(FilmGraphNode node, ThemeData theme) {
    final l10n = context.l10n;
    final title = node.work?.title ?? l10n.text('作品不可用');
    final available = node.target.available;
    final selected = widget.selected == node.identity;
    final searching = widget.searchMatches.isNotEmpty;
    final searchMatch = widget.searchMatches.contains(node.identity);

    final duration = _reduced
        ? Duration.zero
        : const Duration(milliseconds: 200);
    final year = node.work?.year;
    // 悬停与选中只缩放封面，标题、角标和边框保持静止。
    final admitted = _artwork.putIfAbsent(
      node.identity,
      () => ValueNotifier(false),
    );
    final cover = ValueListenableBuilder<String?>(
      valueListenable: _hovered,
      builder: (_, hovered, _) {
        final dim = selected || (searching && searchMatch)
            ? 0.0
            : (hovered == node.identity ? 0.0 : _cardDim);
        final active = (selected || hovered == node.identity) && !_reduced;
        return TweenAnimationBuilder<double>(
          tween: Tween<double>(end: dim),
          duration: duration,
          curve: active ? Curves.easeOutCubic : Curves.easeInOutCubic,
          builder: (_, dimValue, _) => Stack(
            fit: StackFit.expand,
            clipBehavior: Clip.none,
            children: [
              if (_titleDims[node.identity] != dimValue)
                Builder(
                  builder: (_) {
                    _titleDims[node.identity] = dimValue;
                    _scheduleWallRepaint();
                    return const SizedBox.shrink();
                  },
                ),
              TweenAnimationBuilder<double>(
                tween: Tween<double>(end: active ? 1 : 0),
                duration: duration,
                curve: active ? Curves.easeOutCubic : Curves.easeInOutCubic,
                builder: (_, blend, _) => ValueListenableBuilder<bool>(
                  valueListenable: admitted,
                  builder: (_, isAdmitted, _) {
                    if (_coverBlends[node.identity] != blend) {
                      _coverBlends[node.identity] = blend;
                      _scheduleWallRepaint();
                    }
                    final path = isAdmitted ? node.work?.posterPath : null;
                    final texture = active && isAdmitted
                        ? _covers.ensure(
                            node.identity,
                            path,
                            _decodeWidth ?? 342,
                            (filmGraphPosterSize.width *
                                    _textureScale *
                                    _coverOversample *
                                    MediaQuery.devicePixelRatioOf(context))
                                .ceil(),
                          )
                        : _emptyCover;
                    return SizedBox.expand(
                      child: FilmGraphCover(
                        texture: texture,
                        selectedTexture: null,
                        path: path,
                        dim: dimValue,
                        blend: 0,
                        overlayOnly: true,
                      ),
                    );
                  },
                ),
              ),
              Positioned(
                left: 9 - FilmGraphTitleTexture.padding,
                right: 9 - FilmGraphTitleTexture.padding,
                bottom: 12 - FilmGraphTitleTexture.padding,
                child: FilmGraphTitleTexture(
                  title: title,
                  year: year,
                  cache: _titleTextures,
                  dim: dimValue,
                  density: (1.8 * _textureScale / 1.75).clamp(.8, 1.8),
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: Colors.white.withValues(alpha: .92),
                    fontWeight: FontWeight.w600,
                  ),
                  yearStyle: theme.textTheme.labelSmall?.copyWith(
                    color: Colors.white.withValues(alpha: .65),
                  ),
                  paint: false,
                ),
              ),
            ],
          ),
        );
      },
    );
    return Focus(
      onFocusChange: (focused) {
        if (focused) widget.onSelected(node.identity);
      },
      child: Semantics(
        button: true,
        selected: widget.selected == node.identity,
        label: title,
        onTap: available ? () => widget.onOpen(node.identity) : null,
        child: cover,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final locale = Localizations.localeOf(context);
    if (_theme != theme || _locale != locale) {
      _theme = theme;
      _locale = locale;
      _clearLabels();
    }
    final titles = {
      for (final edge in widget.edges)
        edge.type: context.l10n.text(edge.type.label),
    };
    final painter = _GraphPainter(this, theme, titles);
    final faces = <String, Widget>{};
    (int, int, Offset, Size)? lastCards;
    Widget? cards;
    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _key,
      child: ClipRect(
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _press,
          onPointerHover: (event) {
            _hoverSuppressed = false;
            _hoverPoint = event.localPosition;
            _updateHover();
          },
          onPointerMove: _move,
          onPointerUp: _up,
          onPointerCancel: (_) {
            _cancel();
            widget.onIdle();
          },
          onPointerSignal: (event) {
            if (event is PointerScrollEvent && !widget.blocked) {
              GestureBinding.instance.pointerSignalResolver.register(event, (
                signal,
              ) {
                _wheelScroll(signal as PointerScrollEvent);
              });
            }
          },
          onPointerPanZoomStart: (_) {
            if (_pointer == null && !widget.blocked) {
              _stopCamera();
              _rawPan = _camera;
              _trackpad = 1;
            }
          },
          onPointerPanZoomUpdate: (event) {
            if (_trackpad == null || widget.blocked) return;
            _trackpadUpdates.add(event);
            _startTicker();
          },
          onPointerPanZoomEnd: (_) {
            if (_trackpad == null) return;
            _applyTrackpad();
            _trackpad = null;
            _settleCamera(Offset.zero);
            _motion.changed();
            widget.onIdle();
          },
          child: LayoutBuilder(
            builder: (context, constraints) {
              final size = constraints.biggest;
              if (_size != size) {
                _camera += size.center(Offset.zero) - _size.center(Offset.zero);
                _size = size;
                _stopCamera();
                _scale = _fixedScaleForWidth(size.width);
                _camera = _boundedCamera(_camera);
                _rawPan = _camera;
              }
              if (_initialCenter && positions.isNotEmpty) {
                _initialCenter = false;
                _scale = _fixedScaleForWidth(size.width);
                final center =
                    positions[widget.anchor] ??
                    positions[widget.selected] ??
                    _localBounds!.center;
                _camera = _boundedCamera(
                  size.center(Offset.zero) - center * _scale,
                );
              }
              return AnimatedBuilder(
                animation: _motion,
                builder: (_, _) {
                  if (!moving) {
                    final width = _decodeWidthFor(
                      _scale,
                      MediaQuery.devicePixelRatioOf(context),
                    );
                    if (width != _decodeWidth) {
                      _decodeWidth = width;
                      // 档位切换后卡片按新解码宽度重建，纹理与布局数据复用。
                      faces.clear();
                      lastCards = null;
                    }
                    if (_textureBand != _textureScale) {
                      _textureBand = _textureScale;
                      faces.clear();
                      lastCards = null;
                    }
                  }
                  final viewport = Offset.zero & size;
                  final world = _world(viewport.topLeft) & (size / _scale);
                  if (_reportedViewport == null ||
                      (_reportedViewport!.center - world.center).distance >
                          120 ||
                      (_reportedViewport!.width - world.width).abs() > 100 ||
                      (_reportedViewport!.height - world.height).abs() > 100) {
                    _reportedViewport = world;
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) widget.onViewport(world);
                    });
                  }
                  // 海报共用镜头矩阵，保留固定世界尺寸与相对位置。
                  const originStep = 1024.0;
                  final origin = Offset(
                    (world.left / originStep).floorToDouble() * originStep -
                        originStep,
                    (world.top / originStep).floorToDouble() * originStep -
                        originStep,
                  );
                  final translation = _screen(origin);
                  final enter = world.inflate(160 / _scale);
                  final retain = world.inflate(270 / _scale);
                  final retained = _visible.length;
                  _visible.removeWhere(
                    (id) =>
                        !positions.containsKey(id) ||
                        !retain.overlaps(filmGraphPosterRect(positions[id]!)),
                  );
                  if (_visible.length != retained) _visibleRevision++;
                  for (final entry in positions.entries) {
                    if (!_visible.contains(entry.key) &&
                        enter.overlaps(filmGraphPosterRect(entry.value))) {
                      _visible.add(entry.key);
                      _visibleRevision++;
                    }
                  }
                  _scheduleCoverRetain();
                  _syncWallCovers();
                  _syncWallTitles();
                  if (lastCards?.$2 != _visibleRevision) {
                    _scheduleWatch();
                    _scheduleArtwork();
                  }
                  final extent = Size(
                    ((world.width / originStep).ceil() + 2) * originStep,
                    ((world.height / originStep).ceil() + 2) * originStep,
                  );
                  final cardsRevision = (
                    _geometryRevision,
                    _visibleRevision,
                    origin,
                    extent,
                  );
                  if (lastCards != cardsRevision) {
                    lastCards = cardsRevision;
                    cards = _cards(theme, faces, origin, extent);
                  }
                  final scene = Stack(
                    fit: StackFit.expand,
                    clipBehavior: Clip.none,
                    children: [
                      for (final folder in widget.folders)
                        if (viewport.overlaps(_folderScreenRect(folder)))
                          _folder(folder, theme),
                      CustomPaint(painter: _WallCoverPainter(this)),
                      CustomPaint(painter: painter),
                      Positioned(
                        left: 0,
                        top: 0,
                        child: Transform(
                          transform: Matrix4.translationValues(
                            translation.dx,
                            translation.dy,
                            0,
                          )..scaleByDouble(_scale, _scale, 1, 1),
                          child: cards,
                        ),
                      ),
                      IgnorePointer(
                        child: CustomPaint(painter: _WallTitlePainter(this)),
                      ),
                      IgnorePointer(
                        child: CustomPaint(
                          painter: _WallWatchPainter(
                            this,
                            Theme.of(context).colorScheme.primary,
                          ),
                        ),
                      ),
                      IgnorePointer(
                        child: CustomPaint(painter: _WallStatePainter(this)),
                      ),
                    ],
                  );
                  return MouseRegion(
                    onExit: (_) {
                      _hoverPoint = null;
                      _updateHover();
                    },
                    child: scene,
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _cards(
    ThemeData theme,
    Map<String, Widget> faces,
    Offset origin,
    Size extent,
  ) {
    final order = _visible;
    final duration = _reduced
        ? Duration.zero
        : const Duration(milliseconds: 180);
    // 卡片内容直接随镜头绘制：封面与标题都是静态纹理，
    // 移动路径上不再保留合成层，避免缓存位图被设备像素吸附。
    return SizedBox.fromSize(
      size: extent,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          for (final id in order)
            Positioned.fromRect(
              key: ValueKey(id),
              rect: filmGraphPosterRect(positions[id]!).shift(-origin),
              child: _GraphCardFade(
                opacity: id == widget.flying ? 0 : 1,
                duration: id == widget.flying ? Duration.zero : duration,
                child: faces.putIfAbsent(
                  id,
                  () => _face(widget.nodes[id]!, theme),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _GraphMotion extends ChangeNotifier {
  void changed() => notifyListeners();
}

/// 卡片渐隐；全显后不再额外保留透明度合成层。
class _GraphCardFade extends ImplicitlyAnimatedWidget {
  const _GraphCardFade({
    required this.opacity,
    required this.child,
    required super.duration,
  }) : super(curve: Curves.easeOut);

  final double opacity;
  final Widget child;

  @override
  AnimatedWidgetBaseState<_GraphCardFade> createState() =>
      _GraphCardFadeState();
}

class _GraphCardFadeState extends AnimatedWidgetBaseState<_GraphCardFade> {
  Tween<double>? _opacity;

  @override
  void forEachTween(TweenVisitor<dynamic> visitor) {
    _opacity =
        visitor(
              _opacity,
              widget.opacity,
              (dynamic value) => Tween<double>(begin: value as double),
            )
            as Tween<double>?;
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: animation,
    child: widget.child,
    builder: (_, child) => _CardOpacity(
      opacity: _opacity!.evaluate(animation).clamp(0.0, 1.0),
      child: child!,
    ),
  );
}

class _CardOpacity extends Opacity {
  const _CardOpacity({required super.opacity, super.child});

  @override
  RenderOpacity createRenderObject(BuildContext context) =>
      _RenderCardOpacity(opacity: opacity);
}

class _RenderCardOpacity extends RenderOpacity {
  _RenderCardOpacity({required super.opacity});

  // 全显时由父层直接绘制，避免卡片进入按整数像素对齐的合成路径。
  @override
  bool get alwaysNeedsCompositing =>
      opacity < 1 && super.alwaysNeedsCompositing;
}

class _WallCoverPainter extends CustomPainter {
  _WallCoverPainter(this.scene) : super(repaint: scene._motion);

  final _GraphCanvasState scene;

  @override
  void paint(Canvas canvas, Size size) {
    final viewport = Offset.zero & size;
    final shadow = scene._posterShadow;
    for (final id in scene._visible) {
      if (id == scene.widget.flying) continue;
      final rect = scene._visualRect(id);
      if (!rect
          .inflate(_GraphCanvasState._shadowPadding * scene._scale)
          .overlaps(viewport)) {
        continue;
      }
      final contact = RRect.fromRectAndRadius(
        rect.inflate(scene._scale),
        Radius.circular(8 * scene._scale),
      );
      canvas.drawRRect(
        contact,
        Paint()
          ..color = Colors.black.withValues(alpha: .24)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5 * scene._scale
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, 2.5 * scene._scale),
      );
      if (shadow != null) {
        canvas.drawImageRect(
          shadow,
          Rect.fromLTWH(
            0,
            0,
            shadow.width.toDouble(),
            shadow.height.toDouble(),
          ),
          rect.inflate(_GraphCanvasState._shadowPadding * scene._scale),
          Paint()..filterQuality = FilterQuality.low,
        );
      }
      final image = scene._covers.image(id);
      if (image == null) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(8)),
          Paint()..color = const Color(0xFF16161B),
        );
        continue;
      }
      final progress = scene._coverBlends[id] ?? 0;
      final baseDim = _GraphCanvasState._cardDim * (1 - progress);
      final baseValue =
          (255 * (1 - baseDim)).round().clamp(0, 255).toDouble() / 255;
      final paint = Paint()
        ..filterQuality = FilterQuality.low
        ..colorFilter = ColorFilter.matrix([
          baseValue,
          0,
          0,
          0,
          0,
          0,
          baseValue,
          0,
          0,
          0,
          0,
          0,
          baseValue,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
        ]);
      final zoom = 1 + .05 * progress;
      final drawRect = Rect.fromCenter(
        center: rect.center,
        width: rect.width * zoom,
        height: rect.height * zoom,
      );
      if (progress > .001) {
        canvas.save();
        canvas.clipRRect(
          RRect.fromRectAndRadius(rect, Radius.circular(8 * scene._scale)),
        );
        canvas.drawImageRect(
          image,
          Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
          drawRect,
          paint,
        );
        canvas.restore();
      } else {
        canvas.drawImageRect(
          image,
          Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
          drawRect,
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_WallCoverPainter old) => true;
}

class _WallTitlePainter extends CustomPainter {
  _WallTitlePainter(this.scene) : super(repaint: scene._motion);

  final _GraphCanvasState scene;

  @override
  void paint(Canvas canvas, Size size) {
    final viewport = Offset.zero & size;
    for (final id in scene._visible) {
      if (id == scene.widget.flying) continue;
      final title = scene._wallTitles[id];
      if (title == null) continue;
      final rect = scene._visualRect(id);
      final destination = Rect.fromLTWH(
        rect.left + 7 * scene._scale,
        rect.bottom - (10 + title.size.height) * scene._scale,
        title.size.width * scene._scale,
        title.size.height * scene._scale,
      );
      final zoom = 1 + .012 * (scene._coverBlends[id] ?? 0);
      final titleRect = Rect.fromCenter(
        center: destination.center,
        width: destination.width * zoom,
        height: destination.height * zoom,
      );
      if (!titleRect.overlaps(viewport)) continue;
      final titleDim = scene._titleDims[id] ?? _GraphCanvasState._cardDim;
      final value =
          (255 * (1 - titleDim)).round().clamp(0, 255).toDouble() / 255;
      canvas.drawImageRect(
        title.image,
        Rect.fromLTWH(
          0,
          0,
          title.image.width.toDouble(),
          title.image.height.toDouble(),
        ),
        titleRect.shift(Offset(0, scene._scale)),
        Paint()
          ..filterQuality = FilterQuality.low
          ..colorFilter = const ColorFilter.matrix([
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            .55,
            0,
          ]),
      );
      canvas.drawImageRect(
        title.image,
        Rect.fromLTWH(
          0,
          0,
          title.image.width.toDouble(),
          title.image.height.toDouble(),
        ),
        titleRect,
        Paint()
          ..filterQuality = FilterQuality.low
          ..colorFilter = ColorFilter.matrix([
            value,
            0,
            0,
            0,
            0,
            0,
            value,
            0,
            0,
            0,
            0,
            0,
            value,
            0,
            0,
            0,
            0,
            0,
            1,
            0,
          ]),
      );
    }
  }

  @override
  bool shouldRepaint(_WallTitlePainter old) => true;
}

class _WallWatchPainter extends CustomPainter {
  _WallWatchPainter(this.scene, this.primary)
    : super(repaint: Listenable.merge([scene._motion, scene._watch]));

  final _GraphCanvasState scene;
  final Color primary;

  @override
  void paint(Canvas canvas, Size size) {
    final states = scene._watch.value;
    if (states.isEmpty) return;
    final viewport = Offset.zero & size;
    for (final id in scene._visible) {
      final node = scene.widget.nodes[id];
      if (node == null || !node.target.available) continue;
      final watch = states[node.work?.id];
      if (watch == null) continue;
      final rect = scene._visualRect(id);
      if (!rect.overlaps(viewport)) continue;
      final scale = scene._scale;
      if (watch.status == FilmWatchStatus.unwatched) {
        final side = 28 * scale;
        const radius = 8.0;
        final r = radius * scale;
        final path = Path()
          ..moveTo(rect.left, rect.top + r)
          ..quadraticBezierTo(rect.left, rect.top, rect.left + r, rect.top)
          ..lineTo(rect.left + side, rect.top)
          ..lineTo(rect.left, rect.top + side)
          ..close();
        canvas.drawPath(path, Paint()..color = const Color(0xFFFF9500));
      }
      final fraction = watch.status == FilmWatchStatus.inProgress
          ? watch.fraction
          : null;
      if (fraction == null) continue;
      final inset = 5 * scale;
      final height = 4 * scale;
      final left = rect.left + inset;
      final width = rect.width - inset * 2;
      final top = rect.bottom - inset - height;
      if (width <= 0) continue;
      final radius = Radius.circular(height / 2);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(left, top, width * fraction.clamp(0.0, 1.0), height),
          radius,
        ),
        Paint()..color = primary,
      );
    }
  }

  @override
  bool shouldRepaint(_WallWatchPainter old) =>
      old.primary != primary || old.scene != scene;
}

class _WallStatePainter extends CustomPainter {
  _WallStatePainter(this.scene) : super(repaint: scene._motion);

  final _GraphCanvasState scene;

  @override
  void paint(Canvas canvas, Size size) {
    final viewport = Offset.zero & size;
    final selected = scene.widget.selected;
    final searching = scene.widget.searchMatches.isNotEmpty;
    const ice = Color(0xFFACD6FF);
    for (final id in scene._visible) {
      final rect = scene._visualRect(id);
      if (!rect.overlaps(viewport)) continue;
      final radius = Radius.circular(8 * scene._scale);
      final selectedCard = selected == id;
      final searchMatch = scene.widget.searchMatches.contains(id);
      final shape = RRect.fromRectAndRadius(rect.deflate(.5), radius);
      if (selectedCard) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect.inflate(2 * scene._scale), radius),
          Paint()
            ..color = Colors.black.withValues(alpha: .20)
            ..maskFilter = MaskFilter.blur(BlurStyle.normal, 12 * scene._scale),
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect.deflate(1), radius),
          Paint()
            ..color = ice.withValues(alpha: .28)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 3.5 * scene._scale
            ..maskFilter = MaskFilter.blur(BlurStyle.normal, 4 * scene._scale),
        );
      }
      if (selectedCard || (searching && searchMatch)) {
        canvas.drawRRect(
          shape,
          Paint()
            ..color = selectedCard ? ice : ice.withValues(alpha: .38)
            ..style = PaintingStyle.stroke
            ..strokeWidth = scene._scale,
        );
      }
      final node = scene.widget.nodes[id];
      if (node == null ||
          (id != scene.widget.anchor && node.target.available)) {
        continue;
      }
      final text = scene.context.l10n.text(
        node.target.available ? '当前作品' : '当前来源不可用',
      );
      final badge = scene._badgeTexture(text);
      final left = rect.left + 8 * scene._scale;
      final top = rect.top + 8 * scene._scale;
      final paddingX = 6 * scene._scale;
      final paddingY = 3 * scene._scale;
      final badgeShape = RRect.fromRectAndRadius(
        Rect.fromLTWH(
          left,
          top,
          badge.size.width * scene._scale + paddingX * 2,
          badge.size.height * scene._scale + paddingY * 2,
        ),
        Radius.circular(5 * scene._scale),
      );
      canvas.drawRRect(badgeShape, Paint()..color = const Color(0xCF16161B));
      canvas.drawImageRect(
        badge.image,
        Rect.fromLTWH(
          0,
          0,
          badge.image.width.toDouble(),
          badge.image.height.toDouble(),
        ),
        Rect.fromLTWH(
          left + paddingX,
          top + paddingY,
          badge.size.width * scene._scale,
          badge.size.height * scene._scale,
        ),
        Paint()..filterQuality = FilterQuality.low,
      );
    }
  }

  @override
  bool shouldRepaint(_WallStatePainter old) => true;
}

class _GraphPainter extends CustomPainter {
  _GraphPainter(this.scene, this.theme, this.titles)
    : super(repaint: Listenable.merge([scene._motion, scene._focusFade]));
  final _GraphCanvasState scene;
  final ThemeData theme;
  final Map<FilmRelationType, String> titles;

  (int, int)? _worldRevision;
  List<({List<Offset> points, FilmGraphEdge edge, bool hot})> _routes = [];

  void _routeEdges() {
    final revision = (scene._geometryRevision, scene._visibleRevision);
    if (_worldRevision == revision) return;
    _worldRevision = revision;
    final selected = scene.widget.selected;
    final rectangles = {
      for (final id in scene._visible)
        if (scene.positions[id] case final point?)
          id: filmGraphPosterRect(point),
    };
    final folders = {
      for (final folder in scene.widget.folders)
        for (final id in folder.members) id: folder,
    };
    bool hot(FilmGraphEdge edge) =>
        edge.from == selected || edge.to == selected;
    final edges =
        scene.widget.edges
            .where(
              (edge) =>
                  rectangles.containsKey(edge.from) &&
                  rectangles.containsKey(edge.to),
            )
            .toList()
          ..sort((a, b) {
            if (hot(a) != hot(b)) return hot(a) ? -1 : 1;
            final distanceA =
                (rectangles[a.from]!.center - rectangles[a.to]!.center)
                    .distanceSquared;
            final distanceB =
                (rectangles[b.from]!.center - rectangles[b.to]!.center)
                    .distanceSquared;
            return distanceA.compareTo(distanceB);
          });
    final seenPairs = <(String, String)>{};
    final counts = <String, int>{};
    _routes = [];
    for (final edge in edges) {
      if (_routes.length >= 72) break;
      final targetIsSelected = hot(edge);
      final a = folders[edge.from];
      final b = folders[edge.to];
      final left = a?.series.id ?? edge.from, right = b?.series.id ?? edge.to;
      final pair = left.compareTo(right) < 0 ? (left, right) : (right, left);
      if (!targetIsSelected &&
          ((counts[edge.from] ?? 0) >= 2 ||
              (counts[edge.to] ?? 0) >= 2 ||
              (left != right &&
                  (a != null || b != null) &&
                  seenPairs.contains(pair)))) {
        continue;
      }
      final points =
          routeFilmGraphEdge(rectangles[edge.from]!, rectangles[edge.to]!, [
            for (final entry in rectangles.entries)
              if (entry.key != edge.from && entry.key != edge.to)
                entry.value.inflate(6),
            for (final folder in scene.widget.folders)
              if (folder != a && folder != b) folder.bounds.inflate(7),
          ]);
      if (points == null) continue;
      _routes.add((points: points, edge: edge, hot: targetIsSelected));
      if (!targetIsSelected) {
        counts.update(edge.from, (n) => n + 1, ifAbsent: () => 1);
        counts.update(edge.to, (n) => n + 1, ifAbsent: () => 1);
        if (left != right) seenPairs.add(pair);
      }
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    _routeEdges();
    if (_routes.isEmpty) return;
    final viewport = Offset.zero & size;
    final boxes = [
      for (final id in scene._visible)
        if (scene.positions.containsKey(id)) scene._rect(id).inflate(3),
      for (final folder in scene.widget.folders)
        Rect.fromLTWH(
          scene._screen(folder.bounds.topLeft).dx,
          scene._screen(folder.bounds.topLeft).dy,
          folder.bounds.width * scene._scale,
          filmGraphFolderHeader * scene._scale,
        ),
    ];
    final focused = scene.widget.selected != null;
    const ice = Color(0xFFACD6FF);
    final paint = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    for (final route in _routes) {
      final points = route.points.map(scene._screen).toList();
      Rect bounds = Rect.fromPoints(points.first, points.last);
      for (final point in points) {
        bounds = bounds.expandToInclude(point & Size.zero);
      }
      if (!bounds.inflate(12).overlaps(viewport)) continue;
      paint
        ..shader = null
        ..maskFilter = null
        ..color = route.hot
            ? ice
            : Colors.white.withValues(
                alpha: .18 * (1 - .72 * scene._focusFade.value),
              )
        ..strokeWidth = route.hot ? 1.7 : 1.5
        ..style = PaintingStyle.stroke;
      final path = Path()..moveTo(points.first.dx, points.first.dy);
      Offset? label;
      var longest = 0.0;
      for (var i = 1; i < points.length; i++) {
        final from = points[i - 1], to = points[i];
        if (i == points.length - 1) {
          if (points.length == 2) {
            final delta = to - from;
            final normal = Offset(-delta.dy, delta.dx) / delta.distance * 4;
            final first = from + delta / 3 + normal;
            final second = to - delta / 3 + normal;
            path.cubicTo(
              first.dx,
              first.dy,
              second.dx,
              second.dy,
              to.dx,
              to.dy,
            );
          } else {
            path.lineTo(to.dx, to.dy);
          }
        } else {
          final next = points[i + 1];
          final radius = math.min(
            6.0,
            math.min((to - from).distance, (next - to).distance) / 3,
          );
          final entry = to + (from - to) / (to - from).distance * radius;
          final exit = to + (next - to) / (next - to).distance * radius;
          path.lineTo(entry.dx, entry.dy);
          path.cubicTo(to.dx, to.dy, to.dx, to.dy, exit.dx, exit.dy);
        }
        final length = (to - from).distance;
        if (length > longest) {
          longest = length;
          label = (from + to) / 2;
        }
      }
      if (route.hot) {
        final fill = LinearGradient(
          colors: [ice.withValues(alpha: .42), ice, const Color(0xFFD3E8FF)],
        ).createShader(bounds.inflate(2));
        paint
          ..shader = fill
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3)
          ..strokeWidth = 3;
        canvas.drawPath(path, paint);
        paint
          ..maskFilter = null
          ..strokeWidth = 1.7;
      }
      canvas.drawPath(path, paint);
      if (route.edge.type != route.edge.type.reverse) {
        final to = points.last;
        final delta = to - points[points.length - 2];
        if (delta.distance > 8) {
          final axis = delta / delta.distance;
          final back = to - axis * 7;
          final wing = Offset(-axis.dy, axis.dx) * 3.3;
          canvas.drawLine(to, back + wing, paint);
          canvas.drawLine(to, back - wing, paint);
        }
      }
      final text = titles[route.edge.type];
      if (label != null &&
          text != null &&
          longest >= 30 &&
          viewport.contains(label) &&
          (!focused || route.hot) &&
          scene._scale >= (route.hot ? .4 : .65)) {
        _text(canvas, label, text, route.hot, boxes);
      }
    }
  }

  void _text(
    Canvas canvas,
    Offset position,
    String text,
    bool hot,
    List<Rect> boxes,
  ) {
    const ice = Color(0xFFD3E8FF);
    final label = scene._labels.putIfAbsent(
      (text, hot),
      () => TextPainter(
        text: TextSpan(
          text: text,
          style: theme.textTheme.labelSmall?.copyWith(
            color: hot ? ice : Colors.white.withValues(alpha: .76),
          ),
        ),
        maxLines: 1,
        ellipsis: '…',
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: 164),
    );
    final box = Rect.fromCenter(
      center: position,
      width: label.width + 10,
      height: label.height + 6,
    );
    if (boxes.any(box.overlaps)) return;
    boxes.add(box);
    final shape = RRect.fromRectAndRadius(box, const Radius.circular(999));
    canvas.drawRRect(shape, Paint()..color = const Color(0xD912151E));
    canvas.drawRRect(
      shape,
      Paint()
        ..color = hot
            ? ice.withValues(alpha: .55)
            : Colors.white.withValues(alpha: .1)
        ..style = PaintingStyle.stroke,
    );
    final texture = scene._labelImage(text, hot, label);
    canvas.drawImageRect(
      texture.image,
      Rect.fromLTWH(
        0,
        0,
        texture.image.width.toDouble(),
        texture.image.height.toDouble(),
      ),
      Rect.fromLTWH(
        position.dx - texture.size.width / 2,
        position.dy - texture.size.height / 2,
        texture.size.width,
        texture.size.height,
      ),
      Paint()..filterQuality = FilterQuality.low,
    );
  }

  @override
  bool shouldRepaint(covariant _GraphPainter oldDelegate) => true;
}
