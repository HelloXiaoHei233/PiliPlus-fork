import 'dart:async';

/// Not a network TimeoutException: never retry this as a broken audio slice
/// or mark a valid model as defective.
class SbNativeTimeout implements Exception {
  final String stage;
  const SbNativeTimeout(this.stage);

  @override
  String toString() => '$stage超时，请稍后重新识别';
}

class SbNativeDeadline {
  static int _next = 0;
  int _draining = 0;
  bool get isDraining => _draining != 0;

  /// Do not pile more tensors/PCM onto a stalled single-thread executor.
  Future<T> run<T>(
    String stage,
    Future<T> Function(int id) start, {
    required Duration timeout,
    Future<void> Function(int id)? cancel,
    Future<void> Function(T value)? disposeLate,
  }) {
    if (isDraining) return Future<T>.error(SbNativeTimeout(stage));
    final id = ++_next;
    final pending = start(id);
    return pending.timeout(
      timeout,
      onTimeout: () {
        _draining++;
        // Cancellation must not extend the Dart deadline. A late result belongs
        // to this request, not to a new scan or a replacement session.
        if (cancel != null) Future.sync(() => cancel(id)).ignore();
        pending
            .whenComplete(() {
              _draining--;
            })
            .then<void>((value) async {
              if (disposeLate != null) await disposeLate(value);
            })
            .ignore();
        throw SbNativeTimeout(stage);
      },
    );
  }
}
