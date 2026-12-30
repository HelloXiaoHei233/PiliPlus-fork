import 'dart:async';

import 'package:PiliPlus/services/multi_thread/range_downloader.dart'
    show CancelToken;
import 'package:PiliPlus/services/sponsor_block/sb_native_deadline.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ort_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('cancelling an encoder trial targets only that create request', (
    tester,
  ) async {
    const ort = SbOrtClient();
    const channel = MethodChannel('com.example.piliplus/sb_ort');
    final messenger = tester.binding.defaultBinaryMessenger;
    final token = CancelToken();
    final gate = Completer<void>();
    final cancelled = <int>[];
    late int requested;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancelCreate') {
        cancelled.add(call.arguments['requestId'] as int);
        gate.complete();
        return null;
      }
      requested = call.arguments['requestId'] as int;
      await gate.future;
      throw PlatformException(code: 'ORT_CREATE_FAILED');
    });
    final pending = expectLater(
      ort.createSession(
        'encoder',
        threads: 1,
        nnapi: true,
        role: 'encoder',
        trialCancel: token,
      ),
      throwsA(isA<PlatformException>()),
    );
    await tester.pump();
    token.cancel();
    await tester.pump();
    await pending;
    expect(cancelled, [requested]);
  });

  testWidgets(
    'the NNAPI trial is encoder-only and a CPU retry updates its status',
    (tester) async {
      const ort = SbOrtClient();
      const channel = MethodChannel('com.example.piliplus/sb_ort');
      final messenger = tester.binding.defaultBinaryMessenger;
      final trials = <bool>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'createSession') {
          trials.add(call.arguments['nnapi'] == true);
          return {'sessionId': 'test', 'backend': 'NNAPI'};
        }
        if (call.method == 'run') return {'_cpuFallback': true};
        if (call.method == 'devicePressure') return 'thermal';
        fail(call.method);
      });
      final session = await ort.createSession(
        'lite',
        threads: 2,
        role: 'encoder',
        nnapi: true,
      );
      await ort.createSession('lite', threads: 2, role: 'head', nnapi: true);
      await ort.createSession(
        'trial',
        threads: 2,
        role: 'encoder',
        verify: true,
        nnapi: true,
      );
      await ort.createSession('custom', threads: 2, role: 'encoder');
      expect(trials, [true, false, false, false]);
      expect(session.backend, 'NNAPI');
      expect(await ort.run(session, []), isEmpty);
      expect(session.backend, contains('CPU'));
      expect(await ort.devicePressure(), 'thermal');
    },
  );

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
