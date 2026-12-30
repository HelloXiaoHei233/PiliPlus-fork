import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:PiliPlus/models/common/sponsor_block/action_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/services/sponsor_block/sb_cleanup.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';

class SbImportSummary {
  final int importedCount;
  final int skippedCount;
  final int keptLocalCount;
  final int restoredScans;
  final int legacyCount;
  final int aiCount;
  final int manualCount;

  const SbImportSummary({
    required this.importedCount,
    required this.skippedCount,
    this.keptLocalCount = 0,
    this.restoredScans = 0,
    required this.legacyCount,
    required this.aiCount,
    required this.manualCount,
  });
}

class SbPartialImport implements Exception {
  final SbImportSummary summary;
  final Object cause;
  const SbPartialImport(this.summary, this.cause);
}

class SbImportCancelled implements Exception {
  const SbImportCancelled();
}

class _ImportProgress {
  _ImportProgress(this.cancelled);
  final bool Function()? cancelled;
  void check() {
    if (cancelled?.call() == true) throw const SbImportCancelled();
  }

  final counts = [0, 0, 0];
  void add(int source, int n) {
    counts[source == 4 ? 1 : source] += n;
  }

  int skipped = 0;
  int keptLocal = 0;
  int scans = 0;
  int get imported => counts[0] + counts[1] + counts[2];

  SbImportSummary get summary => SbImportSummary(
    importedCount: imported,
    skippedCount: skipped,
    keptLocalCount: keptLocal,
    restoredScans: scans,
    legacyCount: counts[0],
    aiCount: counts[1],
    manualCount: counts[2],
  );
}

/// 原生 database.zip / CSV 及「原生 + AI 打码混合包」流式导入与导出引擎
abstract final class SbArchiveCodec {
  static final Map<String, int> _catByName = {
    for (final t in SegmentType.values) t.name: t.index,
  };
  static final Map<String, int> _actByName = {
    for (final a in ActionType.values) a.name: a.index,
  };

  // Preserve explicit provenance: a manually edited prediction keeps its ai- UUID.
  static int importSource(String value, String agent, String uuid) {
    final explicit = switch (value.trim().toLowerCase()) {
      '0' || 'legacy' => SbSegmentSource.legacy,
      '1' || 'ai' || 'aicache' || 'local-onnx' => SbSegmentSource.aiCache,
      '2' || 'manual' => SbSegmentSource.manual,
      '3' || 'ailive' => SbSegmentSource.aiLive,
      '4' || 'aipartial' => SbSegmentSource.aiPartial,
      _ => null,
    };
    if (explicit != null) return explicit.code;
    final ua = agent.toLowerCase();
    if (ua == 'piliplus/manual' || uuid.startsWith('manual-')) {
      return SbSegmentSource.manual.code;
    }
    if (ua.contains('sponsorskippernet') || uuid.startsWith('ai-')) {
      return SbSegmentSource.aiCache.code;
    }
    return SbSegmentSource.legacy.code;
  }

  static const _fields =
      'cid,start_ms,end_ms,category,action_type,duration_ms,'
      'votes,source,confidence,created_at';
  static const _baseColumns = 'uuid,bvid,$_fields';
  static const _columns = '$_baseColumns,origin_cid,policy_key';
  // Persistent precedence is independent of enum codes and display order.
  static String _rank(String field) =>
      'CASE $field WHEN 2 THEN 3 WHEN 1 THEN 2 WHEN 0 THEN 1 WHEN 4 THEN 0 ELSE -1 END';
  static const _batchSize = 4000;
  static final _rowColumns = _baseColumns.split(',');
  static final _mergeRow =
      '''
    INSERT OR REPLACE INTO segments ($_columns)
    SELECT ?,?,?,?,?,?,?,?,?,?,?,?,NULL,? WHERE NOT EXISTS (
      SELECT 1 FROM segments WHERE uuid = ? AND (
        ${_rank('source')} > ${_rank('?')}
        OR (? = 1 AND source=1 AND (policy_key IS NULL OR policy_key=?))
      )
    )
  ''';

  // Match Dart String.trim (Unicode White_Space plus BOM), not SQLite's
  // default space-only trim. BV suffixes are case-sensitive.
  static String _trim(String column) =>
      'trim($column,char(9,10,11,12,13,32,133,160,5760,8192,8193,8194,8195,'
      '8196,8197,8198,8199,8200,8201,8202,8232,8233,8239,8287,12288,65279))';

  static String _normalizedBv(String column) {
    final bv = _trim(column);
    return "CASE WHEN substr($bv,1,2)='bv' THEN 'BV'||substr($bv,3) ELSE $bv END";
  }

