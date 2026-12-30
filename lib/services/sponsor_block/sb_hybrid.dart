import 'dart:math' as math;

import 'package:PiliPlus/models/common/sponsor_block/action_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/skip_type.dart';
import 'package:PiliPlus/models_new/video/video_play_info/view_point.dart';
import 'package:PiliPlus/services/sponsor_block/sb_community.dart';
import 'package:PiliPlus/services/sponsor_block/sb_decoder.dart'
    show modelCategories;
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';

/// Same guard for imported, predicted and combined timelines. Never infer the
/// video duration from a community row. Connected spans count as one jump.
void guardSbChains(List<SegmentModel> items, int duration) {
  if (duration <= 0) return;
  final sorted = items.where((s) => !s.segment.isEq && s.automatic).toList()
    ..sort();
  int i = 0;
  while (i < sorted.length) {
    final first = sorted[i];
    var end = first.segment.$2;
    var cloud = first.fromCommunity;
    int j = i + 1;
    while (j < sorted.length && sorted[j].segment.$1 <= end + 2000) {
      cloud |= sorted[j].fromCommunity;
      end = math.max(end, sorted[j].segment.$2);
      j++;
    }
    final span = end - first.segment.$1;
    if (SegmentModel.needsSkipGuard(span, duration) ||
        (cloud && span * 4 >= duration * 3)) {
      for (int k = i; k < j; k++) {
        sorted[k].skipType = SkipType.skipManually;
      }
    }
    i = j;
  }
}

typedef SbChapter = ({String title, int start, int end});

Iterable<SbChapter> sbAdChapters(List<ViewPoint> points, int durationMs) sync* {
  final pattern = RegExp('商业推广|本期赞助|恰饭时间|广告时间|赞助商|商务合作|广告环节');
  for (final p in points) {
    final title = p.content?.trim() ?? '';
    final a = p.from, b = p.to;
    if (p.type == 2 &&
        a != null &&
        b != null &&
        a >= 0 &&
        b > a &&
        b * 1000 <= durationMs + 1000 &&
        pattern.hasMatch(title)) {
      yield (title: title, start: a, end: b);
    }
  }
}

class SbTargets {
  final Set<SegmentType> categories;
  final bool automatic;
  final double minimum;
  final SkipType Function(SegmentType) rule;

  SbTargets._(this.categories, this.automatic, this.minimum, this.rule);
  factory SbTargets(SkipType Function(SegmentType) rule, double minimum) {
    final enabled = SegmentType.values
        .where(
          (type) =>
              type.toActionType.contains(ActionType.skip) &&
              rule(type) != SkipType.disable,
        )
        .toSet();
    final auto = enabled
        .where((type) => rule(type) == .alwaysSkip || rule(type) == .skipOnce)
        .toSet();
    return SbTargets._(
      auto.isEmpty ? enabled : auto,
      auto.isNotEmpty,
      minimum,
      rule,
    );
  }

  bool get hasModelTarget => categories.any(modelCategories.contains);

  bool satisfied(Iterable<SegmentModel> items, {required bool beforeLookup}) =>
      items.any((s) {
        if (!categories.contains(s.segmentType) ||
            s.segment.length <= 0 ||
            s.segment.length < minimum ||
            s.skipType == .disable ||
            (automatic && !s.automatic)) {
          return false;
        }
        if (s.fromCommunity) {
          return !beforeLookup &&
              SbNode.builtins.contains('https://${s.communityHost}');
        }
        return s.source == SbSegmentSource.manual.code ||
            s.source == SbSegmentSource.legacy.code ||
            (!beforeLookup && s.source == SbSegmentSource.aiCache.code);
      });
}

/// One UGC page and exact part. Local storage, in-flight AI and remote lookup
/// have separate lifetimes. Only this display projection can contain all three.
class SbHybrid {
  SbHybrid(this.media, this.networkRevision);
  final SbMediaKey media;
  int networkRevision;
  int duration = 0;
  bool localReady = false;
  bool settled = false;
  bool localHit = false;
  bool enough = false;
  bool manualScan = false;
  bool suspended = false;
  int? waitingBinding;
  String? rules;
  SbLookup? lookup;
  SbReply? reply;
  final ignored = <SegmentModel>[];
  int? _reviewAt;

