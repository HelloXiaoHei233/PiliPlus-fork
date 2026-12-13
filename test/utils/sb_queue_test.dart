import 'package:PiliPlus/services/multi_thread/range_downloader.dart'
    show CancelledException, CancelToken, PrioritySemaphore;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'cancel a queued reader without releasing playback or granting a permit',
    () async {
      final queue = PrioritySemaphore(1);
      await queue.acquire(null, 120);
      final token = CancelToken();
      final cancelled = expectLater(
        queue.acquire(token, 18),
        throwsA(isA<CancelledException>()),
      );
      token.cancel();
      await cancelled.timeout(const Duration(seconds: 1));
      final order = <int>[];
      Future<void> read(int priority, int id) async {
        await queue.acquire(null, priority);
        order.add(id);
        queue.release();
      }

      final readers = [read(18, 1), read(90, 2), read(90, 3)];
      await Future<void>.delayed(Duration.zero);
      expect(order, isEmpty);
      queue.release();
      await Future.wait(readers);
      expect(order, [2, 3, 1]);
    },
  );

  test(
    'a grant owns the permit even when cancelled before the await resumes',
    () async {
      final queue = PrioritySemaphore(1);
      await queue.acquire(null, 120);
      final token = CancelToken();
      final granted = queue.acquire(token, 18);
      queue.release();
      token.cancel();
      await granted;
      var passed = false;
      final next = queue.acquire(null, 30).then((_) => passed = true);
      await Future<void>.delayed(Duration.zero);
      expect(passed, isFalse);
      queue.release();
      await next.timeout(const Duration(seconds: 1));
      queue.release();
    },
  );
}