  // Filter before ranking duplicates. INTEGER affinity alone accepts REALs.
  static final _validSnapshotRow =
      """
    typeof(source)='integer' AND typeof(uuid)='text' AND length(${_trim('uuid')})>0
    AND typeof(bvid)='text' AND length(${_trim('bvid')})>0
    AND typeof(cid)='integer' AND cid>=0
    AND typeof(start_ms)='integer' AND start_ms>=0
    AND typeof(end_ms)='integer' AND end_ms>=start_ms
    AND typeof(category)='integer' AND category>=0 AND category<${SegmentType.values.length}
    AND typeof(action_type)='integer' AND action_type>=0 AND action_type<${ActionType.values.length}
    AND typeof(duration_ms) IN ('integer','null')
    AND typeof(votes) IN ('integer','null')
    AND typeof(confidence) IN ('integer','real','null')
    AND typeof(created_at) IN ('integer','null')
  """;

  // A manual edit keeps its UUID and created_at, so timestamps cannot
  // resolve two different edits. Only enrich a matching row, never replace
  // its local metadata with an older or rounded copy from the backup.
  static final _mergeManual =
      '''
    INSERT OR REPLACE INTO segments ($_columns)
    SELECT i.uuid,i.bvid,i.cid,i.start_ms,i.end_ms,i.category,i.action_type,
      CASE WHEN m.duration_ms>0 THEN m.duration_ms ELSE i.duration_ms END,
      COALESCE(m.votes,i.votes),2,COALESCE(m.confidence,i.confidence),
      CASE WHEN m.created_at>0 THEN m.created_at ELSE i.created_at END,
      COALESCE(m.origin_cid,i.origin_cid),NULL
    FROM (SELECT ? AS uuid,? AS bvid,? AS cid,? AS start_ms,? AS end_ms,
      ? AS category,? AS action_type,? AS duration_ms,? AS votes,
      ? AS confidence,? AS created_at,? AS origin_cid) AS i
    LEFT JOIN segments AS m ON m.uuid=i.uuid AND m.source=2
    WHERE m.uuid IS NULL OR (
      (${_normalizedBv('m.bvid')})=i.bvid AND m.cid=i.cid AND m.start_ms=i.start_ms AND
      m.end_ms=i.end_ms AND m.category=i.category AND m.action_type=i.action_type
    )
  ''';

  static void _queueManual(Batch batch, Map<String, Object?> row) {
    final cid = row['cid'] as int;
    final origin = row['origin_cid'];
    batch.rawUpdate(_mergeManual, [
      row['uuid'],
      SbDatabase.normalizeBvid(row['bvid'] as String),
      cid,
      row['start_ms'],
      row['end_ms'],
      row['category'],
      row['action_type'],
      row['duration_ms'] ?? 0,
      row['votes'] ?? 1,
      row['confidence'],
      row['created_at'] ?? 0,
      cid > 0 && origin is int && origin > 0 && origin != cid ? origin : null,
    ]);
  }

  // Keep the existing set-based path for the large community/AI tables.
  static String _mergeTable(
    bool hasPolicy, {
    required bool uniqueUuid,
    required bool hasKey,
  }) {
    final partial = hasPolicy ? 'incoming.policy_key' : 'NULL';
    final inactive =
        'incoming.source=1 AND origin_key IS NOT NULL '
        "AND NULLIF($partial,'') IS NOT NULL AND $partial != origin_key";
    // A table without a primary key always has a rowid. Composite-key
    // snapshots need not have one. SQLite's single MIN selects the source
    // row: prefer an active formal marker, then the first legacy row.
    final order = hasKey ? "''" : "printf('%020d', incoming.rowid)";
    final valid = hasPolicy
        ? "$_validSnapshotRow AND typeof(policy_key) IN ('text','null')"
        : _validSnapshotRow;
    final rows = uniqueUuid
        ? '(SELECT * FROM ext_db.segments WHERE $valid)'
        : '''
      (SELECT $_baseColumns, $partial AS policy_key,
          MIN((CASE WHEN $inactive THEN '1' ELSE '0' END) || $order) AS winner
       FROM ext_db.segments AS incoming
       CROSS JOIN (SELECT ? AS origin_key)
       WHERE incoming.source=? AND $valid
       GROUP BY uuid)
    ''';
    return '''
    INSERT OR REPLACE INTO segments ($_columns)
    SELECT uuid,${_normalizedBv('incoming.bvid')},$_fields, NULL, CASE WHEN $inactive THEN $partial
             WHEN incoming.source=1 THEN receiver_key
             WHEN incoming.source=4 THEN $partial END
    FROM $rows AS incoming
    CROSS JOIN (SELECT ? AS origin_key, ? AS receiver_key)
    WHERE incoming.source = ? AND NOT EXISTS (
      SELECT 1 FROM segments AS local WHERE local.uuid = incoming.uuid
        AND (${_rank('local.source')} > ${_rank('incoming.source')}
          OR ($inactive AND local.source=1 AND
             (local.policy_key IS NULL OR local.policy_key=receiver_key)))
    )
  ''';
  }

