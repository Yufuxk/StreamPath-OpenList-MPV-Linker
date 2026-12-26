import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'package:path/path.dart' as p;
import '../../core/constants.dart';
import '../../core/errors/app_exception.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/media_directory_entry.dart';
import '../../data/models/player_config.dart';
import '../../data/models/webdav_bdmv.dart';
import '../../domain/services/webdav_media_source_adapter.dart';
import '../../domain/services/special_video_playlist_collector.dart';
import '../../domain/services/subtitle_matcher.dart';
import '../../domain/services/webdav_font_matcher.dart';
import '../../domain/services/external_audio_matcher.dart';
import '../../domain/services/iso_subtitle_service.dart';
import '../../domain/services/webdav_bdmv_service.dart';
import '../../domain/services/iso_subtitle_matcher.dart';
import 'video_cache_models.dart';
import 'video_cache_service.dart';

enum _AttachmentKind { subtitle, font, audio }

typedef _Attachment = ({String path, _AttachmentKind kind, String? language});

class VideoCachePlanner {
  VideoCachePlanner(
    this.cache,
    this.source,
    this.config,
    this.subtitleMatcher,
    this.fontMatcher, {
    this.identity,
  }) : attachmentOptions = cache.attachmentOptions;
  final VideoCacheService cache;
  final WebDavMediaSourceAdapter source;
  final PlayerConfig config;
  final SubtitleMatcher subtitleMatcher;
  final WebDavFontMatcher fontMatcher;
  final String? identity;
  final VideoCacheAttachmentOptions attachmentOptions;
  final _directories = <String, List<MediaDirectoryEntry>>{};
  final _probes = <String, Future<Map<String, dynamic>>>{};
  final _discs = <String, WebDavBdmv>{};

  String pathFor(MediaDirectoryEntry entry, String parent) =>
      SpecialVideoPlaylistCollector.directChildPath(source, parent, entry) ??
      (throw const VideoCacheException('缓存文件路径无效'));

  Future<List<MediaDirectoryEntry>> directory(String path) async =>
      _directories[path] ??= await source.fetchDirectory(path);

  MediaDirectoryEntry mainEntryFor(
    FilmResource resource,
    List<MediaDirectoryEntry> siblings,
  ) =>
      siblings
          .where((e) => !e.isSelfEntry)
          .where((e) => pathFor(e, resource.parentPath) == resource.path)
          .firstOrNull ??
      (throw const VideoCacheException('缓存来源文件不存在'));

  Future<WebDavBdmv> discFor(String path) async =>
      _discs[path] ??= await WebDavBdmvService.discover(source.service, path);

