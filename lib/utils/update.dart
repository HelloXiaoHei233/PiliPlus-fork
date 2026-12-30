import 'dart:io' show Platform;

import 'package:PiliPlus/build_config.dart';
import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/services/logger.dart' show logger;
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

abstract final class Update {
  // Only release builds of the fork opt in. Keep upstream and DEV clients
  // on their existing update source.
  static const _repo = String.fromEnvironment('pili.releaseRepo');
  static bool get _fork => Platform.isAndroid && _repo.isNotEmpty;
  static String get _source =>
      _fork ? 'https://github.com/$_repo' : Constants.sourceCodeUrl;

  static (int, Map)? pickLatestForkAndroidRelease(List entries) {
    final tag = RegExp(r'^android-([0-9]+)$');
    (int, Map)? latest;
    for (final entry in entries.whereType<Map>()) {
      if (entry['draft'] != false || entry['prerelease'] != false) continue;
      final match = tag.firstMatch(entry['tag_name'].toString());
      if (match == null) continue;
      final code = int.tryParse(match[1]!);
      if (code != null && (latest == null || code > latest.$1)) {
        latest = (code, entry);
      }
    }
    return latest;
  }

  static List<Map> releaseList(Object? data) {
    if (data is! List || data.isEmpty) {
      throw const FormatException('发布列表无效');
    }
    final entries = data
        .whereType<Map>()
        .where((r) => r['tag_name'] is String)
        .toList();
    if (entries.isEmpty) throw const FormatException('发布信息无效');
    return entries;
  }

  // 检查更新
  static Future<void> checkUpdate([bool isAuto = true]) async {
    if (kDebugMode) return;
    SmartDialog.dismiss();
    try {
      final res = await Request().get(
        _fork
            ? 'https://api.github.com/repos/$_repo/releases?per_page=100'
            : Api.latestApp,
        options: Options(
          headers: {'user-agent': BrowserUa.mob},
          extra: {'account': const NoAccount()},
        ),
      );
      final entries = releaseList(res.data);
      final Map data;
      final bool upToDate;
      if (_fork) {
        final latest = pickLatestForkAndroidRelease(entries);
        if (latest == null) {
          if (!isAuto) SmartDialog.showToast('暂无可用的 Android 发布版');
          return;
        }
        data = latest.$2;
        upToDate = BuildConfig.versionCode >= latest.$1;
      } else {
        data = entries.first;
        final created = data['created_at'];
        if (created is! String) throw const FormatException('发布时间无效');
        final latest = DateTime.parse(created).millisecondsSinceEpoch ~/ 1000;
        upToDate = BuildConfig.buildTime >= latest;
      }
      if (upToDate) {
        if (!isAuto) {
          SmartDialog.showToast('已是最新版本');
        }
      } else {
        SmartDialog.show(
          animationType: SmartAnimationType.centerFade_otherSlide,
          builder: (context) {
            final colorScheme = ColorScheme.of(context);
            Widget downloadBtn(String text, {String? ext}) => TextButton(
              onPressed: () => onDownload(data, ext: ext),
              child: Text(text),
            );
            return AlertDialog(
              title: const Text('🎉 发现新版本 '),
              content: SizedBox(
                height: 280,
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${data['tag_name']}',
                        style: const TextStyle(fontSize: 20),
                      ),
                      const SizedBox(height: 8),
                      Text('${data['body']}'),
                      TextButton(
                        onPressed: () => PageUtils.launchURL(
                          _fork
                              ? '$_source/releases/tag/${data['tag_name']}'
                              : '$_source/commits/main',
                        ),
                        child: Text(
                          _fork ? '查看发布详情' : '点此查看完整更新(即commit)内容',
                          style: TextStyle(color: colorScheme.primary),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                if (isAuto)
                  TextButton(
                    onPressed: () {
                      SmartDialog.dismiss();
                      GStorage.setting.put(SettingBoxKey.autoUpdate, false);
                    },
                    child: Text(
                      '不再提醒',
                      style: TextStyle(color: colorScheme.outline),
                    ),
                  ),
                TextButton(
                  onPressed: SmartDialog.dismiss,
                  child: Text(
                    '取消',
                    style: TextStyle(color: colorScheme.outline),
                  ),
                ),
                if (Platform.isWindows) ...[
                  downloadBtn('zip', ext: 'zip'),
                  downloadBtn('exe', ext: 'exe'),
                ] else if (Platform.isLinux) ...[
                  downloadBtn('rpm', ext: 'rpm'),
                  downloadBtn('deb', ext: 'deb'),
                  downloadBtn('targz', ext: 'tar.gz'),
                ] else
                  downloadBtn('Github'),
              ],
            );
          },
        );
      }
    } on Exception catch (e, stack) {
      logger.w('检查更新失败：${e.runtimeType}', stackTrace: stack);
      if (!isAuto) SmartDialog.showToast('检查更新失败，请稍后重试');
    }
  }

  // 下载适用于当前系统的安装包
  static Future<void> onDownload(Map data, {String? ext}) async {
    SmartDialog.dismiss();
    try {
      final assets = data['assets'];
      if (assets is! List) throw const FormatException('发布附件无效');
      void download(String plat) {
        for (final item in assets.whereType<Map>()) {
          final name = item['name'];
          final url = item['browser_download_url'];
          if (name is String &&
              url is String &&
              name.contains(plat) &&
              (ext == null || ext.isEmpty || name.endsWith(ext))) {
            PageUtils.launchURL(url);
            return;
          }
        }
        throw UnsupportedError('platform not found: $plat');
      }

      if (Platform.isAndroid) {
        // 获取设备信息
        AndroidDeviceInfo androidInfo = await DeviceInfoPlugin().androidInfo;
        // [arm64-v8a]
        if (_fork) {
          for (final abi in androidInfo.supportedAbis) {
            final file = 'PiliPlus_android_$abi.apk';
            if (assets.whereType<Map>().any((a) => a['name'] == file)) {
              PageUtils.launchURL(
                '$_source/releases/download/${data['tag_name']}/$file',
              );
              return;
            }
          }
          PageUtils.launchURL('$_source/releases');
          return;
        }
        download(androidInfo.supportedAbis.first);
      } else {
        download(Platform.operatingSystem);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('download error: $e');
      PageUtils.launchURL('$_source/releases/latest');
    }
  }
}
