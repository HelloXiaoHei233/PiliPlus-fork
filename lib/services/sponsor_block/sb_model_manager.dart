import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/services/logger.dart' show logger;
import 'package:PiliPlus/services/sponsor_block/sb_fbank.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_info.dart';
import 'package:PiliPlus/services/sponsor_block/sb_lite_store.dart';
import 'package:PiliPlus/services/sponsor_block/sb_custom_store.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_download.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ort_client.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/accounts/account.dart' show NoAccount;
import 'package:PiliPlus/services/sponsor_block/sb_cleanup.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:synchronized/synchronized.dart';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart' show PlatformException, rootBundle;
import 'package:get/get.dart' show Rxn;
import 'package:path/path.dart' as path;

typedef SbDownloadProgress = ({
  String title,
  String? stats,
  double? fraction,
  bool canCancel,
});

class SbModelPaths {
  final SbModelTier tier;
  final String encoderPath;
  final String headPath;
  final String cmvnPath;
  final String? metaPath;

  const SbModelPaths({
    required this.tier,
    required this.encoderPath,
    required this.headPath,
    required this.cmvnPath,
    this.metaPath,
  });
}

class SbModelRelease {
  final String repository;
  final int revision;
  final int archiveBytes;
  final String sha256;

  const SbModelRelease({
    required this.repository,
    required this.revision,
    required this.archiveBytes,
    required this.sha256,
  });

  String get version => 'r$revision';
  String get assetUrl =>
      'https://github.com/$repository/releases/download/sponsor-model-lite-$revision/lite-model.zip';
}

typedef SbActiveModel = ({
  SbModelPaths paths,
  String key,
  SbModelInfo info,
});

typedef SbModelSelection = ({
  SbModelTier tier,
  SbModelInfo lite,
  SbModelInfo? custom,
  SbModelInfo? legacy,
});

/// 内置模型更新、单个自定义包与旧安装迁移。
class SbModelManager {
  SbModelManager._();
  static final SbModelManager instance = SbModelManager._();

  static const String _releaseRepo = String.fromEnvironment('pili.releaseRepo');
  static const String _releaseManifestPath = 'model-updates/stable.json';
  static const int _maxModelArchiveBytes = 1024 * 1024 * 1024;
  static const int _maxExtractedModelBytes = 768 * 1024 * 1024;
  static const int _maxOnnxModelBytes = 512 * 1024 * 1024;
  static const int _maxModelMetadataBytes = 2 * 1024 * 1024;
  static const _requiredFiles = SbLiteStore.files;

  SbLiteStore get _lite => SbLiteStore(_modelsRootDir);
  SbModelInfo? _managedInfo;
  SbModelInfo _managed(int revision) {
    if (_managedInfo?.version != 'r$revision')
      _managedInfo = SbModelInfo.managedRelease(revision);
    return _managedInfo!;
  }

  String get _modelsRootDir => path.join(appSupportDirPath, 'sb_models');
  static final _builtinName = RegExp(r'^v[0-9]+(?:\.[0-9]+)+_builtin$');
  CancelToken? _downloadCancelToken;
  final selectionRevision = Rxn<int>();
  void _selectionChanged() =>
      selectionRevision.value = (selectionRevision.value ?? 0) + 1;
  final download = Rxn<SbDownloadProgress>();
  final modelUpdateDownload = Rxn<SbDownloadProgress>();
  bool get isDownloading =>
      download.value != null || modelUpdateDownload.value != null;

  late final Future<SbModelInfo> builtinInfo = rootBundle
      .loadString('assets/models/sponsor_head_meta.json')
      .then((text) => SbModelInfo.fromMetadata(text, lite: true));

  SbCustomStore get _custom => SbCustomStore(_modelsRootDir);
  SbModelInfo? _customInfo, _legacyInfo;
  bool _prepared = false;

  // Staging/validation must not hold the lock used to open ORT sessions.
  final _install = Lock();
  final _publication = Lock();