  Future<VideoCachePlan> plan(FilmResource resource, String target) async {
    if (this.identity != null) {
      final existing = cache.bundles.values
          .where(
            (b) =>
                b['source'] == resource.sourceId &&
                b['path'] == resource.path &&
                b['identity'] == this.identity,
          )
          .firstOrNull;
      if (existing != null) {
        if (cache.complete(existing) &&
            await cache.lookup(
                  resource.sourceId,
                  resource.path,
                  identity: this.identity,
                ) ==
                null) {
          throw const VideoCacheException('缓存成品已失效，请删除后重新缓存');
        }
        return VideoCachePlan(
          bundle: existing,
          files: (existing['files'] as List)
              .map((id) => cache.files[id]!)
              .toList(),
        );
      }
    }
    if (!p.isAbsolute(target) || !await Directory(target).exists()) {
      throw const VideoCacheException('缓存目录不存在');
    }
    final root = await Directory(target).resolveSymbolicLinks();
    final directoryPaths = <String>{resource.parentPath};
    final siblings = await directory(resource.parentPath);
    final mainEntry = mainEntryFor(resource, siblings);
    final mainProbe = resource.mediaKind == 'bdmv'
        ? null
        : await probe(resource.path, strm: mainEntry.isStrm);
    final identity =
        mainProbe?['identity'] as String? ??
        (await cache.resolveTransfer(
              resource.sourceId,
              resource.path,
              false,
            ))['identity']
            as String;
    final tree = p.join(
      root,
      'StreamPathCache',
      videoCacheId('${resource.sourceId}\n$identity'),
    );
    final rows = <String, VideoCacheFile>{};
    Future<String> add(
      String path, {
      bool strm = false,
      Map<String, dynamic>? metadata,
    }) async {
      final file = await _file(
        path,
        root: root,
        tree: tree,
        identity: identity,
        strm: strm,
        metadata: metadata,
      );
      rows[file.id] = file;
      return file.id;
    }

    String? main, subtitle;
    final fonts = <String>[], audio = <String>[];
    String? discPath;
    String subtitleLanguage = 'exact';
    if (resource.mediaKind == 'bdmv') {
      final disc = await discFor(resource.path);
      for (final item in disc.files.where((f) => f['directory'] != true)) {
        final path = disc.rootPath.isEmpty
            ? item['path'] as String
            : '${disc.rootPath}/${item['path']}';
        final id = await add(path);
        main ??= id;
      }
      discPath = p
          .relative(p.joinAll([tree, ...disc.rootPath.split('/')]), from: root)
          .replaceAll('\\', '/');
      if (main == null) throw const VideoCacheException('缓存来源文件不存在');
    } else {
      main = await add(
        resource.path,
        strm: mainEntry.isStrm,
        metadata: mainProbe,
      );
    }
    final attachments = <String>{};
    if (!attachmentOptions.enabled) {
      for (final candidate in await _attachments(
        resource,
        mainEntry,
        siblings,
      )) {
        final id = await add(candidate.path);
        attachments.add(id);
        switch (candidate.kind) {
          case _AttachmentKind.subtitle:
            if (candidate.language case final language?) {
              subtitle = id;
              subtitleLanguage = language;
            }
          case _AttachmentKind.font:
            fonts.add(id);
            directoryPaths.add(_parent(candidate.path));
          case _AttachmentKind.audio:
            audio.add(id);
        }
      }
    }
    // 为离线播放保存目录展示快照，不保存会话 URL。
    if (resource.isDisc) {
      final parents = rows.values.map((f) => p.posix.dirname(f.path)).toSet();
      for (final parent in parents) {
        directoryPaths.add(parent == '.' ? '' : parent);
        await directory(parent == '.' ? '' : parent);
      }
      if (resource.mediaKind == 'bdmv') {
        directoryPaths.add(resource.path);
        await directory(resource.path);
      }
    }
    final progress =
        mainProbe?['progress'] as String? ??
        source.service.persistentUrl(mainEntry.entryKey);
    final bundle = <String, dynamic>{
      'id': videoCacheId('${resource.sourceId}\n$identity\n${resource.path}'),
      'source': resource.sourceId,
      'sourceKind': resource.sourceKind.name,
      'identity': identity,
      'name': resource.name,
      'path': resource.path,
      'kind': resource.mediaKind,
      'root': root,
      'tree': tree,
      'main': main,
      'progress': progress,
      'files': rows.keys.toList(),
      'subtitle': subtitle,
      'subtitleLanguage': subtitleLanguage,
      'fonts': fonts,
      'audio': audio,
      'attachments': attachments.toList(),
      'directories': _snapshots(directoryPaths),
      'discPath': discPath,
    };
    return VideoCachePlan(bundle: bundle, files: rows.values.toList());
  }

  Future<void> enqueue(Map<FilmResource, VideoCachePlan> plans) async {
    await cache.enqueue(plans.values.toList());
    if (attachmentOptions.enabled &&
        (attachmentOptions.subtitles ||
            attachmentOptions.fonts ||
            attachmentOptions.audio)) {
      unawaited(_queueAttachments(plans));
    }
  }

