import 'dart:io';
import 'dart:isolate';

import 'package:PiliPlus/services/sponsor_block/sb_cleanup.dart';
import 'package:PiliPlus/services/sponsor_block/sb_lite_store.dart';
import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as path;

/// Exactly one published custom package. The rollback directory exists only
/// across a rename, never as a second installed or selectable model.
class SbCustomStore {
  final String root;
  SbCustomStore(this.root);

  String get directory => path.join(root, 'custom');
  Directory get _current => Directory(directory);
  Directory get _rollback => Directory(path.join(root, 'custom_rollback'));
  File _file(String name) => File(path.join(directory, name));
  static const _id = 'custom.id';
  static const _url = 'custom.url';
  static const _switch = 'migrate-selection';

  Directory get _legacy => Directory(path.join(root, 'v1_full'));
  Directory get _previous => Directory(path.join(root, 'v1_full_previous'));
  File get _pending => File(path.join(root, 'legacy-pending'));
  static const _origin = 'migrated-from-full';

  Future<String?> readId() => _idAt(_current);

  Future<String?> _idAt(Directory dir) async {
    final marker = File(path.join(dir.path, _id));
    if (!await marker.exists()) return null;
    final id = (await marker.readAsString()).trim();
    return id.isEmpty ? null : id;
  }

  Future<String?> readUrl() async {
    if (await officialOrigin) return null;
    final file = _file(_url);
    if (!await file.exists()) return null;
    final value = (await file.readAsString()).trim();
    return validLink(value) ? value : null;
  }

  static bool validLink(String value) {
    final uri = Uri.tryParse(value);
    return uri != null &&
        (uri.isScheme('https') || uri.isScheme('http')) &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty;
  }

  Future<bool> get hasLegacy => _complete(_legacy);
  String get legacyDirectory => _legacy.path;
  Future<bool> get migrated => _file(_origin).exists();
  Future<bool> get officialOrigin => _official(_current);
  Future<bool> get legacyOfficial => _official(_legacy);
  Future<String?> get legacyId async =>
      await legacyOfficial ? null : _idAt(_legacy);

  // A failed adoption may already have assigned an ID to an official
  // package. Its recorded origin, unlike the directory name, survives retries.
  Future<bool> _official(Directory dir) async {
    final marker = File(path.join(dir.path, _origin));
    if (await marker.exists()) return await marker.readAsString() == 'official';
    return await _idAt(dir) == null;
  }

  Future<bool> _complete(Directory dir, {bool custom = false}) async {
    if (!await dir.exists()) return false;
    for (final name in [
      ...SbLiteStore.files,
      _id,
      _url,
      _origin,
      _switch,
      'sponsor_head_meta.json',
    ]) {
      final file = File(path.join(dir.path, name));
      if (await FileSystemEntity.isLink(file.path)) {
        throw const FileSystemException('模型文件不能是链接');
      }
      if (SbLiteStore.files.contains(name) &&
          (!await file.exists() || await file.length() == 0))
        return false;
    }
    return (!custom && !await File(path.join(dir.path, _id)).exists()) ||
        await _idAt(dir) != null;
  }

  // Never recursively delete the live name: an interrupted deletion must
  // not look like a valid install on the next boot.
  Future<void> _retire(Directory dir, {bool incomplete = false}) async {
    if (!await dir.exists()) return;
    final tag = incomplete ? 'incomplete' : 'removed';
    final retired = await dir.rename('${dir.path}.$tag.${_newId()}');
    if (!incomplete) await removeSbTemporary(retired);
  }

  static String _newId() => DateTime.now().microsecondsSinceEpoch.toString();

  Future<void> _record(File target, String value) async {
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsString(value, flush: true);
    await tmp.rename(target.path);
  }

  Future<void> _repair(
    Directory live,
    Directory backup, {
    bool custom = false,
  }) async {
    if (await _complete(live, custom: custom)) return;
    await _retire(live, incomplete: true);
    if (await _complete(backup, custom: custom)) {
      await backup.rename(live.path);
    } else {
      await _retire(backup, incomplete: true);
    }
  }

  // Under the publication lock. Only previously published names are trusted;
  // staging files are never candidates. Resolve an interrupted selection
  // before touching its rollback directory or a prior Full installation.
  Future<void> recover({
    required bool fullSelected,
    required Future<void> Function() selectCustom,
  }) async {
    for (final dir in [
      root,
      directory,
      _rollback.path,
      _legacy.path,
      _previous.path,
      _pending.path,
    ]) {
      if (await FileSystemEntity.isLink(dir)) {
        throw const FileSystemException('模型目录不能是链接');
      }
    }
    await _repair(_current, _rollback, custom: true);
    final migrating = _file(_switch);
    if (await migrating.exists()) {
      if (fullSelected) await selectCustom();
      if (!await migrated) await _record(_file(_origin), 'custom');
      await migrating.delete();
      fullSelected = false;
    }
    await _retire(_rollback);
    // Very old deletes could leave a predecessor on disk. Without a live
    // directory or an active Full preference, require explicit adoption.
    if (!fullSelected &&
        !await _legacy.exists() &&
        await _complete(_previous) &&
        !await _pending.exists()) {
      await _record(_pending, '1');
    }
    await _repair(_legacy, _previous);
    if (await _previous.exists() && !await _complete(_previous)) {
      await _retire(_previous, incomplete: true);
    }
    if (await _legacy.exists() && await _previous.exists()) {
      // Preserve the other source from releases where both used v1_full.
      final liveCustom = !await legacyOfficial;
      final priorCustom = !await _official(_previous);
      if (!liveCustom && priorCustom && !await _current.exists()) {
        await _previous.rename(directory);
      } else if (liveCustom != priorCustom && await _current.exists()) {
        // Both active names are occupied. Keep the superseded backup out
        // of the recovery path so it cannot reappear after resolution.
        await _retire(_previous, incomplete: true);
      } else if (liveCustom == priorCustom) {
        // Older generation of the same slot, never a second active package.
        await _retire(_previous);
      }
    }
    if (!await _legacy.exists()) {
      if (await _pending.exists()) await _pending.delete();
      return;
    }
    if (!await _current.exists() && !await _pending.exists()) {
      await adoptLegacy(
        null,
        fullSelected: fullSelected,
        selectCustom: selectCustom,
      );
      if (await _previous.exists()) await _previous.rename(_legacy.path);
    }
    if (await _legacy.exists() && !await _pending.exists()) {
      // Deleting the independent custom package is not consent to switch.
      await _record(_pending, '1');
    }
  }

