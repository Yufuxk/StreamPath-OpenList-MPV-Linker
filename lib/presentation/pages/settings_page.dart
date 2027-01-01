import '../../data/models/video_window_mode.dart';
import '../widgets/section_switcher.dart';
import '../widgets/sp_menu.dart';
import '../../domain/services/app_update_service.dart';
import '../widgets/app_update_settings_card.dart';
import '../../data/models/episode_network_failure_mode.dart';
import '../../data/models/video_playlist_mode.dart';
import '../../data/models/disc_title_selection_policy.dart';
import '../widgets/settings_group_card.dart';
import '../widgets/sp_control_bar.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import '../../features/mpv_manager/mpv_manager_page.dart';
import '../../features/mpv_manager/mpv_launch_preview.dart';
import '../../data/models/mpv_scheme.dart';
import '../../features/mpv_manager/mpv_file_store.dart';
import '../widgets/sp_icons.dart';
import '../widgets/sp_dialog.dart';
import '../widgets/sp_notice.dart';

import '../localization/app_text.dart';
import 'package:provider/provider.dart';

import '../../core/errors/app_exception.dart';
import '../../core/utils/extension_filter.dart';
import '../../core/utils/file_sort.dart';
import '../../data/local/global_search_index.dart';
import '../../data/local/film_catalog_store.dart' show FilmCatalogPhase5;
import '../../data/models/appearance_config.dart';
import '../../data/models/accent_color_preset.dart';
import '../../data/models/app_language.dart';
import '../../data/models/mcp_autonomy_level.dart';
import '../../data/models/film_directory_exclusions.dart';
import '../../data/models/media_library_config.dart';
import '../../data/models/openlist_index_config.dart';
import '../../data/models/openlist_recovery_config.dart';
import '../../data/models/player_config.dart';
import '../../data/models/server_profile.dart';
import '../../data/models/stream_path_config.dart';
import '../../data/models/special_playlist_mode.dart';
import '../../domain/services/cache_cleanup_service.dart';
import '../widgets/video_cache_widgets.dart';
import '../../domain/services/diagnostic_service.dart';
import '../../domain/services/external_player_service.dart';
import '../../domain/services/openlist_index_service.dart';
import '../../domain/services/openlist_api_client.dart';
import '../../domain/services/openlist_recovery_service.dart';
import '../../features/cache_control/models/cache_intelligence_config.dart';
import '../../features/cache_control/models/cache_policy_config.dart';
import '../../features/cache_expiration/models/cache_expiration_config.dart';
import '../../features/video_cache/video_cache_models.dart';
import '../../features/video_cache/video_cache_service.dart';
import '../state/app_state.dart';
import '../models/settings_config_draft.dart';
import '../localization/app_localizations.dart';
import '../theme/appearance_controller.dart';
import '../theme/app_theme.dart';
import '../controllers/smooth_wheel_scroll_controller.dart';
import '../widgets/directory_scroll_view.dart';
import '../widgets/clipboard_history_menu.dart';
import '../widgets/glass_dialog.dart';
import '../widgets/film_artwork_picker.dart';
import '../widgets/settings_category_forms.dart';
import '../widgets/settings_columns.dart';
import '../widgets/sp_font_picker.dart';
import '../widgets/sp_controls.dart';
import 'film_library_manage_page.dart';
import '../controllers/film_catalog_controller.dart';

/// 设置页中的可用分类。
///
/// 新增页面时只需补充枚举值，并在 [SettingsPageState._buildSections]
/// 注册页面描述与内容构建器。
enum SettingsSection {
  server,
  playback,
  mediaLibrary,
  films,
  cache,
  diagnostics,
  appearance,
  general,
}

enum _MediaLibraryCleanupTarget {
  favorites,
  continuePlayback,
  recentPlayback,
  recentDirectories,
}

/// 设置页当前分类与最近编辑档案的进程内缓存。
///
/// 不写入配置文件，因此软件重启后会恢复到默认的服务器页面。
class SettingsPageMemory {
  SettingsPageMemory._();

  static SettingsSection _selectedSection = SettingsSection.server;
  static String? _selectedProfileId;

  static SettingsSection get selectedSection => _selectedSection;
  static String? get selectedProfileId => _selectedProfileId;

  static void select(SettingsSection section) {
    _selectedSection = section;
  }

  static void selectProfile(String? profileId) {
    _selectedProfileId = profileId;
  }

  @visibleForTesting
  static void reset() {
    _selectedSection = SettingsSection.server;
    _selectedProfileId = null;
  }
}

class _SettingsSectionDefinition {
  const _SettingsSectionDefinition({
    required this.section,
    required this.label,
    required this.description,
    required this.icon,
    required this.builder,
  });

  final SettingsSection section;
  final String label;
  final String description;
  final int icon;
  final Widget Function() builder;
}

/// 分类设置页：服务器、播放、媒体中心、缓存、界面与基础行为。
///
/// 参数模板按行编辑（每行一个参数），支持占位符：
/// `{url}` 视频地址 · `{subfile}` 字幕地址 · `{start}` 续播秒数；
/// 无值的占位符所在的整行参数会被自动移除。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, this.onSectionBuilt});

  @visibleForTesting
  final ValueChanged<SettingsSection>? onSectionBuilt;

  @override
  State<SettingsPage> createState() => SettingsPageState();
}

class SettingsPageState extends State<SettingsPage> {
  bool _animateSectionChanges = true;

  void selectSection(SettingsSection section) => _selectSection(section);

  Future<FilmCatalogController>? _filmSettings;
  ({FilmCatalogController catalog, FilmDirectoryExclusions saved})?
  _filmExclusions;
  Color get _dropdownMenuColor => AppTheme.dropdownMenuColor(Theme.of(context));

  final Map<SettingsSection, GlobalKey<FormState>> _formKeys = {
    for (final section in SettingsSection.values)
      section: GlobalKey<FormState>(),
  };
  final Map<SettingsSection, SmoothWheelScrollController>
  _pageScrollControllers = {
    for (final section in SettingsSection.values)
      section: SmoothWheelScrollController(),
  };
  final ValueNotifier<int> _serverSectionRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> _appearanceSectionRevision = ValueNotifier<int>(0);
  late final SettingsConfigDraft _draft;

  TextEditingController get _nameController => _draft.nameController;
  TextEditingController get _executableController =>
      _draft.executableController;
  TextEditingController get _argsController => _draft.argsController;
  TextEditingController get _hiddenExtensionsController =>
      _draft.hiddenExtensionsController;
  TextEditingController get _serverUrlController => _draft.serverUrlController;
  TextEditingController get _serverUsernameController =>
      _draft.serverUsernameController;
  TextEditingController get _serverPasswordController =>
      _draft.serverPasswordController;
  TextEditingController get _profileNameController =>
      _draft.profileNameController;
  TextEditingController get _defaultDirectoryController =>
      _draft.defaultDirectoryController;
  TextEditingController get _openListBaseUrlController =>
      _draft.openListBaseUrlController;
  TextEditingController get _openListUsernameController =>
      _draft.openListUsernameController;
  TextEditingController get _openListPasswordController =>
      _draft.openListPasswordController;
  TextEditingController get _openListTokenController =>
      _draft.openListTokenController;
  TextEditingController get _openListIndexUserTokenController =>
      _draft.openListIndexUserTokenController;
  TextEditingController get _openListIndexIntervalController =>
      _draft.openListIndexIntervalController;
  TextEditingController get _cacheMemoryRatioController =>
      _draft.cacheMemoryRatioController;
  TextEditingController get _cacheBaseSecsController =>
      _draft.cacheBaseSecsController;
  TextEditingController get _cacheSmallFileController =>
      _draft.cacheSmallFileController;
  TextEditingController get _cacheBandwidthController =>
      _draft.cacheBandwidthController;
  TextEditingController get _intelligenceMinSamplesController =>
      _draft.intelligenceMinSamplesController;
  TextEditingController get _intelligenceMaxAdjustmentController =>
      _draft.intelligenceMaxAdjustmentController;
  TextEditingController get _directoryFreshnessController =>
      _draft.directoryFreshnessController;
  TextEditingController get _directoryRetentionController =>
      _draft.directoryRetentionController;
  TextEditingController get _directoryScrollRetentionController =>
      _draft.directoryScrollRetentionController;
  TextEditingController get _playbackRetentionController =>
      _draft.playbackRetentionController;
  TextEditingController get _mediaMetadataRetentionController =>
      _draft.mediaMetadataRetentionController;
  TextEditingController get _mediaLibraryFavoritesController =>
      _draft.mediaLibraryFavoritesController;
  TextEditingController get _mediaLibraryContinueController =>
      _draft.mediaLibraryContinueController;
  TextEditingController get _mediaLibraryRecentPlaybackController =>
      _draft.mediaLibraryRecentPlaybackController;
  TextEditingController get _mediaLibraryRecentDirectoriesController =>
      _draft.mediaLibraryRecentDirectoriesController;
  TextEditingController get _implicitPlaylistWindowController =>
      _draft.implicitPlaylistWindowController;

  bool get _subtitleInjectionEnabled => _draft.subtitleInjectionEnabled;
  set _subtitleInjectionEnabled(bool value) =>
      _draft.subtitleInjectionEnabled = value;
  bool get _subtitleAutoSelectEnabled => _draft.subtitleAutoSelectEnabled;
  set _subtitleAutoSelectEnabled(bool value) =>
      _draft.subtitleAutoSelectEnabled = value;
  bool get _audioDynamicLyricsEnabled => _draft.audioDynamicLyricsEnabled;
  set _audioDynamicLyricsEnabled(bool value) =>
      _draft.audioDynamicLyricsEnabled = value;
  bool get _resumeEnabled => _draft.resumeEnabled;
  set _resumeEnabled(bool value) => _draft.resumeEnabled = value;
  bool get _hiddenExtensionsEnabled => _draft.hiddenExtensionsEnabled;
  set _hiddenExtensionsEnabled(bool value) =>
      _draft.hiddenExtensionsEnabled = value;
  FileSortMode get _defaultSortMode => _draft.defaultSortMode;
  set _defaultSortMode(FileSortMode value) => _draft.defaultSortMode = value;
  FileSortDirection get _defaultSortDirection => _draft.defaultSortDirection;
  set _defaultSortDirection(FileSortDirection value) =>
      _draft.defaultSortDirection = value;
  bool get _openListRecoveryEnabled => _draft.openListRecoveryEnabled;
  set _openListRecoveryEnabled(bool value) =>
      _draft.openListRecoveryEnabled = value;
  bool get _openListIndexAutoUpdateEnabled =>
      _draft.openListIndexAutoUpdateEnabled;
  set _openListIndexAutoUpdateEnabled(bool value) =>
      _draft.openListIndexAutoUpdateEnabled = value;
  bool get _requiresOpenListAdminConfig =>
      _openListRecoveryEnabled || _openListIndexAutoUpdateEnabled;
  set _profiles(List<ServerProfile> value) => _draft.profiles = value;
  String? get _selectedProfileId => _draft.selectedProfileId;
  set _selectedProfileId(String? value) => _draft.selectedProfileId = value;
  CredentialStorageMode get _credentialStorageMode =>
      _draft.credentialStorageMode;
  bool get _cacheEnabled => _draft.cacheEnabled;
  set _cacheEnabled(bool value) => _draft.cacheEnabled = value;
  CachePolicyMode get _cacheMode => _draft.cacheMode;
  set _cacheMode(CachePolicyMode value) => _draft.cacheMode = value;
  bool get _overrideUserCacheArgs => _draft.overrideUserCacheArgs;
  set _overrideUserCacheArgs(bool value) =>
      _draft.overrideUserCacheArgs = value;
  bool get _intelligenceEnabled => _draft.intelligenceEnabled;
  set _intelligenceEnabled(bool value) => _draft.intelligenceEnabled = value;
  bool get _applyIntelligence => _draft.applyIntelligence;
  set _applyIntelligence(bool value) => _draft.applyIntelligence = value;
  bool get _bitratePredictionEnabled => _draft.bitratePredictionEnabled;
  set _bitratePredictionEnabled(bool value) =>
      _draft.bitratePredictionEnabled = value;
  bool get _storageOptimizationEnabled => _draft.storageOptimizationEnabled;
  set _storageOptimizationEnabled(bool value) =>
      _draft.storageOptimizationEnabled = value;
  bool get _habitLearningEnabled => _draft.habitLearningEnabled;
  set _habitLearningEnabled(bool value) => _draft.habitLearningEnabled = value;
  InterfaceStyle get _interfaceStyle => _draft.interfaceStyle;
  set _interfaceStyle(InterfaceStyle value) => _draft.interfaceStyle = value;
  WindowMaterialPreference get _windowMaterial => _draft.windowMaterial;
  set _windowMaterial(WindowMaterialPreference value) =>
      _draft.windowMaterial = value;
  double get _glassOpacity => _draft.glassOpacity;
  set _glassOpacity(double value) => _draft.glassOpacity = value;
  String? get _interfaceFontFamily => _draft.interfaceFontFamily;
  set _interfaceFontFamily(String? value) => _draft.interfaceFontFamily = value;
  AppLanguage get _language => _draft.language;
  set _language(AppLanguage value) => _draft.language = value;
  late SettingsSection _selectedSection;
  bool _loaded = false;
  late StreamPathConfig _draftBase;
  McpAutonomyLevel? _mcpPolicyBase;
  late AppearanceConfig _draftBaseAppearance;
  bool _saving = false;
  bool _resettingSettings = false;
  bool _clearingCache = false;
  bool _clearingLearningData = false;
  bool _clearingMediaLibrary = false;
  bool _runningDiagnostics = false;
  bool _exportingDiagnostics = false;
  bool _repairingDatabases = false;
  bool _updatingOpenListIndex = false;
  bool _loadingOpenListIndexProgress = false;
  bool _openListIndexUpdateUnavailable = false;
  OpenListCapabilities? _openListCapabilities;
  OpenListIndexProgress? _openListIndexProgress;
  String? _openListIndexProgressError;
  Timer? _openListIndexProgressTimer;
  DateTime? _openListIndexPollGraceDeadline;
  int _openListIndexProgressGeneration = 0;
  DiagnosticSnapshot? _diagnosticSnapshot;

