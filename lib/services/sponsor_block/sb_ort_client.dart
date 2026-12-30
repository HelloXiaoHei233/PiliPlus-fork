import 'dart:async';
import 'dart:typed_data';

import 'package:PiliPlus/services/logger.dart' show logger;
import 'package:PiliPlus/services/multi_thread/range_downloader.dart'
    show CancelToken;
import 'package:PiliPlus/services/sponsor_block/sb_native_deadline.dart';
import 'package:flutter/services.dart';

class SbOrtTensor {
  final String name;
  final Int32List shape;
  final Object data;

  const SbOrtTensor._({
    required this.name,
    required this.shape,
    required this.data,
  });

  factory SbOrtTensor.float32(String name, Float32List data, List<int> shape) =>
      SbOrtTensor._(
        name: name,
        shape: Int32List.fromList(shape),
        data: data,
      );

  factory SbOrtTensor.int32(String name, Int32List data, List<int> shape) =>
      SbOrtTensor._(
        name: name,
        shape: Int32List.fromList(shape),
        data: data,
      );
}

class SbOrtTensorValue {
  final List<int> shape;
  final Float32List data;

  const SbOrtTensorValue(this.shape, this.data);
}

class SbOrtSession {
  final String id;
  final List<String> inputNames;
  final List<String> outputNames;

  String backend;

  SbOrtSession({
    this.backend = 'CPU',
    required this.id,
    required this.inputNames,
    required this.outputNames,
  });

  Future<void> close() => const SbOrtClient().closeSession(this);
}

class SbOrtClient {
  const SbOrtClient();

  static final _deadline = SbNativeDeadline();

  static const MethodChannel _channel = MethodChannel(
    'com.example.piliplus/sb_ort',
  );

  Future<String> devicePressure() async {
    try {
      return await _channel
              .invokeMethod<String>('devicePressure')
              .timeout(const Duration(seconds: 1)) ??
          'ok';
    } on Exception {
      return 'unavailable';
    }
  }

  Future<SbOrtSession> createSession(
    String modelPath, {
    required int threads,
    String? role,
    bool verify = false,
    bool nnapi = false,
    CancelToken? trialCancel,
  }) async {
    int? trialId;
    void stopTrial() {
      if (trialId case final id?) {
        _channel.invokeMethod<void>('cancelCreate', {'requestId': id}).ignore();
      }
    }

    trialCancel?.throwIfCancelled();
    trialCancel?.add(stopTrial);
    final result = await _deadline
        .run(
          '模型加载',
          (id) {
            trialId = id;
            return _channel.invokeMapMethod<String, dynamic>('createSession', {
              'requestId': id,
              'modelPath': modelPath,
              'threads': threads,
              if (role != null) 'role': role,
              if (verify) 'verify': true,
              if (nnapi && role == 'encoder' && !verify) 'nnapi': true,
            });
          },
          timeout: const Duration(seconds: 90),
          cancel: (id) =>
              _channel.invokeMethod<void>('cancelCreate', {'requestId': id}),
          disposeLate: (lateResult) async {
            if (lateResult?['sessionId'] case final String id) await _close(id);
          },
        )
        .whenComplete(() => trialCancel?.remove(stopTrial));
    if (result == null) {
      throw StateError('ONNX Runtime returned an empty session');
    }
    return SbOrtSession(
      backend: result['backend'] as String? ?? 'CPU',
      id: result['sessionId'] as String,
      inputNames: List<String>.from(result['inputNames'] as List? ?? const []),
      outputNames: List<String>.from(
        result['outputNames'] as List? ?? const [],
      ),
    );
  }

  Future<Map<String, SbOrtTensorValue>> run(
    SbOrtSession session,
    List<SbOrtTensor> inputs,
  ) async {
    final payload = <Map<String, Object>>[
      for (final t in inputs)
        {
          'name': t.name,
          'shape': t.shape,
          'data': t.data,
        },
    ];
    final result = await _deadline.run(
      '模型推理',
      (id) => _channel.invokeMapMethod<String, dynamic>('run', {
        'requestId': id,
        'sessionId': session.id,
        'inputs': payload,
      }),
      timeout: const Duration(seconds: 60),
      cancel: (id) =>
          _channel.invokeMethod<void>('cancelRun', {'requestId': id}),
    );
    if (result == null) {
      throw StateError('ONNX Runtime returned no outputs');
    }
    if (result['_cpuFallback'] == true) session.backend = '硬件推理中断，已切换到 CPU';
    final outputs = <String, SbOrtTensorValue>{};
    for (final entry in result.entries) {
      final raw = entry.value;
      if (raw is! Map) continue;
      final rawShape = raw['shape'];
      final rawData = raw['data'];
      final shape = rawShape is List<int>
          ? rawShape
          : List<int>.from(rawShape as List);
      final data = rawData is Float32List
          ? rawData
          : Float32List.fromList((rawData as List).cast<double>());
      outputs[entry.key] = SbOrtTensorValue(shape, data);
    }
    return outputs;
  }

  Future<void> cancelRun() => _channel.invokeMethod<void>('cancelRun');

  // Enqueue both IDs now: the single native worker may still be stuck in run.
  // A close failure must not mask the original load or inference error.
  Future<void> closeSessions(SbOrtSession? enc, SbOrtSession? head) async {
    Future<void> closeOne(SbOrtSession session) async {
      try {
        await session.close();
      } catch (error, stack) {
        logger.w('释放识别会话失败', error: error, stackTrace: stack);
      }
    }

    final cleanup = Future.wait([
      if (enc != null) closeOne(enc),
      if (head != null) closeOne(head),
    ]);
    if (_deadline.isDraining) {
      unawaited(cleanup);
    } else {
      await cleanup;
    }
  }

  Future<void> closeSession(SbOrtSession session) => _close(session.id);

  Future<void> closeAll() => _close(null);

  static Future<void> _close(String? id) => _channel
      .invokeMethod<void>(
        id == null ? 'closeAll' : 'closeSession',
        id == null ? null : {'sessionId': id},
      )
      .timeout(
        const Duration(seconds: 10),
        onTimeout: () => throw PlatformException(code: 'ORT_CLOSE_TIMEOUT'),
      );
}
