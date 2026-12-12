import 'dart:typed_data';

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

  const SbOrtSession({
    required this.id,
    required this.inputNames,
    required this.outputNames,
  });

  Future<void> close() => const SbOrtClient().closeSession(this);
}

class SbOrtClient {
  const SbOrtClient();

  static const MethodChannel _channel = MethodChannel(
    'com.example.piliplus/sb_ort',
  );

  Future<SbOrtSession> createSession(
    String modelPath, {
    required int threads,
    String? role,
    bool verify = false,
  }) async {
    final result = await _channel.invokeMapMethod<String, dynamic>(
      'createSession',
      {
        'modelPath': modelPath,
        'threads': threads,
        if (role != null) 'role': role,
        if (verify) 'verify': true,
      },
    );
    if (result == null) {
      throw StateError('ONNX Runtime returned an empty session');
    }
    return SbOrtSession(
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
    final result = await _channel.invokeMapMethod<String, dynamic>('run', {
      'sessionId': session.id,
      'inputs': payload,
    });
    if (result == null) {
      throw StateError('ONNX Runtime returned no outputs');
    }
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

  Future<void> closeSession(SbOrtSession session) async {
    await _channel.invokeMethod<void>('closeSession', {
      'sessionId': session.id,
    });
  }

  Future<void> closeAll() async {
    await _channel.invokeMethod<void>('closeAll');
  }
}
