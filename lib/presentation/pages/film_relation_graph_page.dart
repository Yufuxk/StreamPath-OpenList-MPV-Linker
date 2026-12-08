import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui show Image, PictureRecorder;
import 'dart:ui' show ViewFocusEvent, ViewFocusState;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/film_relation.dart';
import '../../data/models/film_relation_graph.dart';
import '../../data/models/film_watch_state.dart';
import '../../data/models/media_library_item.dart';
import '../controllers/film_catalog_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../state/app_state.dart';
import '../widgets/film_detail_back_button.dart';
import '../widgets/adaptive_film_backdrop.dart';
import '../widgets/cinematic_states.dart';
import '../widgets/film_artwork.dart';
import '../widgets/film_detail_backdrop.dart';
import '../widgets/film_graph_flight.dart';
import '../widgets/film_graph_cover.dart';
import '../widgets/film_graph_inertia.dart';
import '../widgets/film_graph_layout.dart';
import '../widgets/film_library_background.dart';
import '../widgets/film_relation_data.dart';
import '../widgets/film_relation_dialog.dart';
import '../widgets/film_work_menu.dart';
import '../widgets/sp_icons.dart';
import '../widgets/sp_menu.dart';
import '../widgets/sp_notice.dart';
import '../widgets/sp_search_field.dart';
import 'film_detail_page.dart';

part 'film_relation_graph_canvas.dart';
part 'film_graph_title_texture.dart';

enum _GraphCommand { wall, entry, related, members, expand, manage, play }

class FilmRelationGraphPage extends StatefulWidget {
  const FilmRelationGraphPage({
    super.key,
    required this.catalog,
    required this.onOpenItem,
    this.anchor,
    this.initialSeries,
    this.initialBackdrop,
    this.onAnchorReady,
    this.onContinueSelected,
    this.onContinueMenu,
    this.fadeFromBlack = false,
  });

  final FilmCatalogController catalog;
  final FilmWork? anchor;
  final FilmSeries? initialSeries;
  final FilmBackdropSnapshot? initialBackdrop;
  final ValueChanged<Rect?>? onAnchorReady;
  final Future<void> Function(MediaLibraryItem) onOpenItem;
  final ValueChanged<MediaLibraryRecord>? onContinueSelected;
  final void Function(MediaLibraryRecord, Offset)? onContinueMenu;

  /// 从影视库边栏进入时先用黑场过渡，等墙面就绪后再淡出。
  final bool fadeFromBlack;

  @override
  State<FilmRelationGraphPage> createState() => _FilmRelationGraphPageState();
}

