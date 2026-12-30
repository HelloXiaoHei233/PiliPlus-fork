import 'dart:async' show unawaited;
import 'dart:io';

import 'package:PiliPlus/common/widgets/dialog/dialog.dart';
import 'package:PiliPlus/common/widgets/pair.dart';
import 'package:PiliPlus/common/widgets/scaffold/simple_scaffold.dart';
import 'package:PiliPlus/common/widgets/view_sliver_safe_area.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/skip_type.dart';
import 'package:PiliPlus/pages/setting/slide_color_picker.dart';
import 'package:PiliPlus/pages/setting/widgets/select_dialog.dart';
import 'package:PiliPlus/pages/setting/widgets/slider_dialog.dart';
import 'package:PiliPlus/pages/sponsor_block/community_settings.dart';
import 'package:PiliPlus/pages/sponsor_block/status_card.dart';
import 'package:PiliPlus/pages/sponsor_block/model_dialog.dart';
import 'package:PiliPlus/pages/sponsor_block/model_export.dart' show saveSbZip;
import 'package:PiliPlus/services/logger.dart' show logger;
import 'package:PiliPlus/services/sponsor_block/sb_ai_engine.dart';
import 'package:PiliPlus/services/sponsor_block/sb_archive_codec.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_device.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_info.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_manager.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/services/sponsor_block/sb_cleanup.dart';
import 'package:PiliPlus/utils/filtering_text.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/share_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart' show FilteringTextInputFormatter;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_design_icons_flutter/material_design_icons_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

class SponsorBlockPage extends StatefulWidget {
  const SponsorBlockPage({super.key});

  @override
  State<SponsorBlockPage> createState() => _SponsorBlockPageState();
}

class _SponsorBlockPageState extends State<SponsorBlockPage> {
  static const _projectUrl =
      'https://github.com/std-microblock/SponsorSkipperNet';

  static String _errorText(Object error) =>
      error is FormatException ? error.message : error.toString();

  final _textController = TextEditingController();
  final Box _setting = GStorage.setting;

  double _blockLimit = Pref.blockLimit;
  final List<Pair<SegmentType, SkipType>> _blockSettings = Pref.blockSettings;
  final List<Color> _blockColor = Pref.blockColor;
  bool _blockToast = Pref.blockToast;

  bool _autoSaveHit = Pref.sbAutoSaveHit;
  SbModelTier _modelTier = SbModelTier.fromCode(Pref.sbModelTier);
  SbThrottleMode _throttleMode = SbThrottleMode.fromCode(Pref.sbThrottleMode);
  double _sponsorThreshold = Pref.sbSponsorThreshold;
  double _otherThreshold = Pref.sbOtherThreshold;
  int _lookaheadMinutes = Pref.sbLookaheadMinutes;
  bool _batteryProtect = Pref.sbBatteryProtect;

  final Rx<SbLocalStats> _stats = const SbLocalStats().obs;
  final _selectedInfo = Rxn<SbModelInfo>();
  int _loadId = 0;
  // The file picker and database task outlive the page that started them.
  static final _busy = false.obs;
  static final _busyStage = ''.obs;
  static final _importing = false.obs;
  static bool _cancelImport = false;
  late final Worker _modelWatcher;
  late final Worker _taskWatcher;

  @override
  void initState() {
    super.initState();
    _taskWatcher = ever(_busy, (busy) {
      if (!busy && mounted) _refreshState();
    });
    if (!_busy.value) unawaited(_pruneShares());
    final manager = SbModelManager.instance;
    _modelWatcher = ever(manager.selectionRevision, (_) {
      if (mounted) _refreshState();
    });
    _refreshState();
  }

  @override
  void dispose() {
    _taskWatcher.dispose();
    _modelWatcher.dispose();
    _textController.dispose();
    super.dispose();
  }

  Future<void> _refreshState() async {
    try {
      await _loadState();
    } on Exception catch (error) {
      if (mounted) SmartDialog.showToast('状态刷新失败：${_errorText(error)}');
    }
  }