  SbModelTier get _tier => SbModelTier.fromCode(Pref.sbModelTier);
  Future<void> _choose(SbModelTier tier) =>
      GStorage.setting.put(SettingBoxKey.sbModelTier, tier.code);

  Future<void> _chooseMigrated() async {
    if (_tier == SbModelTier.legacyFull) await _choose(SbModelTier.custom);
  }

  Future<void> _prepareSlots() async {
    if (!_prepared) {
      await _custom.recover(
        fullSelected: _tier == SbModelTier.legacyFull,
        selectCustom: _chooseMigrated,
      );
      final paths = await _customPaths();
      final old = await _paths(_custom.legacyDirectory, SbModelTier.legacyFull);
      _customInfo = paths == null ? null : await _infoForPaths(paths);
      _legacyInfo = old == null ? null : await _infoForPaths(old);
      _prepared = true;
    }
    // A settings backup can reintroduce an old value after initial recovery.
    if (_tier == SbModelTier.legacyFull && _legacyInfo == null) {
      await _choose(
        _customInfo != null && await _custom.migrated
            ? SbModelTier.custom
            : SbModelTier.lite,
      );
    } else if (_tier == SbModelTier.custom && _customInfo == null) {
      await _choose(SbModelTier.lite);
    }
  }

  Future<SbModelPaths?> _customPaths() async {
    if (await _custom.readId() == null) return null;
    return _paths(_custom.directory, SbModelTier.custom);
  }

  Future<SbModelInfo> _liteInfo() async {
    final managed = await _lite.active();
    return managed == null ? await builtinInfo : _managed(managed.revision);
  }

  Future<SbModelSelection> models() => _publication.synchronized(() async {
    await _prepareSlots();
    return (
      tier: _tier,
      lite: await _liteInfo(),
      custom: _customInfo,
      legacy: _legacyInfo,
    );
  });

  Future<SbModelInfo> selectedInfo() => _publication.synchronized(() async {
    await _prepareSlots();
    if (_tier == SbModelTier.custom) return _customInfo!;
    if (_tier == SbModelTier.legacyFull) return _legacyInfo!;
    return _liteInfo();
  });

  Future<File> exportModel({String? customId, required bool legacy}) =>
      _install.synchronized(() async {
        await _publication.synchronized(_prepareSlots);
        return legacy
            ? _custom.exportLegacy(tmpDirPath)
            : _custom.export(tmpDirPath, customId!);
      });

  Future<void> _mutateSlots(Future<void> Function() change) =>
      _install.synchronized(
        () => _publication.synchronized(() async {
          await _prepareSlots();
          _prepared = false;
          try {
            await change();
          } finally {
            _selectionChanged();
          }
        }),
      );

  Future<void> deleteCustomModel(String id) => _mutateSlots(() async {
    if (await _custom.readId() != id)
      throw const FormatException('模型已变化，请重新确认');
    if (_tier == SbModelTier.custom) await _choose(SbModelTier.lite);
    await _custom.delete(id);
  });

  Future<void> resolveLegacy(String? id, {required bool adopt}) =>
      _mutateSlots(() async {
        if (_legacyInfo == null || id != await _custom.readId()) {
          throw const FormatException('模型已变化，请重新确认');
        }
        if (adopt) {
          await _custom.adoptLegacy(
            id,
            fullSelected: _tier == SbModelTier.legacyFull,
            selectCustom: _chooseMigrated,
          );
        } else {
          if (_tier == SbModelTier.legacyFull) await _choose(SbModelTier.lite);
          await _custom.discardLegacy(id);
        }
      });

  Future<String> selectedKey() => withActiveModel((_, key, _) async => key);

  Future<void> restoreBuiltin(String version) => _install.synchronized(
    () => _publication.synchronized(() async {
      await _prepareSlots();
      final active = await _lite.active();
      if (active == null || 'r${active.revision}' != version) {
        throw const FormatException('内置版本已变化，请重新确认');
      }
      await _ensureBuiltinLiteExtracted();
      await _lite.reset();
      _selectionChanged();
    }),
  );

