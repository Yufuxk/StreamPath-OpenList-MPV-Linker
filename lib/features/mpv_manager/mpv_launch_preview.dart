import '../../data/models/mpv_scheme.dart';
import '../../data/models/playback_media_info.dart';
import '../../data/models/player_config.dart';

enum MpvArgumentAction { kept, filtered, directory, profile, omitProfile }

enum MpvLaunchConflictKind {
  configurationDisabled,
  compound,
  externalReference,
}

typedef MpvArgumentChange = ({
  int? index,
  String? before,
  String? after,
  MpvArgumentAction action,
});

typedef MpvLaunchConflict = ({
  int index,
  String argument,
  MpvLaunchConflictKind kind,
});

class MpvLaunchPreview {
  const MpvLaunchPreview(this.selection, this.changes, this.conflicts);

  final MpvSchemeSelection selection;
  final List<MpvArgumentChange> changes;
  final List<MpvLaunchConflict> conflicts;

  bool get blocked =>
      selection.scheme != null &&
      conflicts.any(
        (issue) => issue.kind != MpvLaunchConflictKind.externalReference,
      );

  List<String>? get plannedArgs =>
      blocked ? null : [for (final change in changes) ?change.after];
}

typedef MpvStartupArguments = ({
  List<String> arguments,
  Set<String> schemeLiterals,
});

MpvStartupArguments resolveMpvStartupArguments(
  PlayerConfig player,
  PlaybackMediaInfo? info,
) {
  if (player.hasMpvSchemeSelection) {
    final preview = previewMpvLaunch(player, info);
    if (!preview.blocked && preview.selection.scheme != null) {
      return (
        arguments: List.unmodifiable(preview.plannedArgs!),
        schemeLiterals: Set.unmodifiable({
          for (final change in preview.changes)
            if (change.after != null &&
                (change.action == MpvArgumentAction.directory ||
                    change.action == MpvArgumentAction.profile))
              change.after!,
        }),
      );
    }
  }
  return (arguments: player.argsFor(info), schemeLiterals: const {});
}

({String directory, String? profile}) mpvSchemeArguments(
  MpvScheme scheme, {
  String? configRoot,
}) => (
  directory: '--config-dir=${configRoot ?? scheme.directory}',
  profile: scheme.profile == null ? null : '--profile=${scheme.profile}',
);

final _compoundOption = RegExp(r'\s+--(?:[\w{]|$)');
final _schemeOption = RegExp(r'(?:^|\s)--(?:config-dir|profile)(?=[=\s]|$)');
final _playingValue = RegExp(r'\{(?:url|subfile|start)\}');
final _externalOption = RegExp(
  r'^--(?:include|input-conf|scripts?(?:-[\w-]+)?|glsl-shaders?(?:-[\w-]+)?)=',
);

MpvLaunchPreview previewMpvLaunch(
  PlayerConfig player,
  PlaybackMediaInfo? info, {
  MpvScheme? inspect,
  MpvSchemeSettings? settings,
}) {
  final selection = inspect == null
      ? (settings ?? player.mpvSchemes).select(info)
      : (scheme: inspect, source: MpvSchemeSource.manual);
  final scheme = selection.scheme;
  final schemeArgs = scheme == null ? null : mpvSchemeArguments(scheme);
  final directory = schemeArgs?.directory;
  final profile = schemeArgs?.profile;
  final filtered = player.argsFor(info);
  var included = 0;
  var optionsEnded = false;
  var fileLocal = false;
  var directoryPlaced = false;
  var profilePlaced = false;
  (int, String)? disabled;
  final conflicts = <MpvLaunchConflict>[];
  final changes = <MpvArgumentChange>[];

  for (final (index, value) in player.args.indexed) {
    String? after = value;
    var action = MpvArgumentAction.kept;
    if (included >= filtered.length || filtered[included] != value) {
      after = null;
      action = MpvArgumentAction.filtered;
    } else {
      included++;
      if (!optionsEnded) {
        final command = value.trim();
        if (command == '--') optionsEnded = true;
        if (command == '--{') fileLocal = true;
        if (command == '--}') fileLocal = false;
        if (command == '--no-config' || command == '--config=no') {
          disabled = (index, value);
        }
        if (command == '--config' || command == '--config=yes') disabled = null;

        if (scheme != null && _schemeOption.hasMatch(command)) {
          final isDirectory = command.startsWith('--config-dir=');
          final isProfile = command.startsWith('--profile=');
          if ((!isDirectory && !isProfile) ||
              fileLocal ||
              _compoundOption.hasMatch(command) ||
              _playingValue.hasMatch(command) ||
              command == '--profile=help') {
            conflicts.add((
              index: index,
              argument: value,
              kind: MpvLaunchConflictKind.compound,
            ));
          } else if (isDirectory) {
            after = directoryPlaced ? null : directory;
            directoryPlaced = true;
            action = MpvArgumentAction.directory;
          } else {
            after = profilePlaced ? null : profile;
            profilePlaced = true;
            action = profile == null
                ? MpvArgumentAction.omitProfile
                : MpvArgumentAction.profile;
          }
        }
        if (scheme != null && _externalOption.hasMatch(command)) {
          conflicts.add((
            index: index,
            argument: value,
            kind: MpvLaunchConflictKind.externalReference,
          ));
        }
      }
    }
    changes.add((index: index, before: value, after: after, action: action));
  }

  if (disabled case (final index, final value)) {
    conflicts.add((
      index: index,
      argument: value,
      kind: MpvLaunchConflictKind.configurationDisabled,
    ));
  }
  return MpvLaunchPreview(selection, [
    if (directory != null && !directoryPlaced)
      (
        index: null,
        before: null,
        after: directory,
        action: MpvArgumentAction.directory,
      ),
    if (profile != null && !profilePlaced)
      (
        index: null,
        before: null,
        after: profile,
        action: MpvArgumentAction.profile,
      ),
    ...changes,
  ], conflicts);
}
