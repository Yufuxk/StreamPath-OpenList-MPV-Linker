enum McpAutonomyLevel {
  balanced('balanced'),
  confirmAllWrites('confirm-all-writes'),
  high('high');

  const McpAutonomyLevel(this.configValue);

  final String configValue;

  static McpAutonomyLevel? fromConfig(Object? group) {
    if (group is! Map) return null;
    if (!group.containsKey('autonomyLevel')) return balanced;
    final value = group['autonomyLevel'];
    return values.where((level) => level.configValue == value).firstOrNull;
  }
}