  void cancel() {
    lookup?.cancel();
    lookup = null;
    waitingBinding = null;
  }

  void reconfigure(int revision) {
    cancel();
    networkRevision = revision;
    reply = null;
    settled = false;
    enough = false;
  }

  void seek(int? ms) => _reviewAt = ms;
  bool reviewing(SegmentModel item, int current) {
    final target = _reviewAt;
    if (target == null) return false;
    return target >= item.segment.$1 - 1500 &&
        target < item.segment.$2 &&
        item.segment.contains(current);
  }

  static bool sameRange(SegmentModel a, SegmentModel b) =>
      sbRangesOverlap(a.segment.$1, a.segment.$2, b.segment.$1, b.segment.$2);

  bool _ignored(SegmentModel s) => ignored.any(
    (v) =>
        (s.fromCommunity && s.uuid == v.uuid) ||
        (s.segmentType == v.segmentType && sameRange(v, s)),
  );

  List<SegmentModel> project({
    required List<SegmentModel> local,
    required SbTargets targets,
    required bool mixed,
    required bool manualOnly,
    required bool Function(int start, int end) dismissed,
  }) {
    final all = local
        .where((s) => s.source == SbSegmentSource.manual.code || !_ignored(s))
        .toList();
    if (mixed) {
      if (!settled) {
        for (final s in all) {
          if (s.source == SbSegmentSource.aiCache.code ||
              s.source == SbSegmentSource.aiPartial.code) {
            if (s.automatic) s.skipType = .showOnly;
          }
        }
      }
      final result = reply;
      if (duration > 0 &&
          result != null &&
          result.kind == .hit &&
          !manualScan) {
        _merge(all, result, targets, dismissed);
      }
    }
    guardSbChains(all, duration);
    localHit =
        targets.categories.isEmpty ||
        targets.satisfied(all, beforeLookup: true);
    enough =
        !targets.hasModelTarget || targets.satisfied(all, beforeLookup: false);
    if (manualOnly) {
      for (final s in all) {
        if (s.automatic) s.skipType = .skipManually;
      }
    }
    return all;
  }

  void _merge(
    List<SegmentModel> all,
    SbReply remote,
    SbTargets targets,
    bool Function(int, int) dismissed,
  ) {
    final node = remote.node!;
    for (final span in remote.items) {
      final start = span.start, end = span.end;
      final rule = targets.rule(span.category);
      if (rule == .disable || end > duration || dismissed(start, end)) continue;
      final remoteDuration = span.duration;
      if (remoteDuration != null &&
          remoteDuration > 0 &&
          (remoteDuration - duration).abs() > 2000) {
        continue;
      }
      final item = SegmentModel(
        uuid: 'remote:${span.id}',
        segmentType: span.category,
        segment: (start, end),
        skipType: end - start < targets.minimum ? .showOnly : rule,
        source: -1,
        communityHost: node.label,
      );
      if (_ignored(item)) continue;
      if (item.automatic &&
          (!node.trusted ||
              !span.supported ||
              remoteDuration == null ||
              remoteDuration <= 0 ||
              (end - start) * 4 >= duration * 3)) {
        item.skipType = .skipManually;
      }
      // A broad interval cannot extend a user's explicit decision. Don't merge
      // the tails of two overlapping predictions into a larger automatic skip.
      final conflicts = all
          .where(
            (s) =>
                s.segment.length > 0 &&
                s.segment.$1 < end &&
                start < s.segment.$2,
          )
          .toList();
      if (conflicts.any(
        (s) =>
            s.fromCommunity ||
            s.source == SbSegmentSource.manual.code ||
            s.source == SbSegmentSource.legacy.code,
      )) {
        continue;
      }
      if (conflicts.isNotEmpty) {
        if (!item.automatic) continue;
        final agrees = conflicts.every(
          (s) =>
              s.segmentType == item.segmentType &&
              (s.segment.$1 - start).abs() <= 2000 &&
              (s.segment.$2 - end).abs() <= 2000,
        );
        if (!agrees) {
          for (final s in conflicts) {
            if (s.automatic) s.skipType = .skipManually;
          }
          item.skipType = .skipManually;
        } else {
          all.removeWhere(conflicts.contains);
        }
      }
      all.add(item);
    }
  }
}
