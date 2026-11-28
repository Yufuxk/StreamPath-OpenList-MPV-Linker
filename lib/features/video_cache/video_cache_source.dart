import 'dart:io';
import 'package:path/path.dart' as p;
import '../../core/errors/app_exception.dart';
import '../../core/utils/url_utils.dart' as url_utils;
import '../../data/models/film_catalog_item.dart';
import '../../data/models/media_directory_entry.dart';
import '../../data/models/media_source.dart';
import '../../data/models/web_dav_file.dart';
import '../../data/remote/webdav_client.dart';
import '../../domain/repositories/media_directory_source.dart';
import '../../domain/services/native_storage_source.dart';
import '../../domain/services/special_video_playlist_collector.dart';
import '../../domain/services/webdav_media_source_adapter.dart';
import '../../domain/services/webdav_service.dart';
import 'video_cache_models.dart';
import 'video_cache_service.dart';

/// 播放宿主使用已保存目录；未缓存资源按需回到原来源。
class VideoCacheSource extends WebDavMediaSourceAdapter {
  VideoCacheSource(
    VideoCacheService cache,
    this.description, {
    required this.identity,
    required String baseUrl,
    required String Function(String path) persistent,
    required Future<MediaDirectorySource> Function() remote,
    WebDavCredentialSnapshot? Function()? playbackCredentials,
    this.mountedWebDav,
    this.mountedNative,
  }) : super(
         _CachedWebDav(
           cache,
           description,
           identity,
           baseUrl,
           persistent,
           remote,
           playbackCredentials,
         ),
       );
  final MediaSourceDescriptor description;
  final String identity;
  final WebDAVService? Function()? mountedWebDav;
  final NativeStorageSource? Function()? mountedNative;
  @override
  MediaSourceDescriptor get descriptor => description;
  @override
  bool get supportsRemoteSearch => false;

  @override
  ({String baseUrl, List<MediaDirectoryEntry> entries})? nativeAudioDirectory(
    String path,
    List<MediaDirectoryEntry> siblings,
  ) {
    // 离线快照的地址不能作为当前挂载的播放地址。
    final source = mountedNative?.call();
    if (source == null) return null;
    final entries = source.cachedDirectory(path);
    return entries == null
        ? null
        : (baseUrl: source.bridge.baseUrl, entries: entries);
  }

  @override
  Future<List<MediaDirectoryEntry>> cachedVideoAudioDirectory(
    String path,
  ) async {
    final origin = mountedWebDav?.call();
    if (origin == null ||
        origin.baseUrl != service.baseUrl ||
        origin.credentialSnapshot.username !=
            service.credentialSnapshot.username) {
      return const [];
    }
    try {
      return await origin
          .fetchDirectory(path, forceRefresh: true)
          .timeout(const Duration(seconds: 2), onTimeout: () => const []);
    } on AppException {
      return const [];
    }
  }

  @override
  Future<MediaOpenTarget> resolve(MediaDirectoryEntry entry) async {
    final cached = service as _CachedWebDav;
    final path = cached.relative(entry.entryKey);
    final local = await cached.cache.localFile(
      descriptor.sourceId,
      path,
      identity: cached.identity,
    );
    if (local != null) return LocalMediaOpenTarget(local);
    if (entry.isDirectory &&
        cached.cache.directorySnapshot(
              descriptor.sourceId,
              path,
              identity: cached.identity,
            ) !=
            null) {
      return WebDavMediaOpenTarget(service.fullUrl(path));
    }
    final source = await cached.remote();
    final parent = p.posix.dirname(path);
    final current = (await source.fetchDirectory(
      parent == '.' ? '' : parent,
    )).where((e) => e.name == entry.name).firstOrNull;
    if (current == null) throw const VideoCacheException('缓存来源文件不存在');
    return source.resolve(current);
  }
}

class _CachedWebDav extends WebDAVService {
  _CachedWebDav(
    this.cache,
    this.descriptor,
    this.identity,
    String base,
    this.persistent,
    this.remote,
    this.playbackCredentials,
  ) : super(
        client: WebDavClient(baseUrl: base),
        profileId: descriptor.sourceId,
      );
  final VideoCacheService cache;
  final MediaSourceDescriptor descriptor;
  final String identity;
  final String Function(String path) persistent;
  final Future<MediaDirectorySource> Function() remote;
  final WebDavCredentialSnapshot? Function()? playbackCredentials;

  @override
  WebDavCredentialSnapshot get credentialSnapshot =>
      playbackCredentials?.call() ?? super.credentialSnapshot;

  String relative(String href) {
    if (!Uri.parse(href).hasScheme && !href.startsWith('/')) return href;
    final root = Uri.parse(
      baseUrl,
    ).pathSegments.where((s) => s.isNotEmpty).length;
    return Uri.parse(
      resolveUrl(href),
    ).pathSegments.skip(root).where((s) => s.isNotEmpty).join('/');
  }