  Future<void> _checkLegacy(String? expected) async {
    if (!await hasLegacy || expected != await readId()) {
      throw const FormatException('模型已变化，请重新确认');
    }
  }

  Future<void> adoptLegacy(
    String? expected, {
    required bool fullSelected,
    required Future<void> Function() selectCustom,
  }) async {
    await _checkLegacy(expected);
    final origin = File(path.join(_legacy.path, _origin));
    final id = await _idAt(_legacy);
    if (!await origin.exists())
      await _record(origin, id == null ? 'official' : 'custom');
    if (id == null) await _record(File(path.join(_legacy.path, _id)), _newId());
    final switchFile = File(path.join(_legacy.path, _switch));
    if (fullSelected) {
      await _record(switchFile, '1');
    } else if (await switchFile.exists()) {
      await switchFile.delete();
    }
    if (expected != null) await _current.rename(_rollback.path);
    var moved = false;
    try {
      await _legacy.rename(directory);
      moved = true;
      if (!await _complete(_current, custom: true))
        throw const FormatException('迁移模型不完整');
      if (fullSelected) await selectCustom();
    } catch (_) {
      if (moved) await _current.rename(_legacy.path);
      if (expected != null) await _rollback.rename(directory);
      rethrow;
    }
    await removeSbTemporary(_file(_switch));
    await removeSbTemporary(_pending);
    await _retire(_rollback);
  }

  Future<void> discardLegacy(String? expected) async {
    await _checkLegacy(expected);
    await _retire(_previous);
    await _retire(_legacy);
    await removeSbTemporary(_pending);
  }

  Future<void> publish(
    Directory stage, {
    String? url,
    String? replaceId,
    required Future<void> Function() activate,
  }) async {
    if (url != null && !validLink(url))
      throw const FormatException('请输入有效的模型链接');
    final prior = await readId();
    if (prior != replaceId || (prior == null && await _current.exists())) {
      throw const FormatException('自定义模型已变化，请重新确认替换');
    }
    for (final name in SbLiteStore.files) {
      final file = File(path.join(stage.path, name));
      if (!await file.exists() || await file.length() == 0)
        throw FormatException('缺少模型文件：$name');
    }
    await File(path.join(stage.path, _id)).writeAsString(
      _newId(),
      flush: true,
    );
    if (url != null)
      await File(path.join(stage.path, _url)).writeAsString(url, flush: true);
    if (await _rollback.exists())
      throw const FileSystemException('无法清理上次替换的临时文件');
    if (prior != null) await _current.rename(_rollback.path);
    var published = false;
    try {
      await stage.rename(directory);
      published = true;
      await activate();
    } catch (_) {
      if (published) await _current.rename(stage.path);
      if (prior != null) await _rollback.rename(directory);
      rethrow;
    }
    if (prior != null) await removeSbTemporary(_rollback);
  }

  Future<void> delete(String id) async {
    if (await readId() != id) throw const FormatException('模型已变化，请重新确认');
    await _retire(_rollback);
    await _retire(_current);
  }

  Future<File> export(String temp, String id) async {
    if (await readId() != id) throw const FormatException('模型已变化，请重新选择');
    return _export(temp, directory);
  }

  Future<File> exportLegacy(String temp) async {
    if (!await hasLegacy) throw const FormatException('旧模型已不存在');
    return _export(temp, legacyDirectory);
  }

  Future<File> _export(String temp, String source) async {
    final target = path.join(
      temp,
      'piliplus-custom-${DateTime.now().microsecondsSinceEpoch}.zip',
    );
    try {
      await Isolate.run(() => _pack(source, target));
      return File(target);
    } catch (_) {
      await removeSbTemporary(File(target));
      rethrow;
    }
  }

  // Whitelist model assets: never export the URL, local identity or migration state.
  static Future<void> _pack(String source, String target) async {
    final zip = ZipFileEncoder()..create(target);
    try {
      for (final name in [...SbLiteStore.files, 'sponsor_head_meta.json']) {
        final file = File(path.join(source, name));
        if (name == 'sponsor_head_meta.json' && !await file.exists()) continue;
        if (await FileSystemEntity.isLink(file.path))
          throw const FormatException('不能导出模型链接文件');
        await zip.addFile(file);
      }
    } finally {
      await zip.close();
    }
  }
}
