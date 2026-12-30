import 'dart:async';

import 'package:PiliPlus/plugin/pl_player/models/vod_stall.dart';
import 'package:PiliPlus/plugin/pl_player/models/vod_startup.dart';

enum VodAction { wait, renew, reopen, manual }

/// Startup and a confirmed track stall use different evidence and budgets.
/// The player owns native reads and executes only the selected action.
final class VodRecovery {
  final startup = VodStartup();
  final stall = VodStall();
  Timer? _readRetry;
  Duration? _lastReadError;

  void open(int source, {required bool automatic}) {
    cancelRetry();
    // Throttle repeated errors of one selection, never the next episode.
    if (!automatic) _lastReadError = null;
    stall.open(source, automatic: automatic);
  }

  void cancelRetry() {
    startup.cancelRetry();
    if (_readRetry?.isActive == true) {
      _readRetry!.cancel();
      _lastReadError = null;
    }
    _readRetry = null;
  }

  void stop() {
    cancelRetry();
    startup.cancel();
    stall.interrupt();
  }

  static bool isStreamError(String event, {required bool proxyActive}) =>
      event.startsWith('Failed to open https://') ||
      event.startsWith('Can not open external file https://') ||
      event.startsWith('tcp: ffurl_read returned ') ||
      (proxyActive &&
          (event.startsWith('Failed to open http://127.0.0.1:') ||
              event.startsWith(
                'Can not open external file http://127.0.0.1:',
              )));

  void schedule(
    int source, {
    required bool video,
    required Duration now,
    required void Function() retry,
  }) {
    if (startup.pending) {
      startup.scheduleRetry(source, retry);
      return;
    }
    // A paused, unconfirmed open is not a mid-playback error.
    if (video && !startup.confirmed(source)) return;
    if (_readRetry?.isActive == true) return;
    final last = _lastReadError;
    if (last != null && now - last < const Duration(seconds: 10)) return;
    _lastReadError = now;
    _readRetry = Timer(VodStartup.retryDelay, retry);
  }

  /// A confirmed stall already claimed the shared allowance in observe().
  /// A delayed read error claims it only after ruling out renewal and no media.
  VodAction decide(
    int source, {
    required bool expired,
    required bool reusable,
    bool automatic = false,
    StallAction? confirmedStall,
  }) {
    if (confirmedStall != null) {
      return confirmedStall == StallAction.reopen && !expired && reusable
          ? .reopen
          : .manual;
    }
    if (expired) return .renew;
    if (!reusable) return .wait;
    if (automatic && startup.confirmed(source) && stall.recovery() == .manual) {
      return .manual;
    }
    return .reopen;
  }
}
