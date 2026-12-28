import 'dart:async';

import 'package:PiliPlus/services/sponsor_block/sb_native_deadline.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ort_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'ORT closes both IDs in one window and never waits behind a timed out run',
    (tester) async {
      const ort = SbOrtClient();
      const channel = MethodChannel('com.example.piliplus/sb_ort');
      final messenger = tester.binding.defaultBinaryMessenger;
      final closes = <String>[];
      final stalled = Completer<void>();
      final run = Completer<Map<String, dynamic>>();
      SbOrtSession session(String id) =>
          SbOrtSession(id: id, inputNames: const [], outputNames: const []);
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'closeSession':
            final id = call.arguments['sessionId'] as String;
            closes.add(id);
            if (id == 'fails') {
              throw PlatformException(code: 'ORT_CLOSE_FAILED');
            }
            await stalled.future;
            return null;
          case 'run':
            return run.future;
          case 'cancelRun':
            return null;
          default:
            fail(call.method);
        }
      });
      var done = false;
      ort
          .closeSessions(session('enc'), session('head'))
          .then((_) => done = true);
      await tester.pump();
      expect(closes, ['enc', 'head']);
      expect(done, isFalse);
      await tester.pump(const Duration(seconds: 10));
      expect(done, isTrue);

      final timeout = expectLater(
        ort.run(session('old'), []),
        throwsA(isA<SbNativeTimeout>()),
      );
      await tester.pump(const Duration(seconds: 60));
      await timeout;
      done = false;
      ort
          .closeSessions(session('fails'), session('other'))
          .then((_) => done = true);
      await tester.pump();
      expect(done, isTrue);
      expect(closes, ['enc', 'head', 'fails', 'other']);
      run.complete({});
      stalled.complete();
      await tester.pump();
      expect(await ort.run(session('new'), []), isEmpty);
    },
  );

  test(
    'timeout cancels only its request, drains late resources, then recovers',
    () async {
      final gate = SbNativeDeadline();
      final response = Completer<String>();
      final cancelled = <int>[];
      final closed = <String>[];
      late int request;
      final pending = gate.run<String>(
        '模型推理',
        (id) {
          request = id;
          return response.future;
        },
        timeout: Duration.zero,
        cancel: (id) async {
          cancelled.add(id);
        },
        disposeLate: (value) async {
          closed.add(value);
        },
      );
      await expectLater(pending, throwsA(isA<SbNativeTimeout>()));
      expect(cancelled, [request]);
      await expectLater(
        gate.run<int>(
          '模型推理',
          (_) => fail('queue is blocked'),
          timeout: Duration.zero,
        ),
        throwsA(isA<SbNativeTimeout>()),
      );
      response.complete('late');
      await Future<void>.delayed(Duration.zero);
      expect(closed, ['late']);
      final next = await gate.run<int>(
        '模型推理',
        (id) async => id,
        timeout: const Duration(seconds: 1),
      );
      expect(next, greaterThan(request));
      expect(cancelled, [request]);
    },
  );

  test('native errors keep their original classification', () async {
    final gate = SbNativeDeadline();
    await expectLater(
      gate.run<void>(
        '模型加载',
        (_) async => throw const FormatException('bad'),
        timeout: const Duration(seconds: 1),
      ),
      throwsFormatException,
    );
  });
}
