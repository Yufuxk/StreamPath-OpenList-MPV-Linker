import '../widgets/sp_menu.dart';
import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../core/errors/app_exception.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/media_connection.dart';
import '../../data/models/media_source.dart';
import '../../data/models/server_profile.dart';
import '../../domain/services/media_server_api.dart';
import '../../domain/services/native_storage_source.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../controllers/film_catalog_controller.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/directory_scroll_view.dart';
import '../widgets/cinematic_states.dart';
import '../widgets/glass_dialog.dart';
import '../widgets/sp_dialog.dart';
import '../widgets/sp_icons.dart';
import '../widgets/sp_notice.dart';
import 'browser_page.dart';

/// 打开统一的来源弹窗；WebDAV 档案复用同一界面并保留 profileId。
Future<void> showSourceEditor(
  BuildContext context, {
  bool servers = false,
  MediaConnection? config,
  ServerProfile? webDavProfile,
}) async {
  await showGlassDialog<bool>(
    context: context,
    builder: (_) => _ConnectionEditor(
      servers: servers,
      config: config,
      webDavProfile: webDavProfile,
    ),
  );
}

class MediaConnectionsPage extends StatefulWidget {
  const MediaConnectionsPage({
    super.key,
    this.servers = false,
    this.embedded = false,
    this.management = false,
    this.networkContentBuilder,
  });
  final bool servers, embedded, management;
  final Widget Function(List<Widget> connections)? networkContentBuilder;
  @override
  State<MediaConnectionsPage> createState() => _MediaConnectionsPageState();
}

