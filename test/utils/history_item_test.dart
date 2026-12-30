import 'package:PiliPlus/models_new/history/list.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('history item progress', () {
    final item = HistoryItemModel(history: .new());
    expect(item.progress, null);
    const progressInSeconds = 100;
    item.progress = progressInSeconds;
    expect(item.progress, progressInSeconds);
    expect(
      item.playbackProgress,
      progressInSeconds * Duration.millisecondsPerSecond,
    );
    expect(item.playbackProgress, null);
    expect(item.progress, progressInSeconds);

    const finish = -1;
    final item2 = HistoryItemModel(history: .new())..progress = finish;
    expect(item2.progress, finish);
    expect(item2.playbackProgress, 0);
    expect(item2.playbackProgress, null);
    expect(item2.progress, finish);
  });

  test('another playback account cannot supply the history resume point', () {
    for (final (seconds, expected) in [(120, 120000), (-1, 0), (null, null)]) {
      final item = HistoryItemModel(history: .new(), progress: seconds);
      expect(item.progressForPlayback(sameAccount: false), expected);
      expect(item.progressForPlayback(sameAccount: false), expected);
      expect(item.progressForPlayback(sameAccount: true), isNull);
      expect(item.progress, seconds);
    }
  });
}
