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
    required this.onSettled,
    required this.onIdle,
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
  final void Function(String, Offset) onMenu, onSettled;
  final VoidCallback onIdle;

  @override
  State<_GraphCanvas> createState() => _GraphCanvasState();
}

class _GraphCanvasState extends State<_GraphCanvas>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  _GraphMotion get _motion => widget.motion;
  final _focus = FocusNode();
  final _folderBackdropKey = BackdropKey();
  ui.Image? _posterShadow;
  static const _shadowPadding = 44.0;
  static const _posterShadows = [
    BoxShadow(color: Color(0x99000000), blurRadius: 24, offset: Offset(0, 12)),
    BoxShadow(color: Color(0x40000000), blurRadius: 5, offset: Offset(0, 2)),
  ];
  late final _focusFade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 155),
    value: widget.selected == null ? 0 : 1,
  );
  final _visible = <String>{};
  final _original = <String, Offset>{};
  final _watch = ValueNotifier(<int, FilmWatchState>{});
  final _watchKnown = <int>{};
  int _watchGeneration = 0;
  bool _watchReading = false;
  Timer? _watchTimer;
  Timer? _artworkTimer;
  final _artwork = <String, ValueNotifier<bool>>{};
  final _hovered = ValueNotifier<String?>(null);
  Offset? _hoverPoint;
  Timer? _zoomHoverTimer;
  bool _overview = false;
  final _springs =
      <
        String,
        ({
          SpringSimulation x,
          SpringSimulation y,
          Offset target,
          double start,
          bool save,
        })
      >{};
  final _labels = <(String, bool), TextPainter>{};
  int _geometryRevision = 0, _visibleRevision = 0;
  ({SpringSimulation x, SpringSimulation y, Offset target, double start})?
  _cameraSpring;
  Offset _rawPan = Offset.zero;
  late final Ticker _ticker = createTicker(_tick);
  late Map<String, Offset> positions = Map.of(widget.positions);
  Offset _camera = Offset.zero;
  double _scale = 1.22, _elapsed = 0;
  Rect? _reportedViewport;
  Size _size = Size.zero;
  int? _pointer;
  String? _pressed, _dragging, _click;
  Offset _down = Offset.zero, _grab = Offset.zero, _clickPoint = Offset.zero;
  Duration _clickTime = Duration.zero;
  bool _moved = false, _right = false, _initialCenter = true;
  VelocityTracker? _velocity;
  double? _trackpad;
  ThemeData? _theme;
  Locale? _locale;

  bool get moving =>
      _pointer != null ||
      _springs.isNotEmpty ||
      _trackpad != null ||
      _cameraSpring != null;
  Offset _screen(Offset point) => point * _scale + _camera;
  Offset _world(Offset point) => (point - _camera) / _scale;
  Rect _rect(String id) =>
      _screen(filmGraphPosterRect(positions[id]!).topLeft) &
      (filmGraphPosterSize * _scale);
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
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          poster.shift(shade.offset),
          const Radius.circular(8),
        ),
        shade.toPaint(),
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
      _springs.clear();
      if (_ticker.isActive) _ticker.stop();
      positions = Map.of(widget.positions);
      _initialCenter = true;
      _reportedViewport = null;
      _overview = false;
      _geometryRevision++;
    } else if (!mapEquals(old.positions, widget.positions)) {
      positions.removeWhere((id, _) => !widget.positions.containsKey(id));
      for (final entry in widget.positions.entries) {
        if (old.positions[entry.key] != entry.value &&
            !_original.containsKey(entry.key)) {
          positions[entry.key] = entry.value;
        }
      }
      _springs.removeWhere((id, _) => !positions.containsKey(id));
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
    for (final id
        in _artwork.keys
            .where((id) => !widget.nodes.containsKey(id))
            .toList()) {
      _artwork.remove(id)!.dispose();
    }
    if (widget.blocked && !old.blocked) _cancel(notify: false);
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
        }
      });
    }
  }

  @override
  void didChangeViewFocus(ViewFocusEvent event) {
    if (event.state == ViewFocusState.unfocused) _cancel();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.catalog.store.watchChanges.removeListener(_watchChanged);
    _watchTimer?.cancel();
    _artworkTimer?.cancel();
    _watch.dispose();
    _zoomHoverTimer?.cancel();
    _hovered.dispose();
    _posterShadow?.dispose();
    for (final admitted in _artwork.values) {
      admitted.dispose();
    }
    _ticker.dispose();
    _focusFade.dispose();
    _focus.dispose();
    _clearLabels();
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
  }

  double get _fitScale {
    final bounds = _bounds;
    if (bounds == null || _size.isEmpty) return .83;
    return math.min(
      (_size.width - 44) / bounds.width,
      (_size.height - 44) / bounds.height,
    );
  }

  double get _minScale => .76;
  double get _maxScale =>
      ((_size.height - 52) / filmGraphPosterSize.height).clamp(.85, 1.75);

  Rect _folderScreenRect(FilmGraphFolder folder) =>
      _screen(folder.bounds.topLeft) & (folder.bounds.size * _scale);

  Offset _dragCenter(String id, Offset desired) {
    final folder = widget.folders
        .where((folder) => folder.members.contains(id))
        .firstOrNull;
    if (folder == null) return desired;
    final area = folder.bounds.deflate(12);
    return Offset(
      desired.dx.clamp(
        area.left + filmGraphPosterSize.width / 2,
        area.right - filmGraphPosterSize.width / 2,
      ),
      desired.dy.clamp(
        area.top + filmGraphFolderHeader + filmGraphPosterSize.height / 2,
        area.bottom - filmGraphPosterSize.height / 2,
      ),
    );
  }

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
        child: GlassSurface(
          level: GlassSurfaceLevel.raised,
          color: Colors.white.withValues(alpha: .035),
          borderRadius: BorderRadius.circular(20 * _scale),
          border: Border.all(color: Colors.white.withValues(alpha: .08)),
          showShadow: false,
          blur: true,
          groupBackdrop: true,
          blurSigma: 14,
          child: Align(
            alignment: Alignment.topLeft,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                20 * _scale,
                13 * _scale,
                16 * _scale,
                0,
              ),
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontSize: (16 * _scale).clamp(9, 23),
                  fontWeight: FontWeight.w600,
                  color: Colors.white.withValues(alpha: .64),
                  letterSpacing: .8,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Rect? get _bounds {
    if (widget.wallAreas.isNotEmpty) {
      return widget.wallAreas.reduce((a, b) => a.expandToInclude(b));
    }
    return _localBounds;
  }

  Rect? get _localBounds {
    Rect? bounds;
    for (final point in positions.values) {
      final rect = filmGraphPosterRect(point);
      bounds = bounds?.expandToInclude(rect) ?? rect;
    }
    for (final folder in widget.folders) {
      bounds = bounds?.expandToInclude(folder.bounds) ?? folder.bounds;
    }
    return bounds;
  }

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

  void fit() {
    final bounds = _bounds;
    if (bounds == null || _size.isEmpty) return;
    _stopCamera();
    _overview = widget.wallAreas.isEmpty && _fitScale < _minScale;
    _scale = _fitScale.clamp(
      _overview ? .01 : _minScale,
      math.min(1.15, _maxScale),
    );
    _camera = _boundedCamera(
      _size.center(Offset.zero) - bounds.center * _scale,
    );
    _motion.changed();
  }

  void zoom(double factor, [Offset? pivot]) {
    if (widget.blocked || _dragging != null) return;
    final anchor = pivot ?? _size.center(Offset.zero);
    final world = _world(anchor);
    _stopCamera();
    _zoomHoverTimer?.cancel();
    _zoomHoverTimer = Timer(const Duration(milliseconds: 130), _updateHover);
    _scale = (_scale * factor).clamp(math.min(_scale, _minScale), _maxScale);
    if (_scale >= _minScale) _overview = false;
    _camera = _boundedCamera(anchor - world * _scale);
    _rawPan = _camera;
    _motion.changed();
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
    _motion.changed();
  }

  void _stopCamera() {
    _cameraSpring = null;
    if (_springs.isEmpty && _ticker.isActive) _ticker.stop();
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
      _motion.changed();
      return;
    }
    if (!_ticker.isActive) {
      _elapsed = 0;
      _ticker.start();
    }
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

  String? _hit(Offset point) {
    final world = _world(point);
    if (_dragging case final active?) {
      if (filmGraphPosterRect(positions[active]!).contains(world)) {
        return active;
      }
    }
    for (final id in _visible.toList().reversed) {
      if (filmGraphPosterRect(positions[id]!).contains(world)) return id;
    }
    return null;
  }

  void _updateHover() {
    final point = _hoverPoint;
    if (point == null ||
        widget.blocked ||
        moving ||
        _zoomHoverTimer?.isActive == true) {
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
    _moved = false;
    _right = (event.buttons & kSecondaryButton) != 0;
    _pressed =
        (event.buttons & kMiddleMouseButton) != 0 ||
            HardwareKeyboard.instance.isLogicalKeyPressed(
              LogicalKeyboardKey.space,
            )
        ? null
        : _hit(_down);
    final id = _pressed;
    if (!_right) {
      _velocity = VelocityTracker.withKind(event.kind)
        ..addPosition(event.timeStamp, _down);
    }
    if (id != null && !_right) {
      final pos = positions[id]!;
      _grab = _world(_down) - pos;
      final spring = _springs.remove(id);
      _original[id] = spring?.target ?? pos;
    }
  }

  void _move(PointerMoveEvent event) {
    if (_pointer != event.pointer || _right) return;
    if (!_moved && (event.localPosition - _down).distance < 5) return;
    final firstMove = !_moved;
    _moved = true;
    _click = null;
    final id = _pressed;
    _velocity?.addPosition(event.timeStamp, event.localPosition);
    if (id == null) {
      _pan(firstMove ? event.localPosition - _down : event.delta);
      return;
    }
    _dragging = id;
    positions[id] = _dragCenter(id, _world(event.localPosition) - _grab);
    _geometryRevision++;
    _avoid(id);
    _motion.changed();
  }

  void _avoid(String active) {
    if (_original.length >= 5) return;
    final center = positions[active]!;
    final rect = filmGraphPosterRect(center).inflate(8);
    for (final id in _visible) {
      if (id == active ||
          _original.containsKey(id) ||
          _springs.containsKey(id)) {
        continue;
      }
      final from = positions[id]!;
      if (!rect.overlaps(filmGraphPosterRect(from))) continue;
      final delta = from - center;
      final displacement = delta.dx.abs() > delta.dy.abs()
          ? Offset(delta.dx.isNegative ? -68 : 68, 0)
          : Offset(0, delta.dy.isNegative ? -76 : 76);
      final target = from + displacement;
      final area = filmGraphPosterRect(target);
      if (!filmGraphCanPlace(id, target, widget.folders) ||
          rect.overlaps(area) ||
          positions.entries.any(
            (entry) =>
                entry.key != id &&
                entry.key != active &&
                area.inflate(8).overlaps(filmGraphPosterRect(entry.value)),
          )) {
        continue;
      }
      _original[id] = from;
      _spring(id, target, Offset.zero, save: false);
      return;
    }
  }

  void _up(PointerUpEvent event) {
    if (_pointer != event.pointer) return;
    final id = _pressed;
    final dragged = _dragging;
    _velocity?.addPosition(event.timeStamp, event.localPosition);
    final pixelVelocity =
        _velocity?.getVelocity().pixelsPerSecond ?? Offset.zero;
    final velocity = pixelVelocity / _scale;
    _pointer = null;
    _pressed = null;
    _dragging = null;
    _velocity = null;
    if (id == null && _moved) _settleCamera(pixelVelocity);
    if (dragged != null) {
      for (final neighbor in _original.keys.where((key) => key != dragged)) {
        final spring = _springs[neighbor];
        if (spring == null) {
          widget.onSettled(neighbor, positions[neighbor]!);
        } else {
          _springs[neighbor] = (
            x: spring.x,
            y: spring.y,
            start: spring.start,
            target: spring.target,
            save: true,
          );
        }
      }
      final desired = positions[dragged]!;
      final occupied = positions.entries
          .where((row) => row.key != dragged)
          .map((row) => _springs[row.key]?.target ?? row.value);
      final target = settleFilmGraphNode(
        desired,
        occupied,
        _original[dragged]!,
        allowed: (point) => filmGraphCanPlace(dragged, point, widget.folders),
      );
      _original.clear();
      _spring(dragged, target, velocity, save: true);
      _motion.changed();
      widget.onIdle();
      return;
    }
    final previous = _original[id];
    if (id != null && previous != null) {
      _spring(id, previous, Offset.zero, save: false);
    }
    _original.clear();
    if (id == null && !_moved && !_right) widget.onSelected(null);
    if (id == null || _moved || _hit(event.localPosition) != id) {
      widget.onIdle();
      return;
    }
    widget.onSelected(id);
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
    for (final entry in _springs.entries) {
      positions[entry.key] = entry.value.target;
      if (entry.value.save) widget.onSettled(entry.key, entry.value.target);
    }
    _springs.clear();
    if (_ticker.isActive) _ticker.stop();
    _motion.changed();
  }

  void _cancel({bool notify = true}) {
    final panning =
        _cameraSpring != null ||
        _trackpad != null ||
        (_pointer != null && _pressed == null && _moved);
    _pointer = null;
    _pressed = null;
    _dragging = null;
    _trackpad = null;
    _velocity = null;
    _click = null;
    _stopCamera();
    if (panning) _camera = _boundedCamera(_camera);
    _geometryRevision++;
    for (final entry in _original.entries) {
      _springs.remove(entry.key);
      positions[entry.key] = entry.value;
    }
    _original.clear();
    if (_springs.isEmpty && _ticker.isActive) _ticker.stop();
    if (notify) _motion.changed();
  }

  void _spring(
    String id,
    Offset target,
    Offset velocity, {
    required bool save,
  }) {
    final from = positions[id]!;
    if (_reduced || (from - target).distance < .35) {
      positions[id] = target;
      _geometryRevision++;
      if (save) widget.onSettled(id, target);
      _motion.changed();
      return;
    }
    final spec = SpringDescription.withDampingRatio(
      mass: 1,
      stiffness: 320,
      ratio: .86,
    );
    final cap = math.min(1100.0, (from - target).distance * 14);
    if (!_ticker.isActive) {
      _elapsed = 0;
      _ticker.start();
    }
    _springs[id] = (
      x: SpringSimulation(
        spec,
        from.dx,
        target.dx,
        velocity.dx.clamp(-cap, cap),
      ),
      y: SpringSimulation(
        spec,
        from.dy,
        target.dy,
        velocity.dy.clamp(-cap, cap),
      ),
      target: target,
      start: _elapsed,
      save: save,
    );
  }

  void _tick(Duration duration) {
    _elapsed = duration.inMicroseconds / Duration.microsecondsPerSecond;
    if (_cameraSpring case final spring?) {
      final t = _elapsed - spring.start;
      if (t > .38 || spring.x.isDone(t) && spring.y.isDone(t)) {
        _camera = spring.target;
        _cameraSpring = null;
      } else {
        _camera = Offset(spring.x.x(t), spring.y.x(t));
      }
    }
    if (_springs.isNotEmpty) _geometryRevision++;
    for (final entry in _springs.entries.toList()) {
      final spring = entry.value;
      final time = _elapsed - spring.start;
      if (time > .35 || spring.x.isDone(time) && spring.y.isDone(time)) {
        positions[entry.key] = spring.target;
        _springs.remove(entry.key);
        if (spring.save) widget.onSettled(entry.key, spring.target);
      } else {
        positions[entry.key] = Offset(spring.x.x(time), spring.y.x(time));
      }
    }
    _motion.changed();
    if (_springs.isEmpty && _cameraSpring == null) {
      _ticker.stop();
      _updateHover();
      widget.onIdle();
    }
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
    } else if (key == LogicalKeyboardKey.equal ||
        key == LogicalKeyboardKey.minus) {
      zoom(key == LogicalKeyboardKey.equal ? 1.2 : 1 / 1.2);
    } else {
      final direction = switch (key) {
        LogicalKeyboardKey.arrowLeft => const Offset(-24, 0),
        LogicalKeyboardKey.arrowRight => const Offset(24, 0),
        LogicalKeyboardKey.arrowUp => const Offset(0, -24),
        LogicalKeyboardKey.arrowDown => const Offset(0, 24),
        _ => null,
      };
      if (direction == null ||
          select == null ||
          !HardwareKeyboard.instance.isShiftPressed) {
        return KeyEventResult.ignored;
      }
      final start = positions[select]!;
      final others = positions.entries
          .where((row) => row.key != select)
          .map((row) => row.value);
      _spring(
        select,
        settleFilmGraphNode(
          _dragCenter(select, start + direction),
          others,
          start,
          allowed: (point) => filmGraphCanPlace(select, point, widget.folders),
        ),
        Offset.zero,
        save: true,
      );
    }
    return KeyEventResult.handled;
  }

  Widget _face(FilmGraphNode node, ThemeData theme) {
    final l10n = context.l10n;
    final title = node.work?.title ?? l10n.text('作品不可用');
    final available = node.target.available;
    final selected = widget.selected == node.identity;

    final border = BorderRadius.circular(8);
    final glow = const Color(0xFFACD6FF).withValues(alpha: .55);
    final duration = _reduced
        ? Duration.zero
        : const Duration(milliseconds: 155);
    final year = node.work?.year;
    return Focus(
      onFocusChange: (focused) {
        if (focused) widget.onSelected(node.identity);
      },
      child: Semantics(
        button: true,
        selected: widget.selected == node.identity,
        label: title,
        onTap: available ? () => widget.onOpen(node.identity) : null,
        child: ValueListenableBuilder(
          valueListenable: _hovered,
          builder: (_, hovered, content) => AnimatedScale(
            scale: (selected || hovered == node.identity) && !_reduced
                ? 1.05
                : 1,
            duration: duration,
            curve: Curves.easeOutCubic,
            child: content,
          ),
          child: RepaintBoundary(
            child: Stack(
              fit: StackFit.expand,
              clipBehavior: Clip.none,
              children: [
                if (_posterShadow case final shadow?)
                  Positioned(
                    left: -_shadowPadding,
                    right: -_shadowPadding,
                    top: -_shadowPadding,
                    bottom: -_shadowPadding,
                    child: RawImage(
                      image: shadow,
                      fit: BoxFit.fill,
                      filterQuality: FilterQuality.low,
                    ),
                  ),
                AnimatedContainer(
                  duration: duration,
                  decoration: BoxDecoration(
                    borderRadius: border,
                    boxShadow: [
                      if (_posterShadow == null) ..._posterShadows,
                      if (selected)
                        BoxShadow(
                          color: glow.withValues(alpha: .25),
                          blurRadius: 14,
                        ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: border,
                    clipBehavior: Clip.antiAliasWithSaveLayer,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        ValueListenableBuilder(
                          valueListenable: _watch,
                          builder: (context, states, child) {
                            final watch = available
                                ? states[node.work?.id]
                                : null;
                            return FilmPosterWatchDecoration(
                              leadingCorner: true,
                              progressInset: 5,
                              unwatched:
                                  watch?.status == FilmWatchStatus.unwatched,
                              fraction:
                                  watch?.status == FilmWatchStatus.inProgress
                                  ? watch?.fraction
                                  : null,
                              child: child!,
                            );
                          },
                          child: Stack(
                            fit: StackFit.expand,
                            clipBehavior: Clip.none,
                            children: [
                              ValueListenableBuilder(
                                valueListenable: _artwork.putIfAbsent(
                                  node.identity,
                                  () => ValueNotifier(false),
                                ),
                                builder: (_, admitted, _) => FilmArtwork(
                                  key: ValueKey(node.work?.posterPath),
                                  cache: widget.catalog.images,
                                  path: admitted ? node.work?.posterPath : null,
                                  width: filmGraphPosterSize.width,
                                  height: filmGraphPosterSize.height,
                                  borderRadius: 0,
                                  clipBehavior: Clip.none,
                                  showCachedImmediately: true,
                                ),
                              ),
                              const Positioned(
                                left: -2,
                                right: -2,
                                top: 0,
                                bottom: -2,
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topCenter,
                                      end: Alignment.bottomCenter,
                                      colors: [
                                        Colors.transparent,
                                        Color(0xEB080A0F),
                                      ],
                                      stops: [.55, .98],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Positioned(
                          left: 9,
                          right: 9,
                          bottom: 12,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall?.copyWith(
                                  color: Colors.white.withValues(alpha: .92),
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if (year != null)
                                Text(
                                  '$year',
                                  maxLines: 1,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: Colors.white.withValues(alpha: .65),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        if (node.identity == widget.anchor || !available)
                          Positioned(
                            left: 8,
                            right: 8,
                            top: 8,
                            child: Align(
                              alignment: Alignment.topLeft,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: const Color(0xCF16161B),
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 3,
                                  ),
                                  child: AppText(
                                    available ? '当前作品' : '当前来源不可用',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        AnimatedContainer(
                          duration: duration,
                          decoration: BoxDecoration(
                            border: Border.all(
                              color: selected
                                  ? glow
                                  : Colors.white.withValues(alpha: .12),
                            ),
                            borderRadius: border,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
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
    final related = <String>{
      ?widget.selected,
      for (final edge in widget.edges)
        if (edge.from == widget.selected)
          edge.to
        else if (edge.to == widget.selected)
          edge.from,
    };
    final titles = {
      for (final edge in widget.edges)
        edge.type: context.l10n.text(edge.type.label),
    };
    final painter = _GraphPainter(this, theme, titles);
    final faces = <String, Widget>{};
    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _key,
      child: ClipRect(
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _press,
          onPointerHover: (event) {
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
                final wheel = signal as PointerScrollEvent;
                zoom(
                  math.exp(-wheel.scrollDelta.dy * .0017),
                  wheel.localPosition,
                );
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
            final previous = _trackpad;
            if (previous == null || _pointer != null || widget.blocked) return;
            _pan(event.panDelta);
            if (event.scale > 0 && event.scale != previous) {
              zoom(event.scale / previous, event.localPosition);
            }
            _trackpad = event.scale;
          },
          onPointerPanZoomEnd: (_) {
            _trackpad = null;
            _settleCamera(Offset.zero);
            widget.onIdle();
          },
          child: LayoutBuilder(
            builder: (context, constraints) {
              final size = constraints.biggest;
              if (_size != size) {
                _camera += size.center(Offset.zero) - _size.center(Offset.zero);
                _size = size;
                _stopCamera();
                _scale = _overview
                    ? _fitScale.clamp(.01, _maxScale)
                    : _scale.clamp(_minScale, _maxScale);
                _camera = _boundedCamera(_camera);
                _rawPan = _camera;
              }
              if (_initialCenter && positions.isNotEmpty) {
                _initialCenter = false;
                _scale = (size.width < 600 ? 1.0 : 1.22).clamp(
                  _minScale,
                  _maxScale,
                );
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
                  final enter = viewport.inflate(160);
                  final retain = viewport.inflate(270);
                  final retained = _visible.length;
                  _visible.removeWhere(
                    (id) =>
                        !positions.containsKey(id) ||
                        !retain.overlaps(_rect(id)),
                  );
                  if (_visible.length != retained) _visibleRevision++;
                  for (final id in positions.keys) {
                    if (enter.overlaps(_rect(id)) && _visible.add(id)) {
                      _visibleRevision++;
                    }
                  }
                  _scheduleWatch();
                  _scheduleArtwork();
                  final order = [
                    ..._visible.where((id) => id != _dragging),
                    ?_dragging,
                  ];
                  return BackdropGroup(
                    backdropKey: _folderBackdropKey,
                    child: Stack(
                      fit: StackFit.expand,
                      clipBehavior: Clip.none,
                      children: [
                        for (final folder in widget.folders)
                          if (viewport.overlaps(_folderScreenRect(folder)))
                            _folder(folder, theme),
                        RepaintBoundary(child: CustomPaint(painter: painter)),
                        Positioned(
                          left: 0,
                          top: 0,
                          child: Transform(
                            transform: Matrix4.translationValues(
                              translation.dx,
                              translation.dy,
                              0,
                            )..scaleByDouble(_scale, _scale, 1, 1),
                            child: SizedBox(
                              width: world.width + originStep * 2,
                              height: world.height + originStep * 2,
                              child: Stack(
                                clipBehavior: Clip.none,
                                children: [
                                  for (final id in order)
                                    Positioned(
                                      key: ValueKey(id),
                                      left:
                                          positions[id]!.dx -
                                          filmGraphPosterSize.width / 2 -
                                          origin.dx,
                                      top:
                                          positions[id]!.dy -
                                          filmGraphPosterSize.height / 2 -
                                          origin.dy,
                                      width: filmGraphPosterSize.width,
                                      height: filmGraphPosterSize.height,
                                      child: AnimatedOpacity(
                                        opacity: id == widget.flying
                                            ? 0
                                            : related.isEmpty ||
                                                  related.contains(id)
                                            ? 1
                                            : .28,
                                        duration:
                                            id == widget.flying || _reduced
                                            ? Duration.zero
                                            : const Duration(milliseconds: 180),
                                        curve: Curves.easeOut,
                                        child: faces.putIfAbsent(
                                          id,
                                          () => _face(widget.nodes[id]!, theme),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }
}

class _GraphMotion extends ChangeNotifier {
  void changed() => notifyListeners();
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
    label.paint(canvas, position - Offset(label.width / 2, label.height / 2));
  }

  @override
  bool shouldRepaint(covariant _GraphPainter oldDelegate) => true;
}
