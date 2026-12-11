import 'dart:io';
import 'dart:typed_data' show Uint8List;

import 'package:PiliPlus/common/widgets/dialog/dialog.dart';
import 'package:PiliPlus/common/widgets/pair.dart';
import 'package:PiliPlus/common/widgets/scaffold/simple_scaffold.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/skip_type.dart';
import 'package:PiliPlus/pages/setting/slide_color_picker.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ai_engine.dart';
import 'package:PiliPlus/services/sponsor_block/sb_archive_codec.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_manager.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/extension/file_ext.dart';
import 'package:PiliPlus/utils/filtering_text.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/share_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_design_icons_flutter/material_design_icons_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;
import 'package:share_plus/share_plus.dart';

class SponsorBlockPage extends StatefulWidget {
  const SponsorBlockPage({super.key});

  @override
  State<SponsorBlockPage> createState() => _SponsorBlockPageState();
}

class _SponsorBlockPageState extends State<SponsorBlockPage> {
  static const _projectUrl =
      'https://github.com/std-microblock/SponsorSkipperNet';

  final _textController = TextEditingController();
  final Box _setting = GStorage.setting;

  double _blockLimit = Pref.blockLimit;
  final List<Pair<SegmentType, SkipType>> _blockSettings = Pref.blockSettings;
  final List<Color> _blockColor = Pref.blockColor;
  bool _blockToast = Pref.blockToast;

  bool _enableAi = Pref.sbEnableAi;
  bool _autoSaveHit = Pref.sbAutoSaveHit;
  SbModelTier _modelTier = SbModelTier.fromCode(Pref.sbModelTier);
  SbThrottleMode _throttleMode = SbThrottleMode.fromCode(Pref.sbThrottleMode);
  double _sponsorThreshold = Pref.sbSponsorThreshold;
  int _lookaheadMinutes = Pref.sbLookaheadMinutes;
  bool _batteryProtect = Pref.sbBatteryProtect;
  String _mirrorPrefix = Pref.sbMirrorPrefix;

  final Rx<SbLocalStats> _stats = const SbLocalStats().obs;
  final RxBool _fullInstalled = false.obs;
  final RxBool _busy = false.obs;
  final RxString _busyStage = ''.obs;
  final RxDouble _downloadProgress = (-1.0).obs;

