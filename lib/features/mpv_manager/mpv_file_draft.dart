import 'mpv_document.dart';

/// 单个真实文件的磁盘基线、当前原文与会话撤销记录。
class MpvFileDraft {
  MpvFileDraft(MpvDocumentSnapshot baseline)
    : _baseline = baseline,
      _document = baseline;

  MpvDocumentSnapshot _baseline;
  MpvDocumentSnapshot _document;
  final _undo = <MpvDocumentSnapshot>[];
  final _redo = <MpvDocumentSnapshot>[];
  Object? _editGroup;

  MpvDocumentSnapshot get baseline => _baseline;
  MpvDocumentSnapshot get document => _document;
  MpvDocumentSnapshot? get previousDocument =>
      _undo.isEmpty ? null : _undo.last;
  bool get isDirty => _document.revision != _baseline.revision;
  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;

  bool matchesDisk(MpvDocumentSnapshot disk) =>
      _baseline.exists == disk.exists && _baseline.revision == disk.revision;

  MpvDocumentSnapshot editBase(Object? group) =>
      group != null && group == _editGroup ? _undo.last : _document;

  bool apply(
    MpvDocumentSnapshot source,
    List<MpvTextEdit> edits, {
    Object? group,
  }) {
    if (!identical(source, editBase(group))) {
      throw const MpvManagerException('staleDraft');
    }
    final next = edits.isEmpty
        ? source
        : MpvDocumentSnapshot.parse(
            source.path,
            source.apply(edits),
            source.kind,
            exists: _baseline.exists,
          );
    if (next.revision == _document.revision) return false;
    if (group == null || group != _editGroup) {
      _undo.add(source);
    } else if (next.revision == source.revision) {
      _undo.removeLast();
      group = null;
    }
    _redo.clear();
    _editGroup = group;
    _document = next;
    return true;
  }

  void endEditGroup() => _editGroup = null;

  void undo() {
    endEditGroup();
    _redo.add(_document);
    _document = _undo.removeLast();
  }

  void redo() {
    endEditGroup();
    _undo.add(_document);
    _document = _redo.removeLast();
  }

  List<MpvTextEdit> editsForSave() => _baseline.replaceBytes(_document.bytes);

  void markSaved(MpvDocumentSnapshot saved) {
    endEditGroup();
    _baseline = saved;
    _document = saved;
  }
}
