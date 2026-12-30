import 'dart:async';

import 'package:PiliPlus/pages/mine/controller.dart';
import 'package:PiliPlus/services/sponsor_block/sb_community.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter/foundation.dart';

/// Device consent and private choices never come from a settings archive.
class SbDevice extends ChangeNotifier {
  static final instance = SbDevice();
  static const dev = bool.fromEnvironment('pili.dev');
  static const _key = LocalCacheKey.sbDevice;
  final SbCommunityClient client;
  final _subs = <StreamSubscription>[];
  SbDevice({SbCommunityClient? client})
    : client = client ?? SbCommunityClient();
  static const _defaults = [
    SbNode(SbNode.primary, enabled: true),
    SbNode(SbNode.mirror, enabled: false),
  ];
  List<SbNode> nodes = _defaults;
  bool mixed = false;
  bool chapterHints = false;
  bool protectDevice = false;
  bool nnapi = false;
  Set<int> manualUps = const {};
  int networkRevision = 0;

  bool get privateMode =>
      MineController.anonymity.value ||
      (Accounts.account.isNotEmpty && !Accounts.heartbeat.isLogin);
  bool get allowed => mixed && Pref.enableSponsorBlock && !privateMode;
  String get databaseSubtitle => mixed ? '使用已有标记和社区标记，不运行 AI' : '仅使用本地数据库';

  // Bind once after account slots have been restored. No network on startup.
  void bind() {
    if (_subs.isNotEmpty) return;
    _read();
    _subs.addAll([
      GStorage.localCache.watch(key: _key).listen((_) => _read()),
      GStorage.setting
          .watch(key: SettingBoxKey.enableSponsorBlock)
          .listen((_) => _invalidate()),
      MineController.anonymity.listen((_) => _invalidate()),
      Accounts.account.watch().listen((event) {
        if (!event.deleted || !mixed) return;
        // Leaving the last account must not silently carry consent into a
        // guest session. Guests can still opt in explicitly on this device.
        if (Accounts.account.isEmpty) {
          mixed = false;
          if (GStorage.localCache.containsKey(_key)) {
            unawaited(save(mixed: false));
          }
        }
        _invalidate();
      }),
      SbDatabase.instance.changes.listen((change) {
        if (change == SbDataChange.clearing ||
            change == SbDataChange.clearedAll) {
          client.clear();
        }
      }),
    ]);
  }

  void _invalidate() {
    networkRevision++;
    client.clear();
    notifyListeners();
  }

  void _read() {
    final value = GStorage.localCache.get(_key);
    final data = value is Map ? value : const {};
    final origins = data['nodes'];
    final next = origins is Map
        ? [
            for (final e in origins.entries)
              if (e.key is String && SbNode.parse(e.key) == e.key)
                SbNode(e.key, enabled: e.value == true),
          ]
        : _defaults;
    final changed =
        mixed != (data['mixed'] == true) ||
        !listEquals(
          nodes.map((n) => (n.origin, n.enabled)).toList(),
          next.map((n) => (n.origin, n.enabled)).toList(),
        );
    mixed = data['mixed'] == true;
    nodes = List.unmodifiable(next);
    final ups = data['manualUps'];
    manualUps = ups is List
        ? ups.whereType<int>().where((id) => id > 0).toSet()
        : const {};
    chapterHints = dev && data['chapters'] == true;
    protectDevice = dev && data['protect'] == true;
    nnapi = dev && data['nnapi'] == true;
    if (changed) {
      _invalidate();
    } else {
      notifyListeners();
    }
  }

  Future<void> save({
    bool? mixed,
    List<SbNode>? nodes,
    Set<int>? manualUps,
    bool? chapterHints,
    bool? protectDevice,
    bool? nnapi,
  }) async {
    final servers = nodes ?? this.nodes;
    if (servers.any((n) => SbNode.parse(n.origin) != n.origin) ||
        servers.where((n) => n.enabled).length > 2) {
      throw const FormatException('最多启用两个 HTTPS 服务器');
    }
    await GStorage.localCache.put(_key, {
      'mixed': mixed ?? this.mixed,
      'nodes': {for (final n in servers) n.origin: n.enabled},
      'manualUps': (manualUps ?? this.manualUps).toList(),
      if (dev) ...{
        'chapters': chapterHints ?? this.chapterHints,
        'protect': protectDevice ?? this.protectDevice,
        'nnapi': nnapi ?? this.nnapi,
      },
    });
  }

  @override
  void dispose() {
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    client.clear();
    super.dispose();
  }
}
