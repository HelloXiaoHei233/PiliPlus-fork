import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/services/logger.dart' show logger;
import 'package:PiliPlus/services/sponsor_block/sb_fbank.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_info.dart';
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

/// 本地模型权重管理（内置轻量模型 + 按需下载或本地导入完整模型）
class SbModelManager {
  SbModelManager._();
  static final SbModelManager instance = SbModelManager._();

  static const String v1FullDownloadUrl =
      'https://github.com/std-microblock/SponsorSkipperNet/releases/download/v1.4.0/sponsorskippernet-models-v1-full-1.4.0.zip';
  static const String v1FullExpectedSha256 =
      '6b5a0b0552a381548d3b3d03d76f89fa456089c90dd91415b8c10b893e1ee584';

  static const List<String> _requiredFiles = [
    'sensevoice_encoder.onnx',
    'sponsor_head.onnx',
    'sensevoice_cmvn.json',
  ];

  String get _modelsRootDir => path.join(appSupportDirPath, 'sb_models');
  static final _builtinName = RegExp(r'^v[0-9]+(?:\.[0-9]+)+_builtin$');
  String get fullDir => path.join(_modelsRootDir, 'v1_full');

  CancelToken? _downloadCancelToken;
  final download = Rxn<SbDownloadProgress>();
  bool get isDownloading => download.value != null;

  late final Future<SbModelInfo> builtinInfo = rootBundle
      .loadString('assets/models/sponsor_head_meta.json')
      .then((text) => SbModelInfo.fromMetadata(text, lite: true));

  File get _customMarker => File(path.join(fullDir, 'custom.id'));

  Future<SbModelInfo?>? _installed;
  // Serialize staging separately: downloads and test runs never hold the
  // publication lock used to open the two sessions.
  final _install = Lock();
  final _publication = Lock();

  Future<SbModelInfo?> installedInfo() =>
      _publication.synchronized(_installedInfo);

  Future<SbModelInfo?> _installedInfo() => _installed ??= _readInstalledInfo();

  Future<SbModelInfo> selectedInfo() async {
    if (Pref.sbModelTier == SbModelTier.full.code) {
      final installed = await installedInfo();
      if (installed != null) return installed;
    }
    return builtinInfo;
  }

  Future<void> select(SbModelTier tier) => _publication.synchronized(
    () => GStorage.setting.put(SettingBoxKey.sbModelTier, tier.code),
  );

  Future<T> withActiveModel<T>(
    Future<T> Function(SbModelPaths paths, String key, SbModelInfo info) use,
  ) => _publication.synchronized(() async {
    final paths = await _resolveActiveModelPaths();
    final key = await _modelKey(paths);
    final info = paths.tier == SbModelTier.lite
        ? await builtinInfo
        : (await _installedInfo())!;
    return use(paths, key, info);
  });

  Future<SbModelInfo?> _readInstalledInfo() async {
    if (!await isFullModelInstalled()) return null;
    final meta = File(path.join(fullDir, 'sponsor_head_meta.json'));
    final custom = await _customMarker.exists();
    String? text;
    if (await meta.exists()) {
      text = utf8.decode(await meta.readAsBytes(), allowMalformed: true);
    }
    return SbModelInfo.fromMetadata(text, lite: false, custom: custom);
  }

  /// 检查完整模型是否已安装就绪
  Future<bool> isFullModelInstalled() async {
    for (final name in _requiredFiles) {
      final f = File(path.join(fullDir, name));
      if (!await f.exists() || await f.length() == 0) {
        return false;
      }
    }
    return true;
  }

  /// 获取当前选定档位的模型文件路径；完整模型未安装时自动回退到内置轻量模型
  Future<SbModelPaths> _resolveActiveModelPaths() async {
    final preferred = SbModelTier.fromCode(Pref.sbModelTier);
    if (preferred == SbModelTier.full && await isFullModelInstalled()) {
      final metaFile = File(path.join(fullDir, 'sponsor_head_meta.json'));
      return SbModelPaths(
        tier: SbModelTier.full,
        encoderPath: path.join(fullDir, 'sensevoice_encoder.onnx'),
        headPath: path.join(fullDir, 'sponsor_head.onnx'),
        cmvnPath: path.join(fullDir, 'sensevoice_cmvn.json'),
        metaPath: await metaFile.exists() ? metaFile.path : null,
      );
    }

    final liteDir = await _ensureBuiltinLiteExtracted();
    return SbModelPaths(
      tier: SbModelTier.lite,
      encoderPath: path.join(liteDir, 'sensevoice_encoder.onnx'),
      headPath: path.join(liteDir, 'sponsor_head.onnx'),
      cmvnPath: path.join(liteDir, 'sensevoice_cmvn.json'),
      metaPath: path.join(liteDir, 'sponsor_head_meta.json'),
    );
  }

