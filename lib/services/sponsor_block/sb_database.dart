import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/models/common/sponsor_block/action_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/post_segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/services/logger.dart' show logger;
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/services/sponsor_block/sb_scan_journal.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:synchronized/synchronized.dart';
import 'package:uuid/uuid.dart';

enum SbDataChange {
  clearing,
  clearedAi,
  clearedAll,
  clearFailed,
  imported,
  thresholdsChanged,
  recognitionModeChanged,
}

/// 离线空降数据库与统计存储层（纯端侧 SQLite，兼容原生 database.zip 与混合包）
class SbDatabase {
  SbDatabase._();
  static final SbDatabase instance = SbDatabase._();

  // Synchronous admission barrier: queued controller writes must lose
  // their scan token before the clearing transaction can start.
  final _changes = StreamController<SbDataChange>.broadcast(sync: true);
  Stream<SbDataChange> get changes => _changes.stream;
  void notifyImport() => _changes.add(SbDataChange.imported);

  SbPolicy Function() policy = () => SbPolicy.defaults;
  Future<String> Function()? activeModelKey;
  bool Function() databaseOnly = () => false;
  void notifyRecognitionMode() =>
      _changes.add(SbDataChange.recognitionModeChanged);

  Future<String> get activeProfile async {
    final model = await activeModelKey?.call();
    return policy().profile(model ?? 'local');
  }

  // Old formal markers are trusted until the first real threshold change.
  static const activeWhere =
      '(source != 1 OR policy_key IS NULL OR policy_key = ?) AND '
      '(source != 4 OR policy_key = ?)';

  static const _dbFileName = 'sponsor_block_local.db';
  static const _uuid = Uuid();

  Database? _db;
  Future<Database>? _opening;

  String get dbPath => path.join(appSupportDirPath, _dbFileName);

  Future<Database> get database => _db != null
      ? Future.value(_db!)
      : (_opening ??= _open().then(
          (db) {
            _db = db;
            _opening = null;
            return db;
          },
          onError: (Object e, StackTrace stack) {
            _opening = null;
            Error.throwWithStackTrace(e, stack);
          },
        ));

