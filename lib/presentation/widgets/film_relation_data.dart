import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_relation.dart';
import '../controllers/film_catalog_controller.dart';
import '../state/app_state.dart';
import 'transition_content.dart';

Set<String>? activeFilmRelationSources(AppState? app) => app == null
    ? null
    : {
        ...app.configStore.current.mountedProfileIds,
        for (final root in app.localRoots)
          if (root.enabled) root.sourceId,
        for (final connection in app.mediaConnections)
          if (connection.enabled) connection.id,
      };

class FilmRelationData extends StatelessWidget {
  const FilmRelationData({
    super.key,
    required this.catalog,
    required this.anchor,
    required this.builder,
    this.seriesId,
    this.preview = false,
  });

  final FilmCatalogController catalog;
  final String anchor;
  final String? seriesId;
  final bool preview;
  final Widget Function(FilmRelationSnapshot?, bool, VoidCallback) builder;

  @override
  Widget build(BuildContext context) {
    final sources = context.select<AppState?, Set<String>?>(
      activeFilmRelationSources,
    );
    return _FilmRelationLoader(
      key: ObjectKey(catalog),
      catalog: catalog,
      anchor: anchor,
      seriesId: seriesId,
      sources: sources,
      enabled: !StreamPathTransitionScope.of(context),
      preview: preview,
      builder: builder,
    );
  }
}

class _FilmRelationLoader extends StatefulWidget {
  const _FilmRelationLoader({
    super.key,
    required this.catalog,
    required this.anchor,
    required this.seriesId,
    required this.sources,
    required this.enabled,
    required this.preview,
    required this.builder,
  });

  final FilmCatalogController catalog;
  final String anchor;
  final String? seriesId;
  final Set<String>? sources;
  final bool enabled, preview;
  final Widget Function(FilmRelationSnapshot?, bool, VoidCallback) builder;

  @override
  State<_FilmRelationLoader> createState() => _FilmRelationLoaderState();
}

class _FilmRelationLoaderState extends State<_FilmRelationLoader> {
  FilmRelationSnapshot? _snapshot;
  bool _failed = false;
  bool _reading = false;
  late bool _shown;
  Timer? _timer;
  int _revision = 0;

  FilmCatalogStore get _store => widget.catalog.store;

  @override
  void initState() {
    super.initState();
    _shown = _store.showFilmRelations;
    _store.filmRelationChanges.addListener(_relationChanged);
    _store.dataChanges.addListener(_schedule);
    _schedule();
  }

  @override
  void didUpdateWidget(_FilmRelationLoader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.anchor != widget.anchor ||
        oldWidget.seriesId != widget.seriesId ||
        !setEquals(oldWidget.sources, widget.sources)) {
      _snapshot = null;
      _failed = false;
      _schedule();
    } else if (oldWidget.enabled != widget.enabled) {
      _schedule();
    }
  }

  void _relationChanged() {
    if (widget.preview && _shown != _store.showFilmRelations) {
      setState(() {
        _shown = _store.showFilmRelations;
        if (_shown) _snapshot = null;
      });
    }
    _schedule();
  }

  void _schedule() {
    ++_revision;
    _timer?.cancel();
    if (_reading ||
        !widget.enabled ||
        (widget.preview && !_store.showFilmRelations)) {
      return;
    }
    _timer = Timer(const Duration(milliseconds: 32), _read);
  }

  Future<void> _read() async {
    final revision = _revision;
    _reading = true;
    try {
      final snapshot = await _store.filmRelations(
        widget.anchor,
        sourceId: widget.catalog.sourceId,
        sourceIds: widget.sources,
        seriesId: widget.seriesId,
        preview: widget.preview,
      );
      if (mounted && revision == _revision) {
        setState(() {
          _snapshot = snapshot;
          _failed = false;
        });
      }
    } on Exception catch (error) {
      debugPrint('Film relation query failed: ${error.runtimeType}');
      if (mounted && revision == _revision) setState(() => _failed = true);
    } finally {
      _reading = false;
      if (mounted && revision != _revision) _schedule();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _store.filmRelationChanges.removeListener(_relationChanged);
    _store.dataChanges.removeListener(_schedule);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.preview && !_store.showFilmRelations) {
      return const SizedBox.shrink();
    }
    return widget.builder(_snapshot, _failed, _schedule);
  }
}
