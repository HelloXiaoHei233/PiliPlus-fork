import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  test(
    'restore/reset preserve legacy policy and apply same-key settings',
    () async {
      final dir = await Directory.systemTemp.createTemp('sb-restore-');
      appSupportDirPath = dir.path;
      final prefs = GStorage.setting = await Hive.openBox<dynamic>(
        'setting',
        bytes: Uint8List(0),
      );
      GStorage.video = await Hive.openBox<dynamic>(
        'video',
        bytes: Uint8List(0),
      );
      final store = SbDatabase.instance
        ..policy = () =>
            SbPolicy(Pref.sbSponsorThreshold, Pref.sbOtherThreshold);
      final db = await store.database;
      final events = <SbDataChange>[];
      final sub = store.changes.listen(events.add);
      addTearDown(() async {
        await sub.cancel();
        await Hive.close();
        await db.close();
        await dir.delete(recursive: true);
      });
      await db.rawInsert(
        """INSERT INTO segments(uuid,bvid,cid,start_ms,end_ms,category,source)
        VALUES('legacy','BVrestore',1,1000,2000,0,1)""",
      );
      Future<void> restore(Object value, int marker) =>
          GStorage.importAllJsonSettings({
            'setting': {
              SettingBoxKey.sbSponsorThreshold: value,
              'extra': marker,
            },
            'video': <String, dynamic>{},
          }).then((_) {});
      await GStorage.video.put('keep', 7);
      await expectLater(restore(1.1, 1), throwsFormatException);
      expect(GStorage.video.get('keep'), 7);
      expect(events, isEmpty);
      await expectLater(
        GStorage.importAllJsonSettings({
          'setting': {'extra': 99},
          'video': [],
        }),
        throwsFormatException,
      );
      expect(prefs.containsKey('extra'), isFalse);
      expect(GStorage.video.get('keep'), 7);

      await restore(.90, 1);
      expect(GStorage.video.containsKey('keep'), isFalse);
      expect((await db.query('segments')).single['policy_key'], 's0.85|o0.65');
      expect(
        (await db.query('sb_policy_meta')).single['active_policy_key'],
        's0.90|o0.65',
      );
      expect(await store.querySegments(bvid: 'BVrestore', cid: 1), isEmpty);
      await restore(.90, 2);
      expect(prefs.get('extra'), 2);
      expect(events, [SbDataChange.clearing, SbDataChange.thresholdsChanged]);
      await GStorage.resetSettings();
      expect(
        (await store.querySegments(bvid: 'BVrestore', cid: 1)).single.uuid,
        'legacy',
      );
      expect(
        (await db.query('sb_policy_meta')).single['active_policy_key'],
        's0.85|o0.65',
      );
    },
  );
}