  Future<void> select(SbModelTier tier) => _publication.synchronized(
    () async {
      await _prepareSlots();
      if (tier == SbModelTier.legacyFull)
        throw const FormatException('旧完整模型不可重新选择');
      if (tier == SbModelTier.custom && await _customPaths() == null) {
        throw const FormatException('请先安装自定义模型');
      }
      if (tier == _tier) return;
      await _choose(tier);
      _selectionChanged();
    },
  );

  Future<T> withActiveModel<T>(
    Future<T> Function(SbModelPaths paths, String key, SbModelInfo info) use,
  ) => _publication.synchronized(() async {
    if (Pref.sbDatabaseOnly) throw StateError('仅本地数据库模式不加载识别模型');
    final active = await _resolveActive();
    return use(active.paths, active.key, active.info);
  });

  Future<SbModelPaths?> _paths(String directory, SbModelTier tier) async {
    for (final name in _requiredFiles) {
      final f = File(path.join(directory, name));
      if (!await f.exists() || await f.length() == 0) {
        return null;
      }
    }
    final meta = File(path.join(directory, 'sponsor_head_meta.json'));
    return SbModelPaths(
      tier: tier,
      encoderPath: path.join(directory, 'sensevoice_encoder.onnx'),
      headPath: path.join(directory, 'sponsor_head.onnx'),
      cmvnPath: path.join(directory, 'sensevoice_cmvn.json'),
      metaPath: await meta.exists() ? meta.path : null,
    );
  }

  Future<SbModelInfo> _infoForPaths(SbModelPaths paths) async {
    if (paths.tier == SbModelTier.lite) return builtinInfo;
    final custom = paths.tier == SbModelTier.custom;
    String? metadata;
    if (paths.metaPath != null) {
      metadata = utf8.decode(
        await File(paths.metaPath!).readAsBytes(),
        allowMalformed: true,
      );
    }
    return SbModelInfo.fromMetadata(
      metadata,
      lite: false,
      custom: custom,
      legacyOfficial: custom
          ? await _custom.officialOrigin
          : await _custom.legacyOfficial,
      customId: custom ? await _custom.readId() : null,
      downloadUrl: custom ? await _custom.readUrl() : null,
    );
  }

  Future<SbActiveModel> _resolveActive() async {
    await _prepareSlots();
    final tier = _tier;
    if (tier == SbModelTier.custom || tier == SbModelTier.legacyFull) {
      final custom = tier == SbModelTier.custom;
      final paths = custom
          ? await _customPaths()
          : await _paths(_custom.legacyDirectory, tier);
      if (paths != null) {
        return (
          paths: paths,
          key: await _modelKey(paths),
          info: custom ? _customInfo! : _legacyInfo!,
        );
      }
      _prepared = false;
      await _choose(SbModelTier.lite);
      _selectionChanged();
    }
    final managed = await _lite.active();
    if (managed != null) {
      final dir = managed.directory;
      return (
        paths: SbModelPaths(
          tier: SbModelTier.lite,
          encoderPath: path.join(dir, 'sensevoice_encoder.onnx'),
          headPath: path.join(dir, 'sponsor_head.onnx'),
          cmvnPath: path.join(dir, 'sensevoice_cmvn.json'),
        ),
        key: managed.key,
        info: _managed(managed.revision),
      );
    }
    final paths = await _litePaths();
    return (paths: paths, key: await _modelKey(paths), info: await builtinInfo);
  }

