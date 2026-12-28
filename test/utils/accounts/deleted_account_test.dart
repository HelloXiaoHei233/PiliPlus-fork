import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/accounts/api_type.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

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
    Accounts.account = await Hive.openBox<LoginAccount>('account');
    GStorage.setting = await Hive.openBox('setting');
    GStorage.localCache = await Hive.openBox('localCache');
  });

  setUp(() => Accounts.account.clear());

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  test('login handoff uses login routing, not the active main account', () {
    expect(ApiType.loginApi, contains(Api.safeCenterSecVerify));
    expect(ApiType.loginApi, contains(Api.webExchangeCookie));
  });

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
