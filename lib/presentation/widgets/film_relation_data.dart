import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../data/models/media_source.dart';

import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_relation.dart';
import '../controllers/film_catalog_controller.dart';
import '../state/app_state.dart';
import 'transition_content.dart';

Set<String>? activeFilmRelationSources(
  AppState? app, {
  bool mainLibrary = false,
}) => app == null
    ? null
    : {
        ...app.configStore.current.mountedProfileIds,
        for (final root in app.localRoots)
          if (root.enabled) root.sourceId,
        for (final connection in app.mediaConnections)
          if (connection.enabled &&
              (!mainLibrary ||
                  !connection.kind.isMediaServer ||
                  connection.includeInMainLibrary))
            connection.id,
      };

Set<String> crossLibraryFilmRelationSources(
  AppState? app,
  FilmCatalogController catalog,
) {
  final active = activeFilmRelationSources(app);
  if (active == null) return const {};
  if (catalog.sourceId case final id?) return active.difference({id});
  return active.difference(
    activeFilmRelationSources(app, mainLibrary: catalog.mainLibrary)!,
  );
}

class FilmRelationData extends StatelessWidget {
  const FilmRelationData({
    super.key,
    required this.catalog,
    required this.anchor,
    required this.builder,
    this.seriesId,
    this.preview = false,
    this.directOnly = false,
    this.includeCrossLibraryManual = false,
    this.hold,
  });

  final FilmCatalogController catalog;
  final String anchor;
  final String? seriesId;
  final bool preview, directOnly;
  final bool includeCrossLibraryManual;
  final ValueListenable<bool>? hold;
  final Widget Function(FilmRelationSnapshot?, bool, VoidCallback) builder;

  @override
  Widget build(BuildContext context) {
    final sources = context.select<AppState?, Set<String>?>(
      (app) => activeFilmRelationSources(app, mainLibrary: catalog.mainLibrary),
    );
    final crossLibrarySources = includeCrossLibraryManual
        ? context.select<AppState?, Set<String>>(
            (app) => crossLibraryFilmRelationSources(app, catalog),
          )
        : const <String>{};
    return _FilmRelationLoader(
      key: ObjectKey(catalog),
      catalog: catalog,
      anchor: anchor,
      seriesId: seriesId,
      sources: sources,
      crossLibrarySources: crossLibrarySources,
      enabled: !StreamPathTransitionScope.of(context),
      preview: preview,
      directOnly: directOnly,
      hold: hold,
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
    required this.crossLibrarySources,
    required this.enabled,
    required this.preview,
    required this.directOnly,
    required this.hold,
    required this.builder,
  });

  final FilmCatalogController catalog;
  final String anchor;
  final String? seriesId;
  final Set<String>? sources;
  final Set<String> crossLibrarySources;
  final bool enabled, preview, directOnly;
  final ValueListenable<bool>? hold;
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
    widget.hold?.addListener(_schedule);
    _schedule();
  }

  @override
  void didUpdateWidget(_FilmRelationLoader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.hold != widget.hold) {
      oldWidget.hold?.removeListener(_schedule);
      widget.hold?.addListener(_schedule);
    }
    if (oldWidget.anchor != widget.anchor ||
        oldWidget.seriesId != widget.seriesId ||
        oldWidget.directOnly != widget.directOnly ||
        !setEquals(oldWidget.crossLibrarySources, widget.crossLibrarySources) ||
        !setEquals(oldWidget.sources, widget.sources)) {
      _snapshot = null;
      _failed = false;
      _schedule();
    } else if (oldWidget.enabled != widget.enabled) {
      _schedule();
    }
  }

  void _relationChanged() {
    if (!_store.filmRelationChangeAffects(widget.anchor)) return;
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
        widget.hold?.value == true ||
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
        directOnly: widget.directOnly,
        crossLibrarySources: widget.crossLibrarySources,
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
    widget.hold?.removeListener(_schedule);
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
