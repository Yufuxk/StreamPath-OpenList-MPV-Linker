typedef WindowExitGuard = ({
  bool Function() needsDecision,
  Future<bool> Function() confirm,
});
