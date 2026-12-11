import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:PiliPlus/utils/path_utils.dart';

class SbOrtTensor {
  final String name;
  final String type;
  final List<int> shape;
  final Uint8List bytes;

  const SbOrtTensor({required this.name, required this.type, required this.shape, required this.bytes});

  factory SbOrtTensor.float32(String name, Float32List data, List<int> shape) => SbOrtTensor(
    name: name, type: 'float32', shape: shape,
    bytes: Uint8List.view(data.buffer, data.offsetInBytes, data.lengthInBytes),
  );

  factory SbOrtTensor.int32(String name, Int32List data, List<int> shape) => SbOrtTensor(
    name: name, type: 'int32', shape: shape,
    bytes: Uint8List.view(data.buffer, data.offsetInBytes, data.lengthInBytes),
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
  const SbOrtSession({required this.id, required this.inputNames, required this.outputNames});
  Future<void> close() => const SbIsolatedOrtRuntime().closeSession(this);
}

/// Android-only bridge to the :sb_ort process. Tensor bytes cross Binder through
/// bounded temporary files; ORT native sessions stay outside the player process.
class SbIsolatedOrtRuntime {
  const SbIsolatedOrtRuntime();
  static const MethodChannel _channel = MethodChannel('com.example.piliplus/sb_ort_isolated');
  static const int _maxTensorBytes = 128 * 1024 * 1024;

  Future<SbOrtSession> createSession(
    String modelPath, {
    required int threads,
    required String role,
  }) async {
    final result = await _channel.invokeMapMethod<String, dynamic>('createSession', {
      'modelPath': modelPath,
      'threads': threads,
      'role': role,
    });
    if (result == null) throw StateError('Isolated ORT returned an empty session');
    return SbOrtSession(
      id: result['sessionId'] as String,
      inputNames: List<String>.from(result['inputNames'] as List? ?? const []),
      outputNames: List<String>.from(result['outputNames'] as List? ?? const []),
    );
  }

  Future<Map<String, SbOrtTensorValue>> run(SbOrtSession session, List<SbOrtTensor> inputs) async {
    final dir = Directory(path.join(tmpDirPath, 'sb_ort_ipc'));
    await dir.create(recursive: true);
    final nonce = '${DateTime.now().microsecondsSinceEpoch}_${session.id}';
    final inputSpecs = <Map<String, Object>>[];
    final inputFiles = <File>[];
    for (int i = 0; i < inputs.length; i++) {
      final tensor = inputs[i];
      _validateTensor(tensor.shape, tensor.bytes.lengthInBytes, tensor.type);
      final file = File(path.join(dir.path, '${nonce}_in_$i.bin'));
      await file.writeAsBytes(tensor.bytes, flush: true);
      inputFiles.add(file);
      inputSpecs.add({'name': tensor.name, 'type': tensor.type, 'shape': tensor.shape, 'path': file.path});
    }

    final outputFiles = <File>[];
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>('run', {
        'sessionId': session.id,
        'inputs': inputSpecs,
      });
      if (result == null) throw StateError('Isolated ORT returned no result');
      final manifest = result['outputsJson'];
      if (manifest is! String) throw StateError('Isolated ORT output manifest missing');
      final raw = jsonDecode(manifest);
      if (raw is! List) throw StateError('Isolated ORT output manifest is invalid');
      final values = <String, SbOrtTensorValue>{};
      for (final item in raw) {
        final map = Map<String, dynamic>.from(item as Map);
        final name = map['name'] as String;
        final dims = List<int>.from(map['shape'] as List);
        final outputFile = File(map['path'] as String);
        outputFiles.add(outputFile);
        if (!await outputFile.exists()) throw StateError('ORT output file missing: $name');
        final length = await outputFile.length();
        _validateTensor(dims, length, 'float32');
        final bytes = await outputFile.readAsBytes();
        final data = Float32List(bytes.lengthInBytes ~/ 4);
        final view = ByteData.sublistView(bytes);
        for (int i = 0; i < data.length; i++) {
          data[i] = view.getFloat32(i * 4, Endian.little);
        }
        values[name] = SbOrtTensorValue(dims, data);
      }
      return values;
    } finally {
      for (final file in [...inputFiles, ...outputFiles]) {
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
  }

  void _validateTensor(List<int> shape, int byteLength, String type) {
    if (shape.isEmpty || (type != 'float32' && type != 'int32')) {
      throw FormatException('Unsupported ORT tensor type/shape');
    }
    var elements = 1;
    for (final dimension in shape) {
      if (dimension <= 0 || elements > _maxTensorBytes ~/ 4 ~/ dimension) {
        throw FormatException('ORT tensor dimensions exceed the safety limit');
      }
      elements *= dimension;
    }
    if (byteLength != elements * 4 || byteLength > _maxTensorBytes) {
      throw FormatException('ORT tensor byte length does not match its shape');
    }
  }

  Future<void> closeSession(SbOrtSession session) async {
    await _channel.invokeMethod<void>('closeSession', {'sessionId': session.id});
  }
}

class OnnxRuntime {
  const OnnxRuntime();
  Future<SbOrtSession> createSession(
    String modelPath, {
    required int threads,
    required String role,
  }) => const SbIsolatedOrtRuntime().createSession(
    modelPath,
    threads: threads,
    role: role,
  );
  Future<Map<String, SbOrtTensorValue>> run(SbOrtSession session, List<SbOrtTensor> inputs) =>
      const SbIsolatedOrtRuntime().run(session, inputs);
}