  Future<String> _modelKey(SbModelPaths paths) async {
    // 同尺寸的不同自定义权重不能复用特征、会话或已扫描状态。
    if (paths.tier == SbModelTier.custom) {
      final id = await _custom.readId();
      if (id == null) throw const FormatException('自定义模型标识缺失');
      return 'custom:$id';
    }
    if (paths.tier == SbModelTier.legacyFull) {
      final legacyId = await _custom.legacyId;
      if (legacyId != null) return 'legacyCustom:$legacyId';
    }
    final encLen = await File(paths.encoderPath).length();
    final headLen = await File(paths.headPath).length();
    final id = paths.tier == SbModelTier.lite
        ? 'lite:${(await builtinInfo).version}'
        : paths.tier.name;
    return '$id:$encLen:$headLen';
  }

  // Called under the publication lock. A missing/incomplete length record
  // means extraction never finished, including upgrades from the old cache.
  Future<String> _ensureBuiltinLiteExtracted({bool force = false}) async {
    final name = '${(await builtinInfo).version}_builtin';
    if (!_builtinName.hasMatch(name)) {
      throw const FormatException('内置模型版本无效');
    }
    final dir = Directory(path.join(_modelsRootDir, name));
    if (await FileSystemEntity.isLink(_modelsRootDir) ||
        await FileSystemEntity.isLink(dir.path)) {
      throw const FileSystemException('内置模型目录不能是链接');
    }
    await dir.create(recursive: true);
    const files = [..._requiredFiles, 'sponsor_head_meta.json'];
    final manifest = File(path.join(dir.path, 'sizes'));
    final sizes = !force && await manifest.exists()
        ? utf8
              .decode(await manifest.readAsBytes(), allowMalformed: true)
              .split(',')
        : const <String>[];
    final actual = <int>[];
    for (final (index, file) in files.indexed) {
      final dst = File(path.join(dir.path, file));
      final expected = sizes.length == files.length
          ? int.tryParse(sizes[index])
          : null;
      if (expected != null &&
          expected > 0 &&
          await dst.exists() &&
          await dst.length() == expected) {
        actual.add(expected);
        continue;
      }
      final data = await rootBundle.load('assets/models/$file');
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      final tmp = File('${dst.path}.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      if (bytes.isEmpty || await tmp.length() != bytes.length) {
        throw FileSystemException('内置模型提取不完整', file);
      }
      await tmp.rename(dst.path);
      actual.add(bytes.length);
    }
    if (force || actual.join(',') != sizes.join(',')) {
      await manifest.writeAsString(actual.join(','), flush: true);
    }
    if (!_retiredOldBundles) {
      try {
        await for (final entry in dir.parent.list(followLinks: false)) {
          final other = path.basename(entry.path);
          if (entry is Directory &&
              other != name &&
              _builtinName.hasMatch(other)) {
            await removeSbTemporary(entry);
          }
        }
        _retiredOldBundles = true;
      } on FileSystemException catch (error, stack) {
        logger.w('无法枚举旧内置模型目录', error: error, stackTrace: stack);
      }
    }
    return dir.path;
  }

  bool _retiredOldBundles = false;

  Future<SbModelPaths> _litePaths({bool force = false}) async {
    final dir = await _ensureBuiltinLiteExtracted(force: force);
    return SbModelPaths(
      tier: SbModelTier.lite,
      encoderPath: path.join(dir, 'sensevoice_encoder.onnx'),
      headPath: path.join(dir, 'sponsor_head.onnx'),
      cmvnPath: path.join(dir, 'sensevoice_cmvn.json'),
      metaPath: path.join(dir, 'sponsor_head_meta.json'),
    );
  }

  bool _isModelLoadFailure(Object error) =>
      error is FormatException ||
      error is TypeError ||
      (error is PlatformException &&
          (error.code == 'ORT_CREATE_FAILED' ||
              error.code == 'ORT_INCOMPATIBLE') &&
          !RegExp(
            'cancel|terminat|out of memory|allocation|bad_alloc',
            caseSensitive: false,
          ).hasMatch(error.message ?? ''));

