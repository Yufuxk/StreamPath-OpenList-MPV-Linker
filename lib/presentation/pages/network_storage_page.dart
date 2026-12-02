import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/errors/app_exception.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/server_profile.dart';
import '../controllers/film_catalog_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/cinematic_states.dart';
import '../widgets/mounted_playback_bars.dart';
import '../widgets/sp_icons.dart';
import '../widgets/sp_notice.dart';
import 'browser_page.dart';

class NetworkStoragePage extends StatefulWidget {
  const NetworkStoragePage({
    super.key,
    this.embedded = false,
    this.followingConnections = const [],
    this.onRemove,
    this.onEdit,
  });
  final bool embedded;
  final List<Widget> followingConnections;
  final ValueChanged<ServerProfile>? onRemove;
  final ValueChanged<ServerProfile>? onEdit;

  @override
  State<NetworkStoragePage> createState() => _NetworkStoragePageState();
}

class _NetworkStoragePageState extends State<NetworkStoragePage>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  final Set<String> _busy = {};
  bool _changingEnabled = false;
  int _barsRevision = 0;

  @override
  void initState() {
    super.initState();
    unawaited(context.read<AppState>().restoreMountedProfiles());
  }

  void _notice(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SPNotice(content: AppText(message)));
    }
  }

  Future<void> _run(String id, Future<void> Function() action) async {
    if (!_busy.add(id)) {
      return;
    }
    setState(() {});
    try {
      await action();
    } on AppException catch (error) {
      _notice(error.message);
    } on FilmCatalogException catch (error) {
      _notice(filmCatalogErrorText(error.code));
    } on FileSystemException {
      _notice(filmCatalogErrorText('connectionConfigFailed'));
    } finally {
      _busy.remove(id);
      if (mounted) setState(() {});
    }
  }

  Future<void> _open(String id) => _run(id, () async {
    await context.read<AppState>().activateMountedProfile(id);
    if (!mounted) return;
    await Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => const BrowserPage()));
    if (mounted) setState(() => _barsRevision++);
  });

  Future<void> _setEnabled(String id, bool enabled) async {
    if (_changingEnabled) return;
    await _run(id, () async {
      setState(() => _changingEnabled = true);
      try {
        await context.read<AppState>().setMountedProfileEnabled(id, enabled);
      } finally {
        _changingEnabled = false;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final app = context.watch<AppState>();
    final config = app.configStore.current;
    final profiles = <ServerProfile>[
      for (final id
          in widget.embedded
              ? config.configuredMountedProfileIds
              : config.mountedProfileIds)
        if (config.profiles.where((item) => item.profileId == id).firstOrNull
            case final ServerProfile profile)
          profile,
    ];
    final content = profiles.isEmpty
        ? widget.embedded
              ? const SizedBox.shrink()
              : const ImmersiveEmptyState(
                  icon: SPIcons.cloud,
                  title: '尚未添加网络存储',
                  description: '添加 WebDAV、SMB、FTP 或 NFS 来源后即可在这里浏览。',
                  padding: EdgeInsets.zero,
                )
        : ListView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: profiles.length,
            itemBuilder: (context, index) {
              final profile = profiles[index];
              final id = profile.profileId;
              final enabled = !config.disabledMountedProfileIds.contains(id);
              final busy = _busy.contains(id);
              final error = app.mountError(id);
              final tile = ListTile(
                key: ValueKey('network-profile-$id'),
                leading: const Icon(SPIcons.cloud),
                title: AppText(profile.name),
                subtitle: AppText(
                  !enabled || (app.isProfileConnected(id) && error == null)
                      ? profile.serverUrl
                      : busy
                      ? '正在连接…'
                      : error == null
                      ? '点击连接'
                      : '连接失败，点击重试',
                ),
                onTap: busy || !enabled ? null : () => _open(id),
                trailing:
                    !widget.embedded &&
                        widget.onEdit == null &&
                        widget.onRemove == null
                    ? null
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (busy)
                            const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          if (widget.embedded) ...[
                            Switch(
                              value: enabled,
                              onChanged: busy || _changingEnabled
                                  ? null
                                  : (value) => _setEnabled(id, value),
                            ),
                            IconButton(
                              tooltip: context.l10n.text('验证连接'),
                              icon: const Icon(SPIcons.refresh),
                              onPressed: busy || !enabled
                                  ? null
                                  : () => _run(id, () async {
                                      await app.refreshMountedProfile(id);
                                      _notice('连接成功');
                                    }),
                            ),
                          ],
                          if (widget.onEdit != null)
                            IconButton(
                              tooltip: context.l10n.text('编辑'),
                              icon: const Icon(SPIcons.edit),
                              onPressed: busy || _changingEnabled
                                  ? null
                                  : () => widget.onEdit!(profile),
                            ),
                          if (widget.onRemove != null)
                            IconButton(
                              tooltip: context.l10n.text('移除挂载'),
                              icon: const Icon(SPIcons.delete),
                              onPressed: busy || _changingEnabled
                                  ? null
                                  : () => widget.onRemove!(profile),
                            ),
                        ],
                      ),
              );
              if (!widget.embedded) return tile;
              return Column(
                key: ValueKey(id),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  tile,
                  if (index < profiles.length - 1) const Divider(height: 1),
                ],
              );
            },
          );
    final bars = MountedPlaybackBars(
      key: ValueKey('$_barsRevision-${config.mountedProfileIds.join('|')}'),
      network: true,
    );
    if (widget.embedded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          content,
          if (profiles.isNotEmpty && widget.followingConnections.isNotEmpty)
            const Divider(height: 1),
          ...widget.followingConnections,
          bars,
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(toolbarHeight: 48, title: const AppText('网络文件夹')),
      body: SingleChildScrollView(
        padding: AppTheme.pagePadding,
        child: content,
      ),
      bottomNavigationBar: bars,
    );
  }
}