  Future<Database> _open() async {
    if (Platform.isWindows || Platform.isLinux) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }
    await Directory(appSupportDirPath).create(recursive: true);
    return openDatabase(
      dbPath,
      version: 2,
      onCreate: (db, version) async {
        await _createSchema(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await _createScanStateTable(db);
        }
      },
      // Build 5671 briefly used user_version 3 for this nullable column.
      // Keep its data; a v2 database without the column needs it just once.
      onDowngrade: (db, oldVersion, newVersion) async {
        if (oldVersion != 3) throw StateError('不支持的标记库版本：$oldVersion');
      },
      onOpen: (db) async {
        final columns = await db.rawQuery('PRAGMA table_info(segments)');
        if (!columns.any((c) => c['name'] == 'origin_cid')) {
          await db.execute(
            'ALTER TABLE segments ADD COLUMN origin_cid INTEGER',
          );
        }
        if (!columns.any((c) => c['name'] == 'policy_key')) {
          await db.execute('ALTER TABLE segments ADD COLUMN policy_key TEXT');
        }
        await SbScanJournal.open(db, policy().key);
      },
    );
  }

  static Future<void> _createSchema(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS segments (
        uuid TEXT PRIMARY KEY,
        bvid TEXT NOT NULL,
        cid INTEGER NOT NULL DEFAULT 0,
        origin_cid INTEGER,
        start_ms INTEGER NOT NULL,
        end_ms INTEGER NOT NULL,
        category INTEGER NOT NULL,
        action_type INTEGER NOT NULL DEFAULT 0,
        duration_ms INTEGER NOT NULL DEFAULT 0,
        votes INTEGER NOT NULL DEFAULT 1,
        source INTEGER NOT NULL DEFAULT 0,
        confidence REAL,
        created_at INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_segments_bvid ON segments(bvid)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_segments_source ON segments(source)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS stats (
        key TEXT PRIMARY KEY,
        val REAL NOT NULL DEFAULT 0
      )
    ''');
    await db.insert('stats', {
      'key': 'skip_count',
      'val': 0,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    await db.insert('stats', {
      'key': 'saved_seconds',
      'val': 0,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    await db.insert('stats', {
      'key': 'ai_scanned_videos',
      'val': 0,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    await _createScanStateTable(db);
  }

  static Future<void> _createScanStateTable(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS scan_state (
        bvid TEXT NOT NULL,
        cid INTEGER NOT NULL,
        model_key TEXT NOT NULL,
        completed_at INTEGER NOT NULL,
        PRIMARY KEY (bvid, cid, model_key)
      )
    ''');
  }

  static String normalizeBvid(String bvid) {
    final trimmed = bvid.trim();
    if (trimmed.startsWith('BV') || trimmed.startsWith('bv')) {
      return 'BV${trimmed.substring(2)}';
    }
    return trimmed;
  }

  /// 查询指定视频的本地片段：优先匹配精确 cid 或 cid == 0 的通用标记
  Future<List<SegmentItemModel>> querySegments({
    bool singlePart = false,
    required String bvid,
    required int cid,
  }) async {
    final db = await database;
    final normBvid = normalizeBvid(bvid);
    final allowBorrow = singlePart && cid > 0;
    final all = await db.query(
      'segments',
      where: allowBorrow ? 'bvid = ?' : 'bvid = ? AND (cid = ? OR cid = 0)',
      whereArgs: [normBvid, if (!allowBorrow) cid],
      orderBy: 'CASE source WHEN 2 THEN 0 WHEN 0 THEN 1 WHEN 1 THEN 2 WHEN 4 THEN 3 ELSE 4 END, votes DESC, start_ms ASC',
    );
    final profile = !databaseOnly() && all.any((r) => r['source'] == 4)
        ? await activeProfile
        : null;
    final key = policy().key;
    final rows = all
        .where(
          (r) => switch (r['source']) {
            1 => r['policy_key'] == null || r['policy_key'] == key,
            4 => profile != null && r['policy_key'] == profile,
            _ => true,
          },
        )
        .toList();
    if (!allowBorrow) return _rowsToModels(rows);

    bool direct(Map<String, Object?> r) => r['cid'] == cid || r['cid'] == 0;
    final exact = rows.where(direct).toList();
    final others = rows
        .where((r) => !direct(r))
        .map((r) => r['cid'] as int)
        .toSet();
    if (others.length != 1 || others.single <= 0) return _rowsToModels(exact);
    final old = others.single;
    // A manual edit made on a borrowed row is the evidence linking the
    // timelines. An unrelated local entry or a generic CID is not evidence.
    final origins = exact
        .where(
          (r) => r['cid'] == cid && r['source'] == SbSegmentSource.manual.code,
        )
        .map((r) => r['origin_cid'])
        .whereType<int>()
        .toSet();
    if (exact.any((r) => r['source'] != 4) &&
        (origins.length != 1 || origins.single != old)) {
      return _rowsToModels(exact);
    }
    return _rowsToModels(
      rows
          .where(
            (r) =>
                direct(r) ||
                (r['cid'] == old && r['source'] == SbSegmentSource.legacy.code),
          )
          .toList(),
    );
  }

  List<SegmentItemModel> _rowsToModels(List<Map<String, Object?>> rows) {
    final result = <SegmentItemModel>[];
    for (final row in rows) {
      final catIdx = (row['category'] as int?) ?? 0;
      if (catIdx < 0 || catIdx >= SegmentType.values.length) continue;
      final actIdx = (row['action_type'] as int?) ?? 0;
      if (actIdx < 0 || actIdx >= ActionType.values.length) continue;
      final act = ActionType.values[actIdx];
      final startMs = (row['start_ms'] as int?) ?? 0;
      final endMs = (row['end_ms'] as int?) ?? 0;
      final durMs = (row['duration_ms'] as int?) ?? 0;
      final cidVal = (row['cid'] as int?) ?? 0;
      result.add(
        SegmentItemModel(
          cid: cidVal > 0 ? cidVal.toString() : null,
          category: SegmentType.values[catIdx].name,
          actionType: act.name,
          segment: [startMs, endMs],
          uuid: (row['uuid'] as String?) ?? '',
          videoDuration: durMs > 0 ? durMs : null,
          votes: (row['votes'] as int?) ?? 1,
          source: (row['source'] as int?) ?? 0,
          confidence: (row['confidence'] as num?)?.toDouble(),
        ),
      );
    }
    return result;
  }

  /// 保存端侧 AI 识别命中的片段；未完成扫描使用独立的 partial 来源。
  Future<List<SegmentItemModel>> saveAiSegments({
    required String bvid,
    required int cid,
    required int durationMs,
    required List<SbPredictedSegment> segments,
    bool persistToDb = true,
    bool partial = false,
    String? profile,
    SbCore? core,
    bool Function()? valid,
    bool Function(SegmentItemModel)? keep,
  }) async {
    final normBvid = normalizeBvid(bvid);
    final models = <SegmentItemModel>[];
    for (final seg in segments) {
      final startMs = (seg.startSec * 1000).round();
      final endMs = (seg.endSec * 1000).round();
      final id = partial
          ? 'ai-partial-${normBvid}_$cid-${seg.category.index}-$startMs-$endMs'
          : 'ai-${normBvid}_$cid-${seg.category.index}-$startMs-$endMs';
      models.add(
        SegmentItemModel(
          cid: cid.toString(),
          category: seg.category.name,
          actionType: seg.actionType.name,
          segment: [startMs, endMs],
          uuid: id,
          videoDuration: durationMs > 0 ? durationMs : null,
          votes: 1,
          source: partial
              ? SbSegmentSource.aiPartial.code
              : SbSegmentSource.aiLive.code,
          confidence: seg.confidence,
        ),
      );
    }
    if (!persistToDb) return models;
    return persistLiveSegments(
      bvid: normBvid,
      cid: cid,
      durationMs: durationMs,
      items: models,
      replaceCache: !partial,
      mergePartial: partial,
      profile: profile ?? (partial ? await activeProfile : null),
      core: core,
      valid: valid,
      keep: keep,
    );
  }

  // Recheck the page/job after acquiring SQLite, not just before queueing.
  // Throwing inside a transaction rolls back its own writes only.
  static void _checkCurrent(bool Function()? valid) {
    if (valid != null && !valid()) throw const SbWriteSuperseded();
  }

  Future<List<SegmentItemModel>> persistLiveSegments({
    required String bvid,
    required int cid,
    required int durationMs,
    required List<SegmentItemModel> items,
    bool replaceCache = false,
    bool mergePartial = false,
    String? profile,
    SbCore? core,
    SegmentItemModel? Function(SegmentItemModel)? resolve,
    bool Function()? valid,
    bool Function(SegmentItemModel)? keep,
  }) async {
    final db = await database;
    final bv = normalizeBvid(bvid);
    return db.transaction((txn) async {
      _checkCurrent(valid);
      final saved = <SegmentItemModel>[];
      final manual = await txn.query(
        'segments',
        columns: ['uuid', 'start_ms', 'end_ms'],
        where: 'bvid = ? AND (cid = ? OR cid = 0) AND source = ?',
        whereArgs: [bv, cid, SbSegmentSource.manual.code],
      );
      bool protected(SegmentItemModel item) => manual.any(
        (r) =>
            r['uuid'] == item.uuid ||
            sbRangesOverlap(
              item.segment[0],
              item.segment[1],
              r['start_ms'] as int,
              r['end_ms'] as int,
            ),
      );
      if (profile != null && !profile.endsWith('|${policy().key}')) {
        throw const SbWriteSuperseded();
      }
      if (mergePartial && core != null && profile != null) {
        await txn.delete(
          'segments',
          where:
              'bvid=? AND cid=? AND source=4 AND policy_key=? '
              'AND start_ms>=? AND end_ms<=?',
          whereArgs: [bv, cid, profile, core.startMs, core.endMs],
        );
        await SbScanJournal.recordRange(txn, bv, cid, profile, core);
      }
      if (replaceCache) {
        _checkCurrent(valid);
        await txn.delete(
          'segments',
          where: 'bvid = ? AND (cid = ? OR cid = 0) AND source IN (?, ?)',
          whereArgs: [
            bv,
            cid,
            SbSegmentSource.aiCache.code,
            SbSegmentSource.aiPartial.code,
          ],
        );
      }
      if (replaceCache) {
        await SbScanJournal.clearProgress(txn, bv, cid);
      }
      final seen = <String>{};
      for (final request in items) {
        _checkCurrent(valid);
        final item = resolve == null ? request : resolve(request);
        if (item == null || (keep != null && !keep(item))) continue;
        if (item.uuid.isNotEmpty && !seen.add(item.uuid)) continue;
        final isManual = item.source == SbSegmentSource.manual.code;
        if (!isManual && protected(item)) continue;
        if (mergePartial &&
            core == null &&
            item.source == SbSegmentSource.aiPartial.code) {
          final category = SegmentType.values.firstWhere(
            (value) => value.name == item.category,
            orElse: () => SegmentType.sponsor,
          );
          final action = ActionType.values.firstWhere(
            (value) => value.name == item.actionType,
            orElse: () => ActionType.skip,
          );
          final priorPartials = await txn.query(
            'segments',
            columns: const ['uuid', 'start_ms', 'end_ms'],
            where: 'bvid = ? AND cid = ? AND source = ? AND category = ? AND action_type = ?',
            whereArgs: [
              bv,
              cid,
              SbSegmentSource.aiPartial.code,
              category.index,
              action.index,
            ],
          );
          for (final prior in priorPartials) {
            if (sbRangesOverlap(
              item.segment[0],
              item.segment[1],
              prior['start_ms'] as int,
              prior['end_ms'] as int,
            )) {
              await txn.delete(
                'segments',
                where: 'uuid = ?',
                whereArgs: [prior['uuid']],
              );
            }
          }
        }
        _checkCurrent(valid);
        if (keep != null && !keep(item)) continue;
        final copy = SegmentItemModel.fromNormalizedJson(item.toJson())
          ..cid = cid.toString()
          ..source = isManual
              ? SbSegmentSource.manual.code
              : item.source == SbSegmentSource.aiPartial.code
              ? SbSegmentSource.aiPartial.code
              : SbSegmentSource.aiCache.code;
        if (copy.uuid.isEmpty) copy.uuid = 'local-${_uuid.v4()}';
        await _insertItem(
          txn,
          bv,
          cid,
          durationMs,
          copy,
          policyKey: isManual
              ? null
              : mergePartial
              ? profile
              : policy().key,
        );
        saved.add(copy);
      }
      if (replaceCache && profile != null) {
        await SbScanJournal.markComplete(txn, bv, cid, profile);
      }
      _checkCurrent(valid);
      return saved;
    });
  }

  static Future<void> _insertItem(
    Transaction txn,
    String bvid,
    int cid,
    int durationMs,
    SegmentItemModel item, {
    String? policyKey,
  }) async {
    final cat = SegmentType.values.firstWhere(
      (e) => e.name == item.category,
      orElse: () => SegmentType.sponsor,
    );
    final act = ActionType.values.firstWhere(
      (e) => e.name == item.actionType,
      orElse: () => ActionType.skip,
    );
    await txn.insert('segments', {
      'uuid': item.uuid,
      'bvid': bvid,
      'cid': cid,
      'start_ms': item.segment[0],
      'end_ms': item.segment[1],
      'category': cat.index,
      'action_type': act.index,
      'duration_ms': durationMs,
      'votes': 1,
      'source': item.source,
      'policy_key': policyKey,
      'confidence': item.confidence,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// A user edit, never a compensating delete from an old scan. A prediction
  /// may have acquired a slightly different UUID while this edit was queued.
  Future<void> editSegment({
    required String bvid,
    required int cid,
    required int durationMs,
    required SegmentItemModel item,
    required SegmentItemModel? replacement,
    required bool Function() valid,
  }) async {
    final db = await database;
    final bv = normalizeBvid(bvid);
    await db.transaction((txn) async {
      _checkCurrent(valid);
      final origin = int.tryParse(item.cid ?? '') ?? 0;
      if (item.source == SbSegmentSource.aiLive.code ||
          item.source == SbSegmentSource.aiPartial.code) {
        // Live and partial predictions may drift before an edit lands. Prefer its exact
        // UUID, otherwise remove at most one matching successor of that type.
        final candidates = await txn.query(
          'segments',
          columns: ['uuid', 'start_ms', 'end_ms'],
          where: 'bvid = ? AND cid = ? AND source IN (1,4) AND category = ? AND action_type = ?',
          whereArgs: [
            bv,
            item.source == SbSegmentSource.aiPartial.code ? origin : cid,
            SegmentType.values.byName(item.category).index,
            ActionType.values.byName(item.actionType ?? 'skip').index,
          ],
          orderBy: 'start_ms ASC',
        );
        String? selected;
        int? best;
        for (final row in candidates) {
          if (row['uuid'] == item.uuid) {
            selected = item.uuid;
            break;
          }
          final a = row['start_ms'] as int;
          final b = row['end_ms'] as int;
          final distance =
              (item.segment[0] - a).abs() + (item.segment[1] - b).abs();
          if ((best == null || distance < best) &&
              sbRangesOverlap(item.segment[0], item.segment[1], a, b)) {
            selected = row['uuid'] as String;
            best = distance;
          }
        }
        if (selected != null) {
          await txn.delete(
            'segments',
            where: 'uuid = ? AND source IN (1,4)',
            whereArgs: [selected],
          );
        }
        if (replacement != null) {
          await _insertItem(txn, bv, cid, durationMs, replacement);
        }
      } else {
        const where = 'uuid = ? AND bvid = ? AND cid = ? AND source = ?';
        final args = [
          item.uuid,
          bv,
          origin,
          item.source ?? SbSegmentSource.legacy.code,
        ];
        if (replacement == null) {
          final count = await txn.delete(
            'segments',
            where: where,
            whereArgs: args,
          );
          if (count != 1) throw StateError('标记已变化');
        } else {
          final borrowed =
              item.source == SbSegmentSource.legacy.code &&
              origin > 0 &&
              cid > 0 &&
              origin != cid;
          final updated = await txn.update(
            'segments',
            {
              'category': SegmentType.values.byName(replacement.category).index,
              'source': SbSegmentSource.manual.code,
              if (borrowed) ...{'origin_cid': origin, 'cid': cid},
            },
            where: where,
            whereArgs: args,
          );
          if (updated != 1) throw StateError('标记已变化');
          if (borrowed) replacement.cid = cid.toString();
        }
      }
      _checkCurrent(valid);
    });
  }

  /// 本地手动打点提交（替代原有的 POST /api/skipSegments）
  Future<List<SegmentItemModel>> saveManualSegments({
    required String bvid,
    required int cid,
    required double videoDurationSec,
    required List<PostSegmentModel> segments,
  }) async {
    final db = await database;
    final normBvid = normalizeBvid(bvid);
    final durMs = (videoDurationSec * 1000).round();
    final now = DateTime.now().millisecondsSinceEpoch;
    final models = <SegmentItemModel>[];

    await db.transaction((txn) async {
      for (final item in segments) {
        final startMs = (item.segment.first * 1000).round();
        final endMs = (item.segment.second * 1000).round();
        final id = 'manual-${_uuid.v4()}';
        await txn.insert(
          'segments',
          {
            'uuid': id,
            'bvid': normBvid,
            'cid': cid,
            'start_ms': startMs,
            'end_ms': endMs,
            'category': item.category.index,
            'action_type': item.actionType.index,
            'duration_ms': durMs,
            'votes': 10,
            'source': SbSegmentSource.manual.code,
            'confidence': 1.0,
            'created_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        models.add(
          SegmentItemModel(
            cid: cid.toString(),
            category: item.category.name,
            actionType: item.actionType.name,
            segment: [startMs, endMs],
            uuid: id,
            videoDuration: durMs > 0 ? durMs : null,
            votes: 10,
            source: SbSegmentSource.manual.code,
            confidence: 1.0,
          ),
        );
      }
    });
    return models;
  }

  /// 删除单条本地片段或更改片段分类
  Future<void> deleteSegment(String uuid) async {
    final db = await database;
    await db.delete('segments', where: 'uuid = ?', whereArgs: [uuid]);
  }

  Future<void> deleteVideoAiSegments(
    String bvid,
    int cid, {
    bool Function()? valid,
  }) async {
    final db = await database;
    final normBvid = normalizeBvid(bvid);
    await db.transaction((txn) async {
      _checkCurrent(valid);
      await txn.delete(
        'segments',
        where: 'bvid = ? AND (cid = ? OR cid = 0) AND source IN (?, ?)',
        whereArgs: [
          normBvid,
          cid,
          SbSegmentSource.aiCache.code,
          SbSegmentSource.aiPartial.code,
        ],
      );
      await SbScanJournal.clearProgress(txn, normBvid, cid);
      _checkCurrent(valid);
    });
  }

  final _policyLock = Lock();

  Future<void> changeThresholds(
    SbPolicy next,
    Future<void> Function() save, {
    bool saveUnchanged = false,
  }) => _policyLock.synchronized(() async {
    final previous = policy().key;
    if (next.key == previous) {
      // Restores also contain settings unrelated to detection.
      if (saveUnchanged) await save();
      return;
    }
    final db = await database;
    _changes.add(SbDataChange.clearing);
    try {
      // Commit the baseline before touching the external preference.
      // This keeps pre-upgrade NULL rows reversible even after a power loss.
      await db.update('segments', {
        'policy_key': previous,
      }, where: 'source=1 AND policy_key IS NULL');
      await db.transaction((txn) async {
        await save();
        await SbScanJournal.syncPolicy(txn, policy().key);
      });
    } catch (_) {
      try {
        await SbScanJournal.syncPolicy(db, policy().key);
      } finally {
        _changes.add(
          policy().key == previous
              ? SbDataChange.clearFailed
              : SbDataChange.thresholdsChanged,
        );
      }
      rethrow;
    }
    _changes.add(SbDataChange.thresholdsChanged);
  });

  Future<List<SbCore>> evaluatedRanges(
    String bvid,
    int cid,
    String profile,
  ) async {
    final rows = await (await database).query(
      'scan_ranges',
      where: 'bvid=? AND cid=? AND profile=?',
      whereArgs: [normalizeBvid(bvid), cid, profile],
      orderBy: 'start_ms',
    );
    return [
      for (final row in rows)
        (startMs: row['start_ms'] as int, endMs: row['end_ms'] as int),
    ];
  }

  Future<void> updateSegmentCategory(
    String uuid,
    SegmentType category, {
    int? newCid,
  }) async {
    final db = await database;
    await db.update(
      'segments',
      {
        'category': category.index,
        if (newCid != null) 'cid': newCid,
        'source': SbSegmentSource.manual.code,
      },
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
  }

  /// 离线跳过统计累加
  Future<void> recordSkippedSegment(int skippedMs) async {
    if (skippedMs <= 0) return;
    final db = await database;
    final sec = skippedMs / 1000.0;
    await db.transaction((txn) async {
      await txn.rawUpdate(
        "INSERT INTO stats(key, val) VALUES('skip_count', 1) "
        "ON CONFLICT(key) DO UPDATE SET val = val + 1",
      );
      await txn.rawUpdate(
        "INSERT INTO stats(key, val) VALUES('saved_seconds', ?) "
        "ON CONFLICT(key) DO UPDATE SET val = val + ?",
        [sec, sec],
      );
    });
  }

  /// 查询指定视频的本地片段：优先匹配精确 cid 或 cid == 0 的通用标记
  Future<bool> isAiScanComplete({
    required String bvid,
    required int cid,
    required String modelKey,
  }) async {
    final db = await database;
    final rows = await db.query(
      'scan_state',
      columns: const ['completed_at'],
      where: 'bvid = ? AND cid = ? AND model_key = ?',
      whereArgs: [normalizeBvid(bvid), cid, modelKey],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<void> markAiScanComplete({
    required String bvid,
    required int cid,
    required String modelKey,
    bool Function()? valid,
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      _checkCurrent(valid);
      await SbScanJournal.markComplete(txn, normalizeBvid(bvid), cid, modelKey);
      _checkCurrent(valid);
    });
  }

  Future<void> recordAiScannedVideo() async {
    final db = await database;
    await db.rawUpdate(
      "INSERT INTO stats(key, val) VALUES('ai_scanned_videos', 1) "
      "ON CONFLICT(key) DO UPDATE SET val = val + 1",
    );
  }

  Future<void> resetStats() async {
    final db = await database;
    await db.update('stats', {
      'val': 0,
    }, where: "key IN ('skip_count','saved_seconds')");
  }

  Future<SbLocalStats> counters(DatabaseExecutor db) async {
    final statRows = await db.query('stats');
    int skipCount = 0;
    double savedSeconds = 0;
    int aiScanned = 0;
    for (final r in statRows) {
      final k = r['key'] as String?;
      final v = (r['val'] as num?)?.toDouble() ?? 0;
      switch (k) {
        case 'skip_count':
          skipCount = v.round();
        case 'saved_seconds':
          savedSeconds = v;
        case 'ai_scanned_videos':
          aiScanned = v.round();
      }
    }

    return SbLocalStats(
      skipCount: skipCount,
      savedSeconds: savedSeconds,
      aiScannedVideos: aiScanned,
    );
  }

  Future<SbLocalStats> getLocalStats() async {
    final db = await database;
    final stats = await counters(db);
    final hasPartial = (await db.query(
      'segments',
      columns: ['uuid'],
      where: 'source=4',
      limit: 1,
    )).isNotEmpty;
    final args = [
      policy().key,
      if (hasPartial && !databaseOnly()) await activeProfile else null,
    ];
    final srcCounts = await db.rawQuery(
      'SELECT source, COUNT(*) as cnt FROM segments WHERE $activeWhere GROUP BY source',
      args,
    );
    int legacyCnt = 0;
    int aiCnt = 0;
    int manualCnt = 0;
    for (final r in srcCounts) {
      final src = (r['source'] as int?) ?? 0;
      final cnt = (r['cnt'] as int?) ?? 0;
      if (src == SbSegmentSource.legacy.code) {
        legacyCnt += cnt;
      } else if (src == SbSegmentSource.aiCache.code ||
          src == SbSegmentSource.aiPartial.code) {
        aiCnt += cnt;
      } else {
        manualCnt += cnt;
      }
    }

    final file = File(dbPath);
    final fileSize = await file.exists() ? await file.length() : 0;

    return SbLocalStats(
      skipCount: stats.skipCount,
      savedSeconds: stats.savedSeconds,
      aiScannedVideos: stats.aiScannedVideos,
      legacySegmentCount: legacyCnt,
      aiSavedSegmentCount: aiCnt,
      manualSegmentCount: manualCnt,
      dbFileSizeBytes: fileSize,
    );
  }

  Future<void> clearSegmentsBySource(int? sourceCode) async {
    final db = await database;
    final clearsAi =
        sourceCode == null ||
        sourceCode == SbSegmentSource.aiCache.code ||
        sourceCode == SbSegmentSource.aiPartial.code;
    if (clearsAi) _changes.add(SbDataChange.clearing);
    try {
      await db.transaction((txn) async {
        if (clearsAi) await txn.delete('scan_ranges');
        if (sourceCode == null) {
          await txn.delete('segments');
          await txn.delete('scan_state');
        } else {
          final where = sourceCode == SbSegmentSource.aiCache.code
              ? 'source IN (?, ?)'
              : 'source = ?';
          final args = sourceCode == SbSegmentSource.aiCache.code
              ? [SbSegmentSource.aiCache.code, SbSegmentSource.aiPartial.code]
              : [sourceCode];
          await txn.delete('segments', where: where, whereArgs: args);
          if (clearsAi) {
            await txn.delete('scan_state');
          }
        }
      });
    } catch (_) {
      if (clearsAi) _changes.add(SbDataChange.clearFailed);
      rethrow;
    }
    _changes.add(
      sourceCode == null
          ? SbDataChange.clearedAll
          : clearsAi
          ? SbDataChange.clearedAi
          : SbDataChange.imported,
    );
    try {
      await db.execute('VACUUM');
    } on DatabaseException catch (error, stack) {
      logger.w('标记已清理，数据库空间回收失败', error: error, stackTrace: stack);
    }
  }
}
