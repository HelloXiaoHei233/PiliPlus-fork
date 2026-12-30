import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

class SbLiteRelease {
  final int revision;
  final String digest;
  final String directory;
  const SbLiteRelease(this.revision, this.digest, this.directory);
  String get key => 'lite:r$revision:$digest';
}

typedef _Selection = ({
  int current,
  int previous,
  bool confirmed,
  int rejected,
});

/// Called under SbModelManager's publication lock. Immutable revision
/// directories, one atomic selection file. A failed candidate cannot evict
/// the last model that actually completed a Head run.
class SbLiteStore {
  final String root;
  // Highest published hot-update revision already included in this APK.
  // This is not the APK versionCode or the display version of the weights.
  final int bundledThrough;
  SbLiteStore(this.root, {this.bundledThrough = 0})
    : assert(bundledThrough >= 0);
  static const _empty = (current: 0, previous: 0, confirmed: true, rejected: 0);
  static const files = [
    'sensevoice_encoder.onnx',
    'sponsor_head.onnx',
    'sensevoice_cmvn.json',
  ];

  String _dir(int rev) => path.join(root, 'lite_r$rev');
  File get _index => File(path.join(root, 'lite.json'));
  File get _backup => File(path.join(root, 'lite_recovery.json'));

  Future<_Selection?> _read(File file) async {
    if (!await file.exists()) return null;
    try {
      final obj = jsonDecode(await file.readAsString());
      if (obj
          case {
            'current': int c,
            'previous': int p,
            'confirmed': bool ok,
            'rejected': int r,
          }
          when c >= 0 && p >= 0 && r >= 0 && (p == 0 || p < c)) {
        return (current: c, previous: p, confirmed: ok, rejected: r);
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  Future<_Selection> _state() async =>
      await _read(_index) ?? await _read(_backup) ?? _empty;

  Future<void> _write(File dest, _Selection s) async {
    final tmp = File('${dest.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'current': s.current,
        'previous': s.previous,
        'confirmed': s.confirmed,
        'rejected': s.rejected,
      }),
      flush: true,
    );
    await tmp.rename(dest.path);
  }

  Future<void> _commit(_Selection next) async {
    await Directory(root).create(recursive: true);
    final recovery = next.confirmed
        ? next
        : (
            current: next.previous,
            previous: 0,
            confirmed: true,
            rejected: next.rejected,
          );
    await _write(_backup, recovery);
    await _write(_index, next);
  }

  Future<SbLiteRelease?> _load(int revision) async {
    if (revision <= bundledThrough) return null;
    final dir = _dir(revision);
    final marker = File(path.join(dir, 'release.json'));
    if (await FileSystemEntity.isLink(dir) || !await marker.exists())
      return null;
    try {
      final obj = jsonDecode(await marker.readAsString());
      if (obj
          case {
            'revision': int version,
            'sha256': String digest,
            'lengths': Map lengths,
          }
          when version == revision &&
              RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
        for (final name in files) {
          final file = File(path.join(dir, name));
          if (!await file.exists() ||
              await file.length() != lengths[name] ||
              lengths[name] == 0)
            return null;
        }
        return SbLiteRelease(revision, digest, dir);
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  Future<SbLiteRelease?> active() async {
    final s = await _state();
    // Do not reset the index or delete files on an APK upgrade. A newer
    // candidate, its rejection history and manual recovery remain independent.
    if (s.current <= bundledThrough) return null;
    final c = await _load(s.current);
    if (c != null) return c;
    return _rollback(s);
  }

  Future<SbLiteRelease?> _rollback(_Selection s) async {
    final good = await _load(s.previous);
    await _commit((
      current: good?.revision ?? 0,
      previous: 0,
      confirmed: true,
      rejected: s.rejected > s.current ? s.rejected : s.current,
    ));
    return good;
  }

  Future<bool> reject(String key) async {
    final s = await _state();
    if (s.current == 0 || (await _load(s.current))?.key != key) return false;
    await _rollback(s);
    return true;
  }

  Future<void> confirm(String key) async {
    final s = await _state();
    if (s.confirmed || s.current == 0 || (await _load(s.current))?.key != key)
      return;
    await _commit((
      current: s.current,
      previous: s.previous,
      confirmed: true,
      rejected: s.rejected,
    ));
  }

  Future<bool> newer(int revision) async {
    await active();
    final s = await _state();
    return revision > bundledThrough &&
        revision > s.current &&
        revision > s.rejected;
  }

  Future<void> publish(Directory stage, int rev, String digest) async {
    if (!await newer(rev)) throw const FormatException('该模型版本已安装或不可用');
    final old = await _state();
    final prior = old.confirmed ? old.current : old.previous;
    final previous = prior > bundledThrough ? prior : 0;
    final lengths = <String, int>{};
    for (final name in files) {
      lengths[name] = await File(path.join(stage.path, name)).length();
      if (lengths[name] == 0) throw FormatException('模型文件为空：$name');
    }
    await File(path.join(stage.path, 'release.json')).writeAsString(
      jsonEncode({'revision': rev, 'sha256': digest, 'lengths': lengths}),
      flush: true,
    );
    final target = Directory(_dir(rev));
    if (await FileSystemEntity.isLink(target.path))
      throw const FileSystemException('模型目录不能是链接');
    // An interrupted publish may have left an unreferenced copy of this revision.
    if (await target.exists()) await target.delete(recursive: true);
    await stage.rename(target.path);
    if (await _load(rev) == null) throw const FormatException('模型安装不完整');
    await _commit((
      current: rev,
      previous: previous,
      confirmed: false,
      rejected: old.rejected,
    ));
    await _retire({rev, previous});
  }

  Future<void> reset() async {
    await _commit(_empty);
    await _retire({});
  }

  Future<void> _retire(Set<int> keep) async {
    await for (final file in Directory(root).list(followLinks: false)) {
      if (file is! Directory) continue;
      final match = RegExp(r'^lite_r([1-9][0-9]*)$')
          .firstMatch(path.basename(file.path));
      if (match == null || keep.contains(int.tryParse(match[1]!))) continue;
      await file.delete(recursive: true);
    }
  }
}