class _FilmRelationGraphPageState extends State<FilmRelationGraphPage>
    with SingleTickerProviderStateMixin {
  static const _focusLimit = 112;
  static const _edgeLimit = 512;
  static const _wallBatch = 48;
  static const _tileExtent = 1800.0;
  final _tiles =
      <
        int,
        ({
          Map<String, FilmGraphNode> nodes,
          Map<String, Offset> positions,
          List<FilmGraphEdge> edges,
          List<FilmGraphFolder> folders,
        })
      >{};
  ({int movie, int tv}) _counts = (movie: 0, tv: 0);
  final _readingTiles = <int>{};
  final _staleTiles = <int>{};
  Set<int> _nearby = const {};
  Rect? _lastViewport;
  int _wallGeneration = 0;
  Timer? _tileTimer;
  static const _tileRetain = 32;
  int _tilesFor(int total) => total <= 144
      ? (total == 0 ? 0 : 1)
      : (total + _wallBatch - 1) ~/ _wallBatch;
  int get _tileCount => _tilesFor(_counts.movie + _counts.tv);

  Future<List<FilmWork>> _readTileWorks(
    int index,
    ({int movie, int tv}) counts,
    String query,
    Set<String>? sources,
  ) async {
    final total = counts.movie + counts.tv;
    if (total == 0) return const [];
    final count = _tilesFor(total);
    final common = total ~/ count;
    final remainder = total % count;
    final start = index * common + (index < remainder ? index : remainder);
    final length = common + (index < remainder ? 1 : 0);
    final works = <FilmWork>[];
    for (var read = 0; read < length; read += _wallBatch) {
      works.addAll(
        await _store.filmGraphWallSlice(
          counts: counts,
          start: start + read,
          length: math.min(_wallBatch, length - read),
          query: query,
          sourceId: _source,
          sourceIds: sources,
        ),
      );
    }
    return works;
  }

  int get _wallColumns => math.sqrt(_tileCount).ceil();
  double get _wallStride =>
      math.max(_tileExtent, _originBounds.longestSide + 32);
  Size _originBounds = Size.zero;
  FilmGraphNode? _node(String? id) {
    return _searchNodes[id] ??
        _nodes[id] ??
        _tiles.values.map((tile) => tile.nodes[id]).nonNulls.firstOrNull ??
        (id != null && _lastSelectedNode?.identity == id
            ? _lastSelectedNode
            : null);
  }

  final _surface = GlobalKey();
  final _canvasMotion = _GraphMotion();
  final _canvasKey = GlobalKey<_GraphCanvasState>();
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _nodes = <String, FilmGraphNode>{};
  final _related = <String, FilmGraphNode>{};
  final _groups = <String, FilmGraphGroup>{};
  Map<String, Offset> _positions = {};
  List<FilmWork> _wall = const [];
  List<FilmGraphEdge> _edges = const [];
  List<FilmGraphGroup> _shownGroups = const [];
  List<FilmGraphFolder> _folders = const [];
  late FilmWork? _focus = widget.anchor;
  late String? _seriesId = widget.initialSeries?.id;
  List<FilmSeries> _series = const [];
  String? _selected, _nextRelation, _nextMember, _flying;
  bool _searchOpen = false;
  bool _limited = false;
  bool _configured = false, _loading = false, _failed = false;
  bool _opening = false, _playing = false, _menu = false;
  bool _dirty = false, _scopePending = false, _focusView = true;
  FilmGraphNode? _lastSelectedNode;
  int _generation = 0, _sceneRevision = 0;
  final _searchNodes = <String, FilmGraphNode>{};
  final _searchPositions = <String, Offset>{};
  List<String> _searchOrder = const [];
  int _searchIndex = 0;
  Set<String> _searchMatches = const {};
  String? _preSearchSelected;
  int _searchGeneration = 0;
  late final AnimationController _curtain;
  bool _curtainClosing = false;

  String _query = '';
  Set<String>? _sources;
  Timer? _refresh;

  FilmCatalogStore get _store => widget.catalog.store;
  String? get _source => widget.catalog.sourceId;
  bool get _busy => _loading || _opening || _menu;

  @override
  void initState() {
    super.initState();
    _curtain = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      reverseDuration: const Duration(milliseconds: 320),
    );
    if (widget.fadeFromBlack) _curtain.forward();
    _searchFocus.addListener(_searchFocusChanged);
    _curtain.addStatusListener((status) {
      if (status == AnimationStatus.completed) _maybeDismissCurtain();
    });
    _store.filmRelationChanges.addListener(_relationChanged);
    _store.dataChanges.addListener(_dataChanged);
  }

  void _relationChanged() {
    _dataChanged();
  }

  void _dataChanged() {
    _dirty = true;
    _refresh?.cancel();
    _refresh = Timer(const Duration(milliseconds: 80), _flush);
  }

  void _flush() {
    if (!_dirty ||
        !_configured ||
        _busy ||
        (_canvasKey.currentState?.moving ?? false) ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    _dirty = false;
    unawaited(_load(refresh: true));
  }

  @override
  void dispose() {
    ++_generation;
    _store.filmRelationChanges.removeListener(_relationChanged);
    _store.dataChanges.removeListener(_dataChanged);
    _refresh?.cancel();
    _tileTimer?.cancel();
    _search.dispose();
    _searchFocus.removeListener(_searchFocusChanged);
    _searchFocus.dispose();
    _canvasMotion.dispose();
    _curtain.dispose();
    super.dispose();
  }

  void _maybeDismissCurtain() {
    if (!widget.fadeFromBlack ||
        _curtainClosing ||
        !_configured ||
        _loading ||
        _curtain.status != AnimationStatus.completed) {
      return;
    }
    _curtainClosing = true;
    _curtain.reverse();
  }

  void _configure(Set<String>? sources) {
    if (_configured && setEquals(sources, _sources)) return;
    _configured = true;
    _sources = sources;
    _lastSelectedNode = null;
    if (_nodes.isNotEmpty) _selected = null;
    _scopePending = false;
    _canvasKey.currentState?.cancel();
    unawaited(_load());
  }

  Future<void> _load({
    bool refresh = false,
    bool extend = false,
    bool members = false,
    bool relations = false,
  }) async {
    final generation = ++_generation;
    final focus = _focusView ? _focus : null;
    final sources = _sources;
    final seriesId = _seriesId;
    final query = _query;
    final previousTileCount = _tileCount;
    final previousStride = _wallStride;
    ++_wallGeneration;
    final related = <String, FilmGraphNode>{if (extend) ..._related};
    final groups = <String, FilmGraphGroup>{if (extend) ..._groups};
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final counts = extend
          ? _counts
          : await _store.filmGraphWallSize(
              query: query,
              sourceId: _source,
              sourceIds: sources,
            );
      if (!mounted || generation != _generation) return;
      final wall = extend
          ? _wall
          : await _readTileWorks(0, counts, query, sources);
      final neighborhood = focus == null
          ? null
          : await _store.filmGraphNeighborhood(
              focus.identity,
              seriesId: seriesId,
              sourceId: _source,
              sourceIds: sources,
              directOnly: seriesId == null,
              afterMember: members ? _nextMember : null,
              afterRelation: relations ? _nextRelation : null,
              loadMembers: !extend || members,
              loadRelations: !extend || relations,
            );
      if (!mounted || generation != _generation) return;
      final available = focus == null
          ? null
          : await _store.availableRelationWork(
              focus.identity,
              sourceId: _source,
              sourceIds: sources,
            );
      if (focus != null && (available != null || sources?.isNotEmpty == true)) {
        related[focus.identity] = FilmGraphNode(
          FilmRelationWork(
            focus.identity,
            available ?? focus,
            available: available != null,
          ),
        );
      }
      if (refresh && focus != null) {
        final retained = await _store.refreshFilmGraphNodes(
          _related.values.where((node) => node.identity != focus.identity),
          sourceId: _source,
          sourceIds: sources,
        );
        for (final node in retained) {
          related[node.identity] = node;
        }
      }
      if (neighborhood != null) {
        for (final node in neighborhood.nodes) {
          if (related.length < _focusLimit ||
              related.containsKey(node.identity)) {
            related[node.identity] = node;
          }
        }
        if (neighborhood.group case final group?) {
          final id = group.series.id;
          groups[id] = (
            series: group.series,
            members: {...?groups[id]?.members, ...group.members},
          );
        }
      }
      final candidates = {
        for (final work in wall)
          work.identity: FilmGraphNode(
            FilmRelationWork(work.identity, work, available: true),
          ),
        ...related,
      };
      if (sources?.isEmpty == true) candidates.clear();
      final identities = candidates.keys.toSet();
      final edges = await _store.filmGraphEdges(
        identities,
        sourceId: _source,
        sourceIds: sources,
      );
      final wallGroups = await _store.filmGraphGroups(
        identities,
        sourceId: _source,
        sourceIds: sources,
      );
      if (refresh && focus != null) {
        final attached = {focus.identity};
        var previousLength = 0;
        while (previousLength != attached.length) {
          previousLength = attached.length;
          for (final edge in edges) {
            if (attached.contains(edge.from) || attached.contains(edge.to)) {
              attached.addAll([edge.from, edge.to]);
            }
          }
          for (final group in [...wallGroups, ...groups.values]) {
            if (group.members.any(attached.contains)) {
              attached.addAll(group.members);
            }
          }
        }
        related.removeWhere((id, _) => !attached.contains(id));
        final wallIds = wall.map((work) => work.identity).toSet();
        candidates.removeWhere(
          (id, _) => !wallIds.contains(id) && !related.containsKey(id),
        );
        for (final group in wallGroups) {
          if (_groups.containsKey(group.series.id) &&
              group.members.any(attached.contains)) {
            groups[group.series.id] = group;
          }
        }
      }
      if (!mounted || generation != _generation) return;
      _related
        ..clear()
        ..addAll(related);
      _groups
        ..clear()
        ..addAll(groups);
      _wall = wall;
      _counts = counts;
      if (neighborhood != null) {
        _series = neighborhood.series;
        if (!extend || relations) _nextRelation = neighborhood.nextRelation;
        if (!extend || members) _nextMember = neighborhood.nextMember;
      }
      final allGroups = {for (final item in wallGroups) item.series.id: item};
      for (final item in groups.values) {
        final id = item.series.id;
        allGroups[id] = (
          series: item.series,
          members: {...?allGroups[id]?.members, ...item.members},
        );
      }
      final keep = refresh || extend;
      final previous = _canvasKey.currentState?.positions ?? _positions;
      final focusId = focus?.identity;
      final visible = edges.where(
        (edge) =>
            candidates.containsKey(edge.from) &&
            candidates.containsKey(edge.to),
      );
      final orderedEdges = [
        ...visible.where((edge) => edge.from == focusId || edge.to == focusId),
        ...visible.where((edge) => edge.from != focusId && edge.to != focusId),
      ];
      _edges = orderedEdges.take(_edgeLimit).toList();
      _shownGroups = [
        for (final id in groups.keys) allGroups[id]!,
        ...allGroups.values.where(
          (group) => !groups.containsKey(group.series.id),
        ),
      ].take(16).toList();
      _limited =
          allGroups.length > 16 ||
          edges.length > _edgeLimit ||
          related.length >= _focusLimit;
      final layout = layoutFilmGraph(
        candidates.keys,
        _edges,
        _shownGroups,
        anchor: focus?.identity,
        preferredSeries: seriesId,
      );
      _folders = layout.folders;
      _positions = Map.of(layout.positions);
      final preferred = keep ? previous : const <String, Offset>{};
      for (final entry in preferred.entries) {
        final id = entry.key;
        final rect = filmGraphPosterRect(entry.value).inflate(10);
        if (_positions.containsKey(id) &&
            filmGraphCanPlace(id, entry.value, _folders) &&
            !_positions.entries.any(
              (e) => e.key != id && rect.overlaps(filmGraphPosterRect(e.value)),
            )) {
          _positions[id] = entry.value;
        }
      }
      _nodes
        ..clear()
        ..addAll(candidates);
      if (_selected != null && _node(_selected) == null ||
          _selected == null && focus != null && !keep) {
        _selected = _nodes.containsKey(focus?.identity)
            ? focus!.identity
            : null;
      }
      _originBounds = _boundsOf(_positions, _folders).size;
      _staleTiles.clear();
      if (keep &&
          previousTileCount == _tileCount &&
          previousStride == _wallStride) {
        _staleTiles.addAll(_tiles.keys);
      } else {
        _tiles.clear();
        _nearby = const {};
      }
      _readingTiles.clear();
      if (!keep) {
        _lastViewport = null;
        ++_sceneRevision;
      }
      if (_lastViewport case final viewport?) _scheduleTiles(viewport);
    } on Exception catch (error) {
      debugPrint('Film graph load failed: ${error.runtimeType}');
      if (mounted && generation == _generation) _failed = true;
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
        if (widget.onAnchorReady case final ready?) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && generation == _generation) {
              ready(
                focus == null
                    ? null
                    : _canvasKey.currentState?.posterBounds(focus.identity),
              );
            }
          });
        }
        _flush();
      }
    }
  }

  Rect _boundsOf(Map<String, Offset> positions, List<FilmGraphFolder> folders) {
    var bounds = Rect.zero;
    for (final point in positions.values) {
      bounds = bounds.expandToInclude(filmGraphPosterRect(point));
    }
    for (final folder in folders) {
      bounds = bounds.expandToInclude(folder.bounds);
    }
    return bounds;
  }

  List<Rect> get _wallAreas {
    if (_tileCount <= 1) return const [];
    final columns = _wallColumns;
    final stride = _wallStride;
    final full = _tileCount ~/ columns;
    final partial = _tileCount % columns;
    final nearbyView = _lastViewport?.inflate(160);
    Rect area(int firstRow, int endRow, int width) {
      double? right, bottom;
      for (final entry in _tiles.entries) {
        final row = entry.key ~/ columns, col = entry.key % columns;
        if (row < firstRow ||
            row >= endRow ||
            col >= width ||
            entry.value.positions.isEmpty) {
          continue;
        }
        final cell = Rect.fromLTWH(col * stride, row * stride, stride, stride);
        if (nearbyView?.overlaps(cell) != true) continue;
        final bounds = _boundsOf(entry.value.positions, entry.value.folders);
        if (col == width - 1) {
          right = math.max(right ?? 0, bounds.right);
        }
        if (row == endRow - 1) {
          bottom = math.max(bottom ?? 0, bounds.bottom);
        }
      }
      return Rect.fromLTRB(
        0,
        firstRow * stride,
        right ?? width * stride,
        bottom ?? endRow * stride,
      );
    }

    return [
      area(0, full, columns),
      if (partial > 0) area(full, full + 1, partial),
    ];
  }

  void _scheduleTiles(Rect viewport) {
    _lastViewport = viewport;
    if (_tileCount <= 1 || _tileTimer?.isActive == true) return;
    _tileTimer = Timer(const Duration(milliseconds: 35), _updateTiles);
  }

  void _updateTiles() {
    if (_loading || _lastViewport == null || _tileCount <= 1) return;
    final stride = _wallStride;
    final columns = _wallColumns;
    Set<int> tilesIn(Rect area) {
      final left = math.max(0, (area.left / stride).floor());
      final right = math.min(columns - 1, (area.right / stride).floor());
      final top = math.max(0, (area.top / stride).floor());
      final bottom = math.min(
        (_tileCount - 1) ~/ columns,
        (area.bottom / stride).floor(),
      );
      return {
        for (var row = top; row <= bottom; row++)
          for (var col = left; col <= right; col++)
            if (row * columns + col > 0 && row * columns + col < _tileCount)
              row * columns + col,
      };
    }

    final wanted = tilesIn(_lastViewport!.inflate(420));
    _nearby = wanted;
    final excess = _tiles.length - _tileRetain;
    if (excess > 0) {
      final evicted = _tiles.keys
          .where((key) => !wanted.contains(key) && !_readingTiles.contains(key))
          .take(excess)
          .toList();
      if (evicted.isNotEmpty) {
        setState(() {
          for (final key in evicted) {
            _tiles.remove(key);
            _staleTiles.remove(key);
          }
        });
      }
    }
    if (_readingTiles.isNotEmpty) return;
    final center = _lastViewport!.center;
    Offset centerOf(int index) => Offset(
      (index % columns + .5) * stride,
      (index ~/ columns + .5) * stride,
    );
    Iterable<int> byDistance(Iterable<int> indices) {
      final list = indices.toList()
        ..sort(
          (a, b) => (centerOf(a) - center).distanceSquared.compareTo(
            (centerOf(b) - center).distanceSquared,
          ),
        );
      return list;
    }

    bool missing(int index) =>
        !_tiles.containsKey(index) || _staleTiles.contains(index);
    final next = byDistance(wanted.where(missing)).firstOrNull;
    if (next != null) unawaited(_loadTile(next));
  }

  Future<void> _loadTile(int index) async {
    final generation = _wallGeneration;
    final sources = _sources;
    final stride = _wallStride;
    final columns = _wallColumns;
    _readingTiles.add(index);
    var continuation = true;
    try {
      final works = await _readTileWorks(index, _counts, _query, sources);
      if (!mounted ||
          generation != _wallGeneration ||
          !_nearby.contains(index)) {
        return;
      }
      final nodes = {
        for (final work in works)
          if (!_nodes.containsKey(work.identity))
            work.identity: FilmGraphNode(
              FilmRelationWork(work.identity, work, available: true),
            ),
      };
      final ids = nodes.keys.toSet();
      final near = <String>{
        ...ids,
        ..._nodes.keys,
        for (final entry in _tiles.entries)
          if (_nearby.contains(entry.key)) ...entry.value.nodes.keys,
      };
      final (edges, groups) = await (
        _store.filmGraphEdges(
          ids,
          nearby: near,
          sourceId: _source,
          sourceIds: sources,
        ),
        _store.filmGraphGroups(ids, sourceId: _source, sourceIds: sources),
      ).wait;
      final layout = layoutFilmGraph(
        ids,
        edges,
        groups,
        wallWidth: stride - 76,
      );
      final offset = Offset(
        (index % columns) * stride,
        (index ~/ columns) * stride,
      );
      if (!mounted ||
          generation != _wallGeneration ||
          !_nearby.contains(index)) {
        return;
      }
      final positions = layout.positions.map(
        (id, point) => MapEntry(id, point + offset),
      );
      final folders = [
        for (final folder in layout.folders)
          (
            series: folder.series,
            members: folder.members,
            bounds: folder.bounds.shift(offset),
          ),
      ];
      setState(() {
        _tiles[index] = (
          nodes: nodes,
          positions: positions,
          edges: edges,
          folders: folders,
        );
        _staleTiles.remove(index);
        if (_selected case final id?) {
          if (nodes[id] case final selected?) _lastSelectedNode = selected;
        }
      });
    } on Exception catch (error) {
      debugPrint('Film graph tile failed: ${error.runtimeType}');
      continuation = false;
      if (mounted && generation == _wallGeneration) {
        setState(() => _failed = true);
      }
    } finally {
      if (mounted && generation == _wallGeneration) {
        _readingTiles.remove(index);
        if (continuation) _updateTiles();
      }
    }
  }

  void _clearSearchResults({bool restore = true}) {
    final hadResults = _searchMatches.isNotEmpty;
    _searchGeneration++;
    _searchNodes.clear();
    _searchPositions.clear();
    _searchOrder = const [];
    _searchIndex = 0;
    _searchMatches = const {};
    if (restore && hadResults) _selected = _preSearchSelected;
    _preSearchSelected = null;
  }

  void _searchFocusChanged() {
    if (mounted) setState(() {});
  }

  void _toggleSearch() {
    if (_searchOpen) {
      _closeSearch();
      return;
    }
    setState(() => _searchOpen = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _searchOpen) _searchFocus.requestFocus();
    });
  }

  void _closeSearch() {
    _searchFocus.unfocus();
    setState(() {
      _searchOpen = false;
      _search.clear();
      _clearSearchResults();
    });
  }

  Future<void> _locateSearch(String value) async {
    final query = value.trim();
    if (query.isEmpty || _loading || _opening || _menu) return;
    final generation = ++_searchGeneration;
    final sources = _sources;
    _searchFocus.unfocus();
    setState(() => _searchOpen = false);
    try {
      final counts = await _store.filmGraphWallSize(
        query: query,
        sourceId: _source,
        sourceIds: sources,
      );
      final works = await _readTileWorks(0, counts, query, sources);
      if (!mounted || generation != _searchGeneration) return;
      FocusManager.instance.primaryFocus?.unfocus();
      if (works.isEmpty) {
        setState(() {
          _searchOpen = false;
          _clearSearchResults();
        });
        return;
      }
      final nodes = {
        for (final work in works)
          work.identity: FilmGraphNode(
            FilmRelationWork(work.identity, work, available: true),
          ),
      };
      final basePositions = <String, Offset>{
        ..._positions,
        for (final tile in _tiles.values) ...tile.positions,
      };
      final matchIds = nodes.keys.toSet();
      final wallBounds = basePositions.isEmpty
          ? Rect.zero
          : _boundsOf(basePositions, _folders);
      final overflowX = wallBounds.right + 300;
      final stepX = filmGraphPosterSize.width + 36;
      final stepY = filmGraphPosterSize.height + 64;
      var overflowIndex = 0;
      Offset nextOverflow() {
        final index = overflowIndex++;
        return Offset(
          overflowX + (index % 6) * stepX,
          wallBounds.top + (index ~/ 6) * stepY,
        );
      }

      // 只补未加载的匹配；已加载封面和合集成员完全不移动。
      final positions = <String, Offset>{};
      for (final id in matchIds) {
        if (!basePositions.containsKey(id)) positions[id] = nextOverflow();
      }
      final matchPositions = <String, Offset>{
        for (final id in matchIds) id: basePositions[id] ?? positions[id]!,
      };
      final order = [for (final work in works) work.identity];
      setState(() {
        if (_searchMatches.isEmpty) _preSearchSelected = _selected;
        _searchNodes
          ..clear()
          ..addAll(nodes);
        _searchPositions
          ..clear()
          ..addAll(positions);
        _searchOrder = order;
        _searchIndex = 0;
        _searchMatches = matchIds;
        _selected = order.first;
        _lastSelectedNode = nodes[order.first];
        _searchOpen = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final first = matchPositions[order.first];
        if (first != null) {
          _canvasKey.currentState?.centerWorld(first, clamp: false);
        }
      });
    } on Exception catch (error) {
      debugPrint('Film graph search failed: ${error.runtimeType}');
      if (mounted && generation == _searchGeneration) {
        setState(() => _searchOpen = false);
      }
    }
  }

  Offset? _searchPosition(String id) {
    if (_searchPositions[id] case final point?) return point;
    if (_positions[id] case final point?) return point;
    for (final tile in _tiles.values) {
      if (tile.positions[id] case final point?) return point;
    }
    return null;
  }

  void _searchStep(int delta) {
    if (_searchOrder.isEmpty) return;
    final next = (_searchIndex + delta) % _searchOrder.length;
    final index = next < 0 ? next + _searchOrder.length : next;
    final id = _searchOrder[index];
    setState(() {
      _searchIndex = index;
      _selected = id;
      _lastSelectedNode = _searchNodes[id];
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final point = _searchPosition(id);
      if (point != null) {
        _canvasKey.currentState?.centerWorld(point, clamp: false);
      }
    });
  }

  void _wallSearch(String value) {
    if (_opening || _menu) return;
    _canvasKey.currentState?.cancel();
    _clearSearchResults(restore: false);
    _query = value.trim();
    if (_query.isEmpty) _search.clear();
    _focusView = false;
    _selected = null;
    _lastSelectedNode = null;
    unawaited(_load());
  }

  void _showFocus(FilmWork work, {FilmSeries? series}) {
    _canvasKey.currentState?.cancel();
    _clearSearchResults(restore: false);
    _focusView = true;
    _focus = work;
    _seriesId = series?.id;
    _selected = work.identity;
    _lastSelectedNode = null;
    _query = '';
    _search.clear();
    unawaited(_load());
  }

  void _showGroup(FilmSeries series) {
    _canvasKey.currentState?.cancel();
    _seriesId = series.id;
    _nextMember = null;
    unawaited(_load(extend: true, members: true));
  }

  void _notice(String message) => ScaffoldMessenger.of(
    context,
  ).showSnackBar(SPNotice(content: AppText(message)));

  Future<FilmWork?> _available(FilmGraphNode node) =>
      _store.availableRelationWork(
        node.identity,
        sourceId: _source,
        sourceIds: activeFilmRelationSources(context.read<AppState?>()),
        verified: node.verified,
      );

  Future<FilmWork?> _checked(FilmGraphNode node) async {
    FilmWork? work;
    final success = await widget.catalog.run(() async {
      work = await _available(node);
    }, clearError: false);
    if (!mounted) return null;
    if (!success || work == null) _notice('当前来源不可用');
    return success ? work : null;
  }

  String? _groupOf(String id) {
    final groups = _shownGroups.where((group) => group.members.contains(id));
    return groups
            .where((group) => group.series.id == _seriesId)
            .firstOrNull
            ?.series
            .id ??
        [..._folders, for (final tile in _tiles.values) ...tile.folders]
            .where((folder) => folder.members.contains(id))
            .firstOrNull
            ?.series
            .id ??
        groups.firstOrNull?.series.id;
  }

  Future<void> _showMenu(String id, Offset position) async {
    if (_opening || _menu || _scopePending) return;
    final node = _node(id);
    if (node == null) return;
    setState(() => _menu = true);
    try {
      final work = await _checked(node);
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (work == null) {
        final overlay =
            Overlay.of(context).context.findRenderObject()! as RenderBox;
        await showSPMenu<int>(
          context: context,
          position: RelativeRect.fromSize(
            overlay.globalToLocal(position) & Size.zero,
            overlay.size,
          ),
          items: const [
            PopupMenuItem(enabled: false, child: AppText('查看详情')),
            PopupMenuItem(enabled: false, child: AppText('当前来源不可用')),
          ],
        );
        return;
      }
      var open = false;
      await showFilmWorkMenu(
        context,
        catalog: widget.catalog,
        work: work,
        position: position,
        relationSeriesId: _groupOf(id),
        onViewDetails: () async {
          open = true;
        },
      );
      if (mounted && open) {
        _menu = false;
        await _open(id);
      }
    } finally {
      if (mounted) {
        setState(() => _menu = false);
        _flush();
      }
    }
  }

  Future<void> _manage(FilmGraphNode node) async {
    if (_busy || _scopePending) return;
    setState(() => _menu = true);
    try {
      final work = await _checked(node);
      if (!mounted ||
          work == null ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      await showFilmRelationDialog(
        context,
        catalog: widget.catalog,
        work: work,
        seriesId: _groupOf(node.identity),
      );
    } finally {
      if (mounted) {
        setState(() => _menu = false);
        _flush();
      }
    }
  }

  Future<void> _play(FilmGraphNode node) async {
    if (_playing || _opening || _scopePending) return;
    _playing = true;
    try {
      final work = await _checked(node);
      if (!mounted ||
          work == null ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      await playRecommendedFilmWork(
        context,
        catalog: widget.catalog,
        work: work,
        onOpenItem: widget.onOpenItem,
        verified: node.verified,
      );
    } finally {
      _playing = false;
    }
  }

  Future<void> _open(String id) async {
    if (_opening || _menu || _scopePending) return;
    final node = _node(id);
    if (node == null) return;
    _canvasKey.currentState?.cancel();
    setState(() => _opening = true);
    try {
      final work = await _checked(node);
      if (!mounted ||
          work == null ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      final canvas = _canvasKey.currentState;
      final surface = _surface.currentContext?.findRenderObject() as RenderBox?;
      final cover = canvas?.posterBounds(id);
      if (surface == null || cover == null) return;
      final file = widget.catalog.images.knownFile(work.posterPath, 'w342');
      final candidate = file == null ? null : filmArtworkProvider(file);
      ImageProvider<Object>? readyImage;
      if (candidate != null) {
        final key = await candidate.obtainKey(ImageConfiguration.empty);
        if (!mounted) return;
        final status = PaintingBinding.instance.imageCache.statusForKey(key);
        if (!status.pending && (status.live || status.keepAlive)) {
          readyImage = candidate;
        }
      }
      final ready = Completer<void>();
      FilmSeries? returnSeries;
      FilmWork? returnFocus;
      await openFilmGraphFlight(
        context,
        scissor: surface.localToGlobal(Offset.zero) & surface.size,
        source: cover,
        image: readyImage,
        texture: canvas?.coverImage(id),
        ready: ready.future,
        title: work.title,
        revalidate: () async => mounted && await _available(node) != null,
        returnToOrigin: id == widget.anchor?.identity,
        returnTarget: () => canvas?.posterBounds(id),
        onFlying: (active) {
          if (mounted) setState(() => _flying = active ? id : null);
        },
        detailBuilder: (_, back) => FilmDetailPage(
          catalog: widget.catalog,
          workId: work.id,
          initialWork: work,
          onGraphDetailReady: () {
            if (!ready.isCompleted) ready.complete();
          },
          onOpenItem: widget.onOpenItem,
          onContinueSelected: widget.onContinueSelected,
          onContinueMenu: widget.onContinueMenu,
          onShowRelationGraph: (work, series) {
            returnFocus = work;
            returnSeries = series;
            back();
          },
        ),
      );
      if (mounted && returnFocus != null) {
        _showFocus(returnFocus!, series: returnSeries);
      }
    } on Exception catch (error) {
      debugPrint('Film graph navigation failed: ${error.runtimeType}');
      if (mounted) _notice('当前来源不可用');
    } finally {
      if (mounted) {
        setState(() => _opening = false);
        _flush();
      }
    }
  }

  void _locateEntry() {
    final anchor = widget.anchor;
    if (anchor == null) return;
    if (_node(anchor.identity) == null) {
      _showFocus(anchor, series: widget.initialSeries);
      return;
    }
    setState(() => _selected = anchor.identity);
    _canvasKey.currentState?.center(anchor.identity);
  }

  void _runCommand(Object command) {
    if (!mounted || _busy) return;
    if (command case final FilmSeries series) {
      _showGroup(series);
      return;
    }
    final selected = _node(_selected);
    switch (command as _GraphCommand) {
      case _GraphCommand.wall:
        _wallSearch('');
      case _GraphCommand.entry:
        _locateEntry();
      case _GraphCommand.related:
        if (selected?.work case final work?) _showFocus(work);
      case _GraphCommand.members:
        unawaited(_load(extend: true, members: true));
      case _GraphCommand.expand:
        unawaited(_load(extend: true, relations: true));
      case _GraphCommand.manage:
        if (selected != null) unawaited(_manage(selected));
      case _GraphCommand.play:
        if (selected != null) unawaited(_play(selected));
    }
  }

  String _relationshipTooltip(String id) {
    final text = context.l10n;
    final descriptions = <String>{
      for (final edge in _edges.where(
        (edge) => edge.from == id || edge.to == id,
      ))
        [
          text.text(
            edge.from == id ? edge.type.label : edge.type.reverse.label,
          ),
          if (edge.manual) text.text('手动关联作品'),
          for (final provider in edge.providers)
            switch (provider) {
              'wikidata' => 'Wikidata',
              'bangumi' => 'Bangumi',
              _ => provider,
            },
        ].join(' · '),
    };
    return descriptions.isEmpty ? text.text('查看关联') : descriptions.join('\n');
  }

  List<PopupMenuEntry<Object>> _commands() {
    final selected = _node(_selected);
    PopupMenuItem<Object> item(
      _GraphCommand value,
      IconData icon,
      String name, {
      bool enabled = true,
    }) => PopupMenuItem(
      value: value,
      enabled: enabled,
      child: SPMenuItemContent(icon: icon, child: AppText(name)),
    );
    return [
      item(_GraphCommand.wall, SPIcons.apps, '全部作品'),
      if (widget.anchor != null)
        item(_GraphCommand.entry, Icons.my_location, '定位入口作品'),
      if (selected?.work != null)
        PopupMenuItem<Object>(
          value: _GraphCommand.related,
          child: Tooltip(
            message: _relationshipTooltip(selected!.identity),
            child: const SPMenuItemContent(
              icon: SPIcons.link,
              child: AppText('查看关联'),
            ),
          ),
        ),
      if (selected?.target.available == true) ...[
        item(_GraphCommand.play, Icons.play_arrow_rounded, '播放'),
        item(_GraphCommand.manage, Icons.settings_outlined, '管理作品关联'),
      ],
      if (_focusView && _nextMember != null)
        item(
          _GraphCommand.members,
          SPIcons.add,
          '展开更多成员',
          enabled: _related.length < _focusLimit,
        ),
      if (_focusView && _nextRelation != null)
        item(
          _GraphCommand.expand,
          SPIcons.link,
          '展开更多关联',
          enabled: _related.length < _focusLimit,
        ),
      if (_focusView &&
          _series.isNotEmpty &&
          (_series.length > 1 || _seriesId == null))
        for (final series in _series)
          PopupMenuItem<Object>(
            value: series,
            child: SPMenuItemContent(
              icon: series.id == _seriesId
                  ? Icons.check_rounded
                  : SPIcons.library,
              child: Text(series.name, overflow: TextOverflow.ellipsis),
            ),
          ),
    ];
  }

  Widget _button(IconData icon, String label, VoidCallback? onPressed) =>
      IconButton(
        icon: Icon(icon, size: 19),
        tooltip: context.l10n.text(label),
        onPressed: onPressed,
        constraints: const BoxConstraints.tightFor(width: 39, height: 39),
        style: const ButtonStyle(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: WidgetStatePropertyAll(EdgeInsets.zero),
        ),
      );

  // 与右上角悬浮按钮一致：常态灰色，悬停、按下和聚焦时提亮。
  Widget _viewButton(IconData icon, String label, VoidCallback? onPressed) =>
      Tooltip(
        message: context.l10n.text(label),
        child: IconButton(
          icon: Icon(icon, size: 15),
          onPressed: onPressed,
          constraints: const BoxConstraints.tightFor(width: 34, height: 32),
          style: const ButtonStyle(
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            padding: WidgetStatePropertyAll(EdgeInsets.zero),
          ),
        ),
      );

  Widget _floating(Widget content, {double radius = 13}) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surface.withValues(alpha: .90),
      elevation: 2,
      shadowColor: Colors.black.withValues(alpha: .22),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(color: colors.outlineVariant.withValues(alpha: .5)),
      ),
      clipBehavior: Clip.antiAlias,
      child: content,
    );
  }

  List<Widget> _controls(double topInset) => [
    Positioned(
      top: topInset + 2,
      left: 4,
      child: IgnorePointer(
        ignoring: _opening,
        child: FilmDetailBackButton(scrollController: _canvasMotion),
      ),
    ),
    Positioned(
      top: topInset + 14,
      right: 14,
      child: _floating(
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              width: _searchOpen ? 224 : 0,
              height: 39,
              child: ClipRect(
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 160),
                  opacity: _searchOpen ? 1 : 0,
                  child: IgnorePointer(
                    ignoring: !_searchOpen,
                    child: ExcludeFocus(
                      excluding: !_searchOpen,
                      child: SizedBox(
                        width: 224,
                        height: 39,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: Colors.white.withValues(
                                alpha: _searchFocus.hasFocus ? .28 : .14,
                              ),
                            ),
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(9),
                            child: SPSearchField(
                              controller: _search,
                              focusNode: _searchFocus,
                              hintText: context.l10n.text('搜索库内作品'),
                              autofocus: _searchOpen,
                              border: InputBorder.none,
                              onTapOutside: (_) {
                                if (_searchOpen) _closeSearch();
                              },
                              onSearch: _locateSearch,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (!_searchOpen)
              _button(
                SPIcons.search,
                '搜索库内作品',
                _opening ? null : _toggleSearch,
              ),
            IgnorePointer(
              ignoring: _busy,
              child: SizedBox.square(
                dimension: 39,
                child: SPPopupMenuButton<Object>(
                  icon: const Icon(SPIcons.more, size: 19),
                  tooltip: context.l10n.text('更多操作'),
                  itemBuilder: (_) => _commands(),
                  onSelected: _runCommand,
                ),
              ),
            ),
          ],
        ),
      ),
    ),

    if (_nodes.isNotEmpty)
      Positioned(
        bottom: 14,
        right: 14,
        child: _floating(
          Padding(
            padding: const EdgeInsets.all(3),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.anchor case final anchor?)
                  _viewButton(
                    SPIcons.home,
                    '回到入口作品',
                    _busy
                        ? null
                        : () =>
                              _canvasKey.currentState?.center(anchor.identity),
                  ),
                if (_selected != null) ...[
                  SizedBox(
                    height: 16,
                    child: VerticalDivider(
                      width: 7,
                      thickness: 1,
                      color: Theme.of(context).colorScheme.outlineVariant,
                    ),
                  ),
                  // 定位只对已选作品有效，未选中时不保留常灰按钮。
                  _viewButton(
                    SPIcons.location,
                    '定位所选作品',
                    _busy
                        ? null
                        : () => _canvasKey.currentState?.center(_selected!),
                  ),
                ],
                if (_searchOrder.isNotEmpty) ...[
                  SizedBox(
                    height: 16,
                    child: VerticalDivider(
                      width: 7,
                      thickness: 1,
                      color: Theme.of(context).colorScheme.outlineVariant,
                    ),
                  ),
                  _viewButton(
                    SPIcons.previous,
                    '上一个结果',
                    _busy ? null : () => _searchStep(-1),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(
                      '${_searchIndex + 1}/${_searchOrder.length}',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ),
                  _viewButton(
                    SPIcons.next,
                    '下一个结果',
                    _busy ? null : () => _searchStep(1),
                  ),
                ],
              ],
            ),
          ),
          radius: 9,
        ),
      ),
    if (_failed || _limited)
      Positioned(
        top: topInset + 64,
        left: 14,
        child: _floating(
          _failed
              ? TextButton(
                  onPressed: _busy ? null : () => _load(refresh: true),
                  child: const AppText('重试'),
                )
              : Tooltip(
                  message: context.l10n.text('部分关联可在子图中继续查看'),
                  child: const Padding(
                    padding: EdgeInsets.all(10),
                    child: Icon(SPIcons.info, size: 18),
                  ),
                ),
        ),
      ),
  ];

  @override
  Widget build(BuildContext context) {
    final sources = context.select<AppState?, Set<String>?>(
      activeFilmRelationSources,
    );
    if (!_configured || !setEquals(_sources, sources)) {
      _scopePending = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _configure(sources);
      });
    }
    final anchor = widget.anchor;
    final nodes = {
      ..._nodes,
      for (final tile in _tiles.values) ...tile.nodes,
      ..._searchNodes,
    };
    final edges = [..._edges, for (final tile in _tiles.values) ...tile.edges];
    final backdrop = _node(_selected)?.work ?? anchor ?? _wall.firstOrNull;
    if (widget.fadeFromBlack) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _maybeDismissCurtain();
      });
    }
    return PopScope(
      canPop: !_opening,
      child: Scaffold(
        body: SizedBox.expand(
          key: _surface,
          child: Stack(
            fit: StackFit.expand,
            children: [
              IgnorePointer(
                child: RepaintBoundary(
                  child: backdrop == null
                      ? FilmLibraryBackground(
                          cache: widget.catalog.images,
                          file: widget.catalog.backgroundFile,
                          revision: widget.catalog.backgroundRevision,
                        )
                      : FilmDetailBackdrop(
                          catalog: widget.catalog,
                          workId: backdrop.id,
                          path: backdrop.backdropPath ?? backdrop.posterPath,
                          style: FilmBackdropStyle.graph,
                          fadeFirstFrame: true,
                          initialFrame: widget.initialBackdrop,
                        ),
                ),
              ),
              ColoredBox(
                color: Theme.of(
                  context,
                ).colorScheme.surface.withValues(alpha: .16),
              ),
              IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(0, -.12),
                      radius: 1.18,
                      colors: [
                        Colors.transparent,
                        Colors.black.withValues(alpha: .30),
                      ],
                      stops: const [.48, 1],
                    ),
                  ),
                ),
              ),
              _GraphCanvas(
                key: _canvasKey,
                catalog: widget.catalog,
                nodes: nodes,
                edges: edges,
                wallAreas: _wallAreas,
                folders: [
                  ..._folders,
                  for (final tile in _tiles.values) ...tile.folders,
                ],
                motion: _canvasMotion,
                positions: {
                  ..._positions,
                  for (final tile in _tiles.values) ...tile.positions,
                  ..._searchPositions,
                },
                onViewport: _scheduleTiles,
                selected: _selected,
                anchor: anchor?.identity,
                sources: sources,
                revision: _sceneRevision,
                blocked: _opening || _menu || _scopePending,
                flying: _flying,
                searchMatches: _searchMatches,
                onSelected: (id) {
                  if (id == null && _searchMatches.isNotEmpty) {
                    setState(() {
                      _clearSearchResults(restore: false);
                      _selected = null;
                      _lastSelectedNode = null;
                    });
                    return;
                  }
                  if (_selected == id) return;
                  setState(() {
                    _selected = id;
                    _lastSelectedNode = id == null ? null : nodes[id];
                    if (id != null) {
                      final index = _searchOrder.indexOf(id);
                      if (index >= 0) _searchIndex = index;
                    }
                  });
                },
                onOpen: _open,
                onMenu: _showMenu,
                onIdle: _flush,
              ),
              if (_nodes.isEmpty &&
                  _searchNodes.isEmpty &&
                  !widget.fadeFromBlack)
                Center(
                  child: _loading || !_configured
                      ? const AppText('正在读取作品关联…')
                      : ImmersiveEmptyState(
                          icon: SPIcons.link,
                          title: _failed ? '无法读取作品关联' : '没有符合条件的作品',
                        ),
                )
              else if (_nodes.isEmpty &&
                  _searchNodes.isEmpty &&
                  widget.fadeFromBlack &&
                  !_loading &&
                  _configured)
                Center(
                  child: ImmersiveEmptyState(
                    icon: SPIcons.link,
                    title: _failed ? '无法读取作品关联' : '没有符合条件的作品',
                  ),
                ),
              if (_searchOpen)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _closeSearch,
                  ),
                ),
              ..._controls(MediaQuery.paddingOf(context).top),
              if (widget.fadeFromBlack)
                Positioned.fill(
                  child: AnimatedBuilder(
                    animation: _curtain,
                    builder: (_, _) {
                      final t = _curtain.value;
                      if (t <= 0) return const SizedBox.shrink();
                      return AbsorbPointer(
                        key: const Key('film-graph-curtain'),
                        child: ColoredBox(
                          color: Colors.black.withValues(alpha: t),
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