  Future<void> _queueAttachments(
    Map<FilmResource, VideoCachePlan> plans,
  ) async {
    for (final MapEntry(key: resource, value: plan) in plans.entries) {
      if (cache.isClosed) return;
      try {
        final siblings = await directory(resource.parentPath);
        if (cache.isClosed) return;
        final candidates = await _attachments(
          resource,
          mainEntryFor(resource, siblings),
          siblings,
        );
        final bundle = plan.bundle;
        final files = <VideoCacheFile>[];
        final fonts = <String>[], audio = <String>[];
        final directoryPaths = <String>{};
        String? subtitle, subtitleLanguage;
        for (final candidate in candidates) {
          if (cache.isClosed) return;
          try {
            final file = await _file(
              candidate.path,
              root: bundle['root'] as String,
              tree: bundle['tree'] as String,
              identity: bundle['identity'] as String,
            );
            if (resource.isDisc) {
              final parent = _parent(candidate.path);
              await directory(parent);
              directoryPaths.add(parent);
            }
            files.add(file);
            switch (candidate.kind) {
              case _AttachmentKind.subtitle:
                if (subtitle == null && candidate.language != null) {
                  subtitle = file.id;
                  subtitleLanguage = candidate.language;
                }
              case _AttachmentKind.font:
                fonts.add(file.id);
              case _AttachmentKind.audio:
                audio.add(file.id);
            }
          } on Exception catch (error) {
            _reportAttachmentFailure(error);
          }
        }
        if (files.isEmpty) continue;
        await cache.enqueueAttachments(
          VideoCachePlan(
            bundle: {
              'id': plan.id,
              'main': bundle['main'],
              'subtitle': subtitle,
              'subtitleLanguage': subtitleLanguage,
              'fonts': fonts,
              'audio': audio,
              'directories': _snapshots(directoryPaths),
            },
            files: files,
          ),
        );
      } on Exception catch (error) {
        _reportAttachmentFailure(error);
      }
    }
  }

  void _reportAttachmentFailure(Exception error) {
    if (error is! VideoCacheException &&
        error is! AppException &&
        error is! FilmCatalogException &&
        error is! FileSystemException &&
        error is! TimeoutException) {
      throw error;
    }
    developer.log(
      'Unable to cache a background companion (${error.runtimeType}).',
      name: 'video_cache',
    );
  }