  Future<bool> _reject(String key) async {
    if (key.startsWith('lite:r')) {
      final changed = await _lite.reject(key);
      if (changed) _selectionChanged();
      return changed;
    }
    if (key.startsWith('lite:')) return false;
    // Faults never remove the user's only copy. A late failure from a
    // previous session must not change the new selection.
    if (_tier == SbModelTier.custom) {
      if (key != 'custom:${await _custom.readId()}') return false;
    } else if (_tier == SbModelTier.legacyFull) {
      final paths = await _paths(
        _custom.legacyDirectory,
        SbModelTier.legacyFull,
      );
      if (paths == null || await _modelKey(paths) != key) return false;
    } else {
      return false;
    }
    await _choose(SbModelTier.lite);
    _selectionChanged();
    return true;
  }

  Future<bool> rejectModel(String key, {required bool Function() cancelled}) =>
      _publication.synchronized(() async {
        if (cancelled()) return false;
        return _reject(key);
      });

  Future<void> confirmModel(String key) =>
      _publication.synchronized(() => _lite.confirm(key));

  // withActiveModel holds the publication lock through all session opens.
  Future<SbActiveModel> openSessions({
    required SbModelPaths paths,
    required String key,
    required SbModelInfo info,
    required bool Function() cancelled,
    required Future<void> Function(SbModelPaths, String, SbModelInfo) open,
  }) async {
    var candidate = (paths: paths, key: key, info: info);
    var extracted = false;
    final attempted = <String>{};
    while (true) {
      if (cancelled()) return candidate;
      try {
        await open(candidate.paths, candidate.key, candidate.info);
        return candidate;
      } catch (error, stack) {
        if (cancelled() || !_isModelLoadFailure(error)) rethrow;
        logger.w(
          '模型加载失败：${candidate.info.version}',
          error: error,
          stackTrace: stack,
        );
        if (!attempted.add(candidate.key)) rethrow;
        if (!await _reject(candidate.key)) {
          if (extracted ||
              candidate.paths.tier != SbModelTier.lite ||
              candidate.key.startsWith('lite:r'))
            rethrow;
          extracted = true;
          await _ensureBuiltinLiteExtracted(force: true);
        }
        candidate = await _resolveActive();
      }
    }
  }

  Future<SbModelRelease?> checkForModelUpdate() async {
    final repo = _releaseRepo.trim();
    if (!RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$').hasMatch(repo)) {
      throw const FormatException('当前版本未配置自有模型仓库');
    }
    final uri = Uri.https(
      'raw.githubusercontent.com',
      '/$repo/$_releaseManifestPath',
    );
    final Object? decoded = jsonDecode(await SbModelDownload.manifest(uri));
    if (decoded is! Map || decoded['schema'] != 1) {
      throw const FormatException('模型更新清单格式无效');
    }
    final revision = decoded['revision'];
    if (revision is! int || revision < 0) {
      throw const FormatException('模型更新序号无效');
    }
    if (revision == 0) return null;
    if (decoded['tier'] != 'lite' || decoded['protocol'] != 1) {
      throw const FormatException('模型类型或协议不兼容');
    }
    if (!await _publication.synchronized(() => _lite.newer(revision)))
      return null;

    final size = decoded['archiveBytes'];
    final digest = decoded['sha256'];
    if (size is! int || size <= 0 || size > _maxModelArchiveBytes) {
      throw const FormatException('模型压缩包大小无效');
    }
    if (digest is! String || !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(digest)) {
      throw const FormatException('模型文件校验值无效');
    }
    return SbModelRelease(
      repository: repo,
      revision: revision,
      archiveBytes: size,
      sha256: digest.toLowerCase(),
    );
  }

  void cancelDownload() {
    if (download.value?.canCancel == true ||
        modelUpdateDownload.value?.canCancel == true) {
      _downloadCancelToken?.cancel('已取消下载');
    }
  }

