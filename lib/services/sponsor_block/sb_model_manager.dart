import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as path;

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

/// 端侧模型权重生命周期管理（内置 v1.3 轻量默认版 + 按需下载/离线导入 v1-full 完整版）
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
  String get liteDir => path.join(_modelsRootDir, 'v1.3_builtin');
  String get fullDir => path.join(_modelsRootDir, 'v1_full');

  CancelToken? _downloadCancelToken;
  bool get isDownloading =>
      _downloadCancelToken != null && !_downloadCancelToken!.isCancelled;

  /// 检查 v1-full 是否已下载就绪且文件完整
  Future<bool> isFullModelInstalled() async {
    for (final name in _requiredFiles) {
      final f = File(path.join(fullDir, name));
      if (!await f.exists() || await f.length() < 1024) {
        return false;
      }
    }
    return true;
  }

  /// 获取当前选定档位的可用模型磁盘路径（若选了 v1-full 但未下载，自动回退到内置 v1.3）
  Future<SbModelPaths> resolveActiveModelPaths() async {
    final preferred = SbModelTier.fromCode(Pref.sbModelTier);
    if (preferred == SbModelTier.fullV1 && await isFullModelInstalled()) {
      final metaFile = File(path.join(fullDir, 'sponsor_head_meta.json'));
      return SbModelPaths(
        tier: SbModelTier.fullV1,
        encoderPath: path.join(fullDir, 'sensevoice_encoder.onnx'),
        headPath: path.join(fullDir, 'sponsor_head.onnx'),
        cmvnPath: path.join(fullDir, 'sensevoice_cmvn.json'),
        metaPath: await metaFile.exists() ? metaFile.path : null,
      );
    }

    await _ensureBuiltinLiteExtracted();
    return SbModelPaths(
      tier: SbModelTier.liteV13,
      encoderPath: path.join(liteDir, 'sensevoice_encoder.onnx'),
      headPath: path.join(liteDir, 'sponsor_head.onnx'),
      cmvnPath: path.join(liteDir, 'sensevoice_cmvn.json'),
      metaPath: path.join(liteDir, 'sponsor_head_meta.json'),
    );
  }

  Future<String> activeModelKey() async {
    final paths = await resolveActiveModelPaths();
    final stamp = <String>[];
    for (final filePath in [paths.encoderPath, paths.headPath]) {
      final stat = await File(filePath).stat();
      stamp.add('${stat.size}-${stat.modified.microsecondsSinceEpoch}');
    }
    return '${paths.tier.name}:${stamp.join(':')}';
  }

  /// 原子化释放 APK 内置的 v1.3 权重到应用支持目录，防止半截损坏文件
  Future<void> _ensureBuiltinLiteExtracted() async {
    await Directory(liteDir).create(recursive: true);
    const assetFiles = [
      'sensevoice_encoder.onnx',
      'sponsor_head.onnx',
      'sensevoice_cmvn.json',
      'sponsor_head_meta.json',
    ];
    for (final name in assetFiles) {
      final dst = File(path.join(liteDir, name));
      if (await dst.exists() && await dst.length() > 512) {
        continue;
      }
      final data = await rootBundle.load('assets/models/$name');
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      final tmp = File('${dst.path}.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      if (await dst.exists()) {
        await dst.delete();
      }
      await tmp.rename(dst.path);
    }
  }

  String resolveFullDownloadUrl() {
    final mirror = Pref.sbMirrorPrefix.trim();
    if (mirror.isEmpty) return v1FullDownloadUrl;
    final prefix = mirror.endsWith('/') ? mirror : '$mirror/';
    return '$prefix$v1FullDownloadUrl';
  }

  void cancelDownload() {
    _downloadCancelToken?.cancel('用户取消下载');
    _downloadCancelToken = null;
  }

  /// 按需在线下载 v1-full 完整版模型包并执行 SHA256 校验与原子解压
  Future<void> downloadFullModel({
    void Function(int received, int total, String stage)? onProgress,
  }) async {
    if (isDownloading) return;
    final token = _downloadCancelToken = CancelToken();
    final tmpZip = File(
      path.join(
        tmpDirPath,
        'sb_v1_full_${DateTime.now().millisecondsSinceEpoch}.zip',
      ),
    );
    try {
      await tmpZip.parent.create(recursive: true);
      final url = resolveFullDownloadUrl();
      onProgress?.call(0, 1, '正在连接下载源...');
      await Request.dio.download(
        url,
        tmpZip.path,
        cancelToken: token,
        options: Options(
          receiveTimeout: const Duration(minutes: 20),
          followRedirects: true,
        ),
        onReceiveProgress: (received, total) {
          onProgress?.call(received, total, '正在下载 v1-full 权重...');
        },
      );

      onProgress?.call(1, 1, '正在校验 SHA256 完整性...');
      final digest = await sha256.bind(tmpZip.openRead()).first;
      final actualHash = digest.toString().toLowerCase();
      if (actualHash != v1FullExpectedSha256) {
        throw FormatException(
          'SHA256 校验不匹配（可能下载损坏或镜像劫持）：expected=${v1FullExpectedSha256.substring(0, 12)}..., got=${actualHash.substring(0, 12)}...',
        );
      }

      onProgress?.call(1, 1, '正在解压部署模型文件...');
      await importFullModelZip(tmpZip.path, verifySha256: false);
    } finally {
      _downloadCancelToken = null;
      try {
        if (await tmpZip.exists()) await tmpZip.delete();
      } catch (_) {}
    }
  }

  /// 支持用户从本地手动选择已下载好的 `sponsorskippernet-models-v1-full-*.zip` 导入
  Future<void> importFullModelZip(
    String zipPath, {
    bool? verifySha256,
    Future<bool> Function(String warning)? onVerificationWarning,
  }) async {
    final zipFile = File(zipPath);
    if (!await zipFile.exists()) {
      throw FileSystemException('模型压缩包不存在', zipPath);
    }

    // Official v1-full release: enforce the pinned hash. Other ZIPs may be custom
    // models, so warn and let the user explicitly decide whether to trust/import them.
    final digest = await sha256.bind(zipFile.openRead()).first;
    final actualHash = digest.toString().toLowerCase();
    final isOfficial = actualHash == v1FullExpectedSha256;
    final shouldVerify = verifySha256 ?? isOfficial;
    if (!isOfficial && shouldVerify) {
      throw const FormatException('该模型包 SHA256 不匹配官方 v1-full');
    }
    if (!isOfficial && onVerificationWarning != null) {
      final accepted = await onVerificationWarning(
        '这个 ZIP 不是已知的 SponsorSkipperNet 官方 v1-full 包（SHA256：${actualHash.substring(0, 12)}…）。'
        '若它是你自己的其他 ONNX 模型，可继续导入；导入后仍会校验文件结构与模型输入输出签名。',
      );
      if (!accepted) throw const FormatException('用户取消了未验证模型导入');
    } else if (!isOfficial) {
      throw const FormatException('非官方模型包需要先确认校验警告');
    }

    final stagingDir = Directory('${fullDir}_staging');
    if (await stagingDir.exists()) {
      await stagingDir.delete(recursive: true);
    }
    await stagingDir.create(recursive: true);

    try {
      final inStream = InputFileStream(zipPath);
      final archive = ZipDecoder().decodeStream(inStream);
      for (final entry in archive) {
        if (!entry.isFile) continue;
        final base = path.basename(entry.name);
        if (_requiredFiles.contains(base) || base == 'sponsor_head_meta.json') {
          final outPath = path.join(stagingDir.path, base);
          final outStream = OutputFileStream(outPath);
          entry.writeContent(outStream);
          await outStream.close();
        }
      }
      await inStream.close();

      for (final req in _requiredFiles) {
        final f = File(path.join(stagingDir.path, req));
        if (!await f.exists() || await f.length() < 1024) {
          throw FormatException('模型包缺少必要权重文件：$req');
        }
      }

      final targetDir = Directory(fullDir);
      if (await targetDir.exists()) {
        await targetDir.delete(recursive: true);
      }
      await stagingDir.rename(fullDir);
    } catch (_) {
      try {
        if (await stagingDir.exists()) {
          await stagingDir.delete(recursive: true);
        }
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> deleteFullModel() async {
    final dir = Directory(fullDir);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }
}
