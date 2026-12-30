import 'package:PiliPlus/pages/sponsor_block/model_export.dart';
import 'package:PiliPlus/services/sponsor_block/sb_custom_store.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ai_engine.dart';
import 'package:PiliPlus/services/sponsor_block/sb_device.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_manager.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_info.dart';
import 'package:PiliPlus/services/sponsor_block/sb_native_deadline.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:file_picker/file_picker.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

class SbModelDialog extends StatefulWidget {
  final ValueChanged<String> onFailure;
  const SbModelDialog({super.key, required this.onFailure});

  @override
  State<SbModelDialog> createState() => _SbModelDialogState();
}

enum _Action {
  check('检查模型更新'),
  reset('恢复内置版本'),
  replace('替换模型'),
  export('导出模型'),
  delete('删除模型');

  const _Action(this.label);
  final String label;
}

class _SbModelDialogState extends State<SbModelDialog> {
  final manager = SbModelManager.instance;
  late final Worker _watcher;
  SbModelSelection? _slots;
  SbModelInfo? _builtin;
  String? _busy, _notice;
  bool _error = false;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _watcher = ever(manager.selectionRevision, (_) {
      if (mounted) _refresh();
    });
    _refresh();
  }

  @override
  void dispose() {
    _watcher.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final request = ++_request;
    try {
      final state = await manager.models();
      final builtin = await manager.builtinInfo;
      if (!mounted || request != _request) return;
      setState(() {
        _slots = state;
        _builtin = builtin;
      });
    } catch (_) {
      if (!mounted || request != _request) return;
      setState(() {
        _slots = null;
        _error = true;
        _notice = '无法读取模型信息';
      });
    }
  }

  bool get _visible => mounted && ModalRoute.of(context)?.isCurrent == true;

  Future<void> _run(String label, Future<String?> Function() action) async {
    if (!mounted || _busy != null) return;
    final notify = widget.onFailure;
    setState(() {
      _busy = label;
      _error = false;
      _notice = null;
    });
    try {
      final notice = await action();
      if (mounted) _notice = notice;
    } catch (e) {
      _error = true;
      _notice = switch (e) {
        FormatException() => e.message,
        SbNativeTimeout() => '模型加载超时，请稍后重试',
        _ => '$label失败，请重试',
      };
      if (!_visible) notify(_notice!);
    } finally {
      if (mounted) {
        setState(() => _busy = null);
        await _refresh();
      }
    }
  }

  Future<void> _select(SbModelTier tier) => _run('切换模型', () async {
    if (tier.code != Pref.sbModelTier)
      await SbAiEngine.instance.selectTier(tier);
    if (_visible) Navigator.pop(context);
    return null;
  });

  Future<void> _releaseIdle() async {
    final engine = SbAiEngine.instance;
    if (!engine.hasActiveScan && engine.isModelLoaded)
      await engine.unloadModels();
  }

  Future<bool> _confirm(String title, String body, String button) async {
    if (!_visible) return false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(button),
          ),
        ],
      ),
    );
    return ok == true && _visible;
  }

  Future<void> _check() => _run('检查模型更新', () async {
    final release = await manager.checkForModelUpdate();
    if (release == null) return '暂无可用更新';
    final size = (release.archiveBytes / 1048576).toStringAsFixed(1);
    if (!await _confirm(
      '更新内置模型？',
      '${_slots!.lite.version} → ${release.version} · $size MB',
      '下载',
    ))
      return null;
    if (!mounted || manager.isDownloading) return null;
    Navigator.pop(context);
    if (await manager.downloadModel(release: release) &&
        Pref.sbModelTier == SbModelTier.lite.code)
      await _releaseIdle();
    return null;
  });

  Future<void> _reset() async {
    final current = _slots!.lite.version;
    if (!await _confirm(
      '恢复内置版本？',
      '$current → ${_builtin!.version}\n将移除已下载的更新及其回退副本。',
      '恢复',
    ))
      return;
    await _run('恢复内置版本', () async {
      await manager.restoreBuiltin(current);
      if (Pref.sbModelTier == SbModelTier.lite.code) await _releaseIdle();
      return null;
    });
  }

  Future<void> _acquire() async {
    final old = _slots!.custom;
    final source = await showDialog<String>(
      context: context,
      builder: (_) => _CustomSource(replacing: old != null),
    );
    if (!_visible || source == null) return;
    String? file;
    if (source.isEmpty) {
      try {
        final picked = await FilePicker.pickFile(
          type: .custom,
          allowedExtensions: const ['zip'],
        );
        file = picked?.xFile.path;
        if (!_visible || file == null || file.isEmpty) return;
      } catch (_) {
        if (mounted)
          setState(() {
            _error = true;
            _notice = '无法打开压缩包';
          });
        return;
      }
    }
    if (old != null &&
        !await _confirm(
          '替换自定义模型？',
          '将替换 ${old.version}。只能保留一个自定义模型，需要留存请先导出。',
          '替换',
        ))
      return;
    await _run('安装自定义模型', () async {
      if (file != null) {
        await manager.importCustomZip(file, replaceId: old?.customId);
      } else {
        if (!_visible || manager.isDownloading) return null;
        Navigator.pop(context);
        if (!await manager.downloadModel(
          customUrl: source,
          replaceId: old?.customId,
        ))
          return null;
      }
      if (Pref.sbModelTier == SbModelTier.custom.code) await _releaseIdle();
      return null;
    });
  }

  Future<void> _export({bool legacy = false}) => _run('导出模型', () async {
    final saved = await exportSbModel(
      customId: _slots!.custom?.customId,
      legacy: legacy,
    );
    return saved ? '模型已导出' : null;
  });

  Future<void> _delete() async {
    final state = _slots!;
    final selected = state.tier == SbModelTier.custom;
    if (!await _confirm(
      '删除自定义模型？',
      '${state.custom!.version}\n${selected ? "删除后将使用内置模型。" : "不会改变当前选择。"}需要留存请先导出。',
      '删除',
    ))
      return;
    await _run('删除模型', () async {
      await manager.deleteCustomModel(state.custom!.customId!);
      if (selected) await _releaseIdle();
      return null;
    });
  }

  Future<void> _legacy() async {
    final state = _slots!;
    final current = state.custom;
    final action = await showDialog<_LegacyAction>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('处理旧完整模型'),
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text(
              current == null
                  ? '本机保留了一份旧模型（${state.legacy!.version}）。'
                  : '自定义模型已占用。要保留两份，请先导出旧模型（${state.legacy!.version}）或自定义模型。',
            ),
          ),
          for (final item in _LegacyAction.values)
            if (item != _LegacyAction.exportCustom || current != null)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, item),
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 14,
                ),
                child: Text(item.label(current != null)),
              ),
        ],
      ),
    );
    if (!_visible || action == null) return;
    if (action == _LegacyAction.exportCustom ||
        action == _LegacyAction.exportOld) {
      await _export(legacy: action == _LegacyAction.exportOld);
      return;
    }
    final adopt = action == _LegacyAction.adopt;
    final active = state.tier == SbModelTier.legacyFull;
    final effect = adopt
        ? '${current == null ? "将旧模型移入自定义槽。" : "将覆盖 ${current.version}，需要留存请先导出。"}${active ? "将继续使用旧模型。" : ""}'
        : '旧模型将从本机删除。${active ? "删除后将使用内置模型。" : "不会改变当前选择。"}';
    if (!await _confirm(
      '${action.label(current != null)}？',
      effect,
      adopt ? (current == null ? '迁入' : '替换') : '移除',
    ))
      return;
    await _run('处理旧模型', () async {
      await manager.resolveLegacy(current?.customId, adopt: adopt);
      await _releaseIdle();
      return null;
    });
  }

  void _manage(_Action action) {
    switch (action) {
      case _Action.check:
        _check();
      case _Action.reset:
        _reset();
      case _Action.replace:
        _acquire();
      case _Action.export:
        _export();
      case _Action.delete:
        _delete();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final slots = _slots;
    return Dialog(
      clipBehavior: Clip.antiAlias,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      child: SizedBox(
        width: 360,
        child: Obx(() {
          final downloading = manager.isDownloading;
          final busy = _busy != null || downloading;
          const divider = Divider(height: 1, indent: 20, endIndent: 20);
          Widget option(SbModelTier tier, String subtitle, List<_Action> menu) {
            final empty = tier == SbModelTier.custom && slots?.custom == null;
            return _ModelRow(
              tier: tier,
              subtitle: subtitle,
              version: tier == SbModelTier.lite ? slots!.lite.version : null,
              selected: empty ? null : slots?.tier == tier,
              menu: menu,
              onAction: busy ? null : _manage,
              onTap: _busy != null
                  ? null
                  : empty
                  ? (busy ? null : _acquire)
                  : () => _select(tier),
            );
          }

          return SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (slots != null) ...[
                  option(SbModelTier.lite, SbModelTier.lite.subtitle, [
                    _Action.check,
                    if (!identical(slots.lite, _builtin)) _Action.reset,
                  ]),
                  divider,
                  option(
                    SbModelTier.custom,
                    slots.custom?.version ?? '待导入',
                    slots.custom == null
                        ? []
                        : [_Action.replace, _Action.export, _Action.delete],
                  ),
                  divider,
                  option(
                    SbModelTier.database,
                    SbDevice.instance.databaseSubtitle,
                    [],
                  ),
                  if (slots.legacy != null) ...[
                    divider,
                    TextButton(
                      onPressed: busy ? null : _legacy,
                      child: Text(
                        slots.tier == SbModelTier.legacyFull
                            ? '处理旧完整模型（当前）'
                            : '处理旧完整模型',
                      ),
                    ),
                  ],
                ],
                if (!downloading &&
                    (_busy != null || (slots == null && _notice == null)))
                  const Padding(
                    padding: EdgeInsets.all(20),
                    child: LinearProgressIndicator(),
                  )
                else if (_notice != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                    child: Text(
                      _notice!,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: _error ? cs.error : cs.primary,
                      ),
                    ),
                  ),
                if (slots == null && _error)
                  TextButton(onPressed: _refresh, child: const Text('重试')),
              ],
            ),
          );
        }),
      ),
    );
  }
}