  // Separate from sponsorTimes: an empty scan is not a zero-length skip.
  static const _scanFile = 'scan_state.jsonl';
  static const _scanColumns = ['bvid', 'cid', 'model_key', 'completed_at'];
  static const _mergeScan = """
    INSERT OR REPLACE INTO scan_state (bvid,cid,model_key,completed_at)
    SELECT ?,?,?,? WHERE NOT EXISTS (
      SELECT 1 FROM scan_state WHERE bvid=? AND cid=? AND model_key=? AND completed_at>=?
    )
  """;

  static Stream<List<Object>> _scanRows(File file) async* {
    await for (final line
        in file
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      if (line.trim().isEmpty) continue;
      if (jsonDecode(line)
          case {
            'bvid': String bv,
            'cid': int cid,
            'model_key': String key,
            'completed_at': int at,
          }
          when bv.trim().isNotEmpty &&
              cid >= 0 &&
              key.trim().isNotEmpty &&
              at > 0) {
        yield [SbDatabase.normalizeBvid(bv), cid, key, at];
      } else {
        throw const FormatException('备份中的扫描记录无效');
      }
    }
  }

  static Future<int> _importScans(File file, _ImportProgress progress) async {
    final db = await SbDatabase.instance.database;
    return db.transaction((txn) async {
      var count = 0;
      var batch = txn.batch();
      Future<void> flush() async {
        progress.check();
        if (batch.length == 0) return;
        final writes = await batch.commit();
        count += writes.where((n) => n == 1).length;
        batch = txn.batch();
      }

      await for (final args in _scanRows(file)) {
        batch.rawUpdate(_mergeScan, [...args, ...args]);
        if (batch.length >= 1000) await flush();
      }
      await flush();
      return count;
    });
  }

  static Future<int> _exportScans(DatabaseExecutor db, File file) async {
    final sink = file.openWrite();
    var count = 0;
    var last = 0;
    try {
      while (true) {
        final rows = await db.query(
          'scan_state',
          columns: ['rowid', ..._scanColumns],
          where: 'rowid > ?',
          whereArgs: [last],
          orderBy: 'rowid',
          limit: 1000,
        );
        if (rows.isEmpty) return count;
        for (final row in rows) {
          sink.writeln(jsonEncode({for (final k in _scanColumns) k: row[k]}));
        }
        await sink.flush();
        last = rows.last['rowid'] as int;
        count += rows.length;
      }
    } finally {
      await sink.close();
    }
  }

  static void _extract(ArchiveFile entry, String destination) {
    final stream = OutputFileStream(destination);
    try {
      entry.writeContent(stream);
    } finally {
      stream.closeSync();
    }
  }

  /// 自动识别并导入压缩包（支持原生 database.zip、单文件 sponsorTimes.csv、混合版 zip、或 .db 快照）
  static Future<SbImportSummary> importArchiveFile(
    String filePath, {
    void Function(int processed, String stage)? onProgress,
    bool Function()? cancelled,
  }) async {
    final progress = _ImportProgress(cancelled);
    try {
      progress.check();
      await _importFile(File(filePath), progress, onProgress);
      return progress.summary;
    } catch (error, stack) {
      if (progress.imported == 0 && progress.scans == 0) rethrow;
      Error.throwWithStackTrace(
        SbPartialImport(progress.summary, error),
        stack,
      );
    } finally {
      if (progress.imported > 0 || progress.scans > 0) {
        SbDatabase.instance.notifyImport();
      }
    }
  }

