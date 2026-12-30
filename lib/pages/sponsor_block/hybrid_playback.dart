part of 'block_mixin.dart';

/// Video-page adapter. A new media owner invalidates both the HTTP consumer
/// and the deferred scan. No HTTP work is awaited inside the database lock.
extension SbVideoLookup on BlockMixin {
  List<SegmentModel> _localModels(List<SegmentItemModel> rows, int duration) {
    final models = <SegmentModel>[];
    for (final row in rows) {
      if (row.segment.length != 2 ||
          row.segment[1] < row.segment[0] ||
          !SegmentType.values.any((type) => type.name == row.category)) {
        continue;
      }
      final s = SegmentModel.fromItemModel(
        row,
        isBlock ? blockConfig : null,
        videoDurationMs: duration,
      );
      if (_mixed &&
          s.automatic &&
          row.source == SbSegmentSource.legacy.code &&
          ((row.cid != null && row.cid != _sbCid.toString()) ||
              (duration > 0 &&
                  (s.segment.$2 > duration ||
                      (row.videoDuration != null &&
                          (row.videoDuration! - duration).abs() > 2000))))) {
        s.skipType = .skipManually;
      }
      models.add(s);
    }
    return models;
  }

  bool _satisfiesLocal(List<SegmentItemModel> rows) {
    final duration = _hybrid!.duration;
    final models = _localModels(rows, duration);
    guardSbChains(models, duration);
    return _targets.satisfied(models, beforeLookup: false);
  }

  List<SegmentModel> _playbackModels(
    List<SegmentItemModel> rows,
    int duration,
  ) {
    final local = _localModels(rows, duration);
    final h = _hybrid;
    if (h == null) {
      if (isBlock) guardSbChains(local, duration);
      return local;
    }
    if (h.duration == 0) guardSbChains(local, duration);
    return h.project(
      local: local,
      targets: _targets,
      mixed: _mixed,
      manualOnly: sbManualOnly.value,
      dismissed: (a, b) => _dismissed.any(
        (s) => sbRangesOverlap(a, b, s.segment.$1, s.segment.$2),
      ),
    );
  }

  bool get _mixed =>
      _hybrid != null && !_hybrid!.manualScan && sbDevice.allowed;
  bool get _automaticCovered => _mixed
      ? (_hybrid!.enough || _hybrid!.ignored.isNotEmpty)
      : _hasBlockingLocalItems;
  SbTargets get _targets => SbTargets(
    (type) => blockConfig.blockSettings[type.index].second,
    blockConfig.blockLimit,
  );

  String get _ruleKey =>
      '${blockConfig.blockLimit}:'
      '${blockConfig.blockSettings.map((pair) => pair.second.index).join(',')}';

  void _bindHybrid(String bv, int cid) {
    final h = _hybrid = SbHybrid((bv: bv, cid: cid), sbDevice.networkRevision)
      ..rules = _ruleKey;
    sbDevice.addListener(_deviceListener);
    _reviewSeeks = blockConfig.seeksFor(bv, cid).listen((target) {
      if (identical(h, _hybrid) && !target.opening) {
        h.seek(target.userInitiated ? target.position.inMilliseconds : null);
        _lastBlockPos = null;
      }
    });
    _refreshCreator();
  }

  void _refreshCreator() {
    final h = _hybrid;
    if (h == null) return;
    final id = sbCreatorFor(h.media.bv);
    sbCreator.value = id;
    // An old video's author must not determine the current skip rule.
    sbManualOnly.value =
        sbDevice.manualUps.isNotEmpty &&
        (id == null || sbDevice.manualUps.contains(id));
  }

  void _settingsChanged() {
    final h = _hybrid;
    if (h == null || sbPageClosed || isClosed) return;
    if (!blockConfig.enableSponsorBlock) {
      resetBlock();
      return;
    }
    final networkChanged = h.networkRevision != sbDevice.networkRevision;
    final rulesChanged = h.rules != _ruleKey;
    h.rules = _ruleKey;
    if (networkChanged) {
      h.reconfigure(sbDevice.networkRevision);
      sbCommunityStatus.value = '';
    } else if (rulesChanged && h.reply == null && !h.manualScan) {
      h.settled = false;
    }
    // The previous policy may have needed no scan at all. Re-evaluate the
    // existing audio binding instead of waiting for another quality change.
    if ((networkChanged || rulesChanged) &&
        canRescanSbWithAi &&
        !sbScanManuallyPaused &&
        !h.manualScan &&
        h.ignored.isEmpty &&
        !hasUnsavedLiveSbSegments &&
        !sbStatus.running) {
      h.waitingBinding = _binding;
    }
    _refreshCreator();
    _projectAgain();
    _tryLookup();
    if (!_mixed || h.settled) _releaseWaiting(h);
  }