class _ModelRow extends StatelessWidget {
  const _ModelRow({
    required this.tier,
    required this.subtitle,
    required this.version,
    required this.selected,
    required this.menu,
    required this.onAction,
    required this.onTap,
  });

  final SbModelTier tier;
  final String subtitle;
  final String? version;
  final bool? selected;
  final List<_Action> menu;
  final ValueChanged<_Action>? onAction;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final active = selected == true;

    return Semantics(
      inMutuallyExclusiveGroup: selected != null,
      checked: selected,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 8, 0),
          child: Row(
            children: [
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 15),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tier.title,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: active ? cs.primary : cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        maxLines: tier == SbModelTier.custom ? 2 : null,
                        overflow: tier == SbModelTier.custom
                            ? TextOverflow.ellipsis
                            : null,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      if (version != null)
                        Text(
                          version!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (menu.isNotEmpty)
                GestureDetector(
                  onTap: onAction == null ? () {} : null,
                  child: PopupMenuButton<_Action>(
                    tooltip: '管理${tier.title}',
                    position: PopupMenuPosition.under,
                    enabled: onAction != null,
                    onSelected: onAction,
                    itemBuilder: (_) => [
                      for (final action in menu)
                        PopupMenuItem(value: action, child: Text(action.label)),
                    ],
                    icon: const Icon(Icons.more_horiz),
                  ),
                ),
              SizedBox.square(
                dimension: 48,
                child: Icon(
                  selected == null
                      ? Icons.download_outlined
                      : active
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  color: onTap == null
                      ? theme.disabledColor
                      : selected == null || active
                      ? cs.primary
                      : cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _LegacyAction {
  exportOld,
  exportCustom,
  adopt,
  discard;

  String label(bool existing) => switch (this) {
    exportOld => '导出旧完整模型',
    exportCustom => '导出自定义模型',
    adopt => existing ? '用旧完整模型替换自定义模型' : '迁入自定义模型',
    discard => existing ? '保留自定义模型并移除旧完整模型' : '移除旧完整模型',
  };
}

// null: dismissed, empty: system file picker, otherwise a validated URL.
class _CustomSource extends StatefulWidget {
  final bool replacing;
  const _CustomSource({required this.replacing});
  @override
  State<_CustomSource> createState() => _CustomSourceState();
}

class _CustomSourceState extends State<_CustomSource> {
  String _url = '';
  @override
  Widget build(BuildContext context) {
    final valid = SbCustomStore.validLink(_url);
    void submit() {
      if (valid) Navigator.pop(context, _url);
    }

    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      scrollable: true,
      title: const Text('自定义模型'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.replacing)
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: Text('只保留一个模型，替换前可先导出。'),
            ),
          TextField(
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: '模型下载链接',
              hintText: 'https://…',
              errorText: _url.isNotEmpty && !valid ? '请输入有效链接' : null,
            ),
            onChanged: (text) => setState(() => _url = text.trim()),
            onSubmitted: (_) => submit(),
          ),
          const SizedBox(height: 12),
          TextButton.icon(
            onPressed: () => Navigator.pop(context, ''),
            icon: const Icon(Icons.folder_zip_outlined),
            label: const Text('从本地导入压缩包'),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: valid ? submit : null, child: const Text('下载')),
      ],
    );
  }
}
