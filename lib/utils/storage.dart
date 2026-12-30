import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show FontWeight;

import 'package:PiliPlus/models/model_owner.dart';
import 'package:PiliPlus/models/user/danmaku_rule_adapter.dart';
import 'package:PiliPlus/models/user/info.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart'
    show SbModelTier, SbPolicy;
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account_adapter.dart';
import 'package:PiliPlus/utils/accounts/account_type_adapter.dart';
import 'package:PiliPlus/utils/accounts/cookie_jar_adapter.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/set_int_adapter.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as path;

abstract final class GStorage {
  static late final Box<UserInfoData> userInfo;
  static late final Box<dynamic> historyWord;
  static late final Box<dynamic> localCache;
  static late final Box<dynamic> setting;
  static late final Box<dynamic> video;
  static late final Box<int> watchProgress;
  static late final Box<Uint8List>? reply;

  static Future<void> init() async {
    Hive.init(path.join(appSupportDirPath, 'hive'));
    regAdapter();

    await Future.wait([
      // 登录用户信息
      Hive.openBox<UserInfoData>(
        'userInfo',
        compactionStrategy: (int entries, int deletedEntries) {
          return deletedEntries > 2;
        },
      ).then((res) => userInfo = res),
      // 本地缓存
      Hive.openBox(
        'localCache',
        compactionStrategy: (int entries, int deletedEntries) {
          return deletedEntries > 4;
        },
      ).then((res) => localCache = res),
      // 设置
      Hive.openBox('setting').then((box) async {
        setting = box;
        await migrateLegacyFontWeight();
        await migrateLegacySbPrefs();
      }),
      // 搜索历史
      Hive.openBox(
        'historyWord',
        compactionStrategy: (int entries, int deletedEntries) {
          return deletedEntries > 10;
        },
      ).then((res) => historyWord = res),
      // 视频设置
      Hive.openBox('video').then((res) => video = res),
      Accounts.init(),
      Hive.openBox<int>(
        'watchProgress',
        keyComparator: _intStrDescKeyComparator,
        compactionStrategy: (entries, deletedEntries) {
          return deletedEntries > 4;
        },
      ).then((res) => watchProgress = res),
    ]);

    if (Pref.saveReply) {
      reply = await Hive.openBox<Uint8List>(
        'reply',
        keyComparator: _intStrDescKeyComparator,
        compactionStrategy: (entries, deletedEntries) {
          return deletedEntries > 10;
        },
      );
    } else {
      reply = null;
    }
  }

  // Assigned after startup. Restoring settings may leave a player mounted.
  static Future<void> Function()? onSbModeChanged;

  static const _oldWeight = 'appFontWeight';

  // Older releases used -1 for the default, otherwise a FontWeight index.
  static int? _weightIndex(Object? value) =>
      value is int && value >= 0 && value < FontWeight.values.length
      ? value
      : null;

  static Future<void> migrateLegacyFontWeight() async {
    if (!setting.containsKey(_oldWeight)) return;
    const key = SettingBoxKey.appFontWeightV2;
    final index = _weightIndex(setting.get(_oldWeight));
    if (index != null && !setting.containsKey(key)) await setting.put(key, index);
    await setting.delete(_oldWeight);
  }

  static bool _legacyAiOff(Object? enabled, Object? tier) =>
      enabled == false &&
      (tier == null ||
          tier == SbModelTier.lite.code ||
          tier == SbModelTier.legacyFull.code);

  static Future<void> migrateLegacySbPrefs() async {
    const old = SettingBoxKey.sbEnableAi;
    if (!setting.containsKey(old)) return;
    if (_legacyAiOff(
      setting.get(old),
      setting.get(SettingBoxKey.sbModelTier),
    )) {
      // A failed write must leave the old opt-out available for the next boot.
      await setting.put(SettingBoxKey.sbModelTier, SbModelTier.database.code);
    }
    await setting.delete(old);
  }

