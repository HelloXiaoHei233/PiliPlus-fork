import 'dart:typed_data';

import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

import 'accounts/stub_device.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    GStorage.setting = await Hive.openBox<dynamic>(
      'setting',
      bytes: Uint8List(0),
    );
    GStorage.video = await Hive.openBox<dynamic>('video', bytes: Uint8List(0));
    GStorage.localCache = await Hive.openBox<dynamic>(
      'localCache',
      bytes: Uint8List(0),
    );
    stubAccountNetwork();
  });
  tearDownAll(Hive.close);

  test(
    'overlay and seek gestures are safe before native player creation',
    () async {
      final controller = PlPlayerController.getInstance();
      expect(controller.videoPlayerController, isNull);
      expect(controller.isCompleted, isFalse);
      await controller.onDoubleTapCenter();
      controller
        ..onForward(const Duration(seconds: 10))
        ..onBackward(const Duration(seconds: 10))
        ..onForwardBackward(Duration.zero);
      expect(controller.videoPlayerController, isNull);
    },
  );

  test(
    'a failed open still routes explicit taps to retry without a player',
    () async {
      final controller = PlPlayerController.getInstance();
      var retries = 0;
      PlPlayerController.setPlayCallBack(() async {
        retries++;
      });
      addTearDown(() => PlPlayerController.setPlayCallBack(null));
      controller.dataStatus.value = .error;
      addTearDown(() => controller.dataStatus.value = .none);
      await controller.onDoubleTapCenter();
      expect(retries, 1);
    },
  );
}
