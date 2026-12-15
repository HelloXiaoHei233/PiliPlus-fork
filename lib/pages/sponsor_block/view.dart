import 'dart:io';
import 'dart:typed_data' show Uint8List;

import 'package:PiliPlus/common/widgets/dialog/dialog.dart';
import 'package:PiliPlus/common/widgets/pair.dart';
import 'package:PiliPlus/common/widgets/scaffold/simple_scaffold.dart';
import 'package:PiliPlus/common/widgets/view_sliver_safe_area.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/skip_type.dart';
import 'package:PiliPlus/pages/setting/slide_color_picker.dart';
import 'package:PiliPlus/pages/setting/widgets/select_dialog.dart';
import 'package:PiliPlus/pages/setting/widgets/slider_dialog.dart';
import 'package:PiliPlus/pages/sponsor_block/status_card.dart';
import 'package:PiliPlus/services/logger.dart' show logger;
import 'package:PiliPlus/services/sponsor_block/sb_ai_engine.dart';
import 'package:PiliPlus/services/sponsor_block/sb_archive_codec.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_info.dart';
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
import 'package:flutter/services.dart' show FilteringTextInputFormatter;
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

  static String _errorText(Object error) =>
      error is FormatException ? error.message : error.toString();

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
  double _otherThreshold = Pref.sbOtherThreshold;
  int _lookaheadMinutes = Pref.sbLookaheadMinutes;
  bool _batteryProtect = Pref.sbBatteryProtect;

  final Rx<SbLocalStats> _stats = const SbLocalStats().obs;
  final _builtinInfo = Rxn<SbModelInfo>();
  final _installedInfo = Rxn<SbModelInfo>();
  final RxBool _busy = false.obs;
  final RxString _busyStage = ''.obs;
  late final Worker _downloadWatcher;

  @override
  void initState() {
    super.initState();
    _downloadWatcher = ever<SbDownloadProgress?>(SbModelManager.instance.download, (value) {
      if (value == null) _refreshState();
    });
    _refreshState();
  }

  @override
  void dispose() {
    _downloadWatcher.dispose();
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
    final manager = SbModelManager.instance;
    final builtin = await manager.builtinInfo;
    final installed = await manager.installedInfo();
    final localStats = await SbDatabase.instance.getLocalStats();
    if (!mounted) return;
    _installedInfo.value = installed;
    _builtinInfo.value = builtin;
    if (_modelTier.code != Pref.sbModelTier) {
      setState(() => _modelTier = SbModelTier.fromCode(Pref.sbModelTier));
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

  Future<void> _onImportArchive() async {
    if (_busy.value) return;
    final picked = await FilePicker.pickFile(
      type: .custom,
      allowedExtensions: const ['zip', 'csv', 'db', 'sqlite'],
    );
    if (picked == null) return;
    final filePath = picked.xFile.path;
    if (filePath.isEmpty) {
      SmartDialog.showToast('无法读取所选文件');
      return;
    }

    _busy.value = true;
    _busyStage.value = '正在准备导入数据...';
    String message;
    try {
      final summary = await SbArchiveCodec.importArchiveFile(
        filePath,
        onProgress: (processed, stage) {
          _busyStage.value = stage;
        },
      );
      message = _importMessage(summary);
    } on SbPartialImport catch (e) {
      message = '部分导入：${_importMessage(e.summary)}。中断原因：${_errorText(e.cause)}';
    } catch (e) {
      message = '导入失败：${_errorText(e)}';
    } finally {
      _busy.value = false;
      _busyStage.value = '';
    }
    await _showDataResult(message);
  }

  String _importMessage(SbImportSummary summary) {
    final skipped = summary.skippedCount == 0
        ? ''
        : '，跳过 ${summary.skippedCount} 条';
    final scans = summary.restoredScans == 0
        ? ''
        : '，恢复 ${summary.restoredScans} 条扫描记录';
    return '已合并 ${summary.importedCount} 条标记$scans$skipped';
  }

  Future<void> _showDataResult(String message) async {
    try {
      final stats = await SbDatabase.instance.getLocalStats();
      if (mounted) _stats.value = stats;
    } catch (error, stack) {
      logger.w('刷新标记统计失败', error: error, stackTrace: stack);
      message += '。统计刷新失败';
    }
    SmartDialog.showToast(message);
  }

  Future<void> _clearData(int? source) async {
    if (_busy.value) return;
    _busy.value = true;
    _busyStage.value = '正在清理标记数据...';
    String message;
    try {
      await SbDatabase.instance.clearSegmentsBySource(source);
      message = source == null ? '已清空全部标记数据' : '已清除识别缓存';
    } catch (error) {
      message = '清理失败：${_errorText(error)}';
    } finally {
      _busy.value = false;
      _busyStage.value = '';
    }
    await _showDataResult(message);
  }

  Future<void> _onExportArchive({
    required bool includeLegacy,
    required bool useShare,
  }) async {
    if (_busy.value) return;
    _busy.value = true;
    _busyStage.value = '正在导出本地标记...';
    File? zipFile;
    try {
      zipFile = await SbArchiveCodec.exportHybridZip(
        includeLegacy: includeLegacy,
        includeScans: !useShare,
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
        SmartDialog.showToast('导出完成');
      }
    } catch (e) {
      SmartDialog.showToast('导出失败：${_errorText(e)}');
    } finally {
      _busy.value = false;
      _busyStage.value = '';
      if (!useShare) {
        zipFile?.tryDel();
      }
    }
  }

  Future<void> _onDownloadFullModel({String? customUrl}) async {
    if (_busy.value || SbModelManager.instance.isDownloading) return;
    try {
      final installed = await SbModelManager.instance.downloadFullModel(
        customUrl: customUrl,
      );
      if (!installed) {
        SmartDialog.showToast('已取消下载');
        return;
      }
      if (!SbAiEngine.instance.hasActiveScan) await SbAiEngine.instance.unloadModels();
      if (mounted) setState(() => _modelTier = SbModelTier.full);
      SmartDialog.showToast(customUrl == null ? '完整模型下载完成' : '自定义模型已安装');
    } catch (e) {
      SmartDialog.showToast('下载失败：${_errorText(e)}');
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
    _busyStage.value = '正在校验并安装模型...';
    try {
      await SbModelManager.instance.importFullModelZip(picked.xFile.path);
      if (!SbAiEngine.instance.hasActiveScan) await SbAiEngine.instance.unloadModels();
      await _refreshState();
      if (!mounted) return;
      SmartDialog.showToast('自定义模型已导入');
    } catch (e) {
      SmartDialog.showToast('模型导入失败：${_errorText(e)}');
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
                        _statCell('已识别视频', '${s.aiScannedVideos} 个', cs),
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
              const SbDownloadIndicator(),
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
        SwitchListTile(
          dense: true,
          title: Text('自动识别片段', style: titleStyle),
          subtitle: Text(
            '本地无标记记录时，通过音频在本地识别广告与片头片尾',
            style: subTitleStyle,
          ),
          value: _enableAi,
          onChanged: (v) {
            setState(() => _enableAi = v);
            _setting.put(SettingBoxKey.sbEnableAi, v);
            if (!v) SbAiEngine.instance.cancelActiveScan(clearCache: true);
          },
        ),
        SwitchListTile(
          dense: true,
          title: Text('自动保存识别结果', style: titleStyle),
          subtitle: Text(
            '识别完成后保存到本地记录，下次播放直接生效',
            style: subTitleStyle,
          ),
          value: _autoSaveHit,
          onChanged: (v) {
            setState(() => _autoSaveHit = v);
            _setting.put(SettingBoxKey.sbAutoSaveHit, v);
          },
        ),
        Obx(() {
          final installed = _installedInfo.value;
          final selected = _modelTier == SbModelTier.full ? installed : null;
          return ListTile(
            dense: true,
            title: Text('识别模型', style: titleStyle),
            subtitle: Text(
              _modelTier == SbModelTier.full && installed == null
                  ? '完整模型尚未安装，当前使用轻量模型'
                  : selected != null && selected.custom
                      ? selected.version
                      : _modelTier.subtitle,
              style: subTitleStyle,
            ),
            trailing: Text(
              selected?.title ?? SbModelTier.lite.title,
              style: TextStyle(fontSize: 13, color: theme.colorScheme.primary),
            ),
            onTap: SbModelManager.instance.isDownloading || _busy.value
                ? null
                : () => _showModelTierDialog(theme),
          );
        }),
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
            '支持 sponsorTimes.csv、database.zip 或导出的备份压缩包',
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

  void _showModelTierDialog(ThemeData theme) {
    showDialog(
      context: context,
      builder: (ctx) => Obx(() {
        final installed = _installedInfo.value;
        final fullOk = installed != null;
        final custom = installed?.custom == true;
        final modelTitle = installed?.title ?? SbModelTier.full.title;
        return AlertDialog(
          title: const Text('识别模型', style: TextStyle(fontSize: 16)),
          content: RadioGroup<SbModelTier>(
            groupValue: _modelTier == SbModelTier.full && fullOk
                ? SbModelTier.full
                : SbModelTier.lite,
            onChanged: (v) async {
              if (v == null) return;
              if (v == SbModelTier.full && !fullOk) return;
              Get.back();
              setState(() => _modelTier = v);
              await SbModelManager.instance.select(v);
              if (!SbAiEngine.instance.hasActiveScan) await SbAiEngine.instance.unloadModels();
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                RadioListTile<SbModelTier>(
                  contentPadding: EdgeInsets.zero,
                  value: SbModelTier.lite,
                  title: Text(
                    SbModelTier.lite.title,
                    style: const TextStyle(fontSize: 14),
                  ),
                  subtitle: Text(
                    SbModelTier.lite.subtitle,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                RadioListTile<SbModelTier>(
                  contentPadding: EdgeInsets.zero,
                  value: SbModelTier.full,
                  enabled: fullOk,
                  title: Text(
                    installed?.title ?? '${SbModelTier.full.title} · 未安装',
                    style: const TextStyle(fontSize: 14),
                  ),
                  subtitle: Text(
                    custom ? installed!.version : SbModelTier.full.subtitle,
                    style: const TextStyle(fontSize: 12),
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
                      label: Text(fullOk && !custom ? '重新下载完整模型' : '下载完整模型'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () {
                        Get.back();
                        _onImportFullModelZip();
                      },
                      icon: const Icon(Icons.folder_zip_outlined, size: 16),
                      label: const Text('导入模型压缩包'),
                    ),
                    TextButton(
                      onPressed: () {
                        Get.back();
                        _showCustomModelDialog();
                      },
                      child: const Text('自定义模型'),
                    ),
                    if (fullOk)
                      TextButton(
                        onPressed: () async {
                          Get.back();
                          await SbModelManager.instance.deleteFullModel();
                          final engine = SbAiEngine.instance;
                          if (!engine.hasActiveScan ||
                              identical(engine.currentInfo, installed)) {
                            await engine.unloadModels();
                          }
                          await _refreshState();
                          SmartDialog.showToast('已删除$modelTitle');
                        },
                        child: Text(
                          '删除$modelTitle',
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

  Future<void> _showCustomModelDialog() async {
    _textController.clear();
    final form = GlobalKey<FormState>();
    final url = await showDialog<String>(
      context: context,
      builder: (ctx) {
        void submit() {
          if (form.currentState!.validate()) {
            Navigator.pop(ctx, _textController.text.trim());
          }
        }

        return AlertDialog(
          title: const Text('自定义模型', style: TextStyle(fontSize: 16)),
          content: Form(
            key: form,
            child: TextFormField(
              controller: _textController,
              autofocus: true,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(hintText: '输入模型链接'),
              validator: (value) {
                final uri = Uri.tryParse(value?.trim() ?? '');
                if (uri == null ||
                    !(uri.isScheme('https') || uri.isScheme('http')) ||
                    uri.host.isEmpty) {
                  return '请输入有效的模型链接';
                }
                return null;
              },
              onFieldSubmitted: (_) => submit(),
            ),
          ),
          actions: [
            TextButton(onPressed: Get.back, child: const Text('取消')),
            TextButton(onPressed: submit, child: const Text('确定')),
          ],
        );
      },
    );
    if (url != null && mounted) await _onDownloadFullModel(customUrl: url);
  }

  Future<void> _showThrottleDialog() async {
    final res = await showDialog<SbThrottleMode>(
      context: context,
      builder: (_) => SelectDialog<SbThrottleMode>(
        title: '推理速度',
        value: _throttleMode,
        values: [
          for (final m in SbThrottleMode.values) (m, m.title),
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
    if (res != null) {
      setState(() => _sponsorThreshold = res);
      await _setting.put(SettingBoxKey.sbSponsorThreshold, res);
    }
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
    if (res != null) {
      setState(() => _otherThreshold = res);
      await _setting.put(SettingBoxKey.sbOtherThreshold, res);
    }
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
        title: const Text('导出标记数据', style: TextStyle(fontSize: 16)),
        children: [
          ListTile(
            leading: const Icon(Icons.bookmark_added_outlined),
            title: const Text('仅导出本地新增标记'),
            subtitle: const Text('包含本地标记和扫描记录，包括未检出片段的视频'),
            onTap: () {
              Get.back();
              _onExportArchive(includeLegacy: false, useShare: false);
            },
          ),
          ListTile(
            leading: const Icon(Icons.all_inbox_outlined),
            title: const Text('导出全部标记'),
            subtitle: const Text('包含导入标记、本地标记和扫描记录'),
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

  void _showCleanupDialog(ThemeData theme) {
    showDialog(
      context: context,
      builder: (_) => SimpleDialog(
        clipBehavior: Clip.hardEdge,
        title: const Text('清理本地数据', style: TextStyle(fontSize: 16)),
        children: [
          ListTile(
            title: const Text('清除识别缓存'),
            subtitle: const Text('删除 AI 标记和扫描记录，保留社区与手动标记'),
            onTap: () async {
              Get.back();
              await _clearData(SbSegmentSource.aiCache.code);
            },
          ),
          ListTile(
            title: const Text('重置跳过统计'),
            onTap: () async {
              Get.back();
              await SbDatabase.instance.resetStats();
              await _refreshState();
              SmartDialog.showToast('已重置跳过统计');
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

  Widget _aboutItem(TextStyle titleStyle, TextStyle subTitleStyle) => ListTile(
    dense: true,
    title: Text('音频识别模型', style: titleStyle),
    subtitle: Obx(() {
      final engine = SbAiEngine.instance;
      final selected = _modelTier == SbModelTier.full ? _installedInfo.value : null;
      final current = engine.currentInfo ?? selected ?? _builtinInfo.value;
      return Text(current?.description ?? '', style: subTitleStyle);
    }),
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
          dividerL,
          SliverToBoxAdapter(child: _aboutItem(titleStyle, subTitleStyle)),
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
              decoration: const InputDecoration(labelText: '超前时长', suffixText: '分钟', border: OutlineInputBorder()),
              validator: (v) => (int.tryParse(v ?? '') ?? 0) > 0 ? null : '请输入正整数',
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