  // Keep archive handles and synchronous inflation off the UI isolate.
  static Future<(File?, File?, List<(File, int?)>)> _unpack(
    String filePath,
    Directory tempDir,
  ) async {
    final inputStream = InputFileStream(filePath);
    File? extractedSqlite;
    File? scans;
    final extractedCsvs = <(File, int?)>[];
    try {
      final archive = ZipDecoder().decodeStream(inputStream);
      for (final entry in archive) {
        if (!entry.isFile) continue;
        final baseName = path.basename(entry.name).toLowerCase();
        if (baseName.endsWith('.db') || baseName.endsWith('.sqlite')) {
          extractedSqlite = File(path.join(tempDir.path, 'snapshot.db'));
          _extract(entry, extractedSqlite.path);
          break;
        }
        if (baseName == _scanFile) {
          scans = File(path.join(tempDir.path, _scanFile));
          _extract(entry, scans.path);
          continue;
        }
        if (!baseName.endsWith('.csv') ||
            ['vote', 'lock', 'warn', 'vip'].any(baseName.contains)) {
          continue;
        }
        final file = File(
          path.join(tempDir.path, 'part-${extractedCsvs.length}.csv'),
        );
        _extract(entry, file.path);
        final forcedSource = switch (baseName) {
          'ai_segments.csv' => SbSegmentSource.aiCache.code,
          'manual_segments.csv' => SbSegmentSource.manual.code,
          _ => null,
        };
        extractedCsvs.add((file, forcedSource));
      }
    } finally {
      await inputStream.close();
    }
    return (extractedSqlite, scans, extractedCsvs);
  }

  static Future<void> _importFile(
    File file,
    _ImportProgress progress,
    void Function(int processed, String stage)? onProgress,
  ) async {
    final filePath = file.path;
    if (!await file.exists()) {
      throw FileSystemException('文件不存在', filePath);
    }

    final lower = filePath.toLowerCase();
    if (lower.endsWith('.csv')) {
      return _importCsvFile(file, progress, onProgress: onProgress);
    }
    if (lower.endsWith('.db') || lower.endsWith('.sqlite')) {
      return _importSqliteFile(file, progress, onProgress: onProgress);
    }

    // 解压 zip 中的目标数据表到临时目录流式读取，避免 170MB CSV 一次性撑爆手机内存
    final tempDir = await Directory(tmpDirPath).createTemp('sb_import_');
    try {
      onProgress?.call(0, '正在解析压缩包...');
      final (extractedSqlite, scans, extractedCsvs) = await Isolate.run(
        () => _unpack(filePath, tempDir),
      );
      progress.check();

      if (extractedSqlite != null) {
        await _importSqliteFile(
          extractedSqlite,
          progress,
          onProgress: onProgress,
        );
        return;
      }
      if (extractedCsvs.isEmpty && scans == null) {
        throw const FormatException('压缩包中未找到有效的标记数据文件');
      }

      // Reject malformed scan history before any CSV batch can commit.
      if (scans != null && extractedCsvs.isNotEmpty) {
        await _scanRows(scans).drain<void>();
      }
      for (final (csvFile, forcedSource) in extractedCsvs) {
        await _importCsvFile(
          csvFile,
          progress,
          forcedSource: forcedSource,
          onProgress: onProgress,
        );
      }
      if (scans != null) {
        progress.check();
        progress.scans = await _importScans(scans, progress);
      }
    } finally {
      await removeSbTemporary(tempDir);
    }
  }

  // Legacy snapshots can lack a UUID constraint. Run manual rows in order
  // against the live transaction so even duplicates in one batch see the
  // first edit. No per-row round trips and no new SQLite syntax required.
  static Future<(int, int)> _mergeSnapshotManual(
    Transaction txn, {
    required bool hasOrigin,
  }) async {
    final columns = hasOrigin ? '$_baseColumns,origin_cid' : _baseColumns;
    final cursor = await txn.rawQueryCursor(
      'SELECT $columns FROM ext_db.segments WHERE source=2 AND $_validSnapshotRow',
      null,
      bufferSize: _batchSize,
    );
    var merged = 0, conflicts = 0;
    var batch = txn.batch();
    Future<void> flush() async {
      if (batch.length == 0) return;
      final writes = await batch.commit();
      for (final n in writes) {
        if (n == 0) {
          conflicts++;
        } else {
          merged++;
        }
      }
      batch = txn.batch();
    }

    try {
      while (await cursor.moveNext()) {
        _queueManual(batch, cursor.current);
        if (batch.length >= _batchSize) await flush();
      }
      await flush();
      return (merged, conflicts);
    } finally {
      await cursor.close();
    }
  }

