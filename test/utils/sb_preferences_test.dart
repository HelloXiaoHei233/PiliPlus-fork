import 'dart:io';

import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  const old = SettingBoxKey.sbEnableAi, tier = SettingBoxKey.sbModelTier;
  late Directory home;
  late Box<dynamic> prefs;
  final events = <bool>[];

  setUpAll(() async {
    home = await Directory.systemTemp.createTemp('sb-preferences-');
    Hive.init(home.path);
    prefs = await Hive.openBox('setting');
    GStorage.setting = prefs;
    GStorage.video = await Hive.openBox('video');
    GStorage.onSbModeChanged = () async {
      events.add(Pref.sbDatabaseOnly);
    };
  });

  setUp(() async {
    events.clear();
    await prefs.clear();
  });

  tearDownAll(() async {
    GStorage.onSbModeChanged = null;
    await Hive.close();
    await home.delete(recursive: true);
  });

  test(
    'only a legacy opt-out over an old tier maps to database mode',
    () async {
      for (final enabled in [null, true, false]) {
        for (final previous in [null, 0, 1, 2, 3]) {
          await prefs.clear();
          await prefs.putAll({
            if (enabled != null) old: enabled,
            if (previous != null) tier: previous,
            SettingBoxKey.enableSponsorBlock: false,
          });
          await GStorage.migrateLegacySbPrefs();
          expect(prefs.containsKey(old), isFalse);
          expect(
            Pref.sbModelTier,
            enabled == false && (previous ?? 0) < 2 ? 2 : previous ?? 0,
          );
          expect(Pref.enableSponsorBlock, isFalse);
          await prefs.put(tier, 0);
          await GStorage.migrateLegacySbPrefs();
          expect(Pref.sbModelTier, 0);
        }
      }
      expect(events, isEmpty);
    },
  );

  test('settings restore changes live recognition mode exactly once', () async {
    final incoming = {old: false, tier: 1, 'sentinel': true};
    final backup = {'setting': incoming, 'video': <String, dynamic>{}};
    await GStorage.importAllJsonSettings(backup);
    expect(Pref.sbDatabaseOnly, isTrue);
    expect(incoming[old], false);
    expect(incoming[tier], 1);
    expect(prefs.containsKey(old), false);
    await GStorage.importAllJsonSettings(backup);
    expect(events, [true]);
    await GStorage.importAllSettings(
      '{"setting":{"sbModelTier":0},"video":{}}',
    );
    expect(prefs.containsKey('sentinel'), isFalse);
    expect(Pref.sbDatabaseOnly, isFalse);
    await GStorage.importAllSettings(
      '{"setting":{"sbModelTier":3,"sbEnableAi":false},"video":{}}',
    );
    expect(Pref.sbModelTier, 3);
    expect(events, [true, false]);
    await GStorage.importAllJsonSettings(backup);
    await GStorage.resetSettings();
    expect(events, [true, false, true, false]);
    expect(Pref.sbModelTier, 0);
  });

  test(
    'battery protection defaults off, preserving existing choices',
    () async {
      expect(Pref.sbBatteryProtect, isFalse);
      for (final value in [true, false]) {
        await prefs.put(SettingBoxKey.sbBatteryProtect, value);
        await GStorage.migrateLegacySbPrefs();
        expect(Pref.sbBatteryProtect, value);
      }
    },
  );
}