class _MediaConnectionsPageState extends State<MediaConnectionsPage> {
  final _failedConnections = <String>{};
  final _busy = <String, bool>{};
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      await context.read<AppState>().getMediaConnections();
    } on FileSystemException {
      _notice('connectionConfigFailed');
    } on FormatException {
      _notice('connectionConfigFailed');
    } on FilmCatalogException catch (error) {
      _notice(error.code);
    }
  }

  void _notice(String code) {
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SPNotice(content: AppText(filmCatalogErrorText(code))));
  }

  Future<void> _run(
    String id,
    Future<void> Function() action, {
    bool connection = false,
  }) async {
    if (_busy.containsKey(id)) return;
    setState(() => _busy[id] = connection);
    void report(String code) {
      if (connection) {
        _failedConnections.add(id);
      } else {
        _notice(code);
      }
    }

    try {
      await action();
      _failedConnections.remove(id);
    } on FilmCatalogException catch (error) {
      report(error.code);
    } on FileSystemException {
      report('connectionConfigFailed');
    } finally {
      _busy.remove(id);
      if (mounted) setState(() {});
    }
  }

  Future<void> _verify(MediaConnection row) => _run(row.id, () async {
    final app = context.read<AppState>();
    if (row.kind.isMediaServer) {
      final retrySync = app.serverSyncError(row.id) != null;
      await app.verifyMediaServer(row.id);
      if (mounted && retrySync) {
        unawaited(
          app
              .refreshMediaServer(row.id)
              .onError<FilmCatalogException>((_, _) {}),
        );
      }
    } else {
      await app.mountMediaConnection(row.id);
      await app.nativeSource(row.id)!.fetchDirectory('', forceRefresh: true);
    }
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SPNotice(content: AppText('连接成功')));
    }
  }, connection: true);

  Future<void> _edit([MediaConnection? config]) async {
    await showSourceEditor(context, servers: widget.servers, config: config);
  }

  Future<void> _open(MediaConnection config) => _run(config.id, () async {
    final app = context.read<AppState>();
    await app.mountMediaConnection(config.id);
    if (!mounted) return;
    if (config.kind.isNativeStorage) {
      final source = app.nativeSource(config.id)!;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => BrowserPage(
            webDavSource: source.service,
            directorySource: source,
          ),
        ),
      );
    }
  }, connection: true);
  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final rows = app.mediaConnections
        .where((row) => row.kind.isMediaServer == widget.servers)
        .toList();
    final config = app.configStore.current;
    final hasWebDav = config.profiles.any(
      (profile) =>
          config.configuredMountedProfileIds.contains(profile.profileId),
    );
    final empty = rows.isEmpty && (widget.servers || !hasWebDav);
    final connections = <Widget>[
      for (final (index, row) in rows.indexed) ...[
        if (widget.management && index > 0) const Divider(height: 1),
        ListTile(
          leading: Icon(widget.servers ? SPIcons.video : SPIcons.cloud),
          title: Text('${row.name} · ${row.kind.name.toUpperCase()}'),
          subtitle: _busy[row.id] == true
              ? const AppText('正在连接…')
              : row.enabled && app.mediaServerRefreshing(row.id)
              ? const AppText('正在同步服务器影视库…')
              : row.enabled && app.serverSyncError(row.id) != null
              ? AppText(filmCatalogErrorText(app.serverSyncError(row.id)!))
              : row.enabled && _failedConnections.contains(row.id)
              ? const AppText('连接失败，点击重试')
              : Text(row.url),
          onTap: !row.enabled || _busy.containsKey(row.id)
              ? null
              : _failedConnections.contains(row.id) ||
                    app.serverSyncError(row.id) != null
              ? () => _verify(row)
              : widget.servers
              ? null
              : () => _open(row),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_busy.containsKey(row.id))
                const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              if (widget.management)
                Switch(
                  value: row.enabled,
                  onChanged: _busy.containsKey(row.id)
                      ? null
                      : (value) => _run(
                          row.id,
                          () => app.saveMediaConnection(
                            MediaConnection.fromJson({
                              ...row.toJson(),
                              'enabled': value,
                            }),
                            syncAfterSave: value && row.kind.isMediaServer,
                          ),
                        ),
                ),
              IconButton(
                tooltip: context.l10n.text('验证连接'),
                icon: const Icon(SPIcons.refresh),
                onPressed: _busy.containsKey(row.id) || !row.enabled
                    ? null
                    : () => _verify(row),
              ),
              IconButton(
                tooltip: context.l10n.text('编辑'),
                icon: const Icon(SPIcons.edit),
                onPressed: () => _edit(row),
              ),
              if (widget.management)
                IconButton(
                  tooltip: context.l10n.text('移除'),
                  icon: const Icon(SPIcons.delete),
                  onPressed: () =>
                      _run(row.id, () => app.removeMediaConnection(row.id)),
                ),
            ],
          ),
        ),
      ],
    ];
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            onPressed: () => _edit(),
            icon: const Icon(SPIcons.add),
            label: AppText(widget.servers ? '添加媒体服务器' : '添加网络存储'),
          ),
        ),
        const SizedBox(height: 12),
        if (empty)
          ImmersiveEmptyState(
            icon: widget.servers ? SPIcons.video : SPIcons.cloud,
            title: widget.servers ? '尚未添加媒体服务器' : '尚未添加网络存储',
            description: widget.servers
                ? '添加 Jellyfin 或 Emby 服务器后即可浏览媒体库。'
                : '添加 WebDAV、SMB、FTP 或 NFS 来源后即可在这里浏览。',
            padding: EdgeInsets.zero,
          )
        else if (widget.networkContentBuilder case final buildNetworkContent?)
          buildNetworkContent(connections)
        else
          ...connections,
      ],
    );
    if (widget.embedded) return content;
    return DirectoryScrollView(
      builder: (controller) => ListView(
        controller: controller,
        padding: AppTheme.pagePadding,
        children: [content],
      ),
    );
  }
}

class _ConnectionEditor extends StatefulWidget {
  const _ConnectionEditor({
    required this.servers,
    this.config,
    this.webDavProfile,
  });
  final bool servers;
  final MediaConnection? config;
  final ServerProfile? webDavProfile;
  @override
  State<_ConnectionEditor> createState() => _ConnectionEditorState();
}

class _ConnectionEditorState extends State<_ConnectionEditor> {
  final _name = TextEditingController(),
      _url = TextEditingController(),
      _user = TextEditingController(),
      _password = TextEditingController(),
      _directory = TextEditingController(),
      _domain = TextEditingController(),
      _uid = TextEditingController(),
      _gid = TextEditingController();
  late MediaSourceKind _kind;
  bool _includeInMainLibrary = false;
  bool _readOnly = false,
      _writeBack = false,
      _local = false,
      _passive = true,
      _saving = false;
  int _nfsVersion = 3;
  String? _error;
  String? _errorMessage;
  @override
  void initState() {
    super.initState();
    final c = widget.config;
    final webDav = widget.webDavProfile;
    _kind =
        c?.kind ??
        (widget.servers ? MediaSourceKind.jellyfin : MediaSourceKind.webdav);
    _name.text = c?.name ?? webDav?.name ?? '';
    _url.text = c?.url ?? webDav?.serverUrl ?? '';
    _user.text = c?.username ?? webDav?.username ?? '';
    _password.text = webDav?.password ?? '';
    _directory.text = webDav?.defaultDirectory ?? '';
    _domain.text = c?.domain ?? '';
    _uid.text = '${c?.uid ?? 65534}';
    _gid.text = '${c?.gid ?? 65534}';
    _readOnly = c?.readOnly ?? false;
    _writeBack = c?.writeBack ?? false;
    _local = c?.localMetadata ?? false;
    _passive = c?.passive ?? true;
    _nfsVersion = c?.nfsVersion ?? 3;
    _includeInMainLibrary = c?.includeInMainLibrary ?? false;
  }