  List<WebDavFile>? snapshot(String path) {
    final rows = cache.directorySnapshot(
      descriptor.sourceId,
      path,
      identity: identity,
    );
    return rows == null
        ? null
        : [
            for (final row in rows)
              StorageMediaEntry(
                name: row['name'] as String,
                href: fullUrl(row['path'] as String),
                logicalPath: row['path'] as String,
                kind: descriptor.kind,
                isDirectory: row['directory'] as bool,
                size: row['size'] as int,
                modified: row['modified'] == null
                    ? null
                    : DateTime.fromMillisecondsSinceEpoch(
                        row['modified'] as int,
                      ),
              ),
          ];
  }

  @override
  List<WebDavFile>? cachedDirectory(String path) => snapshot(path);
  @override
  Future<List<WebDavFile>> fetchDirectory(
    String path, {
    bool forceRefresh = false,
  }) async {
    final cached = snapshot(path);
    if (cached != null && !forceRefresh) return cached;
    try {
      return (await (await remote()).fetchDirectory(
        path,
        forceRefresh: forceRefresh,
      )).cast<WebDavFile>();
    } on AppException {
      // 远程来源不可用时保留已有离线快照。
      if (cached != null) return cached;
      rethrow;
    } on FilmCatalogException {
      if (cached != null) return cached;
      rethrow;
    }
  }

  @override
  Future<List<WebDavFile>> fetchCatalogDirectory(String path) =>
      fetchDirectory(path);
  @override
  Future<List<WebDavFile>> fetchFontDirectory(String path) async {
    final source = await remote() as WebDavMediaSourceAdapter;
    final entries = await source.service.fetchFontDirectory(path);
    if (url_utils.isSameOrigin(baseUrl, source.service.baseUrl)) return entries;
    // 快照与新查到的字体都使用缓存来源的逻辑根地址。
    return [
      for (final entry in entries)
        if (SpecialVideoPlaylistCollector.directChildPath(source, path, entry)
            case final child?)
          WebDavFile(
            name: entry.name,
            href: fullUrl(child),
            isDirectory: entry.isDirectory,
            size: entry.size,
            etag: entry.etag,
            lastModifiedHeader: entry.lastModifiedHeader,
          ),
    ];
  }

  @override
  String persistentUrl(String href) => persistent(relative(href));
  @override
  Future<String?> cachedDiscPath(WebDavFile file) async => (await cache.lookup(
    sourceId,
    relative(file.href),
    identity: identity,
  ))?.discPath;
  @override
  Future<String?> fetchStrmUrl(WebDavFile file) async {
    final hit = await cache.lookup(
      sourceId,
      relative(file.href),
      identity: identity,
    );
    if (hit != null) return hit.path;
    final source = await remote() as WebDavMediaSourceAdapter;
    final path = relative(file.href);
    final parent = p.posix.dirname(path);
    final entry = (await source.fetchDirectory(
      parent == '.' ? '' : parent,
    )).where((e) => e.name == file.name).firstOrNull;
    return entry == null
        ? null
        : source.service.fetchStrmUrl(entry as WebDavFile);
  }

  String _attachmentUrl(WebDAVService service, String url) =>
      !url_utils.isSameOrigin(baseUrl, service.baseUrl) &&
          url_utils.isSameOrigin(baseUrl, url)
      ? service.fullUrl(relative(url))
      : url;

  @override
  Future<List<int>> fetchFileBytes(
    String url, {
    required int maxBytes,
    required Duration timeout,
  }) async {
    final local = await cache.localFile(
      sourceId,
      relative(url),
      identity: identity,
    );
    if (local != null) {
      final file = File(local);
      if (await file.length() > maxBytes) {
        throw AppException.parse('缓存附件超过大小限制', const WebDavDownloadLimit());
      }
      return file.readAsBytes();
    }
    final service = (await remote() as WebDavMediaSourceAdapter).service;
    return service.fetchFileBytes(
      _attachmentUrl(service, url),
      maxBytes: maxBytes,
      timeout: timeout,
    );
  }

  @override
  Future<int> downloadFile(
    String url,
    File destination, {
    required int maxBytes,
    required Duration timeout,
    void Function(int received)? onProgress,
  }) async {
    final local = await cache.localFile(
      sourceId,
      relative(url),
      identity: identity,
    );
    if (local == null) {
      final service = (await remote() as WebDavMediaSourceAdapter).service;
      return service.downloadFile(
        _attachmentUrl(service, url),
        destination,
        maxBytes: maxBytes,
        timeout: timeout,
        onProgress: onProgress,
      );
    }
    final file = File(local), length = await File(local).length();
    if (length > maxBytes) {
      throw AppException.parse('缓存附件超过大小限制', const WebDavDownloadLimit());
    }
    await file.copy(destination.path);
    onProgress?.call(length);
    return length;
  }
}