  static Future<void> _importSqliteFile(
    File sqliteFile,
    _ImportProgress progress, {
    void Function(int processed, String stage)? onProgress,
  }) async {
    onProgress?.call(0, '正在合并本地标记数据...');
    final db = await SbDatabase.instance.database;
    await db.execute('ATTACH DATABASE ? AS ext_db', [sqliteFile.path]);
    try {
      final result = await db.transaction((txn) async {
        final total =
            Sqflite.firstIntValue(
              await txn.rawQuery('SELECT COUNT(*) FROM ext_db.segments'),
            ) ??
            0;
        final schema = await txn.rawQuery('PRAGMA ext_db.table_info(segments)');
        bool has(String col) => schema.any((r) => r['name'] == col);
        final pk = schema
            .where((c) => (c['pk'] as int) > 0)
            .map((c) => c['name'])
            .toSet();
        final uniqueUuid =
            pk.contains('uuid') &&
            pk.every((key) => key == 'uuid' || key == 'source');
        final merge = _mergeTable(
          has('policy_key'),
          uniqueUuid: uniqueUuid,
          hasKey: pk.isNotEmpty,
        );
        String? originKey;
        if (has('policy_key') &&
            (await txn.rawQuery(
              "SELECT 1 FROM ext_db.sqlite_master WHERE type='table' AND name='sb_policy_meta'",
            )).isNotEmpty) {
          final rows = await txn.rawQuery(
            'SELECT active_policy_key FROM ext_db.sb_policy_meta WHERE id=1',
          );
          final key = rows.firstOrNull?['active_policy_key'];
          if (key is! String || !_thresholdKey.hasMatch(key)) {
            throw const FormatException('备份中的识别阈值无效');
          }
          originKey = key;
        }
        final current = SbDatabase.instance.policy().key;
        final counts = <int, int>{};
        for (final source in [4, 0, 1]) {
          progress.check();
          counts[source] = await txn.rawUpdate(merge, [
            if (!uniqueUuid) ...[originKey, source],
            originKey,
            current,
            source,
          ]);
        }
        final (manual, conflicts) = await _mergeSnapshotManual(
          txn,
          hasOrigin: has('origin_cid'),
        );
        counts[SbSegmentSource.manual.code] = manual;
        final scanSchema = await txn.rawQuery(
          'PRAGMA ext_db.table_info(scan_state)',
        );
        var scans = 0;
        if (scanSchema.isNotEmpty) {
          scans = await txn.rawUpdate("""
            INSERT OR REPLACE INTO scan_state (bvid,cid,model_key,completed_at)
            SELECT x.normalized_bv,x.cid,x.model_key,x.completed_at FROM (
              SELECT ${_normalizedBv('bvid')} AS normalized_bv,
                     cid,model_key,MAX(completed_at) AS completed_at
              FROM ext_db.scan_state
              WHERE typeof(bvid)='text' AND length(${_trim('bvid')})>0
                AND typeof(cid)='integer' AND cid>=0
                AND typeof(model_key)='text' AND length(${_trim('model_key')})>0
                AND typeof(completed_at)='integer' AND completed_at>0
              GROUP BY normalized_bv,cid,model_key
            ) x
            WHERE NOT EXISTS (
                SELECT 1 FROM scan_state s WHERE s.bvid=x.normalized_bv AND s.cid=x.cid
                  AND s.model_key=x.model_key AND s.completed_at>=x.completed_at
              )
          """);
        }
        progress.check();
        return (counts, total, scans, conflicts);
      });
      result.$1.forEach(progress.add);
      progress.keptLocal = result.$4;
      progress.skipped = result.$2 - progress.imported - progress.keptLocal;
      progress.scans = result.$3;
    } finally {
      await db.execute('DETACH DATABASE ext_db');
    }
  }

  static final _thresholdKey = RegExp(r'^s[01]\.[0-9]{2}\|o[01]\.[0-9]{2}$');
  static const _inactive = 'inactive-v2';