  Future<void> _loadState() async {
    final id = ++_loadId;
    if (!Platform.isAndroid) {
      final stats = await SbDatabase.instance.getLocalStats();
      if (mounted && id == _loadId) _stats.value = stats;
      return;
    }
    final state = await SbModelManager.instance.models();
    final localStats = await SbDatabase.instance.getLocalStats();
    if (!mounted || id != _loadId) return;
    _selectedInfo.value = switch (state.tier) {
      SbModelTier.legacyFull => state.legacy,
      SbModelTier.custom => state.custom,
      SbModelTier.lite => state.lite,
      SbModelTier.database => null,
    };
    if (_modelTier != state.tier ||
        _sponsorThreshold != Pref.sbSponsorThreshold ||
        _otherThreshold != Pref.sbOtherThreshold) {
      setState(() {
        _modelTier = state.tier;
        _sponsorThreshold = Pref.sbSponsorThreshold;
        _otherThreshold = Pref.sbOtherThreshold;
      });
    }
    _stats.value = localStats;
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  static Future<void> _pruneShares() async {
    try {
      await SbArchiveCodec.pruneSharedArchives();
    } on FileSystemException catch (e, stack) {
      logger.w('清理历史分享文件失败', error: e, stackTrace: stack);
    }
  }

  static Future<void> _runTask(
    String label,
    Future<void> Function() task,
  ) async {
    if (_busy.value) {
      SmartDialog.showToast('请等待当前操作完成');
      return;
    }
    _busyStage.value = label;
    _busy.value = true;
    try {
      await task();
    } finally {
      _importing.value = false;
      _busyStage.value = '';
      _busy.value = false;
    }
  }

  Future<void> _onImportArchive() => _runTask('选择标记文件', () async {
    String message;
    try {
      final picked = await FilePicker.pickFile(
        type: .custom,
        allowedExtensions: const ['zip', 'csv', 'db', 'sqlite'],
      );
      if (picked == null) return;
      final filePath = picked.xFile.path;
      if (filePath.isEmpty) throw const FormatException('无法读取所选文件');
      _cancelImport = false;
      _importing.value = true;
      _busyStage.value = '正在准备导入数据...';
      final summary = await SbArchiveCodec.importArchiveFile(
        filePath,
        cancelled: () => _cancelImport,
        onProgress: (_, stage) {
          if (!_cancelImport) _busyStage.value = stage;
        },
      );
      message = _importMessage(summary);
    } on SbImportCancelled {
      message = '已取消导入';
    } on SbPartialImport catch (e) {
      final summary = _importMessage(e.summary);
      message = e.cause is SbImportCancelled
          ? '已停止导入：$summary'
          : '部分导入：$summary。中断原因：${_errorText(e.cause)}';
    } catch (e) {
      message = '导入失败：${_errorText(e)}';
    }
    SmartDialog.showToast(message);
  });

  String _importMessage(SbImportSummary summary) {
    final parts = [
      if (summary.importedCount > 0) '已合并 ${summary.importedCount} 条标记',
      if (summary.keptLocalCount > 0) '冲突保留原记录 ${summary.keptLocalCount} 条',
      if (summary.skippedCount > 0) '其他跳过 ${summary.skippedCount} 条',
      if (summary.restoredScans > 0) '恢复 ${summary.restoredScans} 条扫描记录',
    ];
    return parts.isEmpty ? '没有可合并的标记或扫描记录' : parts.join('，');
  }

  Future<void> _clearData(int? source) => _runTask('正在清理标记数据...', () async {
    try {
      await SbDatabase.instance.clearSegmentsBySource(source);
      SmartDialog.showToast(source == null ? '已清空全部标记数据' : '已清除识别缓存');
    } catch (error) {
      SmartDialog.showToast('清理失败：${_errorText(error)}');
    }
  });

  Future<void> _onExportArchive({
    required bool includeLegacy,
    required bool useShare,
  }) => _runTask('正在导出本地标记...', () async {
    File? zipFile;
    var handedOff = false;
    try {
      zipFile = await SbArchiveCodec.exportHybridZip(
        includeLegacy: includeLegacy,
        includeScans: !useShare,
        share: useShare,
        onProgress: (exported, stage) {
          _busyStage.value = stage;
        },
      );
      if (useShare && !PlatformUtils.isDesktop) {
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(zipFile.path)],
            sharePositionOrigin: await ShareUtils.sharePositionOrigin,
          ),
        );
        handedOff = true;
      } else {
        final saved = await saveSbZip(zipFile);
        SmartDialog.showToast(saved ? '导出完成' : '已取消保存');
      }
    } catch (e) {
      SmartDialog.showToast('导出失败：${_errorText(e)}');
    } finally {
      if (!handedOff && zipFile != null) await removeSbTemporary(zipFile);
    }
  });

  Widget _buildStatusAndStatsCard(ThemeData theme) {
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Card(
        elevation: 0,
        color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!Platform.isAndroid || _modelTier == SbModelTier.database)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  leading: const Icon(Icons.storage_outlined),
                  title: Text(SbDevice.instance.databaseSubtitle),
                  subtitle: const Text('将按已有标记继续跳过'),
                )
              else
                Obx(() {
                  final st = SbAiEngine.instance.status.value;
                  final loaded = SbAiEngine.instance.modelLoadedRx.value;
                  return Row(
                    children: [
                      Icon(
                        loaded ? Icons.memory : Icons.nights_stay_outlined,
                        color: loaded ? cs.primary : cs.outline,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      Expanded(child: SbScanProgress(st)),
                      if (loaded && !SbAiEngine.instance.hasActiveScan)
                        TextButton(
                          onPressed: () async {
                            await SbAiEngine.instance.unloadModels();
                            SmartDialog.showToast('模型已关停');
                          },
                          child: const Text('关停'),
                        ),
                    ],
                  );
                }),
              const Divider(height: 24),
              Obx(() {
                final s = _stats.value;
                return Column(
                  children: [
                    Row(
                      children: [
                        _statCell('节省时间', s.formattedSavedTime, cs),
                        _statCell('跳过次数', '${s.skipCount} 次', cs),
                        _statCell('识别次数', '${s.aiScannedVideos} 次', cs),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        _statCell('导入标记', '${s.legacySegmentCount}', cs),
                        _statCell(
                          '本地新增',
                          '${s.aiSavedSegmentCount + s.manualSegmentCount}',
                          cs,
                        ),
                        _statCell('数据大小', _formatBytes(s.dbFileSizeBytes), cs),
                      ],
                    ),
                  ],
                );
              }),
              if (Platform.isAndroid)
                const SbDownloadIndicator(includeModelUpdate: true),
              Obx(() {
                if (!_busy.value) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.only(top: 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _busyStage.value,
                              style: TextStyle(fontSize: 12, color: cs.primary),
                            ),
                          ),
                          if (_importing.value)
                            TextButton(
                              onPressed: () {
                                _cancelImport = true;
                                _importing.value = false;
                                _busyStage.value = '正在停止导入...';
                              },
                              child: const Text('停止'),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      LinearProgressIndicator(
                        minHeight: 4,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ],
                  ),
                );
              }),
            ],
          ),
        ),
      ),
    );
  }

  Widget _statCell(String label, String value, ColorScheme cs) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.bold,
              color: cs.onSurface,
            ),
          ),
          const SizedBox(height: 2),
          Text(label, style: TextStyle(fontSize: 11, color: cs.outline)),
        ],
      ),
    );
  }

  Widget _sectionHeader(ThemeData theme, String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }

  Widget _buildAiSettingsSection(
    ThemeData theme,
    TextStyle titleStyle,
    TextStyle subTitleStyle,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionHeader(theme, '本地识别'),
        if (_modelTier != SbModelTier.database)
          SwitchListTile(
            dense: true,
            title: Text('自动保存识别结果', style: titleStyle),
            subtitle: Text(
              '自动保存已确认的片段，下次播放直接生效',
              style: subTitleStyle,
            ),
            value: _autoSaveHit,
            onChanged: (v) {
              setState(() => _autoSaveHit = v);
              _setting.put(SettingBoxKey.sbAutoSaveHit, v);
            },
          ),
        Obx(() {
          final selected = _selectedInfo.value;
          return ListTile(
            dense: true,
            title: Text('识别模型', style: titleStyle),
            subtitle: Text(
              selected?.version ??
                  (_modelTier == SbModelTier.database
                      ? SbDevice.instance.databaseSubtitle
                      : _modelTier.subtitle),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: subTitleStyle,
            ),
            trailing: Text(
              _modelTier.title,
              style: TextStyle(fontSize: 13, color: theme.colorScheme.primary),
            ),
            onTap: _busy.value
                ? null
                : () async {
                    await showDialog<void>(
                      context: context,
                      builder: (_) => SbModelDialog(
                        onFailure: (message) {
                          if (mounted) SmartDialog.showToast(message);
                        },
                      ),
                    );
                    if (mounted) await _refreshState();
                  },
          );
        }),
        if (_modelTier != SbModelTier.database) ...[
          ListTile(
            dense: true,
            title: Text('推理速度', style: titleStyle),
            subtitle: Text(_throttleMode.subtitle, style: subTitleStyle),
            trailing: Text(
              _throttleMode.title,
              style: const TextStyle(fontSize: 13),
            ),
            onTap: _showThrottleDialog,
          ),
          ListTile(
            dense: true,
            title: Text('赞助广告阈值', style: titleStyle),
            subtitle: Text(
              '默认 0.85，数值越高越严格',
              style: subTitleStyle,
            ),
            trailing: Text(
              _sponsorThreshold.toStringAsFixed(2),
              style: const TextStyle(fontSize: 13),
            ),
            onTap: _showSponsorThresholdDialog,
          ),
          ListTile(
            dense: true,
            title: Text('其他类别阈值', style: titleStyle),
            subtitle: Text(
              '默认 0.65，适用于自我推广、三连互动、片头和片尾',
              style: subTitleStyle,
            ),
            trailing: Text(
              _otherThreshold.toStringAsFixed(2),
              style: const TextStyle(fontSize: 13),
            ),
            onTap: _showOtherThresholdDialog,
          ),
          ListTile(
            dense: true,
            title: Text('超前扫描范围', style: titleStyle),
            subtitle: Text(
              _lookaheadMinutes <= 0
                  ? '不限制超前范围，一次性识别完整视频'
                  : '领先播放位置 $_lookaheadMinutes 分钟后暂停，随播放继续',
              style: subTitleStyle,
            ),
            trailing: Text(
              _lookaheadMinutes <= 0 ? '完整视频' : '$_lookaheadMinutes 分钟',
              style: const TextStyle(fontSize: 13),
            ),
            onTap: _showLookaheadDialog,
          ),
          SwitchListTile(
            dense: true,
            title: Text('低电量暂停识别', style: titleStyle),
            subtitle: Text('电量低于 20% 且正在放电时暂停自动识别', style: subTitleStyle),
            value: _batteryProtect,
            onChanged: (v) {
              setState(() => _batteryProtect = v);
              _setting.put(SettingBoxKey.sbBatteryProtect, v);
            },
          ),
        ],
      ],
    );
  }

  Widget _experiments(ThemeData theme) {
    final device = SbDevice.instance;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionHeader(theme, '实验功能'),
        if (Platform.isAndroid) ...[
          Obx(() {
            final detail = SbAiEngine.instance.acceleration.value;
            return SwitchListTile(
              dense: true,
              title: const Text('尝试硬件加速（NNAPI）'),
              subtitle: Text(
                device.nnapi && detail.isNotEmpty
                    ? '上次自检：$detail'
                    : '仅用于内置模型。下次识别时比较速度与结果，合适才启用',
              ),
              value: device.nnapi,
              onChanged: (v) => device.save(nnapi: v),
            );
          }),
          SwitchListTile(
            dense: true,
            title: const Text('设备繁忙时暂停识别'),
            subtitle: const Text('过热或内存不足时暂停自动扫描，恢复后继续'),
            value: device.protectDevice,
            onChanged: (v) => device.save(protectDevice: v),
          ),
        ],
        SwitchListTile(
          dense: true,
          title: const Text('章节提示'),
          subtitle: const Text('在片段列表提示可能含广告的章节，不自动跳过'),
          value: device.chapterHints,
          onChanged: (v) => device.save(chapterHints: v),
        ),
      ],
    );
  }

  Widget _buildOfflineArchiveSection(
    ThemeData theme,
    TextStyle titleStyle,
    TextStyle subTitleStyle,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionHeader(theme, '本地数据'),
        ListTile(
          dense: true,
          leading: const Icon(Icons.drive_folder_upload_outlined),
          title: Text('导入标记数据', style: titleStyle),
          subtitle: Text(
            '支持原空降助手database.zip数据库',
            style: subTitleStyle,
          ),
          onTap: _onImportArchive,
        ),
        ListTile(
          dense: true,
          leading: const Icon(Icons.archive_outlined),
          title: Text('导出标记数据', style: titleStyle),
          subtitle: Text(
            '将本地标记备份为兼容 CSV 格式的压缩包',
            style: subTitleStyle,
          ),
          onTap: _showExportOptionsDialog,
        ),
        ListTile(
          dense: true,
          leading: const Icon(Icons.cleaning_services_outlined),
          title: Text('清理本地数据', style: titleStyle),
          subtitle: Text(
            '清除识别缓存、重置跳过统计或清空本地标记',
            style: subTitleStyle,
          ),
          onTap: () => _showCleanupDialog(theme),
        ),
      ],
    );
  }

  Future<void> _showThrottleDialog() async {
    final res = await showDialog<SbThrottleMode>(
      context: context,
      builder: (_) => SelectDialog<SbThrottleMode>(
        title: '推理速度',
        value: _throttleMode,
        values: [
          for (final m in const [
            SbThrottleMode.smart,
            SbThrottleMode.full,
            SbThrottleMode.balanced,
            SbThrottleMode.eco,
          ])
            (m, m.title),
        ],
        subtitleBuilder: (_, _, m) => Text(
          m.subtitle,
          style: const TextStyle(fontSize: 12),
        ),
      ),
    );
    if (res != null && res != _throttleMode) {
      setState(() => _throttleMode = res);
      await _setting.put(SettingBoxKey.sbThrottleMode, res.code);
    }
  }

  Future<void> _showSponsorThresholdDialog() async {
    final res = await showDialog<double>(
      context: context,
      builder: (_) => SliderDialog(
        title: const Text('赞助广告阈值'),
        value: _sponsorThreshold.clamp(0.50, 0.95),
        min: 0.50,
        max: 0.95,
        divisions: 45,
        precise: 2,
      ),
    );
    if (res != null && mounted) await _changeThreshold(res, true);
  }

  Future<void> _changeThreshold(double value, bool sponsor) async {
    final next = SbPolicy(
      sponsor ? value : _sponsorThreshold,
      sponsor ? _otherThreshold : value,
    );
    final db = SbDatabase.instance;
    if (next.key == db.policy().key) return;
    await _runTask('正在应用识别阈值', () async {
      try {
        await db.changeThresholds(
          next,
          () => _setting.put(
            sponsor
                ? SettingBoxKey.sbSponsorThreshold
                : SettingBoxKey.sbOtherThreshold,
            value,
          ),
        );
        if (!mounted) return;
        setState(() {
          _sponsorThreshold = next.sponsor;
          _otherThreshold = next.other;
        });
      } catch (e) {
        if (mounted) SmartDialog.showToast('更新阈值失败，请重试');
      }
    });
  }

  Future<void> _showOtherThresholdDialog() async {
    final res = await showDialog<double>(
      context: context,
      builder: (_) => SliderDialog(
        title: const Text('其他类别阈值'),
        value: _otherThreshold.clamp(0.50, 0.95),
        min: 0.50,
        max: 0.95,
        divisions: 45,
        precise: 2,
      ),
    );
    if (res != null && mounted) await _changeThreshold(res, false);
  }

  Future<void> _showLookaheadDialog() async {
    final res = await showDialog<int>(
      context: context,
      builder: (_) => _LookaheadDialog(minutes: _lookaheadMinutes),
    );
    if (mounted && res != null && res != _lookaheadMinutes) {
      setState(() => _lookaheadMinutes = res);
      await _setting.put(SettingBoxKey.sbLookaheadMinutes, res);
    }
  }

  void _showExportOptionsDialog() {
    showDialog(
      context: context,
      builder: (_) => SimpleDialog(
        clipBehavior: Clip.hardEdge,
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        title: const Text('导出标记数据', style: TextStyle(fontSize: 16)),
        children: [
          ListTile(
            leading: const Icon(Icons.bookmark_added_outlined),
            title: const Text('仅导出本地新增标记'),
            subtitle: const Text('仅导出手动标记、AI 标记及识别完成记录'),
            onTap: () {
              Get.back();
              _onExportArchive(includeLegacy: false, useShare: false);
            },
          ),
          ListTile(
            leading: const Icon(Icons.all_inbox_outlined),
            title: const Text('导出全部标记'),
            subtitle: const Text('导出所有已知视频片段标记'),
            onTap: () {
              Get.back();
              _onExportArchive(includeLegacy: true, useShare: false);
            },
          ),
          if (!PlatformUtils.isDesktop)
            ListTile(
              leading: const Icon(Icons.share_outlined),
              title: const Text('分享本地新增标记'),
              subtitle: const Text('不分享扫描记录'),
              onTap: () {
                Get.back();
                _onExportArchive(includeLegacy: false, useShare: true);
              },
            ),
        ],
      ),
    );
  }

  Future<void> _confirmClearAi() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        title: const Text('清除识别缓存？'),
        content: const Text('将删除全部 AI 识别结果和扫描记录，包括你主动保存的结果。社区标记和手动标记会保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) {
      await _clearData(SbSegmentSource.aiCache.code);
    }
  }

  void _showCleanupDialog(ThemeData theme) {
    showDialog(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        clipBehavior: Clip.hardEdge,
        title: const Text('清理本地数据', style: TextStyle(fontSize: 16)),
        children: [
          ListTile(
            title: const Text('清除识别缓存'),
            subtitle: const Text('删除 AI 标记和扫描记录，保留社区与手动标记'),
            onTap: () async {
              Navigator.pop(dialogContext);
              await _confirmClearAi();
            },
          ),
          ListTile(
            title: const Text('重置跳过统计'),
            onTap: () async {
              Navigator.pop(dialogContext);
              await _runTask('正在重置跳过统计', () async {
                try {
                  await SbDatabase.instance.resetStats();
                  SmartDialog.showToast('已重置跳过统计');
                } catch (_) {
                  SmartDialog.showToast('重置失败，请重试');
                }
              });
            },
          ),
          ListTile(
            title: Text(
              '清空全部标记数据',
              style: TextStyle(color: theme.colorScheme.error),
            ),
            onTap: () async {
              Get.back();
              final confirmed = await showConfirmDialog(
                context: context,
                title: const Text('清空全部标记数据'),
                content: const Text(
                  '确定清空本地所有导入、自动识别和手动添加的标记数据吗？',
                ),
              );
              if (!confirmed) return;
              await _clearData(null);
            },
          ),
        ],
      ),
    );
  }

  Widget _blockLimitItem(
    ThemeData theme,
    TextStyle titleStyle,
    TextStyle subTitleStyle,
  ) => Builder(
    builder: (context) {
      return ListTile(
        dense: true,
        onTap: () {
          _textController.text = _blockLimit.toString();
          showDialog(
            context: context,
            builder: (_) => AlertDialog(
              title: Text('最短片段时长', style: titleStyle),
              content: TextFormField(
                keyboardType: const .numberWithOptions(decimal: true),
                controller: _textController,
                autofocus: true,
                decoration: const InputDecoration(suffixText: 's'),
                inputFormatters: FilteringText.decimal,
              ),
              actions: [
                TextButton(
                  onPressed: Get.back,
                  child: Text(
                    '取消',
                    style: TextStyle(color: theme.colorScheme.outline),
                  ),
                ),
                TextButton(
                  onPressed: () {
                    try {
                      _blockLimit = double.parse(_textController.text);
                      Get.back();
                      _setting.put(SettingBoxKey.blockLimit, _blockLimit);
                      (context as Element).markNeedsBuild();
                    } catch (e) {
                      SmartDialog.showToast(e.toString());
                    }
                  },
                  child: const Text('确定'),
                ),
              ],
            ),
          );
        },
        title: Text('最短片段时长', style: titleStyle),
        subtitle: Text('忽略短于此时长的片段', style: subTitleStyle),
        trailing: Text(
          '${_blockLimit}s',
          style: const TextStyle(fontSize: 13),
        ),
      );
    },
  );

  Widget _blockToastItem(TextStyle titleStyle) => SwitchListTile(
    dense: true,
    title: Text('显示跳过提示', style: titleStyle),
    value: _blockToast,
    onChanged: (val) {
      setState(() => _blockToast = val);
      _setting.put(SettingBoxKey.blockToast, val);
    },
  );

  Widget _aboutItem(TextStyle titleStyle, TextStyle subTitleStyle) => Obx(() {
    final current = SbAiEngine.instance.currentInfo ?? _selectedInfo.value;
    final custom =
        current?.custom == true ||
        current?.legacy == true ||
        (current == null &&
            (_modelTier == SbModelTier.custom ||
                _modelTier == SbModelTier.legacyFull));
    final link = current?.downloadUrl;
    return ListTile(
      dense: true,
      title: Text('音频识别模型', style: titleStyle),
      subtitle: Text(
        current != null && custom && link == null
            ? '${current.description} · 无原始链接，可在识别模型中导出'
            : current?.description ?? '',
        style: subTitleStyle,
      ),
      trailing: custom && link != null
          ? const Icon(Icons.copy_outlined, size: 18)
          : null,
      onTap: !custom
          ? () => PageUtils.launchURL(_projectUrl)
          : link == null
          ? null
          : () => Utils.copyText(link, toastText: '已复制模型下载链接'),
    );
  });

  void onSelectColor(
    BuildContext context,
    int index,
    Color color,
    Pair<SegmentType, SkipType> item,
  ) {
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        clipBehavior: Clip.hardEdge,
        contentPadding: const EdgeInsets.symmetric(vertical: 16),
        title: Text.rich(
          TextSpan(
            children: [
              const TextSpan(
                text: '颜色选择 ',
                style: TextStyle(fontSize: 15),
              ),
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: Container(
                  height: 10,
                  width: 10,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: color,
                  ),
                ),
                style: const TextStyle(fontSize: 13, height: 1),
              ),
              TextSpan(
                text: ' ${item.first.title}',
                style: const TextStyle(fontSize: 13, height: 1),
              ),
            ],
          ),
        ),
        content: SlideColorPicker(
          color: color,
          showResetBtn: true,
          onChanged: (Color? color) {
            _blockColor[index] = color ?? item.first.color;
            _setting.put(
              SettingBoxKey.blockColor,
              _blockColor
                  .map((item) => item.toARGB32().toRadixString(16).substring(2))
                  .toList(),
            );
            (context as Element).markNeedsBuild();
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: SbDevice.instance,
    builder: (context, _) => _settings(context),
  );

  Widget _settings(BuildContext context) {
    final theme = Theme.of(context);
    const titleStyle = TextStyle(fontSize: 15);
    final subTitleStyle = TextStyle(
      fontSize: 12.5,
      color: theme.colorScheme.outline,
    );
    final divider = Divider(
      height: 1,
      color: theme.colorScheme.outline.withValues(alpha: 0.1),
    );
    final dividerL = SliverToBoxAdapter(
      child: Divider(
        thickness: 12,
        color: theme.colorScheme.outline.withValues(alpha: 0.08),
      ),
    );

    return SimpleScaffold(
      appBar: AppBar(
        title: const Text('空降助手'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: _refreshState,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(child: _buildStatusAndStatsCard(theme)),
          SliverToBoxAdapter(
            child: CommunitySettings(device: SbDevice.instance),
          ),
          if (Platform.isAndroid) ...[
            SliverToBoxAdapter(
              child: _buildAiSettingsSection(theme, titleStyle, subTitleStyle),
            ),
            dividerL,
          ],
          if (SbDevice.dev) ...[
            SliverToBoxAdapter(child: _experiments(theme)),
            dividerL,
          ],
          SliverToBoxAdapter(
            child: _buildOfflineArchiveSection(
              theme,
              titleStyle,
              subTitleStyle,
            ),
          ),
          dividerL,
          SliverToBoxAdapter(
            child: _sectionHeader(theme, '跳过规则'),
          ),
          SliverToBoxAdapter(
            child: _blockLimitItem(theme, titleStyle, subTitleStyle),
          ),
          SliverToBoxAdapter(child: divider),
          SliverToBoxAdapter(child: _blockToastItem(titleStyle)),
          SliverToBoxAdapter(child: divider),
          SliverList.separated(
            itemCount: _blockSettings.length,
            itemBuilder: (context, index) =>
                _buildCategoryItem(theme, index, _blockSettings[index]),
            separatorBuilder: (context, index) => divider,
          ),
          if (Platform.isAndroid && _modelTier != SbModelTier.database) ...[
            dividerL,
            SliverToBoxAdapter(child: _aboutItem(titleStyle, subTitleStyle)),
          ],
          dividerL,
          const ViewSliverSafeArea.bottom(minBottom: 55),
        ],
      ),
    );
  }

  Widget _buildCategoryItem(
    ThemeData theme,
    int index,
    Pair<SegmentType, SkipType> item,
  ) {
    return Builder(
      builder: (context) {
        final Color color = _blockColor[index];
        final isDisable = item.second == SkipType.disable;
        return ListTile(
          dense: true,
          enabled: !isDisable,
          onTap: () => onSelectColor(context, index, color, item),
          title: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Text.rich(
                  TextSpan(
                    children: [
                      WidgetSpan(
                        alignment: PlaceholderAlignment.middle,
                        child: Container(
                          height: 10,
                          width: 10,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: color,
                          ),
                        ),
                        style: const TextStyle(fontSize: 14, height: 1),
                      ),
                      TextSpan(
                        text: ' ${item.first.title}',
                        style: const TextStyle(fontSize: 14, height: 1),
                      ),
                    ],
                  ),
                ),
              ),
              Builder(
                builder: (btnContext) {
                  return PopupMenuButton<SkipType>(
                    initialValue: item.second,
                    onSelected: (e) {
                      final updateItem = isDisable || e == SkipType.disable;
                      item.second = e;
                      _setting.put(
                        SettingBoxKey.blockSettings,
                        _blockSettings.map((e) => e.second.index).toList(),
                      );
                      if (updateItem) {
                        (context as Element).markNeedsBuild();
                      } else {
                        (btnContext as Element).markNeedsBuild();
                      }
                    },
                    itemBuilder: (context) => SkipType.values
                        .map(
                          (item) => PopupMenuItem<SkipType>(
                            value: item,
                            child: Text(item.label),
                          ),
                        )
                        .toList(),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text.rich(
                        style: TextStyle(
                          height: 1,
                          fontSize: 14,
                          color: isDisable
                              ? theme.colorScheme.outline.withValues(alpha: 0.7)
                              : theme.colorScheme.secondary,
                        ),
                        strutStyle: const StrutStyle(
                          height: 1,
                          leading: 0,
                          fontSize: 14,
                        ),
                        TextSpan(
                          children: [
                            TextSpan(text: item.second.label),
                            WidgetSpan(
                              alignment: .middle,
                              child: Icon(
                                size: 14,
                                MdiIcons.unfoldMoreHorizontal,
                                color: isDisable
                                    ? theme.colorScheme.outline.withValues(
                                        alpha: 0.7,
                                      )
                                    : theme.colorScheme.secondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
          subtitle: Text(
            item.first.description,
            style: TextStyle(
              fontSize: 12,
              color: isDisable ? null : theme.colorScheme.outline,
            ),
          ),
        );
      },
    );
  }
}

class _LookaheadDialog extends StatefulWidget {
  final int minutes;
  const _LookaheadDialog({required this.minutes});

  @override
  State<_LookaheadDialog> createState() => _LookaheadDialogState();
}

class _LookaheadDialogState extends State<_LookaheadDialog> {
  late bool _whole = widget.minutes <= 0;
  late final _minutes = TextEditingController(
    text: widget.minutes > 0 ? widget.minutes.toString() : '5',
  );
  final _form = GlobalKey<FormState>();

  @override
  void dispose() {
    _minutes.dispose();
    super.dispose();
  }

  void _save() {
    if (_whole || _form.currentState!.validate()) {
      Navigator.pop(context, _whole ? 0 : int.parse(_minutes.text));
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('超前扫描范围'),
    scrollable: true,
    content: Form(
      key: _form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('扫描完整视频'),
            value: _whole,
            onChanged: (v) => setState(() => _whole = v),
          ),
          if (!_whole) ...[
            const SizedBox(height: 8),
            TextFormField(
              controller: _minutes,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(
                labelText: '超前时长',
                suffixText: '分钟',
                border: OutlineInputBorder(),
              ),
              validator: (v) =>
                  (int.tryParse(v ?? '') ?? 0) > 0 ? null : '请输入正整数',
              onFieldSubmitted: (_) => _save(),
            ),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: Get.back, child: const Text('取消')),
      TextButton(onPressed: _save, child: const Text('保存')),
    ],
  );
}