  void _projectAgain() {
    _lastBlockPos = null;
    _replaceActiveSegments(_rawItems.toList(), refreshingRules: true);
    _removeStalePrompts(_segmentList);
  }

  /// Called once the current manifest has been accepted, even if it contains
  /// no audio or recognition has been disabled. Never use the previous P's data.
  void onSbManifest(String bv, int cid, int? durationMs) {
    final h = _hybrid;
    if (h == null || h.media != (bv: bv, cid: cid)) return;
    final previous = h.duration;
    h
      ..suspended = false
      ..duration = durationMs ?? 0;
    if (h.duration <= 0) h.settled = true;
    if (previous != h.duration && h.localReady) _projectAgain();
    _tryLookup();
  }

  void setSbChapters(List<ViewPoint>? points) {
    final h = _hybrid;
    if (h == null || !SbDevice.dev) return;
    sbChapterHints.assignAll(sbAdChapters(points ?? const [], h.duration));
  }

  void suspendSbLookup() {
    final h = _hybrid;
    if (h == null) return;
    h.suspended = true;
    if (h.lookup != null) {
      h.lookup?.cancel();
      h.lookup = null;
      if (!h.settled) {
        h.settled = true;
        sbCommunityStatus.value = '已转为本地';
      }
    }
  }

  void resumeSbLookup() {
    final h = _hybrid;
    if (h == null || !h.suspended) return;
    h.suspended = false;
    _settingsChanged();
  }

  void _tryLookup() {
    final h = _hybrid;
    if (h == null ||
        !h.localReady ||
        h.suspended ||
        h.settled ||
        h.lookup != null ||
        sbResetting ||
        sbPageClosed ||
        isClosed ||
        !_mixed ||
        !sbCanQuery) {
      return;
    }
    if (_localStatus.value.phase == SbEnginePhase.error) return;
    if (h.duration <= 0) return;
    if (h.localHit ||
        _targets.categories.isEmpty ||
        !sbDevice.nodes.any((n) => n.enabled)) {
      h.settled = true;
      sbCommunityStatus.value = h.localHit && _rawItems.isNotEmpty
          ? '已使用本地标记'
          : '';
      _projectAgain();
      _releaseWaiting(h);
      return;
    }
    final owner = _sbOwner;
    final revision = _dataRevision;
    final request = h.lookup = SbLookup();
    bool valid() =>
        _isCurrent(owner) &&
        identical(_hybrid, h) &&
        identical(h.lookup, request) &&
        !request.cancelled &&
        revision == _dataRevision &&
        !h.suspended &&
        sbCanQuery &&
        sbDevice.networkRevision == h.networkRevision &&
        _mixed &&
        !sbResetting;
    sbCommunityStatus.value = '正在查询社区标记';
    unawaited(
      request
          .run(
            sbDevice.client,
            h.media,
            sbDevice.nodes,
            allowed: valid,
            recent: sbIsRecent(h.media.bv),
            durationMs: h.duration,
          )
          .then((r) async {
            if (!valid()) return;
            await _writes.synchronized(() {
              if (!valid()) return;
              h
                ..reply = r
                ..settled = true;
              _projectAgain();
              final count = sbSegmentListRx
                  .where((s) => s.fromCommunity)
                  .length;
              sbCommunityStatus.value = switch (r.kind) {
                SbReplyKind.hit when count > 0 =>
                  '社区标记 · $count 段 · ${r.node!.label}${r.cached ? '（缓存）' : ''}',
                SbReplyKind.empty || SbReplyKind.hit => '社区暂无适用标记',
                SbReplyKind.limited => '社区请求受限，已转为本地',
                SbReplyKind.slow => '社区响应较慢，已转为本地',
                _ => '社区暂不可用，已转为本地',
              };
              _releaseWaiting(h);
            });
          }),
    );
  }

  void _releaseWaiting(SbHybrid h) {
    if (h.suspended || !h.localReady || !sbCanQuery || sbResetting) return;
    final binding = h.waitingBinding;
    h.waitingBinding = null;
    if (binding == null ||
        binding != _binding ||
        !canRescanSbWithAi ||
        sbStatus.running ||
        sbScanManuallyPaused ||
        _automaticCovered ||
        _localStatus.value.phase == SbEnginePhase.error ||
        h.manualScan) {
      return;
    }
    _triggerAiAnalysis(forceRescan: false);
  }

  void ignoreCommunity(SegmentModel item) {
    final h = _hybrid;
    if (h == null || !item.fromCommunity || !sbSegmentListRx.contains(item)) {
      return;
    }
    h.ignored.add(item);
    _projectAgain();
    final count = sbSegmentListRx.where((s) => s.fromCommunity).length;
    sbCommunityStatus.value = count == 0 ? '已忽略本次社区标记' : '社区标记 · $count 段';
  }
}