  Future<String> _modelKey(SbModelPaths paths) async {
    // 同尺寸的不同自定义权重不能复用特征、会话或已扫描状态。
    if (paths.tier == SbModelTier.full && await _customMarker.exists()) {
      return 'custom:${await _customMarker.readAsString()}';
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

  // Only the engine calls this inside withActiveModel, after closing any
  // partially opened sessions. Never retry an installed model or cancellation.
  Future<void> openSessions(
    SbModelPaths paths, {
    required bool Function() cancelled,
    required Future<void> Function() open,
  }) async {
    try {
      await open();
    } on PlatformException catch (error, stack) {
      if (paths.tier != SbModelTier.lite ||
          error.code != 'ORT_CREATE_FAILED' ||
          cancelled())
        rethrow;
      logger.w('内置模型加载失败，重新提取一次', error: error, stackTrace: stack);
      await _ensureBuiltinLiteExtracted(force: true);
      if (cancelled()) rethrow;
      await open();
    }
  }

  String resolveFullDownloadUrl() {
    final mirror = Pref.sbMirrorPrefix.trim();
    if (mirror.isEmpty) return v1FullDownloadUrl;
    final prefix = mirror.endsWith('/') ? mirror : '$mirror/';
    return '$prefix$v1FullDownloadUrl';
  }

  void cancelDownload() {
    if (download.value?.canCancel == true)
      _downloadCancelToken?.cancel('已取消下载');
  }

  /// 官方包校验发布摘要；自定义链接与本地 ZIP 使用相同的兼容性检查。
  Future<bool> downloadFullModel({String? customUrl}) async {
    if (isDownloading) return false;
    download.value = (
      title: '正在连接',
      stats: null,
      fraction: null,
      canCancel: true,
    );
    final token = _downloadCancelToken = CancelToken();
    final tmpZip = File(
      path.join(
        tmpDirPath,
        'sb_v1_full_${DateTime.now().millisecondsSinceEpoch}.zip',
      ),
    );
    try {
      await tmpZip.parent.create(recursive: true);
      final url = customUrl ?? resolveFullDownloadUrl();
      final name = customUrl == null ? '完整模型' : '自定义模型';
      final sample = Stopwatch()..start();
      int lastReceived = 0;
      double speed = 0;
      await Request.dio.download(
        url,
        tmpZip.path,
        cancelToken: token,
        options: Options(
          extra: {'account': const NoAccount()},
          receiveTimeout: const Duration(minutes: 20),
          followRedirects: true,
        ),
        onReceiveProgress: (received, total) {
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
          final fraction = total > 0
              ? (received / total).clamp(0.0, 1.0)
              : null;
          final size = fraction == null
              ? '${mb(received)} MB'
              : '${(fraction * 100).toStringAsFixed(1)}% · ${mb(received)} / ${mb(total)} MB';
          download.value = (
            title: '正在下载$name',
            stats: '$size · $rate',
            fraction: fraction,
            canCancel: !complete,
          );
        },
      );

      if (token.isCancelled) return false;
      download.value = (
        title: '正在校验文件',
        stats: null,
        fraction: null,
        canCancel: false,
      );
      if (customUrl == null) {
        final digest = await sha256.bind(tmpZip.openRead()).first;
        if (digest.toString().toLowerCase() != v1FullExpectedSha256) {
          throw const FormatException('完整模型文件校验未通过，请重新下载');
        }
      }

      download.value = (
        title: '正在安装模型',
        stats: null,
        fraction: null,
        canCancel: false,
      );
      await importFullModelZip(tmpZip.path, custom: customUrl != null);
      return true;
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) return false;
      rethrow;
    } finally {
      _downloadCancelToken = null;
      download.value = null;
      await removeSbTemporary(tmpZip);
    }
  }

  /// 从本地 ZIP 压缩包导入模型，校验必要文件与模型输入输出签名
  Future<void> importFullModelZip(String zipPath, {bool custom = true}) =>
      _install.synchronized(() => _installZip(zipPath, custom));

  Future<void> _installZip(String zipPath, bool custom) async {
    final zipFile = File(zipPath);
    if (!await zipFile.exists()) {
      throw FileSystemException('模型压缩包不存在', zipPath);
    }

    final stagingDir = Directory('${fullDir}_staging');
    if (await stagingDir.exists()) {
      await stagingDir.delete(recursive: true);
    }
    await stagingDir.create(recursive: true);

    try {
      final inStream = InputFileStream(zipPath);
      try {
        final archive = ZipDecoder().decodeStream(inStream);
        for (final entry in archive) {
          if (!entry.isFile) continue;
          final base = path.basename(entry.name);
          if (_requiredFiles.contains(base) ||
              base == 'sponsor_head_meta.json') {
            final outStream = OutputFileStream(
              path.join(stagingDir.path, base),
            );
            try {
              entry.writeContent(outStream);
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
          Error.throwWithStackTrace(const FormatException('此模型无法用于音频识别'), stack);
        }
      }

      if (custom) {
        await File(path.join(stagingDir.path, 'custom.id'))
            .writeAsString(DateTime.now().microsecondsSinceEpoch.toString());
      }
      await _publication.synchronized(() async {
        final targetDir = Directory(fullDir);
        final previous = Directory('${fullDir}_previous');
        if (await previous.exists()) await previous.delete(recursive: true);
        final replace = await targetDir.exists();
        if (replace) await targetDir.rename(previous.path);
        try {
          await stagingDir.rename(fullDir);
          _installed = null;
        } catch (_) {
          if (replace) await previous.rename(fullDir);
          rethrow;
        }
        if (replace) await removeSbTemporary(previous);
        await GStorage.setting.put(
          SettingBoxKey.sbModelTier,
          SbModelTier.full.code,
        );
      });
    } catch (_) {
      await removeSbTemporary(stagingDir);
      rethrow;
    }
  }

  Future<void> deleteFullModel() => _publication.synchronized(() async {
    final dir = Directory(fullDir);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    _installed = null;
    await GStorage.setting.put(
      SettingBoxKey.sbModelTier,
      SbModelTier.lite.code,
    );
  });
}
