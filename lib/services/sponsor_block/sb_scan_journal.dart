import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:sqflite/sqflite.dart';

/// All writes use the caller's transaction so a marker snapshot and its
/// completion fact cannot commit independently.
abstract final class SbScanJournal {
  static Future<void> open(Database db,String activeKey)async{
        await db.execute('''
          CREATE TABLE IF NOT EXISTS sb_policy_meta (
            id INTEGER PRIMARY KEY CHECK (id=1),
            active_policy_key TEXT NOT NULL
          )
        ''');
        // Preferences are authoritative after a restart, including a crash
        // between saving the preference and committing the SQLite snapshot.
        await syncPolicy(db,activeKey);
        await db.execute('''
          CREATE TABLE IF NOT EXISTS scan_ranges (
            bvid TEXT NOT NULL, cid INTEGER NOT NULL, profile TEXT NOT NULL,
            start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL,
            PRIMARY KEY(bvid,cid,profile,start_ms)
          )
        ''');
  }
  static Future<void> syncPolicy(DatabaseExecutor db, String key) async {
    await db.rawInsert('''
      INSERT OR REPLACE INTO sb_policy_meta(id,active_policy_key)
      SELECT 1,? WHERE NOT EXISTS (
        SELECT 1 FROM sb_policy_meta WHERE id=1 AND active_policy_key=?
      )
    ''', [key,key]);
  }
  static Future<void> recordRange(
    Transaction txn,
    String bv,
    int cid,
    String profile,
    SbCore core,
  ) async {
    const overlap =
        'bvid=? AND cid=? AND profile=? AND start_ms<=? AND end_ms>=?';
    final args = [bv, cid, profile, core.endMs, core.startMs];
    final rows = await txn.query(
      'scan_ranges',
      where: overlap,
      whereArgs: args,
    );
    var start = core.startMs, end = core.endMs;
    for (final row in rows) {
      final a = row['start_ms'] as int, b = row['end_ms'] as int;
      if (a < start) start = a;
      if (b > end) end = b;
    }
    if (rows.isNotEmpty)
      await txn.delete('scan_ranges', where: overlap, whereArgs: args);
    await txn.insert('scan_ranges', {
      'bvid': bv,
      'cid': cid,
      'profile': profile,
      'start_ms': start,
      'end_ms': end,
    });
  }

  static Future<void> clearProgress(
    Transaction txn,
    String bv,
    int cid,
  ) async {
    for (final table in ['scan_state', 'scan_ranges']) {
      await txn.delete(
        table,
        where: 'bvid=? AND (cid=? OR cid=0)',
        whereArgs: [bv, cid],
      );
    }
  }

  static Future<void> markComplete(
    Transaction txn,
    String bv,
    int cid,
    String key,
  ) async {
    await txn.insert('scan_state', {
      'bvid': bv,
      'cid': cid,
      'model_key': key,
      'completed_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
}