  /// 官方包校验发布摘要；自定义链接与本地 ZIP 使用相同的兼容性检查。
  Future<bool> downloadModel({
    String? customUrl,
    String? replaceId,
    SbModelRelease? release,
  }) async {
    if (customUrl != null && !SbCustomStore.validLink(customUrl))
      throw const FormatException('请输入有效的模型链接');
    if ((customUrl == null) == (release == null)) {
      throw ArgumentError('Only one model source can be selected');
    }
    if (isDownloading) return false;
    final progressState = release == null ? download : modelUpdateDownload;
    progressState.value = (
      title: '正在连接',
      stats: null,
      fraction: null,
      canCancel: true,
    );
    final token = _downloadCancelToken = CancelToken();
    final tmpZip = File(
      path.join(
        tmpDirPath,
        'sb_model_${DateTime.now().millisecondsSinceEpoch}.zip',
      ),
    );
    try {
      await tmpZip.parent.create(recursive: true);
      final url = release?.assetUrl ?? customUrl!;
      final name = release != null ? '模型更新 ${release.version}' : '自定义模型';
      final sample = Stopwatch()..start();
      int lastReceived = 0;
      double speed = 0;
      final onProgress = (int received, int total) {
        final ms = sample.elapsedMilliseconds;
        final complete = total > 0 && received >= total;
        if (!complete && ms < 300) return;
        if (ms > 0 && received > lastReceived) {
          speed = (received - lastReceived) * 1000 / ms;
        }
        sample.reset();
        lastReceived = received;
        String mb(num bytes) => (bytes / (1024 * 1024)).toStringAsFixed(1);
        final rate = speed >= 1024 * 1024
            ? '${mb(speed)} MB/s'
            : '${(speed / 1024).round()} KB/s';
        final fraction = total > 0 ? (received / total).clamp(0.0, 1.0) : null;
        final size = fraction == null
            ? '${mb(received)} MB'
            : '${(fraction * 100).toStringAsFixed(1)}% · ${mb(received)} / ${mb(total)} MB';
        progressState.value = (
          title: '正在下载$name',
          stats: '$size · $rate',
          fraction: fraction,
          canCancel: !complete,
        );
      };
      if (release == null) {
        await Request.dio.download(
          url,
          tmpZip.path,
          cancelToken: token,
          options: Options(
            extra: {'account': const NoAccount()},
            receiveTimeout: const Duration(minutes: 20),
            followRedirects: true,
          ),
          onReceiveProgress: onProgress,
        );
      } else {
        await SbModelDownload.asset(
          Uri.parse(url),
          tmpZip,
          release.archiveBytes,
          token.whenCancel.then<void>((_) {}),
          onProgress,
        );
      }
      if (token.isCancelled) return false;
      progressState.value = (
        title: '正在校验文件',
        stats: null,
        fraction: null,
        canCancel: false,
      );
      if (release != null) {
        final digest = await sha256.bind(tmpZip.openRead()).first;
        if (digest.toString().toLowerCase() != release.sha256) {
          throw const FormatException('模型文件校验未通过，请重新检查更新');
        }
      }

      progressState.value = (
        title: '正在安装模型',
        stats: null,
        fraction: null,
        canCancel: false,
      );
      await _install.synchronized(
        () => _installZip(
          tmpZip.path,
          release,
          url: customUrl,
          replaceId: replaceId,
        ),
      );
      return true;
    } catch (e) {
      if (token.isCancelled) return false;
      rethrow;
    } finally {
      _downloadCancelToken = null;
      progressState.value = null;
      await removeSbTemporary(tmpZip);
    }
  }

  /// 从本地 ZIP 压缩包导入模型，校验必要文件与模型输入输出签名
  Future<void> importCustomZip(String zipPath, {String? replaceId}) async {
    if (isDownloading) throw const FormatException('请等待当前安装完成');
    download.value = (
      title: '正在导入自定义模型',
      stats: null,
      fraction: null,
      canCancel: false,
    );
    try {
      await _install.synchronized(
        () => _installZip(zipPath, null, replaceId: replaceId),
      );
    } finally {
      download.value = null;
    }
  }