  Future<List<_Attachment>> _attachments(
    FilmResource resource,
    MediaDirectoryEntry mainEntry,
    List<MediaDirectoryEntry> siblings,
  ) async {
    final automatic = attachmentOptions.enabled;
    final subtitles = automatic
        ? attachmentOptions.subtitles
        : resource.isDisc || config.subtitleInjectionEnabled;
    final fonts = automatic
        ? attachmentOptions.fonts
        : resource.isDisc || config.subtitleInjectionEnabled;
    final audio = automatic
        ? attachmentOptions.audio
        : !resource.isDisc && config.externalAudioInjectionEnabled;
    final found = <_Attachment>[];
    void add(String path, _AttachmentKind kind, [String? language]) =>
        found.add((path: path, kind: kind, language: language));

    if (resource.isDisc && (subtitles || fonts)) {
      final disc = resource.mediaKind == 'bdmv'
          ? await discFor(resource.path)
          : mainEntry;
      final context = await IsoSubtitleContext.create(
        source,
        disc,
        inspectContents: !automatic,
        cancelled: automatic ? () => cache.isClosed : null,
      );
      if (subtitles) {
        final stem = p.posix
            .basenameWithoutExtension(resource.path)
            .toLowerCase();
        final count = resource.mediaKind == 'bdmv'
            ? 1
            : siblings.where((e) => e.isIso).length;
        for (final candidate in context.candidates) {
          if (IsoSubtitleMatcher.describe(candidate.path, stem, count) !=
                  null ||
              context.bindings.values.contains(candidate.path)) {
            add(candidate.path, _AttachmentKind.subtitle);
          }
        }
      }
      if (fonts) {
        for (final font in context.fonts) {
          add(font.path, _AttachmentKind.font);
        }
      }
    } else if (subtitles) {
      final matches = subtitleMatcher.matchFor(mainEntry, siblings);
      for (final match in automatic ? matches : matches.take(1)) {
        final file = siblings.firstWhere((e) => e.entryKey == match.url);
        // VobSub 由索引装载，配套数据文件仍按原名保存。
        final paired =
            automatic &&
            file.extension == '.sub' &&
            siblings.any(
              (e) =>
                  !e.isDirectory &&
                  e.name.toLowerCase() ==
                      '${p.basenameWithoutExtension(file.name).toLowerCase()}.idx',
            );
        add(
          pathFor(file, resource.parentPath),
          _AttachmentKind.subtitle,
          paired ? null : match.language.name,
        );
      }
    }
    if (audio) {
      for (final track in const ExternalAudioMatcher().matchFor(
        mainEntry,
        siblings,
        baseUrl: source.service.baseUrl,
      )) {
        final file = siblings.firstWhere(
          (e) => source.service.resolveUrl(e.entryKey) == track.url,
        );
        add(pathFor(file, resource.parentPath), _AttachmentKind.audio);
      }
    }
    if (fonts && !resource.isDisc) {
      try {
        final remote = await fontMatcher.findFirstWithFiles(
          mainEntry,
          siblings,
          baseUrl: source.service.baseUrl,
          load: (path) async => _directories[path] ??= await source.service
              .fetchFontDirectory(path),
        );
        if (remote != null) {
          for (final font in remote.files) {
            final file = _directories[remote.requestPath]!.firstWhere(
              (e) => e.name == font.name,
            );
            add(pathFor(file, remote.requestPath), _AttachmentKind.font);
          }
        }
      } on AppException catch (error) {
        if (automatic) _reportAttachmentFailure(error);
      } on FilmCatalogException catch (error) {
        if (automatic) _reportAttachmentFailure(error);
      } on FileSystemException catch (error) {
        if (automatic) _reportAttachmentFailure(error);
      }
    }
    if (fonts && automatic) {
      final parent = resource.mediaKind == 'bdmv'
          ? (await discFor(resource.path)).rootPath
          : resource.parentPath;
      final entries = await directory(parent);
      for (final font in entries.where(
        (e) =>
            !e.isDirectory && AppConstants.fontExtensions.contains(e.extension),
      )) {
        add(pathFor(font, parent), _AttachmentKind.font);
      }
    }
    return found;
  }

  String _parent(String path) {
    final parent = p.posix.dirname(path);
    return parent == '.' ? '' : parent;
  }

  Map<String, Object> _snapshots(Iterable<String> paths) => {
    for (final path in paths)
      path: [
        for (final e in _directories[path]!.where((e) => !e.isSelfEntry))
          {
            'name': e.name,
            'path': pathFor(e, path),
            'directory': e.isDirectory,
            'size': e.size,
            'modified': e.modified?.millisecondsSinceEpoch,
          },
      ],
  };

  Future<VideoCacheFile> _file(
    String path, {
    required String root,
    required String tree,
    required String identity,
    bool strm = false,
    Map<String, dynamic>? metadata,
  }) async {
    videoCachePath(path);
    final info = metadata ?? await probe(path, strm: strm);
    if (info['identity'] != identity) {
      throw const VideoCacheException('缓存来源不可用');
    }
    var extension = '.mkv';
    final sourceId = source.descriptor.sourceId;
    if (strm) {
      final transfer = await cache.resolveTransfer(sourceId, path, true);
      final name = Uri.tryParse(
        transfer['url'] as String? ?? '',
      )?.pathSegments.lastOrNull;
      if (name != null && p.extension(name).isNotEmpty) {
        extension = p.extension(name);
      }
    }
    final relative = strm ? '$path.video$extension' : path;
    final destination = p.joinAll([tree, ...relative.split('/')]);
    return VideoCacheFile({
      'id': videoCacheId('$identity\n$destination'),
      'source': sourceId,
      'path': path,
      'strm': strm,
      'identity': identity,
      'destination': destination,
      'root': root,
      ...info,
    });
  }

  Future<Map<String, dynamic>> probe(String path, {bool strm = false}) =>
      _probes.putIfAbsent(
        '$path:$strm',
        () => cache.probe(source.descriptor.sourceId, path, strm: strm),
      );
}