  static Future<void> _importCsvFile(
    File csvFile,
    _ImportProgress progress, {
    int? forcedSource,
    void Function(int processed, String stage)? onProgress,
  }) async {
    final db = await SbDatabase.instance.database;
    final lines = csvFile
        .openRead()
        .transform(utf8.decoder)
        .transform(const LineSplitter());

    Map<String, int>? colIdx;

    var pending = <Map<String, Object?>>[];

    Future<void> flushPending() async {
      progress.check();
      if (pending.isEmpty) return;
      final toCommit = pending;
      pending = <Map<String, Object?>>[];
      final writes = await db.transaction((txn) async {
        final batch = txn.batch();
        final current = SbDatabase.instance.policy().key;
        for (final row in toCommit) {
          if (row['source'] == SbSegmentSource.manual.code) {
            _queueManual(batch, row);
            continue;
          }
          final inactive = row['source'] == 1 && row['policy_key'] != null;
          batch.rawUpdate(_mergeRow, [
            for (final name in _rowColumns) row[name],
            row['source'] == 1 && !inactive ? current : row['policy_key'],
            row['uuid'],
            row['source'],
            inactive ? 1 : 0,
            current,
          ]);
        }
        return batch.commit();
      });
      // Only count committed writes. Publish once when the import finishes.
      for (var i = 0; i < writes.length; i++) {
        if (writes[i] == 0) {
          if (toCommit[i]['source'] == SbSegmentSource.manual.code) {
            progress.keptLocal++;
          } else {
            progress.skipped++;
          }
        } else {
          progress.add(toCommit[i]['source'] as int, 1);
        }
      }
      onProgress?.call(progress.imported, '已合并 ${progress.imported} 条标记...');
      // 让出事件循环保持 UI 帧率流畅
      await Future<void>.delayed(Duration.zero);
    }

    await for (final rawLine in lines) {
      if (rawLine.trim().isEmpty) continue;
      final fields = _parseCsvLine(rawLine);
      if (colIdx == null) {
        colIdx = {for (int i = 0; i < fields.length; i++) fields[i].trim(): i};
        if (!colIdx.containsKey('videoID') && !colIdx.containsKey('bvid')) {
          throw const FormatException('CSV 表头缺少 videoID / bvid 字段');
        }
        continue;
      }

      String fieldAt(String name, [String? alt]) {
        final idx = colIdx![name] ?? (alt != null ? colIdx[alt] : null);
        if (idx == null || idx < 0 || idx >= fields.length) return '';
        return fields[idx];
      }

      final hidden = fieldAt('hidden');
      final shadowHidden = fieldAt('shadowHidden');
      if (hidden == '1' || shadowHidden == '1') {
        progress.skipped++;
        continue;
      }

      final value = double.tryParse(fieldAt('votes')) ?? 0;
      if (!value.isFinite) {
        progress.skipped++;
        continue;
      }
      final votes = value.round();
      if (votes <= -2) {
        progress.skipped++;
        continue;
      }

      final rawBvid = fieldAt('videoID', 'bvid').trim();
      if (rawBvid.isEmpty) {
        progress.skipped++;
        continue;
      }
      final bvid = SbDatabase.normalizeBvid(rawBvid);

      final catStr = fieldAt('category').trim();
      final catIdx = _catByName[catStr] ?? int.tryParse(catStr);
      if (catIdx == null || catIdx < 0 || catIdx >= SegmentType.values.length) {
        progress.skipped++;
        continue;
      }

      final actStr = fieldAt('actionType', 'action_type').trim();
      final actIdx = actStr.isEmpty
          ? ActionType.skip.index
          : _actByName[actStr] ?? int.tryParse(actStr);
      int? timeMs(String key) {
        if (colIdx!.containsKey('${key}_ms'))
          return int.tryParse(fieldAt('${key}_ms'));
        final seconds = double.tryParse(fieldAt('${key}Time', key));
        return seconds != null && seconds.isFinite
            ? (seconds * 1000).round()
            : null;
      }

      final startMs = timeMs('start');
      final endMs = timeMs('end');
      final cidField = fieldAt('cid').trim();
      final cid = cidField.isEmpty ? 0 : int.tryParse(cidField);
      if (actIdx == null ||
          actIdx < 0 ||
          actIdx >= ActionType.values.length ||
          startMs == null ||
          endMs == null ||
          startMs < 0 ||
          endMs < startMs ||
          cid == null ||
          cid < 0) {
        progress.skipped++;
        continue;
      }

      final durVal = double.tryParse(fieldAt('videoDuration', 'duration')) ?? 0;
      final durMs = colIdx.containsKey('duration_ms')
          ? (int.tryParse(fieldAt('duration_ms')) ?? 0)
          : durVal.isFinite
          ? (durVal * 1000).round()
          : 0;

      final rawUuid = fieldAt('UUID', 'uuid').trim();
      final uuid = rawUuid.isNotEmpty
          ? rawUuid
          : 'csv-$bvid-$cid-$catIdx-$startMs-$endMs';

      final explicit = fieldAt('source').trim();
      final src = explicit.isEmpty && forcedSource != null
          ? forcedSource
          : importSource(explicit, fieldAt('userAgent'), uuid);
      if (src == SbSegmentSource.aiLive.code) {
        progress.skipped++;
        continue;
      }
      // Only a versioned state, not a generic policy_key, conveys inactivity.
      final inactive = src == 1 && fieldAt('piliplus_ai_state') == _inactive;
      final key = fieldAt('policy_key').trim();
      if (inactive && !_thresholdKey.hasMatch(key)) {
        throw const FormatException('停用的识别标记缺少有效阈值');
      }
      final origin = int.tryParse(fieldAt('origin_cid').trim());
      final conf = double.tryParse(fieldAt('confidence'));
      final createdAt =
          int.tryParse(fieldAt('timeSubmitted', 'created_at')) ?? 0;

      pending.add({
        'uuid': uuid,
        'bvid': bvid,
        'cid': cid,
        if (src == SbSegmentSource.manual.code) 'origin_cid': origin,
        'start_ms': startMs,
        'end_ms': endMs,
        'category': catIdx,
        'action_type': actIdx,
        'duration_ms': durMs,
        'votes': votes,
        'source': src,
        if (src == 4 || inactive) 'policy_key': key,
        'confidence': conf,
        'created_at': createdAt,
      });
      if (pending.length >= _batchSize) {
        await flushPending();
      }
    }

    await flushPending();
  }

