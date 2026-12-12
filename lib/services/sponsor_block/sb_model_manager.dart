import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/services/sponsor_block/sb_fbank.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ort_client.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:get/get.dart' show Rxn;
import 'package:path/path.dart' as path;

typedef SbDownloadProgress = ({String text, double? fraction, bool canCancel});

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

/// 本地模型权重管理（内置轻量模型 v1.4 + 按需下载或本地导入完整模型）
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
  String get liteDir => path.join(_modelsRootDir, 'v1.4_builtin');
  String get _legacyLiteDir => path.join(_modelsRootDir, 'v1.3_builtin');
  String get fullDir => path.join(_modelsRootDir, 'v1_full');

  CancelToken? _downloadCancelToken;
  final download = Rxn<SbDownloadProgress>();
  bool get isDownloading => download.value != null;

  /// 检查完整模型是否已安装就绪
  Future<bool> isFullModelInstalled() async {
    for (final name in _requiredFiles) {
      final f = File(path.join(fullDir, name));
      if (!await f.exists() || await f.length() < 1024) {
        return false;
      }
    }
    return true;
  }

  /// 获取当前选定档位的模型文件路径；完整模型未安装时自动回退到内置轻量模型
  Future<SbModelPaths> resolveActiveModelPaths() async {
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

    await _ensureBuiltinLiteExtracted();
    return SbModelPaths(
      tier: SbModelTier.lite,
      encoderPath: path.join(liteDir, 'sensevoice_encoder.onnx'),
      headPath: path.join(liteDir, 'sponsor_head.onnx'),
      cmvnPath: path.join(liteDir, 'sensevoice_cmvn.json'),
      metaPath: path.join(liteDir, 'sponsor_head_meta.json'),
    );
  }

  Future<String> activeModelKey() async {
    final paths = await resolveActiveModelPaths();
    final encLen = await File(paths.encoderPath).length();
    final headLen = await File(paths.headPath).length();
    return '${paths.tier.name}:$encLen:$headLen';
  }

  Future<void> _ensureBuiltinLiteExtracted() async {
    final oldDir = Directory(_legacyLiteDir);
    if (await oldDir.exists()) {
      try {
        await oldDir.delete(recursive: true);
      } catch (_) {}
    }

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
    if (download.value?.canCancel == true) _downloadCancelToken?.cancel('已取消下载');
  }

  /// 在线下载完整模型包并校验 SHA256 与模型结构
  Future<bool> downloadFullModel() async {
    if (isDownloading) return false;
    download.value = (text: '正在连接', fraction: null, canCancel: true);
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
      final sample = Stopwatch()..start();
      int lastReceived = 0;
      double speed = 0;
      await Request.dio.download(
        url,
        tmpZip.path,
        cancelToken: token,
        options: Options(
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
          final fraction = total > 0 ? (received / total).clamp(0.0, 1.0) : null;
          final size = fraction == null
              ? '${mb(received)} MB'
              : '${(fraction * 100).toStringAsFixed(1)}% · ${mb(received)} / ${mb(total)} MB';
          download.value = (text: '正在下载完整模型 $size · $rate', fraction: fraction, canCancel: !complete);
        },
      );

      if (token.isCancelled) return false;
      download.value = (text: '正在校验文件', fraction: null, canCancel: false);
      final digest = await sha256.bind(tmpZip.openRead()).first;
      final actualHash = digest.toString().toLowerCase();
      if (actualHash != v1FullExpectedSha256) {
        throw const FormatException('下载文件校验未通过，请检查网络或下载代理设置');
      }

      download.value = (text: '正在安装模型', fraction: null, canCancel: false);
      await importFullModelZip(tmpZip.path);
      return true;
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) return false;
      rethrow;
    } finally {
      _downloadCancelToken = null;
      download.value = null;
      try {
        if (await tmpZip.exists()) await tmpZip.delete();
      } catch (_) {}
    }
  }

  /// 从本地 ZIP 压缩包导入模型，校验必要文件与模型输入输出签名
  Future<void> importFullModelZip(String zipPath) async {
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
          throw FormatException('模型包缺少必要文件：$req');
        }
      }

      // 校验 CMVN JSON 格式
      final cmvnText = await File(
        path.join(stagingDir.path, 'sensevoice_cmvn.json'),
      ).readAsString();
      CmvnStats.fromJson(jsonDecode(cmvnText));

      // 在 Android 上直接通过 ONNX Runtime 验证模型输入输出契约
      if (Platform.isAndroid) {
        const ort = SbOrtClient();
        SbOrtSession? enc;
        SbOrtSession? head;
        try {
          enc = await ort.createSession(
            path.join(stagingDir.path, 'sensevoice_encoder.onnx'),
            threads: 1,
            role: 'encoder',
          );
          head = await ort.createSession(
            path.join(stagingDir.path, 'sponsor_head.onnx'),
            threads: 1,
            role: 'head',
          );
        } finally {
          try {
            await enc?.close();
          } catch (_) {}
          try {
            await head?.close();
          } catch (_) {}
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