  @override
  void initState() {
    super.initState();
    _refreshState();
  }

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  Future<void> _refreshState() async {
    final fullReady = await SbModelManager.instance.isFullModelInstalled();
    final localStats = await SbDatabase.instance.getLocalStats();
    if (!mounted) return;
    _fullInstalled.value = fullReady;
    _stats.value = localStats;
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  Future<void> _onImportArchive() async {
    if (_busy.value) return;
    final picked = await FilePicker.pickFile(
      type: .custom,
      allowedExtensions: const ['zip', 'csv', 'db', 'sqlite'],
    );
    if (picked == null) return;
    final filePath = picked.xFile.path;
    if (filePath.isEmpty) {
      SmartDialog.showToast('无法读取所选文件路径');
      return;
    }

    _busy.value = true;
    _busyStage.value = '正在准备解析数据包...';
    try {
      final summary = await SbArchiveCodec.importArchiveFile(
        filePath,
        onProgress: (processed, stage) {
          _busyStage.value = stage;
        },
      );
      await _refreshState();
      SmartDialog.showToast(
        '导入成功：共 ${summary.importedCount} 条'
        '（历史 ${summary.legacyCount} / AI ${summary.aiCount} / 手动 ${summary.manualCount}）',
      );
    } catch (e) {
      SmartDialog.showToast('导入失败：$e');
    } finally {
      _busy.value = false;
      _busyStage.value = '';
    }
  }

  Future<void> _onExportArchive({
    required bool includeLegacy,
    required bool useShare,
  }) async {
    if (_busy.value) return;
    _busy.value = true;
    _busyStage.value = '正在导出本地标记记录...';
    File? zipFile;
    try {
      zipFile = await SbArchiveCodec.exportHybridZip(
        includeLegacy: includeLegacy,
        onProgress: (exported, stage) {
          _busyStage.value = stage;
        },
      );
      final fileName = path.basename(zipFile.path);
      if (useShare && !PlatformUtils.isDesktop) {
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(zipFile.path)],
            sharePositionOrigin: await ShareUtils.sharePositionOrigin,
          ),
        );
      } else if (PlatformUtils.isDesktop) {
        final dst = await FilePicker.saveFile(
          fileName: fileName,
          bytes: Uint8List(0),
        );
        if (dst == null) {
          SmartDialog.showToast('已取消保存');
          return;
        }
        await zipFile.copy(dst.toFilePath());
        SmartDialog.showToast('导出完成');
      } else {
        final bytes = await zipFile.readAsBytes();
        final dst = await FilePicker.saveFile(
          fileName: fileName,
          bytes: bytes,
        );
        if (dst == null) {
          SmartDialog.showToast('已取消保存');
          return;
        }
        SmartDialog.showToast('已导出 ZIP 压缩包');
      }
    } catch (e) {
      SmartDialog.showToast('导出失败：$e');
    } finally {
      _busy.value = false;
      _busyStage.value = '';
      if (!useShare) {
        zipFile?.tryDel();
      }
    }
  }

  Future<void> _onDownloadFullModel() async {
    if (_busy.value) return;
    _busy.value = true;
    _downloadProgress.value = 0.0;
    _busyStage.value = '正在连接下载 v1-full (161 MiB)...';
    try {
      await SbModelManager.instance.downloadFullModel(
        onProgress: (received, total, stage) {
          _busyStage.value = stage;
          if (total > 0) {
            _downloadProgress.value = (received / total).clamp(0.0, 1.0);
          }
        },
      );
      await SbAiEngine.instance.unloadModels();
      await _refreshState();
      setState(() {
        _modelTier = SbModelTier.fullV1;
      });
      await _setting.put(SettingBoxKey.sbModelTier, SbModelTier.fullV1.code);
      SmartDialog.showToast('v1-full 完整版模型下载校验完成，已切换启用');
    } catch (e) {
      SmartDialog.showToast('下载失败：$e');
    } finally {
      _busy.value = false;
      _downloadProgress.value = -1.0;
      _busyStage.value = '';
    }
  }

  Future<void> _onImportFullModelZip() async {
    if (_busy.value) return;
    final picked = await FilePicker.pickFile(
      type: .custom,
      allowedExtensions: const ['zip'],
    );
    if (picked == null || picked.xFile.path.isEmpty) return;
    _busy.value = true;
    _busyStage.value = '正在校验并部署 v1-full 模型包...';
    try {
      await SbModelManager.instance.importFullModelZip(
        picked.xFile.path,
        onVerificationWarning: (warning) => showConfirmDialog(
          context: context,
          title: const Text('未验证的自定义模型'),
          content: Text(warning),
        ),
      );
      await SbAiEngine.instance.unloadModels();
      await _refreshState();
      setState(() {
        _modelTier = SbModelTier.fullV1;
      });
      await _setting.put(SettingBoxKey.sbModelTier, SbModelTier.fullV1.code);
      SmartDialog.showToast('v1-full 模型导入成功');
    } catch (e) {
      SmartDialog.showToast('模型导入失败：$e');
    } finally {
      _busy.value = false;
      _busyStage.value = '';
    }
  }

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
              Obx(() {
                final st = SbAiEngine.instance.status.value;
                final loaded = SbAiEngine.instance.isModelLoaded;
                return Row(
                  children: [
                    Icon(
                      loaded ? Icons.memory : Icons.nights_stay_outlined,
                      color: loaded ? cs.primary : cs.outline,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '端侧 AI 引擎 · ${st.phase.label}',
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            st.detail.isNotEmpty
                                ? st.detail
                                : (loaded
                                      ? '模型热备中（空闲 3 分钟自动卸载）'
                                      : '按需惰性加载（当前 0 内存占用）'),
                            style: TextStyle(fontSize: 12, color: cs.outline),
                          ),
                        ],
                      ),
                    ),
                    if (loaded)
                      TextButton(
                        onPressed: () async {
                          await SbAiEngine.instance.unloadModels();
                          setState(() {});
                          SmartDialog.showToast('已释放端侧模型内存');
                        },
                        child: const Text('释放内存'),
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
                        _statCell('累计为您节省', s.formattedSavedTime, cs),
                        _statCell('离线跳过次数', '${s.skipCount} 次', cs),
                        _statCell('AI 扫描新视频', '${s.aiScannedVideos} 个', cs),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        _statCell('历史库片段', '${s.legacySegmentCount}', cs),
                        _statCell(
                          'AI / 手动记录',
                          '${s.aiSavedSegmentCount} / ${s.manualSegmentCount}',
                          cs,
                        ),
                        _statCell('本地库体积', _formatBytes(s.dbFileSizeBytes), cs),
                      ],
                    ),
                  ],
                );
              }),
              Obx(() {
                if (!_busy.value) return const SizedBox.shrink();
                final dl = _downloadProgress.value;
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
                          if (SbModelManager.instance.isDownloading)
                            TextButton(
                              onPressed: SbModelManager.instance.cancelDownload,
                              child: const Text('取消'),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      LinearProgressIndicator(
                        value: dl >= 0 ? dl : null,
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
        _sectionHeader(theme, '端侧 AI 模型与算力控制'),
        SwitchListTile(
          dense: true,
          title: Text('启用端侧 AI 音频识别', style: titleStyle),
          subtitle: Text(
            '本地库未命中的点播视频，自动复用播放器音轨缓冲流式识别口播广告（直播流不触发）',
            style: subTitleStyle,
          ),
          value: _enableAi,
          onChanged: (v) {
            setState(() => _enableAi = v);
            _setting.put(SettingBoxKey.sbEnableAi, v);
            if (!v) SbAiEngine.instance.cancelActiveScan();
          },
        ),
        SwitchListTile(
          dense: true,
          title: Text('自动保存 AI 命中的片段', style: titleStyle),
          subtitle: Text(
            '扫描完成后将检出的片段自动存入本地 SQLite，下次播放 0ms 秒跳并可导出 ZIP 备份',
            style: subTitleStyle,
          ),
          value: _autoSaveHit,
          onChanged: (v) {
            setState(() => _autoSaveHit = v);
            _setting.put(SettingBoxKey.sbAutoSaveHit, v);
          },
        ),
        Obx(() {
          final fullOk = _fullInstalled.value;
          return ListTile(
            dense: true,
            title: Text('模型版本选择', style: titleStyle),
            subtitle: Text(
              _modelTier == SbModelTier.fullV1 && !fullOk
                  ? 'v1-full 尚未下载，当前实际运行内置 v1.3 轻量版'
                  : _modelTier.subtitle,
              style: subTitleStyle,
            ),
            trailing: Text(
              _modelTier == SbModelTier.fullV1 && fullOk ? 'v1-full' : 'v1.3 内置',
              style: TextStyle(fontSize: 13, color: theme.colorScheme.primary),
            ),
            onTap: () => _showModelTierDialog(theme),
          );
        }),
        ListTile(
          dense: true,
          title: Text('运行占用与算力限制', style: titleStyle),
          subtitle: Text(_throttleMode.subtitle, style: subTitleStyle),
          trailing: Text(
            _throttleMode.title.split('（').first,
            style: const TextStyle(fontSize: 13),
          ),
          onTap: () => _showThrottleDialog(theme),
        ),
        ListTile(
          dense: true,
          title: Text('口播识别置信度阈值', style: titleStyle),
          subtitle: Text(
            '默认 0.85（精确率 98.1%），调高至 0.90 更严格防误跳，调低至 0.75 提高召回率',
            style: subTitleStyle,
          ),
          trailing: Text(
            _sponsorThreshold.toStringAsFixed(2),
            style: const TextStyle(fontSize: 13),
          ),
          onTap: () => _showThresholdDialog(theme, titleStyle),
        ),
        ListTile(
          dense: true,
          title: Text('超前扫描缓冲上限', style: titleStyle),
          subtitle: Text(
            _lookaheadMinutes <= 0
                ? '不限制：一口气扫完全片音轨后卸载休眠'
                : '领先播放进度 $_lookaheadMinutes 分钟后暂停推理，随播放推进唤醒',
            style: subTitleStyle,
          ),
          trailing: Text(
            _lookaheadMinutes <= 0 ? '全片' : '$_lookaheadMinutes 分钟',
            style: const TextStyle(fontSize: 13),
          ),
          onTap: () => _showLookaheadDialog(theme),
        ),
        SwitchListTile(
          dense: true,
          title: Text('低电量自动保护', style: titleStyle),
          subtitle: Text('电量低于 20% 且未充电时暂停端侧 AI 后台推理', style: subTitleStyle),
          value: _batteryProtect,
          onChanged: (v) {
            setState(() => _batteryProtect = v);
            _setting.put(SettingBoxKey.sbBatteryProtect, v);
          },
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
        _sectionHeader(theme, '离线标记数据包管理（原生 & AI 混合兼容）'),
        ListTile(
          dense: true,
          leading: const Icon(Icons.drive_folder_upload_outlined),
          title: Text('导入标记压缩包 / 数据库', style: titleStyle),
          subtitle: Text(
            '支持上传原版 database.zip (sponsorTimes.csv) 或「原生+AI打码混合版」ZIP/SQLite，自动流式解析入库',
            style: subTitleStyle,
          ),
          onTap: _onImportArchive,
        ),
        ListTile(
          dense: true,
          leading: const Icon(Icons.archive_outlined),
          title: Text('导出离线标记为 ZIP 压缩包', style: titleStyle),
          subtitle: Text(
            '支持仅导出「AI 命中 + 手动打点增量包」或「原生 + AI 全量混合包」用于本地备份与跨机迁移',
            style: subTitleStyle,
          ),
          onTap: () => _showExportOptionsDialog(theme),
        ),
        ListTile(
          dense: true,
          leading: const Icon(Icons.cleaning_services_outlined),
          title: Text('清理离线数据或重置统计', style: titleStyle),
          subtitle: Text('按来源清理 AI 缓存、历史库或重置离线跳过计数', style: subTitleStyle),
          onTap: () => _showCleanupDialog(theme),
        ),
      ],
    );
  }

  void _showModelTierDialog(ThemeData theme) {
    showDialog(
      context: context,
      builder: (ctx) => Obx(() {
        final fullOk = _fullInstalled.value;
        return AlertDialog(
          title: const Text('端侧模型管理', style: TextStyle(fontSize: 16)),
          content: RadioGroup<SbModelTier>(
            groupValue: _modelTier,
            onChanged: (v) async {
              if (v == null) return;
              if (v == SbModelTier.fullV1 && !fullOk) return;
              Get.back();
              setState(() => _modelTier = v);
              await _setting.put(SettingBoxKey.sbModelTier, v.code);
              await SbAiEngine.instance.unloadModels();
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const RadioListTile<SbModelTier>(
                  contentPadding: EdgeInsets.zero,
                  value: SbModelTier.liteV13,
                  title: Text(
                    'v1.3 轻量蒸馏版（内置默认）',
                    style: TextStyle(fontSize: 14),
                  ),
                  subtitle: Text(
                    '34.7 MiB · 14 层量化 · 5 倍速低发热，推荐日常使用',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
                RadioListTile<SbModelTier>(
                  contentPadding: EdgeInsets.zero,
                  value: SbModelTier.fullV1,
                  enabled: fullOk,
                  title: Text(
                    'v1-full 完整版（${fullOk ? "已就绪" : "需下载 161 MiB"}）',
                    style: const TextStyle(fontSize: 14),
                  ),
                  subtitle: const Text(
                    '175.3 MiB · 70 层参考大模型 · 内存与算力开销约为轻量版 5 倍',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              const Divider(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: () {
                      Get.back();
                      _onDownloadFullModel();
                    },
                    icon: const Icon(Icons.cloud_download_outlined, size: 16),
                    label: Text(fullOk ? '重新下载 v1-full' : '在线下载 v1-full'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () {
                      Get.back();
                      _onImportFullModelZip();
                    },
                    icon: const Icon(Icons.folder_zip_outlined, size: 16),
                    label: const Text('本地导入模型 ZIP'),
                  ),
                  TextButton(
                    onPressed: () {
                      Get.back();
                      _showMirrorDialog(theme);
                    },
                    child: Text(
                      _mirrorPrefix.isEmpty ? '配置 GitHub 加速源' : '已配加速源',
                    ),
                  ),
                  if (fullOk)
                    TextButton(
                      onPressed: () async {
                        Get.back();
                        await SbModelManager.instance.deleteFullModel();
                        if (_modelTier == SbModelTier.fullV1) {
                          setState(() => _modelTier = SbModelTier.liteV13);
                          await _setting.put(
                            SettingBoxKey.sbModelTier,
                            SbModelTier.liteV13.code,
                          );
                        }
                        await SbAiEngine.instance.unloadModels();
                        await _refreshState();
                        SmartDialog.showToast('已删除 v1-full 释放存储空间');
                      },
                      child: Text(
                        '删除 v1-full',
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ),
                ],
              ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: Get.back, child: const Text('关闭')),
          ],
        );
      }),
    );
  }

  void _showMirrorDialog(ThemeData theme) {
    _textController.text = _mirrorPrefix;
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('GitHub 下载加速前缀', style: TextStyle(fontSize: 15)),
        content: TextFormField(
          controller: _textController,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '留空直连，或填如 https://ghfast.top/',
            helperText: '下载后仍会强制校验官方 SHA256，防止文件被篡改',
            helperMaxLines: 2,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Get.back();
              setState(() => _mirrorPrefix = '');
              _setting.put(SettingBoxKey.sbMirrorPrefix, '');
            },
            child: const Text('清空直连'),
          ),
          TextButton(onPressed: Get.back, child: const Text('取消')),
          TextButton(
            onPressed: () {
              Get.back();
              setState(() => _mirrorPrefix = _textController.text.trim());
              _setting.put(SettingBoxKey.sbMirrorPrefix, _mirrorPrefix);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }

  void _showThrottleDialog(ThemeData theme) {
    showDialog(
      context: context,
      builder: (_) => SimpleDialog(
        title: const Text('算力与资源占用限制', style: TextStyle(fontSize: 15)),
        children: [
          RadioGroup<SbThrottleMode>(
            groupValue: _throttleMode,
            onChanged: (v) {
              if (v == null) return;
              Get.back();
              setState(() => _throttleMode = v);
              _setting.put(SettingBoxKey.sbThrottleMode, v.code);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: SbThrottleMode.values
                  .map(
                    (m) => RadioListTile<SbThrottleMode>(
                      value: m,
                      title: Text(
                        m.title,
                        style: const TextStyle(fontSize: 14),
                      ),
                      subtitle: Text(
                        m.subtitle,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ),
        ],
      ),
    );
  }

  void _showThresholdDialog(ThemeData theme, TextStyle titleStyle) {
    double temp = _sponsorThreshold;
    showDialog(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text('口播识别置信度阈值', style: titleStyle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                temp.toStringAsFixed(2),
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                ),
              ),
              Slider(
                value: temp,
                min: 0.60,
                max: 0.95,
                divisions: 35,
                label: temp.toStringAsFixed(2),
                onChanged: (v) => setDialogState(() => temp = v),
              ),
              const Text(
                '推荐 0.85（默认平衡点）；严格模式建议 0.90',
                style: TextStyle(fontSize: 12),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                Get.back();
                setState(() => _sponsorThreshold = 0.85);
                _setting.put(SettingBoxKey.sbSponsorThreshold, 0.85);
              },
              child: const Text('恢复 0.85'),
            ),
            TextButton(onPressed: Get.back, child: const Text('取消')),
            TextButton(
              onPressed: () {
                Get.back();
                final val = double.parse(temp.toStringAsFixed(2));
                setState(() => _sponsorThreshold = val);
                _setting.put(SettingBoxKey.sbSponsorThreshold, val);
              },
              child: const Text('确定'),
            ),
          ],
        ),
      ),
    );
  }

  void _showLookaheadDialog(ThemeData theme) {
    const options = [
      (3, '超前 3 分钟（最省流量与电量）'),
      (5, '超前 5 分钟（默认推荐）'),
      (10, '超前 10 分钟'),
      (0, '不限制（一次性扫描全片）'),
    ];
    showDialog(
      context: context,
      builder: (_) => SimpleDialog(
        title: const Text('超前扫描缓冲窗口', style: TextStyle(fontSize: 15)),
        children: [
          RadioGroup<int>(
            groupValue: _lookaheadMinutes,
            onChanged: (v) {
              if (v == null) return;
              Get.back();
              setState(() => _lookaheadMinutes = v);
              _setting.put(SettingBoxKey.sbLookaheadMinutes, v);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: options
                  .map(
                    (opt) => RadioListTile<int>(
                      value: opt.$1,
                      title: Text(
                        opt.$2,
                        style: const TextStyle(fontSize: 14),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ),
        ],
      ),
    );
  }

  void _showExportOptionsDialog(ThemeData theme) {
    showDialog(
      context: context,
      builder: (_) => SimpleDialog(
        title: const Text('导出离线标记压缩包 (ZIP)', style: TextStyle(fontSize: 15)),
        children: [
          ListTile(
            leading: const Icon(Icons.auto_awesome_outlined),
            title: const Text('仅导出 AI 命中 + 本地手动打点（保存文件）'),
            subtitle: const Text('体积小巧，适合日常备份与多设备增量导入'),
            onTap: () {
              Get.back();
              _onExportArchive(includeLegacy: false, useShare: false);
            },
          ),
          ListTile(
            leading: const Icon(Icons.all_inbox_outlined),
            title: const Text('导出「原生历史库 + AI 打码」全量混合包'),
            subtitle: const Text('包含全部历史数据与 AI 新增标记，原生 CSV 兼容格式'),
            onTap: () {
              Get.back();
              _onExportArchive(includeLegacy: true, useShare: false);
            },
          ),
          if (!PlatformUtils.isDesktop)
            ListTile(
              leading: const Icon(Icons.share_outlined),
              title: const Text('通过系统分享发送增量 ZIP 包'),
              onTap: () {
                Get.back();
                _onExportArchive(includeLegacy: false, useShare: true);
              },
            ),
        ],
      ),
    );
  }

  void _showCleanupDialog(ThemeData theme) {
    showDialog(
      context: context,
      builder: (_) => SimpleDialog(
        title: const Text('离线数据清理', style: TextStyle(fontSize: 15)),
        children: [
          ListTile(
            title: const Text('仅清空 AI 自动缓存的片段'),
            subtitle: const Text('保留导入的历史库与手动打点记录'),
            onTap: () async {
              Get.back();
              await SbDatabase.instance.clearSegmentsBySource(
                SbSegmentSource.aiCache.code,
              );
              await _refreshState();
              SmartDialog.showToast('已清空 AI 缓存片段');
            },
          ),
          ListTile(
            title: const Text('重置离线跳过次数与节省时长统计'),
            onTap: () async {
              Get.back();
              await SbDatabase.instance.resetStats();
              await _refreshState();
              SmartDialog.showToast('统计已重置');
            },
          ),
          ListTile(
            title: Text(
              '清空全部本地数据库（历史库 + AI + 手动）',
              style: TextStyle(color: theme.colorScheme.error),
            ),
            onTap: () async {
              Get.back();
              await SbDatabase.instance.clearSegmentsBySource(null);
              await _refreshState();
              SmartDialog.showToast('已清空全部本地空降数据');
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
    title: Text('显示跳过提示 Toast', style: titleStyle),
    value: _blockToast,
    onChanged: (val) {
      setState(() => _blockToast = val);
      _setting.put(SettingBoxKey.blockToast, val);
    },
  );

  Widget _aboutItem(TextStyle titleStyle, TextStyle subTitleStyle) => ListTile(
    dense: true,
    title: Text('端侧音频定位模型：SponsorSkipperNet', style: titleStyle),
    subtitle: Text(_projectUrl, style: subTitleStyle),
    onTap: () => PageUtils.launchURL(_projectUrl),
  );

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
                text: 'Color Picker ',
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
  Widget build(BuildContext context) {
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
        title: const Text('空降助手（离线 & 端侧 AI）'),
        actions: [
          IconButton(
            tooltip: '刷新统计',
            onPressed: _refreshState,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(child: _buildStatusAndStatsCard(theme)),
          SliverToBoxAdapter(
            child: _buildAiSettingsSection(theme, titleStyle, subTitleStyle),
          ),
          dividerL,
          SliverToBoxAdapter(
            child: _buildOfflineArchiveSection(
              theme,
              titleStyle,
              subTitleStyle,
            ),
          ),
          dividerL,
          SliverToBoxAdapter(
            child: _sectionHeader(theme, '跳过策略与片段分类规则'),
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
          dividerL,
          SliverToBoxAdapter(child: _aboutItem(titleStyle, subTitleStyle)),
          SliverToBoxAdapter(
            child: SizedBox(
              height: 55 + MediaQuery.viewPaddingOf(context).bottom,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCategoryItem(
    ThemeData theme,
    int index,
    Pair<SegmentType, SkipType> item,
  ) {
    final isAiSupported = const {
      SegmentType.sponsor,
      SegmentType.selfpromo,
      SegmentType.interaction,
      SegmentType.intro,
      SegmentType.outro,
    }.contains(item.first);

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
                      if (isAiSupported)
                        TextSpan(
                          text: ' [AI]',
                          style: TextStyle(
                            fontSize: 11,
                            color: theme.colorScheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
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