  Future<void> _installZip(
    String zipPath,
    SbModelRelease? release, {
    String? url,
    String? replaceId,
  }) async {
    final zipFile = File(zipPath);
    if (!await zipFile.exists()) {
      throw FileSystemException('模型压缩包不存在', zipPath);
    }

    if (await zipFile.length() > _maxModelArchiveBytes)
      throw const FormatException('模型压缩包过大');
    final stagingDir = Directory(
      path.join(
        _modelsRootDir,
        release == null ? 'custom_staging' : 'lite_staging',
      ),
    );
    if (await FileSystemEntity.isLink(_modelsRootDir) ||
        await FileSystemEntity.isLink(stagingDir.path)) {
      throw const FileSystemException('模型目录不能是链接');
    }
    if (await stagingDir.exists()) {
      await stagingDir.delete(recursive: true);
    }
    await stagingDir.create(recursive: true);

    try {
      final inStream = InputFileStream(zipPath);
      try {
        final archive = ZipDecoder().decodeStream(inStream, verify: true);
        final extracted = <String>{};
        var totalExtractedBytes = 0;
        for (final entry in archive) {
          if (!entry.isFile) continue;
          final base = path.basename(entry.name);
          if (_requiredFiles.contains(base) ||
              base == 'sponsor_head_meta.json') {
            if (!extracted.add(base)) {
              throw FormatException('模型包包含重复文件：$base');
            }
            final limit = base.endsWith('.onnx')
                ? _maxOnnxModelBytes
                : _maxModelMetadataBytes;
            if (entry.size <= 0 || entry.size > limit) {
              throw FormatException('模型文件大小无效：$base');
            }
            final remaining = _maxExtractedModelBytes - totalExtractedBytes;
            final outStream = SbLimitedOutput(
              path.join(stagingDir.path, base),
              remaining < limit ? remaining : limit,
            );
            try {
              entry.writeContent(outStream);
              if (outStream.length != entry.size)
                throw FormatException('文件长度不符：$base');
              totalExtractedBytes += outStream.length;
            } finally {
              await outStream.close();
            }
          }
        }
      } finally {
        await inStream.close();
      }

      for (final req in _requiredFiles) {
        final f = File(path.join(stagingDir.path, req));
        if (!await f.exists() || await f.length() == 0) {
          throw FormatException('模型包缺少必要文件：$req');
        }
      }

      // 校验 CMVN JSON 格式
      final cmvnText = await File(
        path.join(stagingDir.path, 'sensevoice_cmvn.json'),
      ).readAsString();
      final cmvn = CmvnStats.fromJson(jsonDecode(cmvnText));
      if (cmvn.means.length != fbankLfrFeatDim) {
        throw const FormatException('模型的音频特征维度不匹配');
      }

      // 在独立会话试跑，避免播放页退出时取消安装验证。
      if (Platform.isAndroid) {
        const ort = SbOrtClient();
        try {
          for (final (name, role) in const [
            ('sensevoice_encoder.onnx', 'encoder'),
            ('sponsor_head.onnx', 'head'),
          ]) {
            final session = await ort.createSession(
              path.join(stagingDir.path, name),
              threads: 1,
              role: role,
              verify: true,
            );
            await session.close();
          }
        } on PlatformException catch (error, stack) {
          if (error.code != 'ORT_INCOMPATIBLE') rethrow;
          Error.throwWithStackTrace(
            const FormatException('此模型无法用于音频识别'),
            stack,
          );
        }
      }

      await _publication.synchronized(() async {
        await _prepareSlots();
        if (release == null) {
          await _custom.publish(
            stagingDir,
            url: url,
            replaceId: replaceId,
            activate: () async {
              final paths = await _customPaths();
              if (paths == null) throw const FormatException('模型安装不完整');
              _customInfo = await _infoForPaths(paths);
            },
          );
        } else {
          await _lite.publish(stagingDir, release.revision, release.sha256);
        }
        _selectionChanged();
      });
    } catch (_) {
      await removeSbTemporary(stagingDir);
      rethrow;
    }
  }
}
