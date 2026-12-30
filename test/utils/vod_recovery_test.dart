import 'package:PiliPlus/plugin/pl_player/models/vod_recovery.dart';
import 'package:PiliPlus/plugin/pl_player/models/vod_stall.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late VodRecovery recovery;

  setUp(() => recovery = VodRecovery());
  tearDown(() => recovery.stop());

  void opened(int source, {bool automatic = false}) {
    recovery.open(source, automatic: automatic);
    recovery.startup
      ..begin(
        source,
        Duration.zero,
        retry: automatic,
        onTimeout: () => fail('timeout'),
      )
      ..observe(source, Duration.zero, hasVideo: true)
      ..observe(source, const Duration(seconds: 1), hasVideo: true);
  }

  testWidgets('switching videos cancels the old delay and grants a new one', (
    tester,
  ) async {
    final attempts = <int>[];
    void error(int source, int second) => recovery.schedule(
      source,
      video: true,
      now: Duration(seconds: second),
      retry: () => attempts.add(source),
    );
    opened(1);
    error(1, 0);
    await tester.pump(const Duration(seconds: 1));
    opened(2);
    error(2, 1);
    await tester.pump(const Duration(seconds: 2));
    expect(attempts, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(attempts, [2]);

    // An automatic retry is still the same selection. A manual one is not.
    opened(3, automatic: true);
    error(3, 4);
    await tester.pump(const Duration(seconds: 3));
    expect(attempts, [2]);
    opened(4);
    error(4, 7);
    await tester.pump(const Duration(seconds: 3));
    expect(attempts, [2, 4]);
  });

  testWidgets('a seek retires the pre-seek error without blocking a new one', (
    tester,
  ) async {
    opened(1);
    var calls = 0;
    void error(int second) => recovery.schedule(
      1,
      video: true,
      now: Duration(seconds: second),
      retry: () => calls++,
    );
    error(0);
    await tester.pump(const Duration(seconds: 2));
    recovery.cancelRetry();
    error(2);
    await tester.pump(const Duration(seconds: 1));
    expect(calls, 0);
    await tester.pump(const Duration(seconds: 2));
    expect(calls, 1);
  });

  testWidgets('renewal and an empty playlist do not use the stall allowance', (
    tester,
  ) async {
    opened(1);
    VodAction decide({
      bool expired = false,
      bool media = true,
      bool automatic = true,
    }) => recovery.decide(
      1,
      expired: expired,
      reusable: media,
      automatic: automatic,
    );
    expect(decide(expired: true, media: false), VodAction.renew);
    expect(decide(media: false), VodAction.wait);
    expect(decide(automatic: false), VodAction.reopen);
    expect(decide(), VodAction.reopen);
    expect(decide(), VodAction.manual);
    expect(decide(expired: true), VodAction.renew);
  });

  test('a detected stall is not charged twice or renewed behind the user', () {
    recovery.open(1, automatic: false);
    final first = recovery.stall.recovery();
    VodAction decide(
      StallAction result, {
      bool expired = false,
      bool media = true,
    }) => recovery.decide(
      1,
      expired: expired,
      reusable: media,
      confirmedStall: result,
    );
    expect(decide(first), VodAction.reopen);
    expect(decide(first, expired: true), VodAction.manual);
    expect(decide(first, media: false), VodAction.manual);
    expect(decide(recovery.stall.recovery()), VodAction.manual);
  });
}