  /// 导出本地标记库为原生兼容格式 + AI 打码扩展字段的 ZIP 压缩包
  /// [includeLegacy]: true 导出全量混合版压缩包，false 仅导出端侧 AI 命中与手动打点增量包
  static Future<File> exportHybridZip({
    required bool includeLegacy,
    bool includeScans = true,
    bool share = false,
    void Function(int exported, String stage)? onProgress,
  }) async {
    final db = await SbDatabase.instance.database;
    final stamp = DateTime.now()
        .toIso8601String()
        .split('.')
        .first
        .replaceAll(':', '-');
    final modeTag = share
        ? 'share'
        : includeLegacy
        ? 'hybrid_full'
        : 'ai_and_manual';
    final workDir = await Directory(tmpDirPath).createTemp('sb_export_');
    final id = path.basename(workDir.path).substring('sb_export_'.length);
    final csvPath = path.join(workDir.path, 'sponsorTimes.csv');
    final zipPath = path.join(
      tmpDirPath,
      'piliplus_sponsorblock_${modeTag}_${stamp}_$id.zip',
    );

    try {
      final scans = File(path.join(workDir.path, _scanFile));
      // The completion rows must describe exactly the same database snapshot
      // as the markers. Do not retain a read lock while compressing the ZIP.
      final (scanCount, exported, stats) = await db.transaction((txn) async {
        final counters = share ? null : await SbDatabase.instance.counters(txn);
        final current = SbDatabase.instance.policy().key;
        final scanCount = includeScans && !share
            ? await _exportScans(txn, scans)
            : 0;
        final sink = File(csvPath).openWrite();
        try {
          // 保留原生 sponsorTimes.csv 列顺序；借用证据随手动项一同备份。
          sink.writeln(
            'videoID,startTime,endTime,votes,locked,incorrectVotes,UUID,userID,'
            'timeSubmitted,views,category,actionType,service,videoDuration,hidden,'
            'reputation,shadowHidden,hashedVideoID,userAgent,description,ytbID,'
            'ytbSegmentUUID,portUUID,cid,source,confidence,origin_cid,policy_key,piliplus_ai_state',
          );

          const pageSize = 10000;
          int? lastRow;
          int exported = 0;
          final whereClause = [
            'source IN (0,1,2,4)',
            if (!includeLegacy) 'source != 0',
            if (share) 'source != 4',
            if (share) '(source != 1 OR policy_key IS NULL OR policy_key = ?)',
          ].join(' AND ');

          while (true) {
            final rows = await txn.query(
              'segments',
              columns: ['rowid', ..._rowColumns, 'origin_cid', 'policy_key'],
              where: lastRow == null
                  ? whereClause
                  : 'rowid > ? AND ($whereClause)',
              whereArgs: [?lastRow, if (share) current],
              orderBy: 'rowid ASC',
              limit: pageSize,
            );
            if (rows.isEmpty) break;
            lastRow = rows.last['rowid'] as int;

            final sb = StringBuffer();
            for (final r in rows) {
              final bvid = r['bvid'] as String? ?? '';
              final startSec = (((r['start_ms'] as int?) ?? 0) / 1000.0)
                  .toStringAsFixed(3);
              final endSec = (((r['end_ms'] as int?) ?? 0) / 1000.0)
                  .toStringAsFixed(3);
              final votes = (r['votes'] as int?) ?? 1;
              final uuid = _escapeCsv(r['uuid'] as String? ?? '');
              final createdAt = (r['created_at'] as int?) ?? 0;
              final catIdx = (r['category'] as int?) ?? 0;
              final catName =
                  (catIdx >= 0 && catIdx < SegmentType.values.length)
                  ? SegmentType.values[catIdx].name
                  : catIdx.toString();
              final actIdx = (r['action_type'] as int?) ?? 0;
              final actName = (actIdx >= 0 && actIdx < ActionType.values.length)
                  ? ActionType.values[actIdx].name
                  : actIdx.toString();
              final durSec = (((r['duration_ms'] as int?) ?? 0) / 1000.0)
                  .toStringAsFixed(3);
              final cid = (r['cid'] as int?) ?? 0;
              final origin = r['origin_cid'] ?? '';
              final src = (r['source'] as int?) ?? 0;
              final key = r['policy_key'] as String?;
              final inactive = src == 1 && key != null && key != current;
              final profile = src == 4 || inactive ? _escapeCsv(key ?? '') : '';
              final state = src != 1
                  ? ''
                  : inactive
                  ? _inactive
                  : 'active-v2';
              final conf = (r['confidence'] as num?)?.toStringAsFixed(4) ?? '';
              final ua = src == SbSegmentSource.aiCache.code
                  ? 'SponsorSkipperNet/local-onnx'
                  : (src == SbSegmentSource.manual.code
                        ? 'PiliPlus/manual'
                        : '');

              sb.writeln(
                '$bvid,$startSec,$endSec,$votes,0,0,$uuid,,$createdAt,0,'
                '$catName,$actName,YouTube,$durSec,0,0,0,,$ua,"",,,,$cid,$src,$conf,$origin,$profile,$state',
              );
              exported++;
            }
            sink.write(sb.toString());
            await sink.flush();
            onProgress?.call(exported, '已导出 $exported 条标记...');
            await Future<void>.delayed(Duration.zero);
          }

          return (scanCount, exported, counters);
        } finally {
          await sink.close();
        }
      });
      onProgress?.call(exported, '正在生成备份压缩包...');

      final metaPath = path.join(workDir.path, 'metadata.json');
      await File(metaPath).writeAsString(
        const JsonEncoder.withIndent('  ').convert({
          'format': 'piliplus-sponsorblock-hybrid-v2',
          'exportedAt': DateTime.now().toIso8601String(),
          'includeLegacy': includeLegacy,
          'exportedSegments': exported,
          'exportedScans': scanCount,
          if (stats != null)
            'stats': {
              'skipCount': stats.skipCount,
              'savedSeconds': stats.savedSeconds,
              'aiScannedVideos': stats.aiScannedVideos,
            },
        }),
      );

      await Isolate.run(
        () => _compress(zipPath, csvPath, scans.path, scanCount, metaPath),
      );
      return File(zipPath);
    } catch (_) {
      await removeSbTemporary(File(zipPath));
      rethrow;
    } finally {
      await removeSbTemporary(workDir);
    }
  }

