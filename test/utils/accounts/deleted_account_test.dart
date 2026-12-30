import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/login.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/accounts/api_type.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

import 'stub_device.dart';

LoginAccount _account() => LoginAccount(
  cookieJar: BiliCookieJar.fromJson({
    'DedeUserID': '123',
    'bili_jct': 'csrf',
  }),
  buvid: 'test-device',
  accessKey: 'access-key',
  refresh: 'refresh-token',
);

void main() {
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('piliplus-account-test-');
    Hive.init(tempDir.path);
    GStorage.regAdapter();
    GStorage.setting = await Hive.openBox('setting');
    await GStorage.setting.put(SettingBoxKey.buvid, 'test-buvid');
    GStorage.localCache = await Hive.openBox('localCache');
    stubAccountNetwork();
    Accounts.account = await Hive.openBox<LoginAccount>('account');
  });

  setUp(() async {
    await Accounts.account.clear();
    Accounts.accountMode.fillRange(
      0,
      AccountType.values.length,
      AnonymousAccount(),
    );
  });

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  test('login handoff uses login routing, not the active main account', () {
    expect(ApiType.loginApi, contains(Api.safeCenterSecVerify));
    expect(ApiType.loginApi, contains(Api.webExchangeCookie));
  });

  test(
    'exchange cookies are returned to login, never the anonymous jar',
    () async {
      final result = await LoginHttp.webExchangeCookie(
        source: 'main_web',
        code: 'test',
        goUrl: '',
      );
      expect(result['status'], isTrue);
      expect(result['cookies']['DedeUserID'], '123');
      final anonymous = AnonymousAccount().cookieJar.toJson();
      expect(anonymous.containsKey('SESSDATA'), isFalse);
      expect(anonymous.containsKey('DedeUserID'), isFalse);
    },
  );

  test(
    'fresh credentials retain stored roles without ending temporary anonymity',
    () async {
      final old = _account()
        ..type.addAll({
          AccountType.main,
          AccountType.video,
          AccountType.heartbeat,
        });
      final other = LoginAccount(
        cookieJar: BiliCookieJar.fromJson({'DedeUserID': '456'}),
        buvid: 'other-device',
        type: {AccountType.recommend},
      )..activated = true;
      await old.onChange();
      await other.onChange();
      Accounts.accountMode[AccountType.main.index] = old;
      Accounts.accountMode[AccountType.video.index] = old;
      Accounts.accountMode[AccountType.recommend.index] = other;

      final fresh = _account()..activated = true;
      expect(fresh.type, isEmpty);
      await Accounts.saveLogin(fresh);
      expect(Accounts.main, same(fresh));
      expect(Accounts.video, same(fresh));
      expect(Accounts.heartbeat.isLogin, isFalse);
      expect(Accounts.get(AccountType.recommend), same(other));
      expect(old.canRefresh, isFalse);
      expect(fresh.canRefresh, isTrue);
      expect(Accounts.account.get('123')!.type, old.type);
      await Accounts.deleteAll({old});
      expect(Accounts.main, same(fresh));
      expect(fresh.isStored, isTrue);

      // Re-read serialized roles into new instances; do not run device activation.
      final restored = LoginAccount.fromJson(fresh.toJson())..activated = true;
      await restored.onChange();
      Accounts.accountMode.fillRange(
        0,
        AccountType.values.length,
        AnonymousAccount(),
      );
      await Accounts.refresh();
      expect(Accounts.main, same(restored));
      expect(Accounts.video, same(restored));
      expect(Accounts.heartbeat, same(restored));
      expect(Accounts.get(AccountType.recommend), same(other));
    },
  );

  test(
    'cookie login replaces only the active UID and tolerates missing csrf',
    () async {
      final old = _account()..type.add(AccountType.video);
      await old.onChange();
      Accounts.accountMode[AccountType.video.index] = old;
      final fresh = LoginAccount(
        cookieJar: BiliCookieJar.fromJson({'DedeUserID': '123'}),
        buvid: 'test-device',
      );
      await Accounts.saveLogin(fresh);
      expect(Accounts.video, same(fresh));
      expect(Accounts.main.isLogin, isFalse);
      expect(fresh.type, {AccountType.video});
      expect(fresh.canRefresh, isFalse);
      expect(fresh.csrf, isEmpty);
      final inactive = LoginAccount(
        cookieJar: BiliCookieJar.fromJson({'DedeUserID': '789'}),
        buvid: 'other-device',
      );
      await Accounts.saveLogin(inactive);
      expect(inactive.type, isEmpty);
      expect(Accounts.video, same(fresh));
      expect(Accounts.main.isLogin, isFalse);
    },
  );

  test('refresh follows the stored role, not a stale object with the same ID', () async {
    final old = _account();
    await old.onChange();
    expect(old.canRefresh, isFalse);
    old.type.add(AccountType.video);
    expect(old.canRefresh, isTrue);

    final replacement = LoginAccount.fromJson(old.toJson());
    await replacement.onChange();
    expect(old.canRefresh, isFalse);
    expect(replacement.canRefresh, isTrue);
    await Accounts.account.clear();
    expect(replacement.canRefresh, isFalse);
  });

  test('cookie-only accounts skip refresh and read the current csrf value', () async {
    final account = LoginAccount(
      cookieJar: BiliCookieJar.fromJson({'DedeUserID': '124', 'bili_jct': 'old'}),
      type: {AccountType.main},
      buvid: 'test-device',
    );
    await account.onChange();
    expect(account.canRefresh, isFalse);
    expect(account.cookieJar.toJson(), contains('buvid3'));
    expect(account.csrf, 'old');
    await account.cookieJar.saveFromResponse(
      Uri.parse('https://www.bilibili.com'),
      [Cookie('bili_jct', 'new')..setBiliDomain()],
    );
    expect(account.csrf, 'new');
  });

  test('late account changes cannot recreate a deleted account', () async {
    final account = _account();
    await account.onChange();
    expect(Accounts.account.containsKey('123'), isTrue);

    final lateResponse = Completer<void>();
    final persistLateResponse = lateResponse.future.then((_) {
      account.cookieJar.saveFromResponse(
        Uri.parse('https://www.bilibili.com'),
        [Cookie('SESSDATA', 'late-cookie')..setBiliDomain()],
      );
      return account.onChange();
    });

    await account.delete();
    lateResponse.complete();
    await persistLateResponse;

    expect(Accounts.account.containsKey('123'), isFalse);
  });

  test(
    'delete tombstone is active before asynchronous deletion completes',
    () async {
      final account = _account();
      await account.onChange();

      final deletion = account.delete();
      await account.onChange();
      await deletion;

      expect(Accounts.account.containsKey('123'), isFalse);
    },
  );
}