  @override
  void dispose() {
    for (final c in [
      _name,
      _url,
      _user,
      _password,
      _directory,
      _domain,
      _uid,
      _gid,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
      _errorMessage = null;
    });
    final app = context.read<AppState>();
    try {
      if (_kind == MediaSourceKind.webdav) {
        await _saveWebDav(app);
      } else {
        await _saveConnection(app);
      }
      if (mounted) Navigator.of(context).pop(true);
    } on FormatException {
      _error = 'connectionConfigFailed';
    } on FilmCatalogException catch (error) {
      _error = error.code;
    } on FileSystemException {
      _error = 'connectionConfigFailed';
    } on AppException catch (error) {
      _errorMessage = error.message;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// WebDAV 复用服务器档案机制：验证成功后同时提交档案、挂载与活动连接。
  Future<void> _saveWebDav(AppState app) async {
    final name = _name.text.trim();
    final url = _url.text.trim();
    final username = _user.text.trim();
    if (name.isEmpty || url.isEmpty || username.isEmpty) {
      throw const FormatException('Invalid WebDAV profile');
    }
    final existing = widget.webDavProfile;
    final profile = existing == null
        ? ServerProfile(
            profileId: ServerProfile.newId(),
            name: name,
            serverUrl: url,
            username: username,
            password: _password.text,
            defaultDirectory: _directory.text.trim(),
          )
        : existing.copyWith(
            name: name,
            serverUrl: url,
            username: username,
            password: _password.text,
            defaultDirectory: _directory.text.trim(),
          );
    await app.saveWebDavMountProfile(profile);
    app.refreshOpenListIndexSchedule();
  }

  Future<void> _saveConnection(AppState app) async {
    final c = MediaConnection(
      id: widget.config?.id ?? MediaConnection.newId(_kind),
      kind: _kind,
      name: _name.text.trim(),
      url: _url.text.trim(),
      username: _user.text.trim(),
      domain: _domain.text.trim(),
      uid: int.parse(_uid.text),
      gid: int.parse(_gid.text),
      nfsVersion: _nfsVersion,
      passive: _passive,
      enabled: widget.config?.enabled ?? true,
      readOnly: _readOnly,
      writeBack: _kind != MediaSourceKind.ftp && !_readOnly && _writeBack,
      localMetadata: _local,
      includeInMainLibrary: _includeInMainLibrary,
    );
    c.validate();
    final previous = widget.config;
    if (c.kind.isMediaServer &&
        previous != null &&
        previous.url == c.url &&
        previous.username == c.username &&
        _password.text.isEmpty &&
        c.includeInMainLibrary != previous.includeInMainLibrary) {
      await app.saveMediaConnection(c);
      return;
    }
    final saved = widget.config == null
        ? <String, dynamic>{}
        : await (await app.getMediaConnections()).secrets(c.id);
    final password = _password.text.isEmpty
        ? saved['password'] as String? ?? ''
        : _password.text;
    Map<String, dynamic> secrets;
    if (_kind.isMediaServer) {
      final api = mediaServerApi(c);
      try {
        secrets = await api.authenticate(password);
      } finally {
        api.close();
      }
    } else {
      final source = await NativeStorageSource.open(c, password);
      try {
        await source.fetchDirectory('', forceRefresh: true);
      } finally {
        await source.close();
      }
      secrets = {'password': password};
    }
    await app.saveMediaConnection(
      c,
      secrets: secrets,
      syncAfterSave: c.kind.isMediaServer,
    );
    if (c.enabled && !c.kind.isMediaServer) {
      await app.mountMediaConnection(c.id);
    }
  }

  Widget _field(
    TextEditingController c,
    String label,
    IconData icon, {
    bool obscure = false,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      controller: c,
      obscureText: obscure,
      decoration: InputDecoration(
        label: AppText(label),
        prefixIcon: Icon(icon),
      ),
    ),
  );
  @override
  Widget build(BuildContext context) => SPDialog(
    title: AppText(
      widget.config == null && widget.webDavProfile == null ? '添加来源' : '编辑来源',
    ),
    content: SizedBox(
      width: 520,
      child: DirectoryScrollView(
        builder: (controller) => SingleChildScrollView(
          controller: controller,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SPDropdownButtonFormField<MediaSourceKind>(
                initialValue: _kind,
                isExpanded: true,
                dropdownColor: AppTheme.dropdownMenuColor(Theme.of(context)),
                borderRadius: AppTheme.dropdownBorderRadius,
                decoration: InputDecoration(prefixIcon: Icon(SPIcons.network)),
                items: [
                  for (final kind in MediaSourceKind.values.where(
                    (k) => widget.servers
                        ? k.isMediaServer
                        : k.isNativeStorage || k == MediaSourceKind.webdav,
                  ))
                    DropdownMenuItem(
                      value: kind,
                      child: Text(kind.name.toUpperCase()),
                    ),
                ],
                onChanged:
                    _saving ||
                        widget.config != null ||
                        widget.webDavProfile != null
                    ? null
                    : (value) => setState(() => _kind = value!),
              ),
              const SizedBox(height: 12),
              _field(_name, '来源名称', SPIcons.label),
              _field(_url, '来源地址', SPIcons.link),
              if (_kind != MediaSourceKind.nfs) ...[
                _field(_user, '用户名', SPIcons.person),
                _field(_password, '密码', SPIcons.lock, obscure: true),
              ],
              if (_kind == MediaSourceKind.webdav)
                _field(_directory, '默认目录', SPIcons.folder),
              if (_kind.isMediaServer)
                SPDropdownButtonFormField<bool>(
                  initialValue: _includeInMainLibrary,
                  decoration: InputDecoration(
                    labelText: context.l10n.text('在影视库中显示'),
                  ),
                  items: const [
                    DropdownMenuItem(value: false, child: AppText('独立影视库')),
                    DropdownMenuItem(value: true, child: AppText('并入主影视库')),
                  ],
                  onChanged: _saving
                      ? null
                      : (value) =>
                            setState(() => _includeInMainLibrary = value!),
                ),
              if (_kind == MediaSourceKind.smb)
                _field(_domain, '域（可选）', SPIcons.globe),
              if (_kind == MediaSourceKind.nfs) ...[
                _field(_uid, 'UID', SPIcons.person),
                _field(_gid, 'GID', SPIcons.permissions),
                SPDropdownButtonFormField<int>(
                  initialValue: _nfsVersion,
                  dropdownColor: AppTheme.dropdownMenuColor(Theme.of(context)),
                  borderRadius: AppTheme.dropdownBorderRadius,
                  decoration: InputDecoration(
                    prefixIcon: Icon(SPIcons.settings),
                  ),
                  items: [
                    for (final v in [3, 4])
                      DropdownMenuItem(value: v, child: Text('NFS v$v')),
                  ],
                  onChanged: (v) => setState(() => _nfsVersion = v!),
                ),
              ],
              if (_kind == MediaSourceKind.ftp)
                SwitchListTile(
                  title: const AppText('被动模式'),
                  value: _passive,
                  onChanged: (v) => setState(() => _passive = v),
                ),
              if (_kind.isNativeStorage) ...[
                SwitchListTile(
                  title: const AppText('只读来源'),
                  value: _readOnly,
                  onChanged: (v) => setState(() {
                    _readOnly = v;
                    if (v) _writeBack = false;
                  }),
                ),
                if (_kind == MediaSourceKind.ftp)
                  const AppText('该来源不支持安全创建文件，已禁用自动写回'),
                SwitchListTile(
                  title: const AppText('允许写回缺少的 NFO 和图片'),
                  value: _kind != MediaSourceKind.ftp && _writeBack,
                  onChanged: _readOnly || _kind == MediaSourceKind.ftp
                      ? null
                      : (v) => setState(() => _writeBack = v),
                ),
                SwitchListTile(
                  title: const AppText('本地元数据模式'),
                  value: _local,
                  onChanged: (v) => setState(() => _local = v),
                ),
              ],
              if (_error != null || _errorMessage != null)
                AppText(
                  _errorMessage ?? filmCatalogErrorText(_error!),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: _saving ? null : () => Navigator.of(context).pop(),
        child: const AppText('取消'),
      ),
      FilledButton(
        onPressed: _saving ? null : _save,
        child: AppText(_saving ? '正在验证…' : '验证并保存'),
      ),
    ],
  );
}