  static Future<void> _compress(
    String zipPath,
    String csvPath,
    String scanPath,
    int scanCount,
    String metaPath,
  ) async {
    final encoder = ZipFileEncoder()..create(zipPath);
    try {
      await encoder.addFile(File(csvPath), 'sponsorTimes.csv');
      if (scanCount > 0) await encoder.addFile(File(scanPath), _scanFile);
      await encoder.addFile(File(metaPath), 'metadata.json');
    } finally {
      await encoder.close();
    }
  }

  // The receiving app can open the URI after the share sheet has closed.
  static Future<void> pruneSharedArchives() async {
    final cutoff = DateTime.now().subtract(const Duration(days: 1));
    final owned = RegExp(
      r'^piliplus_sponsorblock_share_[0-9T-]+_[a-zA-Z0-9_-]+\.zip$',
    );
    await for (final file in Directory(tmpDirPath).list(followLinks: false)) {
      if (file is File &&
          owned.hasMatch(path.basename(file.path)) &&
          (await file.lastModified()).isBefore(cutoff)) {
        await removeSbTemporary(file);
      }
    }
  }

  static String _escapeCsv(String val) {
    if (val.contains(',') || val.contains('"') || val.contains('\n')) {
      return '"${val.replaceAll('"', '""')}"';
    }
    return val;
  }

  /// RFC-4180 标准单行 CSV 解析器（无引号快路径优化，47 万行仅需数百毫秒）
  static List<String> _parseCsvLine(String line) {
    if (!line.contains('"')) {
      return line.split(',');
    }
    final out = <String>[];
    final sb = StringBuffer();
    bool inQuotes = false;
    final len = line.length;
    for (int i = 0; i < len; i++) {
      final ch = line.codeUnitAt(i);
      if (inQuotes) {
        if (ch == 0x22) {
          // '"'
          if (i + 1 < len && line.codeUnitAt(i + 1) == 0x22) {
            sb.writeCharCode(0x22);
            i++;
          } else {
            inQuotes = false;
          }
        } else {
          sb.writeCharCode(ch);
        }
      } else {
        if (ch == 0x22) {
          inQuotes = true;
        } else if (ch == 0x2C) {
          // ','
          out.add(sb.toString());
          sb.clear();
        } else if (ch != 0x0D) {
          sb.writeCharCode(ch);
        }
      }
    }
    out.add(sb.toString());
    return out;
  }
}