  @override
  void initState() {
    super.initState();
    _selectedSection = SettingsPageMemory.selectedSection;
    _draft = SettingsConfigDraft();
    _loadConfig();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await context.read<AppearanceController>().refreshCapabilities();
    });
  }

  @override
  void dispose() {
    _openListIndexProgressTimer?.cancel();
    _openListIndexProgressGeneration++;
    _serverSectionRevision.dispose();
    _appearanceSectionRevision.dispose();
    _draft.dispose();
    for (final controller in _pageScrollControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<bool> _loadConfig() async {
    try {
      final appState = context.read<AppState>();
      final appearanceController = context.read<AppearanceController>();
      final fullConfig = await appState.configStore.load();
      final appearance = appearanceController.config;
      final cacheConfig =
          await appState.cachePolicyConfigStore?.load() ??
          CachePolicyConfig.defaults();
      final intelligenceConfig =
          await appState.cacheIntelligenceConfigStore?.load() ??
          CacheIntelligenceConfig.defaults();
      final expirationConfig =
          await appState.cacheExpirationConfigStore?.load() ??
          CacheExpirationConfig.defaults();
      if (!mounted) return false;
      setState(() {
        _draftBase = fullConfig;
        _mcpPolicyBase = fullConfig.mcpAutonomyLevel;
        _draftBaseAppearance = appearance;
        _draft.loadFrom(
          fullConfig: fullConfig,
          appearance: appearance,
          cacheConfig: cacheConfig,
          intelligenceConfig: intelligenceConfig,
          expirationConfig: expirationConfig,
        );
        _draft.videoCacheDirectoryController.text =
            appState.videoCacheDirectory;
        _draft.videoCacheAttachments =
            appState.videoCache?.attachmentOptions ??
            defaultVideoCacheAttachments;
        if (_filmExclusions case final film?) {
          _draft.loadFilmDirectoryExclusions(film.saved);
        }
        _loaded = true;
      });
      if (_selectedSection == SettingsSection.server) {
        unawaited(_refreshOpenListIndexProgress());
      }
      return true;
    } on AppException catch (e) {
      if (!mounted) return false;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SPNotice(content: AppText(e.message)));
      return false;
    }
  }

  Future<void> _save() async {
    if (_formKeys[_selectedSection]?.currentState == null) {
      _selectSection(_selectedSection, animate: false);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
    }
    final invalidSection = _firstInvalidSection();
    if (invalidSection != null) {
      if (invalidSection == _selectedSection) {
        _formKeys[invalidSection]?.currentState?.validate();
      } else {
        _selectSection(invalidSection, animate: false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _formKeys[invalidSection]?.currentState?.validate();
        });
      }
      return;
    }
    if (!(_formKeys[_selectedSection]?.currentState?.validate() ?? false)) {
      return;
    }
    final currentConfig = context.read<AppState>().configStore.current;
    final requestedPolicy = _draft.mcpAutonomyLevel;
    final changedPolicy = requestedPolicy != _mcpPolicyBase;
    if (changedPolicy &&
        currentConfig.mcpAutonomyLevel != _mcpPolicyBase &&
        currentConfig.mcpAutonomyLevel != requestedPolicy) {
      setState(() {
        _mcpPolicyBase = currentConfig.mcpAutonomyLevel;
        _draft.mcpAutonomyLevel = _mcpPolicyBase;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SPNotice(content: AppText('MCP 权限已更新，请核对当前选项后重新保存。')),
      );
      return;
    }
    final config = _draft.buildPlayerConfig(
      audioInjection:
          _draft.externalAudioInjectionEnabled ==
              _draftBase.externalAudioInjectionEnabled
          ? currentConfig.externalAudioInjectionEnabled
          : _draft.externalAudioInjectionEnabled,
    );
    if (config.hasMpvSchemeSelection &&
        [null, ...MpvMediaCategory.values].any(
          (category) => previewMpvLaunch(config, category?.mediaInfo).blocked,
        )) {
      _selectSection(SettingsSection.playback, animate: false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SPNotice(content: AppText('请在配置方案的启动预览中处理启动参数冲突后再保存。')),
      );
      return;
    }
    final cacheConfig = _draft.buildCachePolicyConfig();
    final intelligenceConfig = _draft.buildIntelligenceConfig();
    final expirationConfig = _draft.buildExpirationConfig();
    final sidebarAppearance = currentConfig.appearance;
    final requestedFont =
        _draft.interfaceFontFamily == _draftBaseAppearance.fontFamily
        ? sidebarAppearance.fontFamily
        : _draft.interfaceFontFamily;
    final appearance = _draft.buildAppearanceConfig().copyWith(
      fontFamily: requestedFont,
      clearFontFamily: requestedFont == null,
      accentColor: _draft.accentColor == _draftBaseAppearance.accentColor
          ? sidebarAppearance.accentColor
          : _draft.accentColor,
      sidebarMode: sidebarAppearance.sidebarMode,
      sidebarCompact: sidebarAppearance.sidebarCompact,
    );
    final mediaLibraryConfig = _draft.buildMediaLibraryConfig();
    final filmExclusions = _filmExclusions;
    final exclusions = _draft.buildFilmDirectoryExclusions();

    setState(() => _saving = true);
    try {
      final appState = context.read<AppState>();
      final appearanceController = context.read<AppearanceController>();
      final path = _draft.videoCacheDirectoryController.text.trim();
      final cacheDirectoryChanged = path != appState.videoCacheDirectory;
      final cacheAttachmentsChanged =
          _draft.videoCacheAttachments !=
          (appState.videoCache?.attachmentOptions ??
              defaultVideoCacheAttachments);
      final cacheDirectory = path == appState.defaultVideoCacheDirectory
          ? null
          : path;
      if (cacheDirectoryChanged) {
        await VideoCacheService.validateDirectory(cacheDirectory);
      }
      await appState.windowCoordinator?.configure(config);
      final previousAppearance = appearanceController.config;
      final appearanceChanged =
          previousAppearance.style != appearance.style ||
          previousAppearance.material != appearance.material ||
          previousAppearance.glassOpacity != appearance.glassOpacity ||
          previousAppearance.fontFamily != appearance.fontFamily ||
          previousAppearance.fontWeightOffset != appearance.fontWeightOffset ||
          previousAppearance.accentColor != appearance.accentColor;
      final profileId = _selectedProfileId ?? ServerProfile.newId();
      final profile = _draft.buildProfile(profileId: profileId);
      final shouldActivate =
          currentConfig.profiles.isEmpty ||
          currentConfig.profileId == profileId;
      final nextConfig = currentConfig
          .upsertProfile(profile, activate: shouldActivate)
          .withCredentialStorageMode(_credentialStorageMode)
          .copyWithGlobalSettings(
            player: config,
            appearance: appearance,
            mediaLibrary: mediaLibraryConfig,
            language: _language == _draftBase.language
                ? currentConfig.language
                : _language,
            mcpAutonomyLevel: changedPolicy ? requestedPolicy : null,
          );
      final hasCompleteConnection =
          profile.serverUrl.trim().isNotEmpty &&
          profile.username.trim().isNotEmpty;
      final switchingProfile =
          currentConfig.profileId != profileId &&
          hasCompleteConnection &&
          !currentConfig.disabledMountedProfileIds.contains(profileId);
      var savedConfig = nextConfig;
      if (appearanceChanged && !await appearanceController.apply(appearance)) {
        throw AppException.config('无法启用所选窗口样式，已保留当前界面');
      }
      try {
        if (switchingProfile) {
          savedConfig = await appState.connectAndActivateProfile(
            profile: profile,
            config: nextConfig,
            base: currentConfig,
          );
        } else {
          await appState.configStore.save(nextConfig, base: currentConfig);
        }
        SettingsPageMemory.selectProfile(profileId);
        appState.applyLanguage(savedConfig.language);
        _draftBase = savedConfig;
        _draftBaseAppearance = appearance;
        _draft.language = savedConfig.language;
        _mcpPolicyBase = savedConfig.mcpAutonomyLevel;
        _draft.mcpAutonomyLevel = _mcpPolicyBase;
        _draft.interfaceFontFamily = appearance.fontFamily;
        _draft.accentColor = appearance.accentColor;
        _draft.externalAudioInjectionEnabled =
            savedConfig.externalAudioInjectionEnabled;
      } on NetworkException {
        if (appearanceChanged) {
          await appearanceController.apply(previousAppearance);
        }
        _restoreProfileFields(currentConfig);
        rethrow;
      } on AppException {
        if (appearanceChanged) {
          await appearanceController.apply(previousAppearance);
        }
        rethrow;
      }
      appState.refreshOpenListIndexSchedule();
      await appState.applyDirectoryMemoryMode();
      try {
        await appState.applyMediaLibraryConfig(currentConfig.mediaLibrary);
      } catch (error) {
        throw AppException.storage('配置已保存，但媒体中心容量应用失败', error);
      }
      final cacheStore = appState.cachePolicyConfigStore;
      if (cacheStore != null && !await cacheStore.save(cacheConfig)) {
        throw AppException.storage('播放器配置已保存，但基础缓存配置保存失败');
      }
      final intelligenceStore = appState.cacheIntelligenceConfigStore;
      if (intelligenceStore != null &&
          !await intelligenceStore.save(intelligenceConfig)) {
        throw AppException.storage('基础配置已保存，但智能缓存配置保存失败');
      }
      final expirationStore = appState.cacheExpirationConfigStore;
      if (expirationStore != null &&
          !await expirationStore.save(expirationConfig)) {
        throw AppException.storage('基础配置已保存，但缓存过期配置保存失败');
      }
      if (cacheDirectoryChanged || cacheAttachmentsChanged) {
        try {
          final cache = await appState.getVideoCache();
          await cache.saveDirectory(
            cacheDirectory,
            attachments: _draft.videoCacheAttachments,
          );
        } on FileSystemException catch (error) {
          throw AppException.storage('视频缓存操作失败', error);
        }
      }
      if (filmExclusions != null &&
          (exclusions.exact != filmExclusions.saved.exact ||
              !listEquals(exclusions.names, filmExclusions.saved.names))) {
        final catalog = filmExclusions.catalog;
        if (!await catalog.run(
          () => catalog.store.setPreference(
            'directory_exclusions',
            exclusions.toJson(),
          ),
        )) {
          throw AppException.storage(filmCatalogErrorText(catalog.error!));
        }
        _filmExclusions = (catalog: catalog, saved: exclusions);
      }
      if (!mounted) return;
      setState(() {
        _profiles = [...savedConfig.profiles];
        _selectedProfileId = profileId;
        _draft.videoCacheDirectoryController.text =
            appState.videoCacheDirectory;
        if (filmExclusions != null) {
          _draft.loadFilmDirectoryExclusions(exclusions);
        }
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SPNotice(content: AppText('全部配置已保存')));
    } on VideoCacheException catch (e) {
      if (!mounted) return;
      _selectSection(SettingsSection.cache, animate: false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SPNotice(content: AppText(e.message)));
    } on AppException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SPNotice(content: AppText(e.message)));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  SettingsSection? _firstInvalidSection() {
    bool invalidNumber(
      TextEditingController controller, {
      required double min,
      required double max,
      required String unit,
      bool integer = false,
      bool allowEmpty = false,
    }) =>
        _validateNumber(
          controller.text,
          min: min,
          max: max,
          unit: unit,
          integer: integer,
          allowEmpty: allowEmpty,
        ) !=
        null;

    if ((_requiresOpenListAdminConfig &&
            (OpenListRecoveryService.normalizeBaseUri(
                      _openListBaseUrlController.text,
                    ) ==
                    null ||
                (_openListTokenController.text.trim().isEmpty &&
                    (_openListUsernameController.text.trim().isEmpty ||
                        _openListPasswordController.text.isEmpty)))) ||
        (_openListIndexAutoUpdateEnabled &&
            invalidNumber(
              _openListIndexIntervalController,
              min: OpenListIndexConfig.minUpdateIntervalMinutes.toDouble(),
              max: OpenListIndexConfig.maxUpdateIntervalMinutes.toDouble(),
              unit: '分钟',
              integer: true,
            ))) {
      return SettingsSection.server;
    }

    final executable = _executableController.text.trim();
    if (List.generate(5, _menuShortcutError).any((error) => error != null)) {
      return SettingsSection.playback;
    }
    if (executable.isEmpty ||
        ExternalPlayerService(
              configStore: context.read<AppState>().configStore,
            ).validateExecutable(
              PlayerConfig(
                name: _nameController.text,
                executable: executable,
                args: const [],
              ),
            ) !=
            null) {
      return SettingsSection.playback;
    }

    if (invalidNumber(
      _implicitPlaylistWindowController,
      min: PlayerConfig.minImplicitPlaylistWindowSize.toDouble(),
      max: PlayerConfig.maxImplicitPlaylistWindowSize.toDouble(),
      unit: '集',
      integer: true,
    )) {
      return SettingsSection.playback;
    }

    if (invalidNumber(
          _mediaLibraryFavoritesController,
          min: MediaLibraryConfig.minItemLimit.toDouble(),
          max: MediaLibraryConfig.systemMaxFavoritesPerSource.toDouble(),
          unit: '条',
          integer: true,
        ) ||
        invalidNumber(
          _mediaLibraryContinueController,
          min: MediaLibraryConfig.minItemLimit.toDouble(),
          max: MediaLibraryConfig.systemMaxContinuePerLane.toDouble(),
          unit: '条',
          integer: true,
        ) ||
        invalidNumber(
          _mediaLibraryRecentPlaybackController,
          min: MediaLibraryConfig.minItemLimit.toDouble(),
          max: MediaLibraryConfig.systemMaxRecentPlaybackPerLane.toDouble(),
          unit: '条',
          integer: true,
        ) ||
        invalidNumber(
          _mediaLibraryRecentDirectoriesController,
          min: MediaLibraryConfig.minItemLimit.toDouble(),
          max: MediaLibraryConfig.systemMaxRecentDirectoriesPerSource
              .toDouble(),
          unit: '条',
          integer: true,
        )) {
      return SettingsSection.mediaLibrary;
    }

    if (invalidNumber(
          _cacheMemoryRatioController,
          min: 5,
          max: 50,
          unit: '%',
        ) ||
        invalidNumber(
          _cacheBaseSecsController,
          min: CachePolicyConfig.minBaseCacheSecs.toDouble(),
          max: CachePolicyConfig.maxBaseCacheSecs.toDouble(),
          unit: '秒',
          integer: true,
        ) ||
        invalidNumber(
          _cacheSmallFileController,
          min: CachePolicyConfig.minSmallFileThresholdMB.toDouble(),
          max: CachePolicyConfig.maxSmallFileThresholdMB.toDouble(),
          unit: 'MB',
          integer: true,
        ) ||
        invalidNumber(
          _cacheBandwidthController,
          min: 0.1,
          max: 100000,
          unit: 'Mbps',
          allowEmpty: true,
        ) ||
        invalidNumber(
          _directoryFreshnessController,
          min: CacheExpirationConfig.minMinutes.toDouble(),
          max: CacheExpirationConfig.maxMinutes.toDouble(),
          unit: '分钟',
          integer: true,
        ) ||
        invalidNumber(
          _directoryScrollRetentionController,
          min: CacheExpirationConfig.minMinutes.toDouble(),
          max: CacheExpirationConfig.maxMinutes.toDouble(),
          unit: '分钟',
          integer: true,
        ) ||
        invalidNumber(
          _directoryRetentionController,
          min: CacheExpirationConfig.minDays.toDouble(),
          max: CacheExpirationConfig.maxDays.toDouble(),
          unit: '天',
          integer: true,
        ) ||
        invalidNumber(
          _playbackRetentionController,
          min: CacheExpirationConfig.minDays.toDouble(),
          max: CacheExpirationConfig.maxDays.toDouble(),
          unit: '天',
          integer: true,
        ) ||
        invalidNumber(
          _mediaMetadataRetentionController,
          min: CacheExpirationConfig.minDays.toDouble(),
          max: CacheExpirationConfig.maxDays.toDouble(),
          unit: '天',
          integer: true,
        ) ||
        invalidNumber(
          _intelligenceMinSamplesController,
          min: CacheIntelligenceConfig.minMinSamples.toDouble(),
          max: CacheIntelligenceConfig.maxMinSamples.toDouble(),
          unit: '个',
          integer: true,
        ) ||
        invalidNumber(
          _intelligenceMaxAdjustmentController,
          min: CacheIntelligenceConfig.minMaxAdjustmentRatio * 100,
          max: CacheIntelligenceConfig.maxMaxAdjustmentRatio * 100,
          unit: '%',
        )) {
      return SettingsSection.cache;
    }

    try {
      parseHiddenExtensions(_hiddenExtensionsController.text);
    } on FormatException {
      return SettingsSection.general;
    }
    return null;
  }

  void _resetToDefault() {
    final def = PlayerConfig.defaultMpv();
    setState(() {
      _nameController.text = def.name;
      _executableController.text = def.executable;
      _argsController.text = def.args.join('\n');
    });
  }

  Future<void> _reloadConfig() async {
    await _refreshConfigFields();
  }

  Future<bool> _refreshConfigFields() async {
    setState(() => _loaded = false);
    return _loadConfig();
  }

  Future<void> _confirmAndResetSettings() async {
    final colorScheme = Theme.of(context).colorScheme;
    await showGlassDialog<void>(
      context: context,
      builder: (dialogContext) => SPDialog(
        title: const AppText('重置全部设置？'),
        content: const AppText(
          '服务器、播放、媒体中心容量、缓存策略、界面和基础设置将恢复默认值。媒体中心个人资产、目录缓存、续播记录、学习数据和其他缓存文件不会被删除；当前连接与正在播放的会话不会被中断。',
        ),
        actions: [
          TextButton(
            key: const Key('cancel-reset-settings-button'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const AppText('取消'),
          ),
          FilledButton(
            key: const Key('confirm-reset-settings-button'),
            style: FilledButton.styleFrom(
              backgroundColor: colorScheme.error,
              foregroundColor: colorScheme.onError,
            ),
            onPressed: () async {
              Navigator.of(dialogContext).pop();
              await _resetAllSettings();
            },
            child: const AppText('确认重置'),
          ),
        ],
      ),
    );
  }

  Future<void> _resetAllSettings() async {
    setState(() => _resettingSettings = true);
    var settingsChanged = false;
    try {
      final appState = context.read<AppState>();
      final appearanceController = context.read<AppearanceController>();
      final defaultConfig = StreamPathConfig.defaults();
      final defaultAppearance = defaultConfig.appearance;
      final previousMediaLibrary = appState.configStore.current.mediaLibrary;
      final previousAppearance = appearanceController.config;
      final appearanceChanged =
          previousAppearance.style != defaultAppearance.style ||
          previousAppearance.material != defaultAppearance.material ||
          previousAppearance.glassOpacity != defaultAppearance.glassOpacity ||
          previousAppearance.fontFamily != defaultAppearance.fontFamily ||
          previousAppearance.fontWeightOffset !=
              defaultAppearance.fontWeightOffset ||
          previousAppearance.accentColor != defaultAppearance.accentColor;

      if (appearanceChanged &&
          !await appearanceController.apply(defaultAppearance)) {
        throw AppException.config('无法恢复默认窗口样式，设置未重置');
      }
      try {
        await appState.configStore.resetToDefaults();
        appState.applyLanguage(defaultConfig.language);
        appState.refreshOpenListIndexSchedule();
        settingsChanged = true;
      } on AppException {
        if (appearanceChanged) {
          await appearanceController.apply(previousAppearance);
        }
        rethrow;
      }
      await appState.applyDirectoryMemoryMode();
      try {
        await appState.applyMediaLibraryConfig(previousMediaLibrary);
      } catch (error) {
        throw AppException.storage('主配置已重置，但媒体中心容量恢复失败', error);
      }

      final cacheStore = appState.cachePolicyConfigStore;
      if (cacheStore != null &&
          !await cacheStore.save(CachePolicyConfig.defaults())) {
        throw AppException.storage('主配置已重置，但基础缓存设置重置失败');
      }
      final intelligenceStore = appState.cacheIntelligenceConfigStore;
      if (intelligenceStore != null &&
          !await intelligenceStore.save(CacheIntelligenceConfig.defaults())) {
        throw AppException.storage('部分配置已重置，但智能缓存设置重置失败');
      }
      final expirationStore = appState.cacheExpirationConfigStore;
      if (expirationStore != null &&
          !await expirationStore.save(CacheExpirationConfig.defaults())) {
        throw AppException.storage('部分配置已重置，但缓存过期设置重置失败');
      }

      if (!await _refreshConfigFields() || !mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SPNotice(content: AppText('全部设置已恢复默认值')));
    } on AppException catch (e) {
      if (settingsChanged && mounted) await _refreshConfigFields();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SPNotice(content: AppText(e.message)));
    } catch (error) {
      if (settingsChanged && mounted) await _refreshConfigFields();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SPNotice(content: AppText('重置设置失败：$error')));
    } finally {
      if (mounted) setState(() => _resettingSettings = false);
    }
  }

  Future<void> _confirmAndClearCache(CacheCleanupScope scope) async {
    final description = switch (scope) {
      CacheCleanupScope.all =>
        '清除目录缓存、媒体探测元数据、影视图片、播放进度（含光盘）、底栏继续播放和临时文件。保留媒体中心收藏、历史及学习数据。',
      CacheCleanupScope.directory => '仅清除目录缓存，保留元数据、图片、播放进度及媒体中心数据。',
      CacheCleanupScope.metadata =>
        '仅清除媒体探测元数据、影视图片和蓝光结构缓存，保留影视目录、作品匹配、播放进度及媒体中心数据。',
      CacheCleanupScope.playback =>
        '清除光盘续播进度、未被媒体中心引用的其他播放进度和底栏继续播放记录。保留光盘选集、媒体中心收藏及历史。',
      CacheCleanupScope.temporary => '仅清除播放器临时文件，保留目录缓存、元数据、图片、播放进度及媒体中心数据。',
    };
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (dialogContext) => SPDialog(
        title: const AppText('清理缓存？'),
        content: AppText(description),
        actions: [
          TextButton(
            key: const Key('cancel-clear-cache-button'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const AppText('取消'),
          ),
          FilledButton(
            key: const Key('confirm-clear-cache-button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const AppText('确认清理'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _clearingCache = true);
    try {
      await context.read<AppState>().clearCache(scope: scope);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SPNotice(content: AppText('缓存已清理')));
    } on CacheCleanupException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SPNotice(content: AppText(error.message)));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SPNotice(content: AppText('清理缓存失败：$error')));
    } finally {
      if (mounted) setState(() => _clearingCache = false);
    }
  }

  Future<void> _confirmAndClearLearningData() async {
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (dialogContext) => SPDialog(
        title: const AppText('清理学习数据？'),
        content: const AppText('将清除智能缓存积累的学习数据。'),
        actions: [
          TextButton(
            key: const Key('cancel-clear-learning-data-button'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const AppText('取消'),
          ),
          FilledButton(
            key: const Key('confirm-clear-learning-data-button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const AppText('确认清理'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _clearingLearningData = true);
    try {
      await context.read<AppState>().clearLearningData();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SPNotice(content: AppText('学习数据已清理')));
    } on CacheCleanupException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SPNotice(content: AppText(error.message)));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SPNotice(content: AppText('清理学习数据失败：$error')));
    } finally {
      if (mounted) setState(() => _clearingLearningData = false);
    }
  }

  Future<void> _confirmAndClearMediaLibrary(
    _MediaLibraryCleanupTarget target,
  ) async {
    final appState = context.read<AppState>();

    final (title, description, successMessage) = switch (target) {
      _MediaLibraryCleanupTarget.favorites => (
        '清空收藏列表？',
        '将清除所有来源的影视作品、目录及媒体文件收藏。',
        '收藏列表已清空',
      ),
      _MediaLibraryCleanupTarget.continuePlayback => (
        '清空继续播放列表？',
        '将隐藏所有来源的继续播放项，保留最近播放与播放进度。再次播放后，对应会话可重新出现。',
        '继续播放列表已清空',
      ),
      _MediaLibraryCleanupTarget.recentPlayback => (
        '清空最近播放列表？',
        '将清除所有来源的最近播放及对应的继续播放项，保留播放进度。',
        '最近播放列表已清空',
      ),
      _MediaLibraryCleanupTarget.recentDirectories => (
        '清空最近目录列表？',
        '将清除所有来源的最近访问目录，保留目录缓存与收藏。',
        '最近目录列表已清空',
      ),
    };
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (dialogContext) => SPDialog(
        title: AppText(title),
        content: AppText(description),
        actions: [
          TextButton(
            key: const Key('cancel-clear-media-library-button'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const AppText('取消'),
          ),
          FilledButton(
            key: const Key('confirm-clear-media-library-button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const AppText('确认清空'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _clearingMediaLibrary = true);
    try {
      final film = appState.filmMediaLibraryStore;
      final legacy = appState.mediaLibraryStore;
      if (legacy == null && target != _MediaLibraryCleanupTarget.favorites) {
        throw AppException.storage('读取媒体资产失败');
      }
      if (film != null && target == _MediaLibraryCleanupTarget.recentPlayback) {
        await appState.initializeFilmPlayback();
      }
      for (final store in [legacy, film].nonNulls) {
        await switch (target) {
          _MediaLibraryCleanupTarget.favorites => store.clearFavorites(),
          _MediaLibraryCleanupTarget.continuePlayback =>
            store.clearContinuePlayback(),
          _MediaLibraryCleanupTarget.recentPlayback =>
            store.clearAllPlaybackHistory(),
          _MediaLibraryCleanupTarget.recentDirectories =>
            store.clearRecentDirectories(),
        };
      }
      if (target == _MediaLibraryCleanupTarget.favorites) {
        await (await appState.getFilmCatalogStore()).clearFavorites();
      }
      if (target == _MediaLibraryCleanupTarget.continuePlayback ||
          target == _MediaLibraryCleanupTarget.recentPlayback) {
        appState.schedulePlaybackArtifactPrune();
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SPNotice(content: AppText(successMessage)));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SPNotice(content: AppText('清理媒体中心记录失败：$error')));
    } finally {
      if (mounted) setState(() => _clearingMediaLibrary = false);
    }
  }

  void _selectSection(SettingsSection section, {bool animate = true}) {
    SettingsPageMemory.select(section);
    if (_selectedSection == section && animate) return;
    _pageScrollControllers[_selectedSection]!.stopWheelScroll();
    _stopOpenListIndexProgressPolling(clear: false);
    setState(() {
      _animateSectionChanges = animate;
      _selectedSection = section;
    });
  }

  void _loadProfileFields(ServerProfile profile) {
    _selectedProfileId = profile.profileId;
    _profileNameController.text = profile.name;
    _serverUrlController.text = profile.serverUrl;
    _serverUsernameController.text = profile.username;
    _serverPasswordController.text = profile.password;
    _defaultDirectoryController.text = profile.defaultDirectory;
    _openListRecoveryEnabled = profile.openListRecovery.enabled;
    _draft.openListRestartDirectory = profile.openListRecovery.restartDirectory;
    _openListBaseUrlController.text = profile.openListRecovery.baseUrl;
    _openListUsernameController.text = profile.openListRecovery.username;
    _openListPasswordController.text = profile.openListRecovery.password;
    _openListTokenController.text = profile.openListRecovery.token;
    _openListIndexUserTokenController.text = profile.openListIndex.userToken;
    _openListIndexAutoUpdateEnabled = profile.openListIndex.autoUpdateEnabled;
    _openListIndexIntervalController.text = profile
        .openListIndex
        .updateIntervalMinutes
        .toString();
  }

  void _restoreProfileFields(StreamPathConfig config) {
    final activeProfile = config.activeProfile;
    SettingsPageMemory.selectProfile(activeProfile?.profileId);
    if (!mounted) return;
    setState(() {
      _profiles = [...config.profiles];
      _openListIndexUpdateUnavailable = false;
      if (activeProfile == null) {
        _clearProfileFields(name: '默认服务器');
      } else {
        _loadProfileFields(activeProfile);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _formKeys[SettingsSection.server]?.currentState?.reset();
    });
  }

  void _clearProfileFields({required String name}) {
    _selectedProfileId = null;
    _profileNameController.text = name;
    _serverUrlController.clear();
    _serverUsernameController.clear();
    _serverPasswordController.clear();
    _defaultDirectoryController.clear();
    _openListRecoveryEnabled = false;
    _draft.openListRestartDirectory = OpenListRestartDirectory.userProfile;
    _openListBaseUrlController.clear();
    _openListUsernameController.clear();
    _openListPasswordController.clear();
    _openListTokenController.clear();
    _openListIndexUserTokenController.clear();
    _openListIndexAutoUpdateEnabled = false;
    _openListIndexIntervalController.text = OpenListIndexConfig
        .defaultUpdateIntervalMinutes
        .toString();
  }

  Future<void> _updateOpenListIndexNow() async {
    final base = OpenListRecoveryService.normalizeBaseUri(
      _openListBaseUrlController.text,
    );
    if (base == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SPNotice(content: AppText('请先填写有效的 OpenList/AList 后台地址')),
      );
      return;
    }
    if (_openListTokenController.text.trim().isEmpty &&
        (_openListUsernameController.text.trim().isEmpty ||
            _openListPasswordController.text.isEmpty)) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SPNotice(content: AppText('请填写管理员 Token 或管理员账号密码')));
      return;
    }
    setState(() => _updatingOpenListIndex = true);
    try {
      final profile = _buildOpenListDraftProfile();
      final result = await context.read<AppState>().updateOpenListIndex(
        profile: profile,
      );
      if (!mounted) return;
      if (result.message.contains('/api/admin/index/update') ||
          result.message.contains('/api/admin/index/progress')) {
        setState(() => _openListIndexUpdateUnavailable = true);
      }
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SPNotice(content: AppText(result.message)));
      if (result.accepted || result.alreadyRunning) {
        _openListIndexPollGraceDeadline = DateTime.now().add(
          const Duration(seconds: 5),
        );
        _openListIndexProgressTimer?.cancel();
        _openListIndexProgressTimer = Timer(
          const Duration(milliseconds: 500),
          () => _refreshOpenListIndexProgress(showLoading: false),
        );
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SPNotice(content: AppText('索引更新失败：$error')));
    } finally {
      if (mounted) setState(() => _updatingOpenListIndex = false);
    }
  }

  ServerProfile _buildOpenListDraftProfile() =>
      _draft.buildProfile(profileId: _selectedProfileId ?? 'settings-draft');

  bool get _canReadOpenListIndexProgress {
    if (OpenListRecoveryService.normalizeBaseUri(
          _openListBaseUrlController.text,
        ) ==
        null) {
      return false;
    }
    return _openListTokenController.text.trim().isNotEmpty ||
        (_openListUsernameController.text.trim().isNotEmpty &&
            _openListPasswordController.text.isNotEmpty);
  }

  bool get _openListStorageRecoveryUnavailable =>
      _openListCapabilities?.storageReload ==
      OpenListCapabilitySupport.unsupported;

  bool get _openListSearchUnavailable =>
      _openListCapabilities?.indexSearch ==
      OpenListCapabilitySupport.unsupported;

  String? get _openListCapabilitySummary {
    final capabilities = _openListCapabilities;
    if (capabilities == null) return null;
    String label(OpenListCapabilitySupport support) => switch (support) {
      OpenListCapabilitySupport.supported => '可用',
      OpenListCapabilitySupport.unsupported => '不可用',
      OpenListCapabilitySupport.unknown => '尚不可证明',
    };
    final version = capabilities.version?.trim();
    final template = version == null || version.isEmpty
        ? '增强能力探测：基础 WebDAV {webDav}；索引搜索 {indexSearch}；索引更新 {indexUpdate}；存储恢复 {storageRecovery}。尚不可证明的功能会按端点响应失败关闭。'
        : '后台 {version} 能力：基础 WebDAV {webDav}；索引搜索 {indexSearch}；索引更新 {indexUpdate}；存储恢复 {storageRecovery}。尚不可证明的功能会按端点响应失败关闭。';
    final l10n = context.l10n;
    return l10n.format(template, <String, Object?>{
      'version': version,
      'webDav': l10n.text(label(capabilities.webDavConnection)),
      'indexSearch': l10n.text(label(capabilities.indexSearch)),
      'indexUpdate': l10n.text(label(capabilities.indexUpdate)),
      'storageRecovery': l10n.text(label(capabilities.storageReload)),
    });
  }

  Future<void> _refreshOpenListIndexProgress({bool showLoading = true}) async {
    _openListIndexProgressTimer?.cancel();
    _openListIndexProgressTimer = null;
    final generation = ++_openListIndexProgressGeneration;
    if (_selectedSection != SettingsSection.server) {
      if (mounted) {
        _mutateServerSection(() {
          _loadingOpenListIndexProgress = false;
          _openListIndexProgress = null;
          _openListIndexProgressError = null;
        });
      }
      return;
    }
    // 未配置后台地址时没有可探测的 OpenList 端点，避免无意义的
    // deadline 请求在页面销毁后留下异步定时器。
    if (OpenListRecoveryService.normalizeBaseUri(
          _openListBaseUrlController.text,
        ) ==
        null) {
      if (mounted) {
        _mutateServerSection(() {
          _loadingOpenListIndexProgress = false;
          _openListCapabilities = null;
          _openListIndexProgress = null;
          _openListIndexProgressError = null;
        });
      }
      return;
    }
    if (mounted && showLoading) {
      _mutateServerSection(() => _loadingOpenListIndexProgress = true);
    }
    try {
      final profile = _buildOpenListDraftProfile();
      final capabilities = await context
          .read<AppState>()
          .getOpenListCapabilities(profile: profile);
      if (!mounted || generation != _openListIndexProgressGeneration) return;
      _mutateServerSection(() {
        _openListCapabilities = capabilities;
        if (capabilities.indexProgress ==
                OpenListCapabilitySupport.unsupported ||
            capabilities.indexUpdate == OpenListCapabilitySupport.unsupported) {
          _openListIndexUpdateUnavailable = true;
        }
      });
      if (!_canReadOpenListIndexProgress ||
          capabilities.indexProgress == OpenListCapabilitySupport.unsupported) {
        _mutateServerSection(() {
          _loadingOpenListIndexProgress = false;
          _openListIndexProgress = null;
          _openListIndexProgressError =
              capabilities.indexProgress ==
                  OpenListCapabilitySupport.unsupported
              ? capabilities.unavailableMessage(
                  '索引状态',
                  '/api/admin/index/progress',
                )
              : null;
        });
        return;
      }
      final progress = await context.read<AppState>().getOpenListIndexProgress(
        profile: profile,
      );
      if (!mounted || generation != _openListIndexProgressGeneration) return;
      _mutateServerSection(() {
        _loadingOpenListIndexProgress = false;
        _openListIndexProgress = progress;
        _openListIndexProgressError = null;
        if (capabilities.indexUpdate == OpenListCapabilitySupport.unsupported) {
          _openListIndexUpdateUnavailable = true;
        }
      });
      final withinGrace =
          _openListIndexPollGraceDeadline?.isAfter(DateTime.now()) == true;
      if (!progress.isDone || withinGrace) {
        _openListIndexProgressTimer = Timer(
          const Duration(seconds: 2),
          () => _refreshOpenListIndexProgress(showLoading: false),
        );
      } else {
        _openListIndexPollGraceDeadline = null;
      }
    } catch (error) {
      if (!mounted || generation != _openListIndexProgressGeneration) return;
      _mutateServerSection(() {
        _loadingOpenListIndexProgress = false;
        _openListIndexProgressError = error is FormatException
            ? error.message.toString()
            : '读取索引状态失败，请检查后台连接';
        if (_openListIndexProgressError?.contains(
              '/api/admin/index/progress',
            ) ==
            true) {
          _openListIndexUpdateUnavailable = true;
        }
      });
      _openListIndexPollGraceDeadline = null;
    }
  }

  void _mutateServerSection(VoidCallback mutation) {
    mutation();
    _serverSectionRevision.value++;
  }

  void _mutateAppearanceSection(VoidCallback mutation) {
    mutation();
    _appearanceSectionRevision.value++;
  }

  void _stopOpenListIndexProgressPolling({required bool clear}) {
    _openListIndexProgressTimer?.cancel();
    _openListIndexProgressTimer = null;
    _openListIndexPollGraceDeadline = null;
    _openListIndexProgressGeneration++;
    if (clear) {
      _loadingOpenListIndexProgress = false;
      _openListIndexProgress = null;
      _openListIndexProgressError = null;
      _openListCapabilities = null;
    }
  }

  void _handleOpenListAdminConfigChanged(String _) {
    _stopOpenListIndexProgressPolling(clear: true);
    _openListIndexUpdateUnavailable = false;
    setState(() {});
  }

  Future<void> _runDiagnostics() async {
    setState(() => _runningDiagnostics = true);
    try {
      final snapshot = await context
          .read<AppState>()
          .createDiagnosticService()
          .run();
      if (!mounted) return;
      setState(() => _diagnosticSnapshot = snapshot);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SPNotice(
          content: AppText('诊断执行失败：${redactDiagnosticText(error.toString())}'),
        ),
      );
    } finally {
      if (mounted) setState(() => _runningDiagnostics = false);
    }
  }

  Future<void> _exportDiagnostics() async {
    setState(() => _exportingDiagnostics = true);
    try {
      final service = context.read<AppState>().createDiagnosticService();
      final snapshot = _diagnosticSnapshot ?? await service.run();
      final file = await service.export(snapshot);
      if (!mounted) return;
      setState(() => _diagnosticSnapshot = snapshot);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SPNotice(content: AppText('脱敏诊断包已导出：${file.path}')));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SPNotice(
          content: AppText('导出诊断包失败：${redactDiagnosticText(error.toString())}'),
        ),
      );
    } finally {
      if (mounted) setState(() => _exportingDiagnostics = false);
    }
  }

  Future<void> _repairDatabases() async {
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (dialogContext) => SPDialog(
        title: const AppText('执行非破坏性数据库维护？'),
        content: const AppText(
          '系统会先为每个 SQLite 数据库创建一致性备份，再重建索引和统计信息；不会删除播放进度。完整性检查已报告损坏时会停止，不尝试强行修复。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const AppText('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const AppText('创建备份并维护'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _repairingDatabases = true);
    try {
      final results = await context
          .read<AppState>()
          .repairDatabasesNonDestructive();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SPNotice(content: AppText('数据库维护完成，已创建 ${results.length} 个备份')),
      );
      await _runDiagnostics();
    } on CacheCleanupException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SPNotice(content: AppText(error.message)));
    } on AppException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SPNotice(content: AppText(error.message)));
    } finally {
      if (mounted) setState(() => _repairingDatabases = false);
    }
  }

  String? _validateNumber(
    String? raw, {
    required double min,
    required double max,
    required String unit,
    bool integer = false,
    bool allowEmpty = false,
  }) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty && allowEmpty) return null;
    final value = integer
        ? int.tryParse(text)?.toDouble()
        : double.tryParse(text);
    if (value == null) return context.l10n.text('请输入有效数字');
    if (value < min || value > max) {
      return context.l10n.format('请输入 {min}～{max} {unit}', {
        'min': min,
        'max': max,
        'unit': context.l10n.text(unit),
      });
    }
    return null;
  }

  List<_SettingsSectionDefinition> _buildSections() {
    return [
      _SettingsSectionDefinition(
        section: SettingsSection.server,
        label: '服务与连接',
        description: 'WebDAV 连接与服务恢复',
        icon: 0xE753,
        builder: () => ValueListenableBuilder<int>(
          valueListenable: _serverSectionRevision,
          builder: (context, revision, child) => _observeSectionBuild(
            SettingsSection.server,
            _buildServerSettings(),
          ),
        ),
      ),
      _SettingsSectionDefinition(
        section: SettingsSection.playback,
        label: '播放设置',
        description: '播放器、字幕与续播',
        icon: 0xE714,
        builder: () => _observeSectionBuild(
          SettingsSection.playback,
          _buildPlaybackSettings(),
        ),
      ),
      _SettingsSectionDefinition(
        section: SettingsSection.mediaLibrary,
        label: '媒体记录',
        description: '容量限制与个人资产清理',
        icon: 0xE8F1,
        builder: () => _observeSectionBuild(
          SettingsSection.mediaLibrary,
          _buildMediaLibrarySettings(),
        ),
      ),
      _SettingsSectionDefinition(
        section: SettingsSection.films,
        label: '影视库',
        description: '刮削、背景与媒体探测',
        icon: 0xE714,
        builder: () => _observeSectionBuild(
          SettingsSection.films,
          FutureBuilder<FilmCatalogController>(
            future: _filmSettings ??= _loadFilmSettings(),
            builder: (_, state) => state.hasData
                ? FilmLibraryManagePage(
                    catalog: state.data!,
                    embedded: true,
                    directoryExclusionFields: _buildFilmDirectoryExclusions(),
                  )
                : state.hasError
                ? const AppText('影视目录库操作失败')
                : const Center(child: CircularProgressIndicator()),
          ),
        ),
      ),
      _SettingsSectionDefinition(
        section: SettingsSection.cache,
        label: '缓存与存储',
        description: '基础策略与智能优化',
        icon: 0xE74E,
        builder: () =>
            _observeSectionBuild(SettingsSection.cache, _buildCachePage()),
      ),
      _SettingsSectionDefinition(
        section: SettingsSection.diagnostics,
        label: '诊断与维护',
        description: '连接、存储与数据可靠性',
        icon: 0xE9D9,
        builder: () => _observeSectionBuild(
          SettingsSection.diagnostics,
          _buildDiagnosticsSettings(),
        ),
      ),
      _SettingsSectionDefinition(
        section: SettingsSection.appearance,
        label: '外观',
        description: '界面样式与窗口背景',
        icon: 0xE771,
        builder: () => ValueListenableBuilder<int>(
          valueListenable: _appearanceSectionRevision,
          builder: (context, revision, child) => _buildAppearanceSettings(),
        ),
      ),
      _SettingsSectionDefinition(
        section: SettingsSection.general,
        label: '通用',
        description: '文件显示与默认排序',
        icon: 0xE713,
        builder: () => _observeSectionBuild(
          SettingsSection.general,
          _buildGeneralSettings(),
        ),
      ),
    ];
  }

  Future<FilmCatalogController> _loadFilmSettings() async {
    final catalog = await context.read<AppState>().getFilmCatalog();
    final exclusions = await catalog.store.directoryExclusions();
    if (mounted) {
      _filmExclusions = (catalog: catalog, saved: exclusions);
      _draft.loadFilmDirectoryExclusions(exclusions);
    }
    return catalog;
  }

  Widget _buildFilmDirectoryExclusions() {
    final enabled = !_saving && !_resettingSettings;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextFormField(
          key: const Key('film-excluded-folders-field'),
          controller: _draft.excludedFoldersController,
          enabled: enabled,
          contextMenuBuilder: buildClipboardHistoryMenu,
          decoration: InputDecoration(
            labelText: context.l10n.text('排除的文件夹名称'),
            helperText: context.l10n.text('使用英文逗号分隔，区分大小写；命中后跳过整个子目录'),
            helperMaxLines: 3,
            prefixIcon: const Icon(SPIcons.hide),
          ),
        ),
        const SizedBox(height: 12),
        ValueListenableBuilder<bool>(
          valueListenable: _draft.exactFolderExclusions,
          builder: (context, exact, _) => SPDropdownButtonFormField<bool>(
            key: ValueKey('film-excluded-folders-mode-$exact'),
            initialValue: exact,
            menuIcon: SPIcons.manageSearch,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: context.l10n.text('文件夹排除匹配方式'),
              prefixIcon: const Icon(SPIcons.manageSearch),
            ),
            items: const [
              DropdownMenuItem(value: false, child: AppText('模糊匹配（包含连续关键字）')),
              DropdownMenuItem(value: true, child: AppText('精确匹配（完整名称相同）')),
            ],
            onChanged: enabled
                ? (value) => _draft.exactFolderExclusions.value = value!
                : null,
          ),
        ),
      ],
    );
  }

  Widget _observeSectionBuild(SettingsSection section, Widget child) {
    return _SettingsSectionBuildProbe(
      section: section,
      onBuild: widget.onSectionBuilt,
      child: child,
    );
  }

  Widget _buildServerSettings() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SettingsColumns(
        children: [
          SettingsGroupCard(
            icon: SPIcons.health,
            title: 'OpenList/AList 后台',
            description: '管理员凭据供播放恢复和索引更新共用。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsLabeledField(
                  label: context.l10n.text('服务地址'),
                  child: TextFormField(
                    key: const Key('openlist-recovery-base-url'),
                    controller: _openListBaseUrlController,
                    onChanged: _handleOpenListAdminConfigChanged,
                    keyboardType: TextInputType.url,
                    contextMenuBuilder: buildClipboardHistoryMenu,
                    decoration: InputDecoration(
                      hintText: context.l10n.text('http://192.168.2.124:5244'),
                      helperText: context.l10n.text(
                        '基础 WebDAV 可独立连接；搜索、索引更新和存储恢复按实际端点能力分别判断。',
                      ),
                      prefixIcon: Icon(SPIcons.network),
                      border: OutlineInputBorder(),
                    ),
                    validator: (value) {
                      if (!_requiresOpenListAdminConfig) return null;
                      if (OpenListRecoveryService.normalizeBaseUri(
                            value ?? '',
                          ) ==
                          null) {
                        return context.l10n.text('请输入有效的 HTTP/HTTPS 后台地址');
                      }
                      return null;
                    },
                  ),
                ),
                const SizedBox(height: 12),
                _SettingsLabeledField(
                  label: context.l10n.text('管理员 Token'),
                  child: TextFormField(
                    key: const Key('openlist-recovery-token'),
                    controller: _openListTokenController,
                    onChanged: _handleOpenListAdminConfigChanged,
                    obscureText: true,
                    contextMenuBuilder: buildClipboardHistoryMenu,
                    decoration: InputDecoration(
                      helperText: context.l10n.text(
                        '优先使用 Token；Authorization 不会添加 Bearer。',
                      ),
                      prefixIcon: Icon(SPIcons.permissions),
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                _buildFieldPair(
                  _SettingsLabeledField(
                    label: context.l10n.text('管理员用户名'),
                    child: TextFormField(
                      key: const Key('openlist-recovery-username'),
                      controller: _openListUsernameController,
                      onChanged: _handleOpenListAdminConfigChanged,
                      contextMenuBuilder: buildClipboardHistoryMenu,
                      decoration: InputDecoration(
                        helperText: context.l10n.text('填写 Token 时可留空'),
                        prefixIcon: Icon(SPIcons.shield),
                        border: OutlineInputBorder(),
                      ),
                      validator: (value) {
                        if (!_requiresOpenListAdminConfig ||
                            _openListTokenController.text.trim().isNotEmpty) {
                          return null;
                        }
                        return (value ?? '').trim().isEmpty
                            ? context.l10n.text('请输入管理员用户名或填写 Token')
                            : null;
                      },
                    ),
                  ),
                  _SettingsLabeledField(
                    label: context.l10n.text('管理员密码'),
                    child: TextFormField(
                      key: const Key('openlist-recovery-password'),
                      controller: _openListPasswordController,
                      onChanged: _handleOpenListAdminConfigChanged,
                      obscureText: true,
                      contextMenuBuilder: buildClipboardHistoryMenu,
                      decoration: InputDecoration(
                        helperText: context.l10n.text('启用 2FA 时请使用 Token'),
                        prefixIcon: Icon(SPIcons.lock),
                        border: OutlineInputBorder(),
                      ),
                      validator: (value) {
                        if (!_requiresOpenListAdminConfig ||
                            _openListTokenController.text.trim().isNotEmpty) {
                          return null;
                        }
                        return (value ?? '').isEmpty
                            ? context.l10n.text('请输入管理员密码或填写 Token')
                            : null;
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
          SettingsGroupCard(
            icon: SPIcons.manageSearch,
            title: '索引搜索与更新',
            description: '搜索只读取服务端本地索引；更新索引时才可能访问挂载源。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsLabeledField(
                  label: context.l10n.text('搜索 Token（普通用户）'),
                  child: TextFormField(
                    key: const Key('openlist-index-user-token'),
                    controller: _openListIndexUserTokenController,
                    enabled: !_openListSearchUnavailable,
                    obscureText: true,
                    contextMenuBuilder: buildClipboardHistoryMenu,
                    decoration: InputDecoration(
                      helperText: context.l10n.text(
                        '索引搜索使用独立的最小权限普通用户 Token。账号启用 2FA 时请填写。',
                      ),
                      prefixIcon: const Icon(SPIcons.person),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                SPToggleTile(
                  key: const Key('openlist-index-auto-update-switch'),
                  title: const AppText('定时更新索引'),
                  subtitle: const AppText('默认关闭；启动后先等待完整间隔，不会立即更新'),
                  value: _openListIndexAutoUpdateEnabled,
                  onChanged: _openListIndexUpdateUnavailable
                      ? null
                      : (value) => setState(
                          () => _openListIndexAutoUpdateEnabled = value,
                        ),
                ),
                const SizedBox(height: 4),
                _SettingsLabeledField(
                  label: context.l10n.text('更新间隔'),
                  child: TextFormField(
                    key: const Key('openlist-index-update-interval'),
                    controller: _openListIndexIntervalController,
                    enabled:
                        _openListIndexAutoUpdateEnabled &&
                        !_openListIndexUpdateUnavailable,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      helperText: context.l10n.text(
                        '最短 5 分钟，最长 7 天；低于最短值的外部配置会自动按 5 分钟执行。',
                      ),
                      prefixIcon: Icon(SPIcons.clock),
                      border: OutlineInputBorder(),
                    ),
                    validator: (value) => !_openListIndexAutoUpdateEnabled
                        ? null
                        : _validateNumber(
                            value,
                            min: OpenListIndexConfig.minUpdateIntervalMinutes
                                .toDouble(),
                            max: OpenListIndexConfig.maxUpdateIntervalMinutes
                                .toDouble(),
                            unit: '分钟',
                            integer: true,
                          ),
                  ),
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.icon(
                    key: const Key('openlist-index-update-now'),
                    onPressed:
                        _updatingOpenListIndex ||
                            _openListIndexUpdateUnavailable
                        ? null
                        : _updateOpenListIndexNow,
                    icon: _updatingOpenListIndex
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(SPIcons.refresh),
                    label: AppText(_updatingOpenListIndex ? '正在提交…' : '立即更新索引'),
                  ),
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: AppText(
                    _openListIndexUpdateUnavailable
                        ? '当前后台缺少索引更新所需端点，手动与定时更新已禁用；不会回退为全量构建。'
                        : '保护规则：手动与定时请求互斥；若服务端正在构建索引则直接跳过；StreamPath 不会递归扫描 WebDAV。需先在 OpenList/AList 启用数据库索引与自动更新能力。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 16),
      SettingsColumns(
        children: [
          SettingsGroupCard(
            icon: SPIcons.restore,
            title: '播放故障恢复',
            description: '管理 OpenList/AList 播放恢复与本机服务重启。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SPToggleTile(
                  key: const Key('openlist-recovery-switch'),
                  title: const AppText('播放失败时自动恢复'),
                  subtitle: AppText(
                    _openListStorageRecoveryUnavailable
                        ? '当前后台缺少存储恢复端点，自动恢复已禁用'
                        : '默认关闭，不会改变普通 WebDAV 播放行为',
                  ),
                  value: _openListRecoveryEnabled,
                  onChanged: _openListStorageRecoveryUnavailable
                      ? null
                      : (value) =>
                            setState(() => _openListRecoveryEnabled = value),
                ),
                const SizedBox(height: 12),
                _SettingsLabeledField(
                  label: context.l10n.text('本机服务重启目录'),
                  child: SPDropdownButtonFormField<OpenListRestartDirectory>(
                    key: ValueKey(
                      'openlist-restart-directory-${_selectedProfileId ?? "new"}',
                    ),
                    initialValue: _draft.openListRestartDirectory,
                    isExpanded: true,
                    dropdownColor: _dropdownMenuColor,
                    borderRadius: AppTheme.dropdownBorderRadius,
                    decoration: InputDecoration(
                      helperText: context.l10n.text(
                        '默认使用 Windows 用户目录；安装目录在连接本机服务后自动识别并记录。',
                      ),
                      prefixIcon: const Icon(SPIcons.folderOpen),
                    ),
                    items: const [
                      DropdownMenuItem(
                        value: OpenListRestartDirectory.userProfile,
                        child: AppText('默认路径（用户目录）'),
                      ),
                      DropdownMenuItem(
                        value: OpenListRestartDirectory.installation,
                        child: AppText('安装路径（程序所在目录）'),
                      ),
                    ],
                    onChanged: (value) => setState(
                      () => _draft.openListRestartDirectory = value!,
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: AppText(
                    '安全限制：每个会话最多自动恢复 3 次；第三次仅对身份已确认的本机进程执行优雅关闭和重启，绝不强制结束。全存储刷新至少间隔 5 分钟。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
          SettingsGroupCard(
            icon: SPIcons.diagnostic,
            title: '服务与索引状态',
            description: '查看后台能力、索引进度与最近更新时间。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_openListCapabilitySummary != null) ...[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: AppText(
                      _openListCapabilitySummary!,
                      key: const Key('openlist-capability-summary'),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                _buildOpenListIndexProgressPanel(),
                const _SearchSourceStatusSection(),
              ],
            ),
          ),
        ],
      ),
    ],
  );

  Widget _buildOpenListIndexProgressPanel() {
    final scheme = Theme.of(context).colorScheme;
    final progress = _openListIndexProgress;
    final error = _openListIndexProgressError;
    final statusText = progress == null
        ? '尚未读取'
        : progress.isDone
        ? '空闲'
        : '正在更新';
    final statusColor = progress?.isDone == false
        ? scheme.primary
        : scheme.onSurfaceVariant;
    return SettingsProgressPanel(
      key: const Key('openlist-index-progress-panel'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                SPIcons.diagnostic,
                size: 20,
                color: AppTheme.accentForeground(scheme),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: AppText(
                  '索引更新进度',
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    fontWeight: AppTheme.fontWeight(context, FontWeight.w700),
                  ),
                ),
              ),
              IconButton(
                key: const Key('refresh-openlist-index-progress'),
                tooltip: context.l10n.text('刷新索引状态'),
                visualDensity: VisualDensity.compact,
                onPressed:
                    !_canReadOpenListIndexProgress ||
                        _loadingOpenListIndexProgress
                    ? null
                    : _refreshOpenListIndexProgress,
                icon: _loadingOpenListIndexProgress
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(SPIcons.refresh, size: 20),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (!_canReadOpenListIndexProgress)
            AppText(
              '配置后台地址和管理员凭据后可读取索引状态。',
              style: Theme.of(context).textTheme.bodySmall,
            )
          else if (error != null)
            AppText(
              error,
              key: const Key('openlist-index-progress-error'),
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: scheme.error),
            )
          else if (progress == null)
            AppText(
              _loadingOpenListIndexProgress ? '正在读取索引状态…' : '尚未读取索引状态，可点击右侧刷新。',
              style: Theme.of(context).textTheme.bodySmall,
            )
          else ...[
            LinearProgressIndicator(
              key: const Key('openlist-index-progress-indicator'),
              value: progress.isDone ? 1 : null,
              minHeight: 5,
              borderRadius: BorderRadius.circular(99),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 18,
              runSpacing: 6,
              children: [
                AppText(
                  context.l10n.format('状态：{status}', {
                    'status': context.l10n.text(statusText),
                  }),
                  key: const Key('openlist-index-progress-status'),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: statusColor,
                    fontWeight: AppTheme.fontWeight(context, FontWeight.w600),
                  ),
                ),
                AppText(
                  context.l10n.format('已处理条目：{count}', {
                    'count': progress.objectCount,
                  }),
                  key: const Key('openlist-index-progress-count'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                AppText(
                  context.l10n.format('上次更新时间：{time}', {
                    'time': _formatOpenListIndexTime(progress.lastDoneTime),
                  }),
                  key: const Key('openlist-index-last-update-time'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
            if (progress.error.isNotEmpty) ...[
              const SizedBox(height: 8),
              AppText(
                context.l10n.format('上次错误：{error}', {
                  'error': context.l10n.text(progress.error),
                }),
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ],
          ],
        ],
      ),
    );
  }

  String _formatOpenListIndexTime(DateTime? value) {
    if (value == null) return '暂无记录';
    final local = value.toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
  }

  String? _menuShortcutError(int index) {
    final keys = _draft.menuShortcutControllers
        .map((controller) => controller.text.trim())
        .toList();
    final key = keys[index];
    final parts = key.toLowerCase().split('+');
    final modifiers = parts.take(parts.length - 1).toList();
    if (!RegExp(r'^[^\s+]+(?:\+[^\s+]+)*$').hasMatch(key) ||
        modifiers.any(
          (part) => !{'ctrl', 'alt', 'shift', 'meta'}.contains(part),
        ) ||
        modifiers.toSet().length != modifiers.length) {
      return context.l10n.text('请输入有效的 MPV 快捷键');
    }
    String normalized(String value) {
      final pieces = value.toLowerCase().split('+');
      final modifiers = pieces.take(pieces.length - 1).toList()..sort();
      return [...modifiers, pieces.last].join('+');
    }

    if (keys.where((other) => normalized(other) == normalized(key)).length >
        1) {
      return context.l10n.text('菜单快捷键不能重复');
    }
    return null;
  }

  Widget _buildPlaybackSettings() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SettingsGroupCard(
        icon: SPIcons.playerSettings,
        title: '播放器',
        description: '选择播放器程序及窗口模式。',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SettingsLabeledField(
              label: context.l10n.text('播放器名称'),
              child: TextFormField(
                key: const Key('player-name-field'),
                controller: _nameController,
                contextMenuBuilder: buildClipboardHistoryMenu,
                decoration: InputDecoration(
                  hintText: context.l10n.text('mpv / PotPlayer / VLC'),
                  prefixIcon: Icon(SPIcons.movies),
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(height: 12),
            _SettingsLabeledField(
              label: context.l10n.text('播放器程序路径'),
              child: TextFormField(
                key: const Key('player-executable-field'),
                controller: _executableController,
                contextMenuBuilder: buildClipboardHistoryMenu,
                decoration: InputDecoration(
                  hintText: context.l10n.text(
                    'mpv 或 C:\\Program Files\\mpv\\mpv.exe',
                  ),
                  prefixIcon: Icon(SPIcons.apps),
                  border: OutlineInputBorder(),
                ),
                validator: (value) {
                  final executable = value?.trim() ?? '';
                  if (executable.isEmpty) {
                    return context.l10n.text('请输入播放器路径');
                  }
                  return ExternalPlayerService(
                    configStore: context.read<AppState>().configStore,
                  ).validateExecutable(
                    PlayerConfig(
                      name: _nameController.text,
                      executable: executable,
                      args: const [],
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: SPButton(
                controlKey: const Key('mpv-manager-button'),
                onPressed: () async {
                  final app = context.read<AppState>();
                  final store = app.configStore;
                  await Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => MpvManagerPage(
                        player: store.current.toPlayerConfig(),
                        previewPlayer: _draft.buildMpvPreviewPlayer(),
                        onSchemesChanged: (schemes) =>
                            _draft.mpvSchemes = schemes,
                        exitGuards: app.windowExitGuards,
                        store: MpvFileStore(
                          p.join(
                            p.dirname(store.configFilePath),
                            'mpv_manager_history',
                          ),
                        ),
                      ),
                    ),
                  );
                  if (mounted) setState(() {});
                },
                label: const Flexible(child: AppText('管理 MPV 配置')),
                icon: Icon(SPIcons.playerSettings),
              ),
            ),
            if (_draft.mpvSchemes != _draftBase.mpvSchemes)
              const AppText('配置方案有待保存的设置更改。'),
            const SizedBox(height: 12),
            SPToggleTile(
              key: const Key('embedded-mpv-enabled'),
              title: const AppText('内嵌视频播放'),
              subtitle: const AppText('保存后用于新视频；不兼容时使用独立窗口。音频和光盘菜单保持独立窗口。'),
              value: _draft.videoWindowMode == VideoWindowMode.embedded,
              onChanged: (value) => setState(
                () => _draft.videoWindowMode = value
                    ? VideoWindowMode.embedded
                    : VideoWindowMode.external,
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 16),
      SettingsColumns(
        children: [
          SettingsGroupCard(
            icon: SPIcons.list,
            title: '播放列表',
            description: '设置列表的生成方式、命名与剧集顺序。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SPDropdownButtonFormField<VideoPlaylistMode>(
                  initialValue: _draft.videoPlaylistMode,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: context.l10n.text('播放列表模式'),
                    helperText: context.l10n.text(
                      '隐式列表只包含当前集附近的集数；完整列表包含目录内全部视频',
                    ),
                    prefixIcon: const Icon(SPIcons.list),
                  ),
                  items: [
                    for (final mode in VideoPlaylistMode.values)
                      DropdownMenuItem(
                        value: mode,
                        child: AppText(
                          mode == VideoPlaylistMode.implicit
                              ? '隐式播放列表'
                              : '传统完整播放列表',
                        ),
                      ),
                  ],
                  onChanged: (mode) {
                    if (mode != null) {
                      setState(() => _draft.videoPlaylistMode = mode);
                    }
                  },
                ),
                const SizedBox(height: 12),
                _SettingsLabeledField(
                  label: context.l10n.text('隐式列表集数上限'),
                  child: TextFormField(
                    key: const Key('implicit-playlist-window-size'),
                    controller: _implicitPlaylistWindowController,
                    keyboardType: TextInputType.number,
                    contextMenuBuilder: buildClipboardHistoryMenu,
                    decoration: InputDecoration(
                      helperText: context.l10n.text(
                        '包含当前正在播放的集数；2～10，默认 2，仅作用于隐式播放列表',
                      ),
                      suffixText: context.l10n.text('集'),
                      prefixIcon: const Icon(SPIcons.list),
                      border: const OutlineInputBorder(),
                    ),
                    validator: (value) => _validateNumber(
                      value,
                      min: PlayerConfig.minImplicitPlaylistWindowSize
                          .toDouble(),
                      max: PlayerConfig.maxImplicitPlaylistWindowSize
                          .toDouble(),
                      unit: '集',
                      integer: true,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                SPToggleTile(
                  key: const Key('video-playlist-simple-naming'),
                  title: const AppText('简洁列表名称'),
                  subtitle: const AppText('按当前语言显示从文件名提取的片名、年份与季集；识别不足时保留原名'),
                  value: _draft.videoPlaylistSimpleNaming,
                  onChanged: (value) =>
                      setState(() => _draft.videoPlaylistSimpleNaming = value),
                ),
                SPToggleTile(
                  key: const Key('video-playlist-insert-decimal-episodes'),
                  title: const AppText('按小数集号插入番外'),
                  subtitle: const AppText(
                    '仅对已识别剧集的隐式播放列表生效；季归属明确且在集数范围内时忽略首播日期',
                  ),
                  value: _draft.videoPlaylistInsertDecimalEpisodes,
                  onChanged:
                      _draft.videoPlaylistMode != VideoPlaylistMode.implicit
                      ? null
                      : (value) => setState(
                          () =>
                              _draft.videoPlaylistInsertDecimalEpisodes = value,
                        ),
                ),
              ],
            ),
          ),
          SettingsGroupCard(
            icon: SPIcons.progress,
            title: '连续播放与续播',
            description: '设置续播、切季和剧集网络故障处理。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SPToggleTile(
                  title: const AppText('自动续播'),
                  subtitle: const AppText('视频或音频存在播放进度时从上次位置继续'),
                  value: _resumeEnabled,
                  onChanged: (value) => setState(() => _resumeEnabled = value),
                ),
                SPToggleTile(
                  key: const Key('auto-season-transition'),
                  title: const AppText('自动切季'),
                  subtitle: const AppText('当前季播放列表结束后接续同级目录中的下一季'),
                  value: _draft.autoSeasonTransitionEnabled,
                  onChanged: (value) => setState(
                    () => _draft.autoSeasonTransitionEnabled = value,
                  ),
                ),
                SPToggleTile(
                  key: const Key('allow-season-gap'),
                  title: const AppText('跳过缺失季'),
                  subtitle: const AppText('找不到相邻下一季时，接续最小的更高季数'),
                  value: _draft.allowSeasonGap,
                  onChanged: !_draft.autoSeasonTransitionEnabled
                      ? null
                      : (value) =>
                            setState(() => _draft.allowSeasonGap = value),
                ),
                const SizedBox(height: 12),
                SPDropdownButtonFormField<EpisodeNetworkFailureMode>(
                  key: const Key('episode-network-failure-mode'),
                  initialValue: _draft.episodeNetworkFailureMode,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: context.l10n.text('剧集网络播放失败时'),
                    helperText: context.l10n.text('MPV 确认网络故障后，关闭播放器或尝试下一集'),
                    helperMaxLines: 3,
                    prefixIcon: const Icon(SPIcons.list),
                  ),
                  menuIcon: SPIcons.list,
                  items: const [
                    DropdownMenuItem(
                      value: EpisodeNetworkFailureMode.stop,
                      child: AppText('停止播放'),
                    ),
                    DropdownMenuItem(
                      value: EpisodeNetworkFailureMode.autoSkip,
                      child: AppText('自动切集'),
                    ),
                  ],
                  onChanged: (mode) {
                    if (mode != null) {
                      setState(() => _draft.episodeNetworkFailureMode = mode);
                    }
                  },
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 16),
      SettingsColumns(
        children: [
          SettingsGroupCard(
            icon: SPIcons.subtitles,
            title: '外挂资源',
            description: '管理外挂字幕、字体、音轨与 LRC。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SPToggleTile(
                  title: const AppText('自动加载外挂字幕、字体与 LRC'),
                  subtitle: const AppText('匹配同级字幕和歌词，并加载同级已识别字体目录中的直属字体'),
                  value: _subtitleInjectionEnabled,
                  onChanged: (value) =>
                      setState(() => _subtitleInjectionEnabled = value),
                ),
                SPToggleTile(
                  title: const AppText('优先选用外挂字幕与 LRC'),
                  subtitle: const AppText('关闭时保留播放器原有的内封字幕或歌词轨道选择'),
                  value:
                      _subtitleInjectionEnabled && _subtitleAutoSelectEnabled,
                  onChanged: !_subtitleInjectionEnabled
                      ? null
                      : (value) =>
                            setState(() => _subtitleAutoSelectEnabled = value),
                ),
                SPToggleTile(
                  key: const Key('external-audio-injection'),
                  title: const AppText('自动加载外挂音轨'),
                  subtitle: const AppText('播放开始后加载同目录同名前缀的音轨，保留当前音轨选择，仅支持 MPV'),
                  value: _draft.externalAudioInjectionEnabled,
                  onChanged: (value) => setState(
                    () => _draft.externalAudioInjectionEnabled = value,
                  ),
                ),
                SPToggleTile(
                  key: const Key('webdav-font-cache'),
                  title: const AppText('缓存远程外挂字体'),
                  subtitle: const AppText('保留续播媒体所需字体，重播时直接使用已下载文件'),
                  value: _draft.webDavFontCacheEnabled,
                  onChanged: !_subtitleInjectionEnabled
                      ? null
                      : (value) => setState(
                          () => _draft.webDavFontCacheEnabled = value,
                        ),
                ),
              ],
            ),
          ),
          SettingsGroupCard(
            icon: SPIcons.video,
            title: '特典',
            description: '选择加入列表的特典范围，以及扫描和字体共享方式。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsLabeledField(
                  label: context.l10n.text('特典加入范围'),
                  child: SPDropdownButtonFormField<SpecialPlaylistMode>(
                    key: const Key('special-playlist-mode'),
                    initialValue: _draft.specialPlaylistMode,
                    isExpanded: true,
                    dropdownColor: _dropdownMenuColor,
                    borderRadius: AppTheme.dropdownBorderRadius,
                    decoration: InputDecoration(
                      helperText: context.l10n.text('决定特典视频加入播放列表的范围；关闭时只包含正片'),
                      prefixIcon: const Icon(SPIcons.video),
                    ),
                    items: const [
                      DropdownMenuItem(
                        value: SpecialPlaylistMode.off,
                        child: AppText('仅正片'),
                      ),
                      DropdownMenuItem(
                        value: SpecialPlaylistMode.ovaOnly,
                        child: AppText('仅 OVA 与番外'),
                      ),
                      DropdownMenuItem(
                        value: SpecialPlaylistMode.all,
                        child: AppText('全部特典视频'),
                      ),
                    ],
                    onChanged: (value) =>
                        setState(() => _draft.specialPlaylistMode = value!),
                  ),
                ),
                SPToggleTile(
                  key: const Key('special-child-folders'),
                  title: const AppText('扫描子级特典目录'),
                  subtitle: const AppText('扫描正片目录内的特典子目录（SPs、PVs 等）'),
                  value: _draft.scanSpecialChildFolders,
                  onChanged: (value) =>
                      setState(() => _draft.scanSpecialChildFolders = value),
                ),
                SPToggleTile(
                  key: const Key('special-sibling-folders'),
                  title: const AppText('扫描同级特典目录'),
                  subtitle: const AppText('扫描与正片目录并列的特典文件夹'),
                  value: _draft.scanSpecialSiblingFolders,
                  onChanged: (value) =>
                      setState(() => _draft.scanSpecialSiblingFolders = value),
                ),
                SPToggleTile(
                  title: const AppText('特典共享字体'),
                  subtitle: const AppText('当前视频没有同目录字体时，使用播放列表根目录的字体'),
                  value: _draft.sharePlaylistFonts,
                  onChanged: !_subtitleInjectionEnabled
                      ? null
                      : (value) =>
                            setState(() => _draft.sharePlaylistFonts = value),
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 16),
      SettingsGroupCard(
        icon: SPIcons.movies,
        title: '蓝光播放',
        description: '设置蓝光标题选择与菜单进度的共享方式。',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SPDropdownButtonFormField<DiscTitleSelectionPolicy>(
              key: const Key('disc-title-selection-policy'),
              initialValue: _draft.discTitleSelectionPolicy,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: context.l10n.text('蓝光标题选择'),
                prefixIcon: const Icon(SPIcons.list),
              ),
              items: [
                for (final policy in DiscTitleSelectionPolicy.values)
                  DropdownMenuItem(
                    value: policy,
                    child: AppText(switch (policy) {
                      DiscTitleSelectionPolicy.full => '完整播放列表',
                      DiscTitleSelectionPolicy.single => '单一播放列表',
                      DiscTitleSelectionPolicy.adaptive => '智能选择',
                    }),
                  ),
              ],
              onChanged: (policy) {
                if (policy != null) {
                  setState(() => _draft.discTitleSelectionPolicy = policy);
                }
              },
            ),
            const SizedBox(height: 12),
            _SettingsLabeledField(
              label: context.l10n.text('蓝光菜单进度'),
              child: SPDropdownButtonFormField<bool>(
                key: const Key('menu-progress-sharing'),
                isExpanded: true,
                initialValue: _draft.menuProgressSharingEnabled,
                dropdownColor: _dropdownMenuColor,
                borderRadius: AppTheme.dropdownBorderRadius,
                decoration: InputDecoration(
                  prefixIcon: const Icon(SPIcons.progress),
                ),
                items: const [
                  DropdownMenuItem(value: false, child: AppText('独立（不记录进度）')),
                  DropdownMenuItem(value: true, child: AppText('共享（供标题模式续播）')),
                ],
                onChanged: (value) =>
                    setState(() => _draft.menuProgressSharingEnabled = value!),
              ),
            ),
            const SizedBox(height: 8),
            const AppText('菜单始终从头启动；共享时记录正片进度供标题模式使用。更改对新会话生效。'),
          ],
        ),
      ),
      const SizedBox(height: 16),
      SettingsGroupCard(
        icon: SPIcons.playerSettings,
        title: '播放器启动参数',
        description: '每行输入一个参数，并选择附加参数的适用范围。',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SettingsLabeledField(
              label: context.l10n.text('启动参数'),
              child: TextFormField(
                key: const Key('player-args-field'),
                controller: _argsController,
                minLines: 5,
                maxLines: 8,
                contextMenuBuilder: buildClipboardHistoryMenu,
                decoration: InputDecoration(
                  helperText: context.l10n.text(
                    '占位符：{url} 视频地址 · {subfile} 字幕地址 · {start} 续播秒数\n无值的占位符所在行会自动移除',
                  ),
                  alignLabelWithHint: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(height: 12),
            SPToggleTile(
              key: const Key('arg-injection-all'),
              title: const AppText('全部注入'),
              subtitle: const AppText('每次播放都注入启动参数；关闭后改为按分类注入'),
              value: _draft.argInjectionAllEnabled,
              onChanged: (value) =>
                  setState(() => _draft.argInjectionAllEnabled = value),
            ),
            SPToggleTile(
              key: const Key('arg-injection-anime'),
              title: const AppText('动漫注入'),
              subtitle: const AppText('影片元数据包含动画类型时注入'),
              value: _draft.argInjectionAnimeEnabled,
              onChanged: _draft.argInjectionAllEnabled
                  ? null
                  : (value) =>
                        setState(() => _draft.argInjectionAnimeEnabled = value),
            ),
            SPToggleTile(
              key: const Key('arg-injection-movie'),
              title: const AppText('电影注入'),
              subtitle: const AppText('影片元数据为电影时注入'),
              value: _draft.argInjectionMovieEnabled,
              onChanged: _draft.argInjectionAllEnabled
                  ? null
                  : (value) =>
                        setState(() => _draft.argInjectionMovieEnabled = value),
            ),
            SPToggleTile(
              key: const Key('arg-injection-series'),
              title: const AppText('剧集注入'),
              subtitle: const AppText('影片元数据为剧集时注入'),
              value: _draft.argInjectionSeriesEnabled,
              onChanged: _draft.argInjectionAllEnabled
                  ? null
                  : (value) => setState(
                      () => _draft.argInjectionSeriesEnabled = value,
                    ),
            ),
            const SizedBox(height: 8),
            const AppText('关闭「全部注入」后，仅在影片元数据命中已开启的分类时注入附加参数。'),
            const AppText(
              '含 {url}、{subfile}、{start} 的行始终注入；没有影视库元数据的播放不注入附加参数。',
            ),
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: _resetToDefault,
                icon: const Icon(SPIcons.restore, size: 20),
                label: const AppText('恢复默认模板'),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 16),
      SettingsColumns(
        children: [
          SettingsGroupCard(
            icon: SPIcons.settings,
            title: '内嵌播放器菜单快捷键',
            description: '新视频使用 MPV 按键名称，例如 Ctrl+Alt+m。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Align(
                  alignment: Alignment.centerLeft,
                  child: AppText(
                    '保存后应用于新视频。自定义菜单操作键后使用内置菜单。首次编辑前，MPV 原有的呼出键优先。',
                  ),
                ),
                const SizedBox(height: 12),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final labels = ['呼出菜单', '向上选择', '向下选择', '确认选择', '关闭菜单'];
                    return Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      children: List.generate(
                        labels.length,
                        (index) => SizedBox(
                          width: constraints.maxWidth < 380
                              ? constraints.maxWidth
                              : (constraints.maxWidth - 12) / 2,
                          child: _SettingsLabeledField(
                            label: context.l10n.text(labels[index]),
                            child: TextFormField(
                              key: Key('mpv-menu-shortcut-$index'),
                              controller: _draft.menuShortcutControllers[index],
                              contextMenuBuilder: buildClipboardHistoryMenu,
                              decoration: const InputDecoration(
                                border: OutlineInputBorder(),
                              ),
                              onChanged: (_) =>
                                  _draft.menuShortcutsChanged = true,
                              validator: (_) => _menuShortcutError(index),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
          SettingsGroupCard(
            key: const Key('audio-lyrics-settings'),
            icon: SPIcons.music,
            title: '歌词显示',
            description: '设置 MPV 窗口内歌词的动态显示和样式。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SPToggleTile(
                  title: const AppText('MPV 动态歌词'),
                  subtitle: const AppText(
                    '在 MPV 窗口中滚动显示音频歌词；逐字时间戳用于高亮，译文和罗马音按文件顺序显示',
                  ),
                  value: _audioDynamicLyricsEnabled,
                  onChanged: (value) =>
                      setState(() => _audioDynamicLyricsEnabled = value),
                ),
                const SizedBox(height: 12),
                _SettingsLabeledField(
                  label: context.l10n.text('歌词字体'),
                  child: TextFormField(
                    key: const Key('audio-lyrics-font-family'),
                    controller: _draft.audioLyricsFontFamilyController,
                    contextMenuBuilder: buildClipboardHistoryMenu,
                    decoration: InputDecoration(
                      helperText: context.l10n.text(
                        '填写 MPV 可用的字体名称；留空使用 Arial。',
                      ),
                      prefixIcon: const Icon(SPIcons.lyrics),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    const Expanded(child: AppText('歌词描边')),
                    Text(_draft.audioLyricsOutlineWidth.toStringAsFixed(1)),
                  ],
                ),
                Slider(
                  key: const Key('audio-lyrics-outline-width'),
                  min: 0,
                  max: PlayerConfig.maxAudioLyricsOutlineWidth,
                  divisions: 16,
                  label: _draft.audioLyricsOutlineWidth.toStringAsFixed(1),
                  value: _draft.audioLyricsOutlineWidth,
                  onChanged: (value) =>
                      setState(() => _draft.audioLyricsOutlineWidth = value),
                ),
                Row(
                  children: [
                    const Expanded(child: AppText('歌词透明度')),
                    Text('${(_draft.audioLyricsTransparency * 100).round()}%'),
                  ],
                ),
                Slider(
                  key: const Key('audio-lyrics-transparency'),
                  min: 0,
                  max: 1,
                  divisions: 20,
                  label: '${(_draft.audioLyricsTransparency * 100).round()}%',
                  value: _draft.audioLyricsTransparency,
                  onChanged: (value) =>
                      setState(() => _draft.audioLyricsTransparency = value),
                ),
              ],
            ),
          ),
        ],
      ),
    ],
  );

  Widget _buildMediaLibraryLimitField({
    required Key key,
    required TextEditingController controller,
    required String label,
    required String helperText,
    required IconData icon,
    required int maximum,
  }) => _SettingsLabeledField(
    label: label,
    child: TextFormField(
      key: key,
      controller: controller,
      keyboardType: TextInputType.number,
      contextMenuBuilder: buildClipboardHistoryMenu,
      decoration: InputDecoration(
        helperText: helperText,
        helperMaxLines: 3,
        suffixText: context.l10n.text('条'),
        prefixIcon: Icon(icon),
        border: const OutlineInputBorder(),
      ),
      validator: (value) => _validateNumber(
        value,
        min: MediaLibraryConfig.minItemLimit.toDouble(),
        max: maximum.toDouble(),
        unit: '条',
        integer: true,
      ),
    ),
  );

  Widget _buildMediaLibrarySettings() {
    final clearDisabled =
        _clearingMediaLibrary ||
        !_loaded ||
        _saving ||
        _resettingSettings ||
        _clearingCache ||
        _clearingLearningData;
    Widget cleanupButton({
      required Key key,
      required IconData icon,
      required String label,
      required _MediaLibraryCleanupTarget target,
    }) => OutlinedButton.icon(
      key: key,
      onPressed: clearDisabled
          ? null
          : () => _confirmAndClearMediaLibrary(target),
      icon: Icon(icon),
      label: AppText(label),
    );

    final sharingMode = _draft.mediaLibrarySharingMode;
    final networkShared =
        sharingMode == MediaLibrarySharingMode.networkShared ||
        sharingMode == MediaLibrarySharingMode.networkAndLocalShared;
    final localShared =
        sharingMode == MediaLibrarySharingMode.localShared ||
        sharingMode == MediaLibrarySharingMode.networkAndLocalShared;
    Widget sharingButton(
      String key,
      String label,
      bool selected,
      MediaLibrarySharingMode nextMode,
    ) {
      final action = _saving
          ? null
          : () => setState(() => _draft.mediaLibrarySharingMode = nextMode);
      return selected
          ? FilledButton(
              key: Key(key),
              onPressed: action,
              child: AppText(label),
            )
          : OutlinedButton(
              key: Key(key),
              onPressed: action,
              child: AppText(label),
            );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsGroupCard(
          icon: SPIcons.folderOpen,
          title: '来源共享范围',
          description: '决定各来源的记录共享范围，以及媒体中心可用的来源分组。',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    sharingButton(
                      'sharing-independent',
                      '各来源独立',
                      sharingMode == MediaLibrarySharingMode.independent,
                      MediaLibrarySharingMode.independent,
                    ),
                    sharingButton(
                      'sharing-network',
                      '网络存储共享',
                      networkShared,
                      networkShared
                          ? (localShared
                                ? MediaLibrarySharingMode.localShared
                                : MediaLibrarySharingMode.independent)
                          : (localShared
                                ? MediaLibrarySharingMode.networkAndLocalShared
                                : MediaLibrarySharingMode.networkShared),
                    ),
                    sharingButton(
                      'sharing-local',
                      '本地文件夹共享',
                      localShared,
                      localShared
                          ? (networkShared
                                ? MediaLibrarySharingMode.networkShared
                                : MediaLibrarySharingMode.independent)
                          : (networkShared
                                ? MediaLibrarySharingMode.networkAndLocalShared
                                : MediaLibrarySharingMode.localShared),
                    ),
                    sharingButton(
                      'sharing-all',
                      '全部来源共享',
                      sharingMode == MediaLibrarySharingMode.allShared,
                      MediaLibrarySharingMode.allShared,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        SettingsGroupCard(
          key: const Key('media-library-capacity-section'),
          icon: SPIcons.package,
          title: '记录数量',
          description: '数量按当前来源隔离；超过限制时优先淘汰最旧记录。',
          child: Column(
            children: [
              _buildFieldPair(
                _buildMediaLibraryLimitField(
                  key: const Key('media-library-favorites-limit-field'),
                  controller: _mediaLibraryFavoritesController,
                  label: '收藏数量上限',
                  icon: SPIcons.favorite,
                  helperText: context.l10n.format(
                    '影视作品收藏与旧版收藏分别计算，每个来源最多 {max} 条。',
                    {'max': MediaLibraryConfig.systemMaxFavoritesPerSource},
                  ),
                  maximum: MediaLibraryConfig.systemMaxFavoritesPerSource,
                ),
                _buildMediaLibraryLimitField(
                  key: const Key('media-library-continue-limit-field'),
                  controller: _mediaLibraryContinueController,
                  label: '继续播放显示上限',
                  icon: SPIcons.play,
                  helperText: context.l10n.format(
                    '影视库合计影片和光盘；旧版按视频、音频和 ISO 分计，最高 {max} 条。',
                    {'max': MediaLibraryConfig.systemMaxContinuePerLane},
                  ),
                  maximum: MediaLibraryConfig.systemMaxContinuePerLane,
                ),
              ),
              const SizedBox(height: 12),
              _buildFieldPair(
                _buildMediaLibraryLimitField(
                  key: const Key('media-library-recent-playback-limit-field'),
                  controller: _mediaLibraryRecentPlaybackController,
                  label: '最近播放保留上限',
                  icon: SPIcons.history,
                  helperText: context.l10n.format(
                    '视频、音频、ISO 各自计算；系统最高 {max} 条',
                    {'max': MediaLibraryConfig.systemMaxRecentPlaybackPerLane},
                  ),
                  maximum: MediaLibraryConfig.systemMaxRecentPlaybackPerLane,
                ),
                _buildMediaLibraryLimitField(
                  key: const Key(
                    'media-library-recent-directories-limit-field',
                  ),
                  controller: _mediaLibraryRecentDirectoriesController,
                  label: '最近目录保留上限',
                  icon: SPIcons.folderOpen,
                  helperText: context.l10n.format('用于旧媒体中心，每个来源最多 {max} 条。', {
                    'max':
                        MediaLibraryConfig.systemMaxRecentDirectoriesPerSource,
                  }),
                  maximum:
                      MediaLibraryConfig.systemMaxRecentDirectoriesPerSource,
                ),
              ),
              const SizedBox(height: 10),
              const Align(
                alignment: Alignment.centerLeft,
                child: AppText(
                  '降低上限并保存后会立即裁剪超出的旧记录；继续播放仅限制媒体中心显示数量，不改变底层播放进度。',
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        SettingsGroupCard(
          key: const Key('media-library-cleanup-section'),
          icon: SPIcons.erase,
          title: '记录清理',
          description: '清理范围包括所有来源的影视库和旧媒体中心记录。',
          child: Align(
            alignment: Alignment.centerLeft,
            child: Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                cleanupButton(
                  key: const Key('clear-media-library-favorites-button'),
                  icon: SPIcons.favorite,
                  label: '清空收藏',
                  target: _MediaLibraryCleanupTarget.favorites,
                ),
                cleanupButton(
                  key: const Key('clear-media-library-continue-button'),
                  icon: SPIcons.play,
                  label: '清空继续播放',
                  target: _MediaLibraryCleanupTarget.continuePlayback,
                ),
                cleanupButton(
                  key: const Key('clear-media-library-recent-button'),
                  icon: SPIcons.history,
                  label: '清空播放历史',
                  target: _MediaLibraryCleanupTarget.recentPlayback,
                ),
                cleanupButton(
                  key: const Key('clear-media-library-directories-button'),
                  icon: SPIcons.delete,
                  label: '清空目录历史',
                  target: _MediaLibraryCleanupTarget.recentDirectories,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildCachePage() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      VideoCacheSettingsCard(
        directoryController: _draft.videoCacheDirectoryController,
        defaultDirectory: context.read<AppState>().defaultVideoCacheDirectory,
        enabled: !_saving && !_resettingSettings,
        attachmentOptions: _draft.videoCacheAttachments,
        onAttachmentsChanged: (value) =>
            setState(() => _draft.videoCacheAttachments = value),
      ),
      const SizedBox(height: 16),
      SettingsColumns(
        children: [_buildCacheSettings(), _buildIntelligenceSettings()],
      ),
      const SizedBox(height: 16),
      _buildCacheExpirationSettings(),
      const SizedBox(height: 16),
      SettingsColumns(
        children: [
          _buildCacheCleanupSettings(),
          _buildLearningDataCleanupSettings(),
        ],
      ),
    ],
  );

  Widget _buildDiagnosticsSettings() {
    final snapshot = _diagnosticSnapshot;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsGroupCard(
          icon: SPIcons.checklist,
          title: '系统诊断',
          description: '逐项检查外部连接、播放器、数据目录、SQLite 和缓存。',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  FilledButton.icon(
                    key: const Key('run-diagnostics-button'),
                    onPressed:
                        _runningDiagnostics ||
                            _exportingDiagnostics ||
                            _repairingDatabases
                        ? null
                        : _runDiagnostics,
                    icon: _runningDiagnostics
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(SPIcons.play),
                    label: AppText(_runningDiagnostics ? '检查中…' : '运行诊断'),
                  ),
                  OutlinedButton.icon(
                    key: const Key('export-diagnostics-button'),
                    onPressed:
                        _exportingDiagnostics ||
                            _runningDiagnostics ||
                            _repairingDatabases
                        ? null
                        : _exportDiagnostics,
                    icon: const Icon(SPIcons.download),
                    label: AppText(_exportingDiagnostics ? '导出中…' : '导出脱敏诊断包'),
                  ),
                ],
              ),
              if (snapshot == null) ...[
                const SizedBox(height: 14),
                const AppText('尚未运行检查。导出时会自动执行一次。'),
              ] else ...[
                const SizedBox(height: 16),
                for (final item in snapshot.items) ...[
                  _DiagnosticResultRow(item: item),
                  if (item != snapshot.items.last) const Divider(height: 18),
                ],
              ],
            ],
          ),
        ),
        const SizedBox(height: 16),
        SettingsGroupCard(
          icon: SPIcons.hardDrive,
          title: '数据库维护',
          description: '只在完整性检查通过后创建一致性备份并重建索引。',
          child: Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              key: const Key('repair-databases-button'),
              onPressed:
                  _repairingDatabases ||
                      _runningDiagnostics ||
                      _exportingDiagnostics
                  ? null
                  : _repairDatabases,
              icon: const Icon(SPIcons.repair),
              label: AppText(_repairingDatabases ? '维护中…' : '创建备份并维护'),
            ),
          ),
        ),
        const SizedBox(height: 16),
        SettingsGroupCard(
          icon: SPIcons.shield,
          title: '诊断隐私说明',
          description: '诊断包用于排障，不复制原始配置和运行数据。',
          child: const AppText(
            '服务器 URL 仅导出来源和路径 SHA-256；密码、Token、Authorization、URL userinfo、查询参数与签名参数不会写入诊断包。迁移记录只保留版本、结果和备份文件名。',
          ),
        ),
      ],
    );
  }

  Widget _buildCacheSettings() {
    return SettingsGroupCard(
      key: const Key('cache-settings-section'),
      icon: SPIcons.hardDrive,
      title: '播放缓存',
      description: '根据媒体、内存和网络条件生成播放器缓存参数。',
      child: Column(
        children: [
          SPToggleTile(
            key: const Key('cache-enabled-switch'),
            title: const AppText('自动配置播放缓存'),
            subtitle: const AppText('关闭后不向播放器注入自动缓存参数'),
            value: _cacheEnabled,
            onChanged: (value) => setState(() => _cacheEnabled = value),
          ),
          _SettingsLabeledField(
            label: context.l10n.text('缓存模式'),
            child: SPDropdownButtonFormField<CachePolicyMode>(
              key: const Key('cache-mode-dropdown'),
              initialValue: _cacheMode,
              isExpanded: true,
              dropdownColor: _dropdownMenuColor,
              borderRadius: AppTheme.dropdownBorderRadius,
              decoration: InputDecoration(
                helperText: context.l10n.text(
                  '自动按媒体与网络估算；性能、节省与蓝光模式在基准上放大或收紧缓存',
                ),
                prefixIcon: const Icon(SPIcons.settings),
                border: OutlineInputBorder(),
              ),
              items: [
                for (final mode in CachePolicyMode.values)
                  DropdownMenuItem(value: mode, child: AppText(mode.label)),
              ],
              onChanged: !_cacheEnabled
                  ? null
                  : (mode) {
                      if (mode != null) setState(() => _cacheMode = mode);
                    },
            ),
          ),
          const SizedBox(height: 12),
          _buildFieldPair(
            _SettingsLabeledField(
              label: context.l10n.text('缓存内存预算'),
              child: TextFormField(
                key: const Key('cache-memory-ratio-field'),
                controller: _cacheMemoryRatioController,
                enabled: _cacheEnabled,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  helperText: context.l10n.text('可用内存的 5%～50%'),
                  suffixText: context.l10n.text('%'),
                  prefixIcon: const Icon(SPIcons.progress),
                  border: OutlineInputBorder(),
                ),
                validator: (value) =>
                    _validateNumber(value, min: 5, max: 50, unit: '%'),
              ),
            ),
            _SettingsLabeledField(
              label: context.l10n.text('目标缓存时长'),
              child: TextFormField(
                key: const Key('cache-base-secs-field'),
                controller: _cacheBaseSecsController,
                enabled: _cacheEnabled,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  helperText: context.l10n.text('策略目标时长'),
                  suffixText: context.l10n.text('秒'),
                  prefixIcon: const Icon(SPIcons.clock),
                  border: OutlineInputBorder(),
                ),
                validator: (value) => _validateNumber(
                  value,
                  min: CachePolicyConfig.minBaseCacheSecs.toDouble(),
                  max: CachePolicyConfig.maxBaseCacheSecs.toDouble(),
                  unit: '秒',
                  integer: true,
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          _buildFieldPair(
            _SettingsLabeledField(
              label: context.l10n.text('小文件完整缓存阈值'),
              child: TextFormField(
                key: const Key('cache-small-file-field'),
                controller: _cacheSmallFileController,
                enabled: _cacheEnabled,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  suffixText: context.l10n.text('MB'),
                  prefixIcon: const Icon(SPIcons.package),
                  border: OutlineInputBorder(),
                ),
                validator: (value) => _validateNumber(
                  value,
                  min: CachePolicyConfig.minSmallFileThresholdMB.toDouble(),
                  max: CachePolicyConfig.maxSmallFileThresholdMB.toDouble(),
                  unit: 'MB',
                  integer: true,
                ),
              ),
            ),
            _SettingsLabeledField(
              label: context.l10n.text('预估下行带宽（可留空）'),
              child: TextFormField(
                key: const Key('cache-bandwidth-field'),
                controller: _cacheBandwidthController,
                enabled: _cacheEnabled,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  suffixText: context.l10n.text('Mbps'),
                  prefixIcon: const Icon(SPIcons.network),
                  border: OutlineInputBorder(),
                ),
                validator: (value) => _validateNumber(
                  value,
                  min: 0.1,
                  max: 100000,
                  unit: 'Mbps',
                  allowEmpty: true,
                ),
              ),
            ),
          ),
          SPToggleTile(
            key: const Key('cache-override-user-args-switch'),
            title: const AppText('覆盖手动缓存参数'),
            subtitle: const AppText('开启后自动策略优先于播放器模板中的手动缓存参数。'),
            value: _overrideUserCacheArgs,
            onChanged: !_cacheEnabled
                ? null
                : (value) => setState(() => _overrideUserCacheArgs = value),
          ),
        ],
      ),
    );
  }

  Widget _buildCacheExpirationSettings() {
    return SettingsGroupCard(
      key: const Key('cache-expiration-settings-section'),
      icon: SPIcons.stopwatch,
      title: '缓存保留期限',
      description: '设置目录刷新间隔，以及缓存、播放历史和进度的保留期限。',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildFieldPair(
            _SettingsLabeledField(
              label: context.l10n.text('目录刷新间隔'),
              child: TextFormField(
                key: const Key('directory-freshness-minutes-field'),
                controller: _directoryFreshnessController,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  helperText: context.l10n.text('超过后先显示旧快照并后台刷新'),
                  suffixText: context.l10n.text('分钟'),
                  prefixIcon: const Icon(SPIcons.refresh),
                  border: OutlineInputBorder(),
                ),
                validator: (value) => _validateNumber(
                  value,
                  min: CacheExpirationConfig.minMinutes.toDouble(),
                  max: CacheExpirationConfig.maxMinutes.toDouble(),
                  unit: '分钟',
                  integer: true,
                ),
              ),
            ),
            _SettingsLabeledField(
              label: context.l10n.text('滚动位置保留时间'),
              child: TextFormField(
                key: const Key('directory-scroll-retention-minutes-field'),
                controller: _directoryScrollRetentionController,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  helperText: context.l10n.text('长时间未打开的目录不再恢复位置'),
                  suffixText: context.l10n.text('分钟'),
                  prefixIcon: const Icon(SPIcons.history),
                  border: OutlineInputBorder(),
                ),
                validator: (value) => _validateNumber(
                  value,
                  min: CacheExpirationConfig.minMinutes.toDouble(),
                  max: CacheExpirationConfig.maxMinutes.toDouble(),
                  unit: '分钟',
                  integer: true,
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          _buildFieldPair(
            _SettingsLabeledField(
              label: context.l10n.text('目录快照保留期限'),
              child: TextFormField(
                key: const Key('directory-retention-days-field'),
                controller: _directoryRetentionController,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  helperText: context.l10n.text('按最后访问时间清理 Hive 快照'),
                  suffixText: context.l10n.text('天'),
                  prefixIcon: const Icon(SPIcons.folder),
                  border: OutlineInputBorder(),
                ),
                validator: (value) => _validateNumber(
                  value,
                  min: CacheExpirationConfig.minDays.toDouble(),
                  max: CacheExpirationConfig.maxDays.toDouble(),
                  unit: '天',
                  integer: true,
                ),
              ),
            ),
            _SettingsLabeledField(
              label: context.l10n.text('播放记录与进度保留期限'),
              child: TextFormField(
                key: const Key('playback-retention-days-field'),
                controller: _playbackRetentionController,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  helperText: context.l10n.text('同时作用于进度、历史和 MPV 恢复文件'),
                  suffixText: context.l10n.text('天'),
                  prefixIcon: const Icon(SPIcons.play),
                  border: OutlineInputBorder(),
                ),
                validator: (value) => _validateNumber(
                  value,
                  min: CacheExpirationConfig.minDays.toDouble(),
                  max: CacheExpirationConfig.maxDays.toDouble(),
                  unit: '天',
                  integer: true,
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          _buildFieldPair(
            _SettingsLabeledField(
              label: context.l10n.text('媒体信息缓存保留期限'),
              child: TextFormField(
                key: const Key('media-metadata-retention-days-field'),
                controller: _mediaMetadataRetentionController,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  helperText: context.l10n.text('适用于文件大小、时长、码率和资源验证器缓存'),
                  suffixText: context.l10n.text('天'),
                  prefixIcon: const Icon(SPIcons.document),
                  border: OutlineInputBorder(),
                ),
                validator: (value) => _validateNumber(
                  value,
                  min: CacheExpirationConfig.minDays.toDouble(),
                  max: CacheExpirationConfig.maxDays.toDouble(),
                  unit: '天',
                  integer: true,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildIntelligenceSettings() {
    return SettingsGroupCard(
      key: const Key('cache-intelligence-settings-section'),
      icon: SPIcons.sparkle,
      title: '智能缓存',
      description: '使用本机匿名聚合数据，在安全边界内修正缓存目标。',
      child: Column(
        children: [
          SPToggleTile(
            key: const Key('cache-intelligence-enabled-switch'),
            title: const AppText('本地缓存学习'),
            subtitle: const AppText('仅使用本机聚合数据，不上传媒体地址或播放记录'),
            value: _intelligenceEnabled,
            onChanged: (value) => setState(() => _intelligenceEnabled = value),
          ),
          SPToggleTile(
            key: const Key('cache-intelligence-apply-switch'),
            title: const AppText('应用学习结果'),
            subtitle: AppText(switch ((
              _intelligenceEnabled,
              _applyIntelligence,
            )) {
              (true, true) => '在安全范围内调整缓存目标，遵守内存预算，样本不足时沿用原策略。',
              (false, true) => '建议会在安全边界内修正缓存目标',
              (_, false) => '影子模式：只学习和记录建议，不改变原策略',
            }),
            value: _applyIntelligence,
            onChanged: !_intelligenceEnabled
                ? null
                : (value) => setState(() => _applyIntelligence = value),
          ),
          SPToggleTile(
            title: const AppText('历史码率预测'),
            subtitle: const AppText('按历史实测码率修正缓存目标'),
            value: _bitratePredictionEnabled,
            onChanged: !_intelligenceEnabled
                ? null
                : (value) => setState(() => _bitratePredictionEnabled = value),
          ),
          SPToggleTile(
            title: const AppText('不同存储类型优化'),
            subtitle: const AppText('为本地、WebDAV 与 SMB 分别调整缓存参数'),
            value: _storageOptimizationEnabled,
            onChanged: !_intelligenceEnabled
                ? null
                : (value) =>
                      setState(() => _storageOptimizationEnabled = value),
          ),
          SPToggleTile(
            title: const AppText('用户缓存习惯学习'),
            subtitle: const AppText('记录本机缓存命中情况用于后续建议'),
            value: _habitLearningEnabled,
            onChanged: !_intelligenceEnabled
                ? null
                : (value) => setState(() => _habitLearningEnabled = value),
          ),
          const SizedBox(height: 8),
          _buildFieldPair(
            _SettingsLabeledField(
              label: context.l10n.text('最小有效样本数'),
              child: TextFormField(
                key: const Key('cache-intelligence-min-samples-field'),
                controller: _intelligenceMinSamplesController,
                enabled: _intelligenceEnabled,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  helperText: context.l10n.text('达到数量后历史画像才影响策略'),
                  prefixIcon: const Icon(SPIcons.checklist),
                  border: OutlineInputBorder(),
                ),
                validator: (value) => _validateNumber(
                  value,
                  min: CacheIntelligenceConfig.minMinSamples.toDouble(),
                  max: CacheIntelligenceConfig.maxMinSamples.toDouble(),
                  unit: '个',
                  integer: true,
                ),
              ),
            ),
            _SettingsLabeledField(
              label: context.l10n.text('最大策略修正比例'),
              child: TextFormField(
                key: const Key('cache-intelligence-max-adjustment-field'),
                controller: _intelligenceMaxAdjustmentController,
                enabled: _intelligenceEnabled,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  helperText: context.l10n.text('相对基础缓存时间的调整上限'),
                  suffixText: context.l10n.text('%'),
                  prefixIcon: const Icon(SPIcons.sparkle),
                  border: OutlineInputBorder(),
                ),
                validator: (value) => _validateNumber(
                  value,
                  min: CacheIntelligenceConfig.minMaxAdjustmentRatio * 100,
                  max: CacheIntelligenceConfig.maxMaxAdjustmentRatio * 100,
                  unit: '%',
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCacheCleanupSettings() {
    final errorColor = Theme.of(context).colorScheme.error;
    final appState = context.read<AppState>();
    final enabled =
        _loaded &&
        !_saving &&
        !_resettingSettings &&
        !_clearingCache &&
        !_clearingLearningData &&
        !_clearingMediaLibrary &&
        appState.canClearCache;
    const labels = {
      CacheCleanupScope.all: '全部清理',
      CacheCleanupScope.directory: '清理目录缓存',
      CacheCleanupScope.metadata: '清理元数据与图片',
      CacheCleanupScope.playback: '清理播放进度',
      CacheCleanupScope.temporary: '清理临时文件',
    };
    return SettingsGroupCard(
      key: const Key('cache-cleanup-settings-section'),
      icon: SPIcons.delete,
      title: '缓存文件清理',
      description: '按类别清理缓存与播放进度，已下载的离线视频会保留。',
      child: Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          for (final scope in CacheCleanupScope.values)
            OutlinedButton.icon(
              key: Key(
                scope == CacheCleanupScope.all
                    ? 'clear-cache-button'
                    : 'clear-${scope.name}-cache-button',
              ),
              onPressed: enabled ? () => _confirmAndClearCache(scope) : null,
              style: OutlinedButton.styleFrom(foregroundColor: errorColor),
              icon: _clearingCache
                  ? const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(SPIcons.delete),
              label: AppText(_clearingCache ? '正在清理…' : labels[scope]!),
            ),
        ],
      ),
    );
  }

  Widget _buildLearningDataCleanupSettings() {
    final errorColor = Theme.of(context).colorScheme.error;
    final appState = context.read<AppState>();
    return SettingsGroupCard(
      key: const Key('learning-data-cleanup-settings-section'),
      icon: SPIcons.idea,
      title: '缓存学习数据',
      description: '清除智能缓存积累的学习数据。',
      child: Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          key: const Key('clear-learning-data-button'),
          onPressed:
              !_loaded ||
                  _saving ||
                  _resettingSettings ||
                  _clearingCache ||
                  _clearingLearningData ||
                  _clearingMediaLibrary ||
                  !appState.canClearLearningData
              ? null
              : _confirmAndClearLearningData,
          style: OutlinedButton.styleFrom(foregroundColor: errorColor),
          icon: _clearingLearningData
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(SPIcons.idea),
          label: AppText(_clearingLearningData ? '正在清理…' : '清理学习数据'),
        ),
      ),
    );
  }

  Future<void> _openGlobalBackground(BuildContext context) async {
    final FilmCatalogController catalog;
    try {
      catalog = await context.read<AppState>().getFilmCatalog();
    } on Exception catch (error) {
      debugPrint(
        'Failed to load film catalog (error-type=${error.runtimeType})',
      );
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SPNotice(content: AppText('影视目录库操作失败')));
      }
      return;
    }
    if (context.mounted) await showFilmArtworkPicker(context, catalog);
  }

  Widget _buildAppearanceSettings() {
    return Consumer<AppearanceController>(
      builder: (context, appearanceController, child) => _observeSectionBuild(
        SettingsSection.appearance,
        _buildAppearanceSettingsContent(context, appearanceController),
      ),
    );
  }

  Widget _buildAppearanceSettingsContent(
    BuildContext context,
    AppearanceController appearanceController,
  ) {
    final glassSelected = _interfaceStyle == InterfaceStyle.glass;
    final opacityPercent = (_glassOpacity * 100).round();
    const weightLabels = ['更细', '较细', '默认', '较粗', '更粗'];
    String weightLabel(double value) => context.l10n.text(
      weightLabels[value.round() - AppearanceConfig.minFontWeightOffset],
    );
    final capabilities = appearanceController.capabilities;
    final result = appearanceController.lastResult;
    final capabilityError = appearanceController.capabilityError;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsGroupCard(
          icon: SPIcons.layers,
          title: '主题与背景',
          description: '默认样式为不透明界面；Windows 材质使用 Acrylic 或 Mica 背景。',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: SegmentedButton<InterfaceStyle>(
                  key: const Key('interface-style-selector'),
                  segments: const [
                    ButtonSegment(
                      value: InterfaceStyle.classic,
                      icon: Icon(SPIcons.square),
                      label: AppText('默认'),
                    ),
                    ButtonSegment(
                      value: InterfaceStyle.glass,
                      icon: Icon(SPIcons.blur),
                      label: AppText('Windows 材质'),
                    ),
                  ],
                  selected: {_interfaceStyle},
                  onSelectionChanged: (selection) {
                    if (selection.isNotEmpty) {
                      setState(() => _interfaceStyle = selection.first);
                    }
                  },
                ),
              ),
              const Divider(height: 24),
              const AppText('背景应用于整个界面，可选择本地图片或已缓存封面；默认跟随软件界面样式'),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  key: const Key('global-background-button'),
                  onPressed: () => _openGlobalBackground(context),
                  child: const AppText('设置全局背景'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        SettingsColumns(
          children: [
            SettingsGroupCard(
              icon: SPIcons.font,
              title: '字体与强调色',
              description: '调整界面字体、字重和主要交互控件的颜色。',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SPFontPicker(
                    selectedFamily: _interfaceFontFamily,
                    onChanged: (family) =>
                        setState(() => _interfaceFontFamily = family),
                  ),
                  const SizedBox(height: 6),
                  AppText(
                    '保存后应用于软件界面；缺少字形时由系统字体补齐。',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      const Expanded(child: AppText('字体粗细')),
                      Text(
                        weightLabel(
                          _draft.interfaceFontWeightOffset.toDouble(),
                        ),
                        style: Theme.of(context).textTheme.labelLarge,
                      ),
                    ],
                  ),
                  Semantics(
                    label: context.l10n.text('字体粗细'),
                    child: Slider(
                      key: const Key('interface-font-weight-slider'),
                      min: AppearanceConfig.minFontWeightOffset.toDouble(),
                      max: AppearanceConfig.maxFontWeightOffset.toDouble(),
                      divisions:
                          AppearanceConfig.maxFontWeightOffset -
                          AppearanceConfig.minFontWeightOffset,
                      value: _draft.interfaceFontWeightOffset.toDouble(),
                      label: weightLabel(
                        _draft.interfaceFontWeightOffset.toDouble(),
                      ),
                      semanticFormatterCallback: weightLabel,
                      onChanged: (value) => _mutateAppearanceSection(
                        () => _draft.interfaceFontWeightOffset = value.round(),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  SPDropdownButtonFormField<int>(
                    key: const Key('accent-color-selector'),
                    initialValue: _draft.accentColor,
                    decoration: InputDecoration(
                      labelText: context.l10n.text('强调色'),
                      helperText: context.l10n.text('用于主按钮、选中态与滑块的强调色'),
                    ),
                    items: [
                      for (final preset in AccentColorPreset.values)
                        DropdownMenuItem(
                          value: preset.argb,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 16,
                                height: 16,
                                decoration: BoxDecoration(
                                  color: Color(preset.argb),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.outline,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              AppText(preset.label),
                            ],
                          ),
                        ),
                      if (!AccentColorPreset.values.any(
                        (preset) => preset.argb == _draft.accentColor,
                      ))
                        DropdownMenuItem(
                          value: _draft.accentColor,
                          child: const AppText('自定义颜色'),
                        ),
                    ],
                    onChanged: (value) {
                      if (value != null) {
                        setState(() => _draft.accentColor = value);
                      }
                    },
                  ),
                ],
              ),
            ),
            SettingsGroupCard(
              icon: SPIcons.color,
              title: '窗口材质',
              description: '参数在保存时应用，拖动滑块不会刷新窗口特效。',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AppText(
                    '材质类型',
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: SegmentedButton<WindowMaterialPreference>(
                      key: const Key('window-material-selector'),
                      segments: const [
                        ButtonSegment(
                          value: WindowMaterialPreference.automatic,
                          icon: Icon(SPIcons.sparkle),
                          label: AppText('自动'),
                        ),
                        ButtonSegment(
                          value: WindowMaterialPreference.acrylic,
                          icon: Icon(SPIcons.blur),
                          label: AppText('Acrylic'),
                        ),
                        ButtonSegment(
                          value: WindowMaterialPreference.mica,
                          icon: Icon(SPIcons.design),
                          label: AppText('Mica'),
                        ),
                      ],
                      selected: {_windowMaterial},
                      onSelectionChanged: glassSelected
                          ? (selection) {
                              if (selection.isNotEmpty) {
                                setState(
                                  () => _windowMaterial = selection.first,
                                );
                              }
                            }
                          : null,
                    ),
                  ),
                  const SizedBox(height: 8),
                  AppText(
                    _windowMaterialDescription(capabilities),
                    key: const Key('window-material-description'),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Row(
                    children: [
                      const Expanded(child: AppText('界面背景不透明度')),
                      AppText(
                        '$opacityPercent%',
                        key: const Key('glass-opacity-value'),
                        style: Theme.of(context).textTheme.labelLarge,
                      ),
                    ],
                  ),
                  Slider(
                    key: const Key('glass-opacity-slider'),
                    min: AppearanceConfig.minGlassOpacity,
                    max: AppearanceConfig.maxGlassOpacity,
                    divisions: 35,
                    label: '$opacityPercent%',
                    value: _glassOpacity,
                    onChanged: glassSelected
                        ? (value) => _mutateAppearanceSection(
                            () => _glassOpacity = value,
                          )
                        : null,
                  ),
                  AppText(
                    glassSelected
                        ? '数值越低，系统材质越明显；最低值已限制以保证文字对比度。'
                        : '选择“Windows 材质”后可调整。',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        SettingsGroupCard(
          key: const Key('windows-appearance-capabilities-section'),
          icon: SPIcons.diagnostic,
          title: '材质兼容性',
          description: '只读取系统能力与窗口实际材质，用于说明磨砂效果是否生效。',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _AppearanceStatusRow(
                label: '系统版本',
                value: capabilities.isDetected && capabilities.platformSupported
                    ? context.l10n
                          .format('Windows {major}.{minor}（内部版本 {build}）', {
                            'major': capabilities.versionMajor,
                            'minor': capabilities.versionMinor,
                            'build': capabilities.buildNumber,
                          })
                    : capabilities.windowsVersionLabel,
              ),
              const SizedBox(height: 10),
              _AppearanceStatusRow(
                label: '辅助显示',
                value: capabilities.isDetected && capabilities.platformSupported
                    ? context.l10n
                          .format('透明效果：{transparency} · 高对比度：{contrast}', {
                            'transparency': context.l10n.text(
                              capabilities.transparencyEnabled ? '已开启' : '已关闭',
                            ),
                            'contrast': context.l10n.text(
                              capabilities.highContrast ? '已开启' : '未开启',
                            ),
                          })
                    : capabilities.transparencyStatusLabel,
              ),
              const SizedBox(height: 10),
              _AppearanceStatusRow(
                label: '支持材质',
                value: capabilities.supportedMaterialsLabel,
              ),
              const SizedBox(height: 10),
              _AppearanceStatusRow(
                label: '实际材质',
                value: result?.actualEffectLabel ?? '尚未应用',
                valueKey: const Key('actual-window-backdrop-value'),
              ),
              const SizedBox(height: 12),
              AppText(
                capabilityError ??
                    (result?.isDegraded == true
                        ? result!.degradation.message
                        : capabilities.availabilityLabel),
                key: const Key('window-appearance-capability-summary'),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: capabilityError != null || result?.isDegraded == true
                      ? Theme.of(context).colorScheme.tertiary
                      : Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  key: const Key('refresh-window-capabilities-button'),
                  onPressed: appearanceController.checkingCapabilities
                      ? null
                      : appearanceController.refreshCapabilities,
                  icon: appearanceController.checkingCapabilities
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(SPIcons.refresh, size: 20),
                  label: AppText(
                    appearanceController.checkingCapabilities
                        ? '正在检测…'
                        : '重新检测',
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  String _windowMaterialDescription(
    WindowAppearanceCapabilities capabilities,
  ) => switch (_windowMaterial) {
    WindowMaterialPreference.automatic =>
      capabilities.supportsMica
          ? '由 Windows 自动选择，当前系统优先使用低透视的 Mica。'
          : '由 Windows 自动选择，当前系统将使用带背景模糊的 Acrylic。',
    WindowMaterialPreference.acrylic => 'Acrylic 是带背景模糊与透视的半透明材质，呈现更明显的磨砂效果。',
    WindowMaterialPreference.mica =>
      capabilities.supportsMica
          ? 'Mica 从桌面背景取色形成低透视表面，不等同于 Acrylic 磨砂玻璃。'
          : '当前系统不支持 Mica，保存后会自动回退到 Acrylic。',
  };

  Widget _buildGeneralSettings() {
    final errorColor = Theme.of(context).colorScheme.error;
    final updates = context.read<AppUpdateService?>();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (updates != null) ...[
          AppUpdateSettingsCard(service: updates),
          const SizedBox(height: 16),
        ],
        SettingsGroupCard(
          key: const Key('language-settings-section'),
          icon: SPIcons.language,
          title: '语言',
          description: '选择软件使用的显示语言；保存全部配置后立即切换。',
          child: _SettingsLabeledField(
            label: context.l10n.text('界面语言'),
            child: SPDropdownButtonFormField<AppLanguage>(
              key: const Key('app-language-field'),
              initialValue: _language,
              dropdownColor: _dropdownMenuColor,
              borderRadius: AppTheme.dropdownBorderRadius,
              decoration: InputDecoration(
                prefixIcon: const Icon(SPIcons.language),
                border: const OutlineInputBorder(),
              ),
              items: [
                for (final language in AppLanguage.values)
                  DropdownMenuItem(
                    value: language,
                    child: AppText(language.nativeLabel),
                  ),
              ],
              onChanged: (language) {
                if (language != null) setState(() => _language = language);
              },
            ),
          ),
        ),
        const SizedBox(height: 16),
        if (Platform.isWindows) ...[
          SettingsGroupCard(
            icon: Icons.desktop_windows_outlined,
            title: '窗口行为',
            description: '设置主窗口关闭按钮的行为。',
            child: SPToggleTile(
              key: const Key('tray-mode-switch'),
              title: const AppText('托盘模式'),
              subtitle: const AppText('点击标题栏或任务栏缩略图的叉号时收起窗口，并在后台继续运行。'),
              value: _draft.trayModeEnabled,
              onChanged: _saving || _resettingSettings
                  ? null
                  : (value) => setState(() => _draft.trayModeEnabled = value),
            ),
          ),
          const SizedBox(height: 16),
        ],
        SettingsGroupCard(
          icon: SPIcons.folderOpen,
          title: '文件浏览',
          description: '设置文件列表的显示、排序和目录位置记忆。',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SPToggleTile(
                key: const Key('hidden-extensions-enabled-switch'),
                title: const AppText('按后缀隐藏文件'),
                subtitle: const AppText('关闭后停止过滤，但保留并允许编辑下方后缀内容'),
                value: _hiddenExtensionsEnabled,
                onChanged: (value) =>
                    setState(() => _hiddenExtensionsEnabled = value),
              ),
              const SizedBox(height: 4),
              _SettingsLabeledField(
                label: context.l10n.text('隐藏的文件后缀'),
                child: TextFormField(
                  key: const Key('hidden-extensions-field'),
                  controller: _hiddenExtensionsController,
                  contextMenuBuilder: buildClipboardHistoryMenu,
                  decoration: InputDecoration(
                    helperText: context.l10n.text(
                      '格式：.ass, .mkv（必须使用英文逗号）；后台引用与字幕加载不受影响。',
                    ),
                    prefixIcon: Icon(SPIcons.hide),
                    border: OutlineInputBorder(),
                  ),
                  validator: (value) {
                    try {
                      parseHiddenExtensions(value ?? '');
                      return null;
                    } on FormatException catch (error) {
                      return context.l10n.text(error.message);
                    }
                  },
                ),
              ),
              const SizedBox(height: 12),
              _buildFieldPair(
                _SettingsLabeledField(
                  label: context.l10n.text('默认排序'),
                  child: SPDropdownButtonFormField<FileSortMode>(
                    key: const Key('default-sort-mode-field'),
                    initialValue: _defaultSortMode,
                    dropdownColor: _dropdownMenuColor,
                    borderRadius: AppTheme.dropdownBorderRadius,
                    decoration: InputDecoration(
                      prefixIcon: Icon(SPIcons.sort),
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      for (final mode in FileSortMode.values)
                        DropdownMenuItem(
                          value: mode,
                          child: AppText(mode.label),
                        ),
                    ],
                    onChanged: (mode) {
                      if (mode != null) setState(() => _defaultSortMode = mode);
                    },
                  ),
                ),
                _SettingsLabeledField(
                  label: context.l10n.text('排序方向'),
                  child: SPDropdownButtonFormField<FileSortDirection>(
                    key: const Key('default-sort-direction-field'),
                    initialValue: _defaultSortDirection,
                    dropdownColor: _dropdownMenuColor,
                    borderRadius: AppTheme.dropdownBorderRadius,
                    decoration: InputDecoration(
                      prefixIcon: Icon(SPIcons.swapVertical),
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      for (final direction in FileSortDirection.values)
                        DropdownMenuItem(
                          value: direction,
                          child: AppText(direction.label),
                        ),
                    ],
                    onChanged: (direction) {
                      if (direction != null) {
                        setState(() => _defaultSortDirection = direction);
                      }
                    },
                  ),
                ),
              ),
              const Divider(height: 24),
              AppText('目录位置记忆', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: SegmentedButton<DirectoryMemoryMode>(
                  key: const Key('directory-memory-mode'),
                  segments: const [
                    ButtonSegment(
                      value: DirectoryMemoryMode.temporary,
                      label: AppText('仅本次运行'),
                    ),
                    ButtonSegment(
                      value: DirectoryMemoryMode.persistent,
                      label: AppText('跨次保留'),
                    ),
                  ],
                  selected: {_draft.directoryMemoryMode},
                  onSelectionChanged: (selection) {
                    if (selection.isNotEmpty) {
                      setState(
                        () => _draft.directoryMemoryMode = selection.first,
                      );
                    }
                  },
                ),
              ),
              const SizedBox(height: 6),
              AppText(
                '选择是否在下次启动时恢复上次浏览的目录。',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        SettingsGroupCard(
          key: const Key('settings-maintenance-section'),
          icon: SPIcons.restore,
          title: '配置管理',
          description: '仅重置用户设置，不清理缓存或中断当前会话。',
          child: Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              key: const Key('reset-settings-button'),
              onPressed:
                  !_loaded ||
                      _saving ||
                      _resettingSettings ||
                      _clearingCache ||
                      _clearingLearningData ||
                      _clearingMediaLibrary
                  ? null
                  : _confirmAndResetSettings,
              style: OutlinedButton.styleFrom(foregroundColor: errorColor),
              icon: _resettingSettings
                  ? const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(SPIcons.restore),
              label: AppText(_resettingSettings ? '正在重置…' : '重置全部设置'),
            ),
          ),
        ),
        if (Platform.isWindows) ...[
          const SizedBox(height: 16),
          SettingsGroupCard(
            key: const Key('mcp-settings-section'),
            icon: Icons.shield_outlined,
            title: 'MCP 自主权限',
            description: '控制 MCP 写入前何时确认，高风险及独占操作始终需要确认。',
            child: _SettingsLabeledField(
              label: context.l10n.text('权限级别'),
              child: SPDropdownButtonFormField<McpAutonomyLevel>(
                key: const Key('mcp-autonomy-level-field'),
                initialValue: _draft.mcpAutonomyLevel,
                dropdownColor: _dropdownMenuColor,
                borderRadius: AppTheme.dropdownBorderRadius,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  helperText: context.l10n.text(
                    switch (_draft.mcpAutonomyLevel) {
                      McpAutonomyLevel.balanced => '低风险写入自动执行，重要批量修改需要确认。',
                      McpAutonomyLevel.confirmAllWrites => '所有写入在执行前均需要确认。',
                      McpAutonomyLevel.high => '明确要求的低风险写入与重要批量修改可自动执行。',
                      null => '已保存的权限值无效。选择一个选项后保存，以恢复 MCP 写入权限判断。',
                    },
                  ),
                  helperMaxLines: 3,
                ),
                items: const [
                  DropdownMenuItem(
                    value: McpAutonomyLevel.balanced,
                    child: AppText('分级授权'),
                  ),
                  DropdownMenuItem(
                    value: McpAutonomyLevel.confirmAllWrites,
                    child: AppText('所有写入均确认'),
                  ),
                  DropdownMenuItem(
                    value: McpAutonomyLevel.high,
                    child: AppText('高自主执行'),
                  ),
                ],
                onChanged: _saving || _resettingSettings
                    ? null
                    : (level) =>
                          setState(() => _draft.mcpAutonomyLevel = level),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildFieldPair(Widget first, [Widget? second]) => LayoutBuilder(
    builder: (context, constraints) {
      final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final width = constraints.maxWidth >= 620 * scale
          ? (constraints.maxWidth - 12) / 2
          : constraints.maxWidth;
      return Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          SizedBox(width: width, child: first),
          if (second != null) SizedBox(width: width, child: second),
        ],
      );
    },
  );

  Widget _buildNavigationBar(
    BuildContext context,
    List<_SettingsSectionDefinition> sections,
  ) => Padding(
    padding: const EdgeInsets.fromLTRB(
      AppTheme.pageInset,
      12,
      AppTheme.pageInset,
      0,
    ),
    child: SPControlBar(
      key: const Key('settings-navigation-bar'),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: AppTheme.controlBarMaxWidth,
          ),
          child: DirectoryScrollView(
            hideScrollbar: true,
            scrollDirection: Axis.horizontal,
            builder: (controller) => LayoutBuilder(
              builder: (context, constraints) {
                final geometry = (
                  constraints.maxWidth,
                  MediaQuery.textScalerOf(context),
                  Localizations.localeOf(context),
                );
                return SingleChildScrollView(
                  controller: controller,
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var index = 0; index < sections.length; index++) ...[
                        _SettingsNavigationButton(
                          key: Key(
                            'settings-section-${sections[index].section.name}',
                          ),
                          geometry: geometry,
                          definition: sections[index],
                          selected: sections[index].section == _selectedSection,
                          onTap: () => _selectSection(sections[index].section),
                        ),
                        if (index != sections.length - 1)
                          const SizedBox(width: 8),
                      ],
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    ),
  );

  Widget _buildPageShell(_SettingsSectionDefinition definition) {
    final scrollController = _pageScrollControllers[definition.section]!;
    final formKey = _formKeys[definition.section]!;
    final content = definition.builder();
    return SettingsCategoryForm(
      sectionName: definition.section.name,
      formKey: formKey,
      scrollController: scrollController,
      content: content,
    );
  }

  @override
  Widget build(BuildContext context) {
    final sections = _buildSections();
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(
        inputDecorationTheme: theme.inputDecorationTheme.copyWith(
          helperMaxLines: 4,
          errorMaxLines: 4,
        ),
        listTileTheme: theme.listTileTheme.copyWith(
          dense: true,
          visualDensity: const VisualDensity(vertical: -2),
        ),
      ),
      child: Scaffold(
        appBar: AppBar(
          toolbarHeight: 48,
          title: const AppText('设置'),
          actions: [
            IconButton(
              tooltip: context.l10n.text('从配置文件重新加载'),
              onPressed:
                  !_loaded ||
                      _saving ||
                      _resettingSettings ||
                      _clearingMediaLibrary
                  ? null
                  : _reloadConfig,
              icon: const Icon(SPIcons.refresh),
            ),
            Padding(
              padding: const EdgeInsets.only(left: 4, right: 10),
              child: SPButton(
                controlKey: const Key('save-settings-button'),
                kind: SPButtonKind.primary,
                onPressed:
                    !_loaded ||
                        _saving ||
                        _resettingSettings ||
                        _clearingMediaLibrary
                    ? null
                    : _save,
                icon: _saving
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : SPGlyph(
                        0xE74E,
                        size: 18,
                        color: theme.colorScheme.onPrimary,
                      ),
                label: Tooltip(
                  message: context.l10n.text(_saving ? '保存中…' : '保存全部配置'),
                  child:
                      MediaQuery.sizeOf(context).width < 900 &&
                          MediaQuery.textScalerOf(context).scale(14) > 21
                      ? const SizedBox.shrink()
                      : AppText(_saving ? '保存中…' : '保存全部配置'),
                ),
              ),
            ),
          ],
        ),
        body: !_loaded
            ? const Center(child: CircularProgressIndicator())
            : Column(
                children: [
                  _buildNavigationBar(context, sections),
                  Expanded(
                    child: StreamPathSectionSwitcher<SettingsSection>(
                      selected: _selectedSection,
                      order: SettingsSection.values,
                      animate: _animateSectionChanges,
                      shellBuilder: (context, section) =>
                          const SizedBox.expand(),
                      contentBuilder: (context, section) => _buildPageShell(
                        sections.firstWhere((item) => item.section == section),
                      ),
                      onSettled: (section) {
                        if (section == SettingsSection.server) {
                          unawaited(_refreshOpenListIndexProgress());
                        }
                      },
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class _DiagnosticResultRow extends StatelessWidget {
  const _DiagnosticResultRow({required this.item});

  final DiagnosticItem item;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, color) = switch (item.status) {
      DiagnosticStatus.passed => (SPIcons.completed, scheme.primary),
      DiagnosticStatus.warning => (SPIcons.warning, scheme.tertiary),
      DiagnosticStatus.failed => (SPIcons.error, scheme.error),
      DiagnosticStatus.skipped => (SPIcons.blocked, scheme.outline),
    };
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: color, size: 20),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AppText(
                item.label,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  fontWeight: AppTheme.fontWeight(context, FontWeight.w600),
                ),
              ),
              const SizedBox(height: 2),
              AppText(
                item.summary,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SettingsLabeledField extends StatelessWidget {
  const _SettingsLabeledField({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 4),
          child: ExcludeSemantics(
            child: AppText(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                fontSize: 13,
                fontWeight: AppTheme.fontWeight(context, FontWeight.w600),
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
        Semantics(label: context.l10n.text(label), child: child),
      ],
    );
  }
}

class _SettingsSectionBuildProbe extends StatelessWidget {
  const _SettingsSectionBuildProbe({
    required this.section,
    required this.onBuild,
    required this.child,
  });

  final SettingsSection section;
  final ValueChanged<SettingsSection>? onBuild;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    onBuild?.call(section);
    return child;
  }
}

class _SettingsNavigationButton extends StatefulWidget {
  const _SettingsNavigationButton({
    super.key,
    required this.geometry,
    required this.definition,
    required this.selected,
    required this.onTap,
  });

  final (double, TextScaler, Locale) geometry;
  final _SettingsSectionDefinition definition;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_SettingsNavigationButton> createState() =>
      _SettingsNavigationButtonState();
}

class _SettingsNavigationButtonState extends State<_SettingsNavigationButton> {
  @override
  void initState() {
    super.initState();
    if (widget.selected) _revealSelection();
  }

  @override
  void didUpdateWidget(_SettingsNavigationButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected &&
        (!oldWidget.selected || oldWidget.geometry != widget.geometry)) {
      _revealSelection();
    }
  }

  void _revealSelection() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.selected) return;
      final position = Scrollable.of(context).position;
      final button = context.findRenderObject()! as RenderBox;
      if (button.size.width > position.viewportDimension) {
        position.ensureVisible(button);
        return;
      }
      position.ensureVisible(
        button,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
      position.ensureVisible(
        button,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final selected = widget.selected;
    final definition = widget.definition;
    return Semantics(
      selected: selected,
      button: true,
      child: SPTile(
        selected: selected,
        selectedColor: scheme.primary,
        onTap: widget.onTap,
        borderRadius: AppTheme.controlRadius,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: AppTheme.controlHeightFor(context),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SPGlyph(
                  definition.icon,
                  size: 20,
                  color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                AppText(
                  definition.label,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: selected
                        ? scheme.onPrimary
                        : scheme.onSurfaceVariant,
                    fontWeight: AppTheme.fontWeight(
                      context,
                      selected ? FontWeight.w700 : FontWeight.w500,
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
}

class _SearchSourceStatusSection extends StatelessWidget {
  const _SearchSourceStatusSection();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final config = app.configStore.current;
    final names = {
      for (final root in config.localRoots)
        if (root.enabled) root.sourceId: root.displayName,
      for (final profile in config.profiles)
        if (config.mountedProfileIds.contains(profile.profileId))
          profile.profileId: profile.name,
    };
    if (names.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: const AppText('各来源索引状态'),
        children: [_SearchSourceStatusList(names: names)],
      ),
    );
  }
}

class _SearchSourceStatusList extends StatefulWidget {
  const _SearchSourceStatusList({required this.names});

  final Map<String, String> names;

  @override
  State<_SearchSourceStatusList> createState() =>
      _SearchSourceStatusListState();
}

class _SearchSourceStatusListState extends State<_SearchSourceStatusList> {
  late final _app = context.read<AppState>();
  late final _saved = _app.getGlobalSearchIndex().then(
    (index) => index.statuses(),
  );

  @override
  Widget build(BuildContext context) =>
      FutureBuilder<Map<String, SearchIndexStatus>>(
        future: _saved,
        builder: (context, state) => ValueListenableBuilder(
          valueListenable: _app.searchSourceStatuses,
          builder: (context, live, _) => Column(
            children: [
              for (final entry in widget.names.entries)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(entry.value),
                  subtitle: Text(
                    _statusText(
                      context,
                      live[entry.key],
                      state.data?[entry.key],
                      state,
                    ),
                  ),
                ),
            ],
          ),
        ),
      );

  String _statusText(
    BuildContext context,
    ({String message, Map<String, Object?> arguments})? live,
    SearchIndexStatus? saved,
    AsyncSnapshot<Map<String, SearchIndexStatus>> snapshot,
  ) {
    final l10n = context.l10n;
    if (live != null) return l10n.format(live.message, live.arguments);
    if (saved != null) {
      return l10n.format('已索引 {count} 项 · {time}', {
        'count': saved.entryCount,
        'time': saved.builtAt.toLocal(),
      });
    }
    if (snapshot.hasError) return l10n.text('无法读取来源索引状态');
    return l10n.text(
      snapshot.connectionState == ConnectionState.waiting
          ? '正在读取索引状态…'
          : '等待建立索引',
    );
  }
}

class _AppearanceStatusRow extends StatelessWidget {
  const _AppearanceStatusRow({
    required this.label,
    required this.value,
    this.valueKey,
  });

  final String label;
  final String value;
  final Key? valueKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 88,
          child: AppText(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        Expanded(
          child: AppText(
            value,
            key: valueKey,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: AppTheme.fontWeight(context, FontWeight.w600),
            ),
          ),
        ),
      ],
    );
  }
}
