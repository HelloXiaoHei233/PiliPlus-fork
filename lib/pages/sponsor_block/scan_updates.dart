part of 'block_mixin.dart';

/// The player owns its write queue. Compute and commit one prediction update
/// before advancing the visible list. Never publish a superseded owner.
extension _ScanUpdates on BlockMixin {
  Future<void> _receiveScan({
    required Object scan,
    required String bvid,
    required int cid,
    required int durMs,
    required bool forceRescan,
    required List<SbPredictedSegment> predictions,
    required String profile,
    required SbCore? core,
    required bool finalPass,
    required bool Function() current,
  }) => _writes.synchronized(() async {
    bool valid() => current() && _currentScan(scan) && !sbResetting;
    if (!valid()) return;
    final auto = Pref.sbAutoSaveHit;
    var replace = finalPass && (auto || (forceRescan && predictions.isEmpty));
    var partial = !finalPass && !forceRescan && auto && core != null;
    bool inCore(SbPredictedSegment s) =>
        core != null &&
        sbInsideCore(
          (s.startSec * 1000).round(),
          (s.endSec * 1000).round(),
          core,
        );
    final store = SbDatabase.instance;
    Future<List<SegmentItemModel>> buildItems() => store.saveAiSegments(
      bvid: bvid,
      cid: cid,
      durationMs: durMs,
      segments: predictions
          .where(
            (s) => (!partial || inCore(s)) && _keepPrediction(s),
          )
          .toList(),
      persistToDb: replace || partial,
      partial: partial,
      profile: profile,
      core: partial ? core : null,
      valid: () => valid() && (!auto || Pref.sbAutoSaveHit),
      keep: _keepItem,
    );
    List<SegmentItemModel> items;
    try {
      items = await buildItems();
    } on SbWriteSuperseded {
      if (!valid() || !auto || Pref.sbAutoSaveHit) rethrow;
      // The toggle won while SQLite was waiting. Continue in preview
      // mode; do not terminate the scan or publish a stale snapshot.
      partial = false;
      replace = forceRescan && finalPass && predictions.isEmpty;
      items = await store.saveAiSegments(
        bvid: bvid,
        cid: cid,
        durationMs: durMs,
        segments: predictions.where(_keepPrediction).toList(),
        persistToDb: replace,
        valid: valid,
        profile: profile,
        keep: _keepItem,
      );
    }
    if (!valid()) return;
    if (replace) {
      _rawItems.removeWhere(BlockMixin._isLive);
      _applySaved(items, replace: true);
      _completedKey = null;
      return;
    }
    if (partial && core != null) {
      _showPartial(items, core);
    } else {
      await _showPreview(items, scan, profile, finalPass);
    }
    sbHitLocalDb.value = _hasBlockingLocalItems;
  });

  void _showPartial(List<SegmentItemModel> items, SbCore core) {
    _rawItems.removeWhere(
      (s) =>
          s.source == SbSegmentSource.aiPartial.code &&
          !_editing.containsKey(s.uuid) &&
          sbInsideCore(s.segment[0], s.segment[1], core),
    );
    _rawItems.addAll(items.where(_keepItem));
    final live = _rawItems
        .where(BlockMixin._isLive)
        .where(
          (s) => !sbInsideCore(s.segment[0], s.segment[1], core),
        )
        .toList();
    _mergeScanResults(live);
  }

  Future<void> _showPreview(
    List<SegmentItemModel> items,
    Object scan,
    String profile,
    bool finalPass,
  ) async {
    // Preview only. Hide superseded rows, but retain the durable
    // snapshot until a complete result is explicitly accepted.
    _rawItems.removeWhere(
      (s) =>
          BlockMixin._isAi(s) &&
          !_editing.containsKey(s.uuid) &&
          (finalPass ||
              items.any(
                (v) => sbRangesOverlap(
                  v.segment[0],
                  v.segment[1],
                  s.segment[0],
                  s.segment[1],
                ),
              )),
    );
    _mergeScanResults(items);
    if (finalPass) {
      // Without consent to replace durable rows, never claim
      // completion over a previous partial or a hidden old result.
      _completedKey = profile;
      await _recordIfSettled(scan);
    }
  }

  Future<void> _restoreStored(Object scan, String bv, int cid) async {
    if (!_currentScan(scan)) return;
    final result = await SponsorBlock.getSkipSegments(
      bvid: bv,
      cid: cid,
      singlePart: confirmedSinglePart(bv, cid),
    );
    if (!_currentScan(scan)) return;
    if (result case Error(:final code) when code != 404) {
      result.toast();
      return;
    }
    _replaceActiveSegments(
      result is Success<List<SegmentItemModel>>
          ? result.response
          : <SegmentItemModel>[],
    );
    sbHitLocalDb.value = _hasBlockingLocalItems;
    _removeStalePrompts(_segmentList);
  }

  // Keep the latest live predictions, not the snapshot taken before the await.
  void _applySaved(List<SegmentItemModel> written, {bool replace = false}) {
    final accepted = written.where(_keepItem).toList();
    if (accepted.isEmpty && !replace) return;
    final live = _rawItems.where(BlockMixin._isLive).toList();
    final ids = accepted.map((e) => e.uuid).toSet();
    _rawItems.removeWhere(
      (e) =>
          ids.contains(e.uuid) ||
          (replace &&
              (e.source == SbSegmentSource.aiCache.code ||
                  e.source == SbSegmentSource.aiPartial.code) &&
              !_editing.containsKey(e.uuid)),
    );
    _rawItems.addAll(accepted);
    sbHitLocalDb.value = _hasBlockingLocalItems;
    _mergeScanResults(live);
  }

  void _mergeScanResults(
    List<SegmentItemModel> items, {
    bool refreshingRules = false,
  }) {
    final saved = _rawItems
        .where((e) => _editing.containsKey(e.uuid) || !BlockMixin._isLive(e))
        .toList();
    _replaceActiveSegments([
      ...saved,
      for (final item in items)
        if (_keepItem(item) &&
            !saved.any(
              (s) =>
                  s.uuid == item.uuid ||
                  ((s.source == SbSegmentSource.aiCache.code ||
                          s.source == SbSegmentSource.aiPartial.code) &&
                      s.category == item.category &&
                      s.actionType == item.actionType &&
                      sbRangesOverlap(
                        item.segment[0],
                        item.segment[1],
                        s.segment[0],
                        s.segment[1],
                      )),
            ))
          item,
    ], refreshingRules: refreshingRules);
  }
}
