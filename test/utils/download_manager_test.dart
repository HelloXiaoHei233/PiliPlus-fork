import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/services/download/download_manager.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late File file;
  late Dio dio;
  final progress = <(int, int)>[];
  final results = <Object?>[];

  setUpAll(() async {
    GStorage.setting = await Hive.openBox<dynamic>(
      'setting',
      bytes: Uint8List(0),
    );
    Request();
    dio = Request.http11Dio;
  });
  tearDownAll(Hive.close);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pili-resume-');
    file = await File('${dir.path}/video.m4s').writeAsBytes([1, 2]);
    progress.clear();
    results.clear();
  });
  tearDown(() => dir.delete(recursive: true));

  DownloadManager start(
    int status,
    String? range,
    List<int> bytes, {
    int? declared,
    int offset = 2,
    Stream<Uint8List>? stream,
  }) {
    final headers = {
      if (range != null) 'content-range': [range],
      'content-length': ['${declared ?? bytes.length}'],
    };
    final mock = InterceptorsWrapper(
      onRequest: (options, handler) {
        expect(options.headers['range'], 'bytes=$offset-');
        handler.resolve(
          Response<ResponseBody>(
            requestOptions: options,
            statusCode: status,
            data: ResponseBody(
              stream ?? Stream.value(Uint8List.fromList(bytes)),
              status,
              headers: headers,
            ),
            headers: Headers.fromMap(headers),
          ),
        );
      },
    );
    dio.interceptors.insert(0, mock);
    addTearDown(() => dio.interceptors.remove(mock));
    return DownloadManager(
      url: 'https://example.invalid/video',
      path: file.path,
      onReceiveProgress: (current, total) => progress.add((current, total)),
      onDone: ([error]) => results.add(error),
    );
  }

  for (final (status, range, bytes) in [
    (200, null, [1, 2, 3, 4]),
    (206, 'bytes 0-3/4', [1, 2, 3, 4]),
    (206, 'bytes 2-3/4', [3, 4]),
  ]) {
    test('resume $status $range writes exactly one file', () async {
      final manager = start(status, range, bytes);
      await manager.task;
      expect(file.readAsBytesSync(), [1, 2, 3, 4]);
      expect(manager.status, DownloadStatus.completed);
      expect(results, [null]);
      if (bytes.length == 4) expect(progress.first, (0, 4));
      expect(progress.last, (4, 4));
    });
  }

  test(
    '416 confirms a matching nonempty file without writing the error body',
    () async {
      final manager = start(416, 'bytes */2', [99]);
      await manager.task;
      expect(manager.status, DownloadStatus.completed);
      expect(results, [null]);
      expect(file.readAsBytesSync(), [1, 2]);
    },
  );

  test('416 never promotes an empty file', () async {
    await file.writeAsBytes([]);
    final manager = start(416, 'bytes */0', [], offset: 0);
    await manager.task;
    expect(manager.status, DownloadStatus.failDownload);
    expect(results.single, isNotNull);
  });

  test(
    '416 rejects an oversized stale partial and allows a fresh retry',
    () async {
      final manager = start(416, 'bytes */1', []);
      await manager.task;
      expect(manager.status, DownloadStatus.failDownload);
      expect(file.existsSync(), isFalse);
      expect(results.single, isNotNull);
    },
  );

  for (final (status, range) in [
    (416, 'bytes */4'),
    (416, 'bytes */*'),
    (416, 'garbage/2'),
    (416, null),
    (206, null),
    (206, 'bytes 1-2/3'),
    (206, 'bytes 3-4/5'),
    (206, 'bytes 2-3/7'),
    (206, 'bytes 0-1/8'),
    (206, 'bytes 2-4/5'),
  ]) {
    test(
      '$status $range cannot append or complete an uncertain range',
      () async {
        final manager = start(status, range, [9, 9]);
        await manager.task;
        expect(results.single, isNotNull);
        expect(manager.status, DownloadStatus.failDownload);
        expect(file.readAsBytesSync(), [1, 2]);
      },
    );
  }

  test(
    'silent short read keeps the prefix but never signals completion',
    () async {
      final manager = start(206, 'bytes 2-3/4', [3], declared: 2);
      await manager.task;
      expect(manager.status, DownloadStatus.failDownload);
      expect(results.single, isNotNull);
      expect(file.readAsBytesSync(), [1, 2, 3]);
    },
  );

  test('rejected whole-file restart leaves the old prefix intact', () async {
    final manager = start(200, null, [], declared: 4);
    await manager.task;
    expect(manager.status, DownloadStatus.failDownload);
    expect(file.readAsBytesSync(), [1, 2]);
    expect(results.single, isNotNull);
  });

  for (final deleting in [false, true]) {
    test(
      'cancel between headers and body does not truncate or complete (delete=$deleting)',
      () async {
        final ready = Completer<void>();
        final body = StreamController<Uint8List>(onListen: ready.complete);
        final manager = start(200, null, [], declared: 4, stream: body.stream);
        await ready.future;
        final cancelled = manager.cancel(isDelete: deleting);
        body.add(Uint8List.fromList([1, 2, 3, 4]));
        await body.close();
        await cancelled;
        expect(
          manager.status,
          deleting ? DownloadStatus.failDownload : DownloadStatus.pause,
        );
        expect(results.single, isNotNull);
        expect(file.readAsBytesSync(), [1, 2]);
      },
    );
  }
}