  static Future<void> _restoreSettings(Map values) async {
    final incoming = Map<dynamic, dynamic>.of(values);
    if (_weightIndex(incoming.remove(_oldWeight)) case final weight?) {
      incoming.putIfAbsent(SettingBoxKey.appFontWeightV2, () => weight);
    }
    const tier = SettingBoxKey.sbModelTier;
    if (_legacyAiOff(
      incoming.remove(SettingBoxKey.sbEnableAi),
      incoming[tier],
    )) {
      incoming[tier] = SbModelTier.database.code;
    }
    double threshold(String key, double fallback) {
      if (!incoming.containsKey(key)) return fallback;
      final raw = incoming[key];
      if (raw is! num || !raw.isFinite || raw < 0 || raw > 1) {
        throw const FormatException('备份中的识别阈值无效');
      }
      final value = raw.toDouble();
      incoming[key] = value;
      return value;
    }

    final next = SbPolicy(
      threshold(SettingBoxKey.sbSponsorThreshold, SbPolicy.defaults.sponsor),
      threshold(SettingBoxKey.sbOtherThreshold, SbPolicy.defaults.other),
    );
    var wasDatabaseOnly = Pref.sbDatabaseOnly;
    try {
      await SbDatabase.instance.changeThresholds(next, () async {
        wasDatabaseOnly = Pref.sbDatabaseOnly;
        if (incoming.isEmpty) {
          await setting.clear();
          return;
        }
        final obsolete = setting.keys
            .where((key) => !incoming.containsKey(key))
            .toList();
        await setting.putAll(incoming);
        if (obsolete.isNotEmpty) await setting.deleteAll(obsolete);
      }, saveUnchanged: true);
    } finally {
      // Mode callbacks can query SQLite: run them outside the policy transaction.
      if (wasDatabaseOnly != Pref.sbDatabaseOnly) await onSbModeChanged?.call();
    }
  }

  static Future<void> resetSettings() => _restoreSettings(const {});

  static String exportAllSettings() {
    return Utils.jsonEncoder.convert({
      setting.name: setting.toMap(),
      video.name: video.toMap(),
    });
  }

  static Future<void> importAllSettings(String data) =>
      importAllJsonSettings(jsonDecode(data));

  static Future<List<void>> importAllJsonSettings(
    Map<String, dynamic> map,
  ) {
    final settings = map[setting.name];
    final playback = map[video.name];
    if (settings is! Map || playback is! Map) {
      return Future.error(const FormatException('设置备份格式无效'));
    }
    // A rejected threshold or a failed policy write must not clear playback.
    final restored = _restoreSettings(settings);
    return Future.wait([
      restored,
      restored.then((_) async {
        await video.clear();
        await video.putAll(playback);
      }),
    ]);
  }

  static void regAdapter() {
    Hive
      ..registerAdapter(OwnerAdapter())
      ..registerAdapter(UserInfoDataAdapter())
      ..registerAdapter(LevelInfoAdapter())
      ..registerAdapter(BiliCookieJarAdapter())
      ..registerAdapter(LoginAccountAdapter())
      ..registerAdapter(AccountTypeAdapter())
      ..registerAdapter(SetIntAdapter())
      ..registerAdapter(RuleFilterAdapter());
  }

  static Future<List<void>> compact() {
    return Future.wait([
      userInfo.compact(),
      historyWord.compact(),
      localCache.compact(),
      setting.compact(),
      video.compact(),
      Accounts.account.compact(),
      watchProgress.compact(),
      ?reply?.compact(),
    ]);
  }

  static Future<List<void>> close() {
    return Future.wait([
      userInfo.close(),
      historyWord.close(),
      localCache.close(),
      setting.close(),
      video.close(),
      Accounts.account.close(),
      watchProgress.close(),
      ?reply?.close(),
    ]);
  }

  static Future<List<void>> clear() {
    return Future.wait([
      userInfo.clear(),
      historyWord.clear(),
      localCache.clear(),
      resetSettings(),
      video.clear(),
      Accounts.clear(),
      watchProgress.clear(),
      ?reply?.clear(),
    ]);
  }

  static int _intStrDescKeyComparator(dynamic k1, dynamic k2) {
    if (k1 is int) {
      if (k2 is int) {
        return k2.compareTo(k1);
      } else {
        return -1;
      }
    } else if (k2 is String) {
      final lenCompare = k2.length.compareTo((k1 as String).length);
      if (lenCompare == 0) {
        return k2.compareTo(k1);
      } else {
        return lenCompare;
      }
    } else {
      return 1;
    }
  }
}
