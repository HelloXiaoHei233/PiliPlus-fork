import 'package:PiliPlus/services/multi_thread/range_downloader.dart'
    show CancelToken;
import 'package:PiliPlus/services/sponsor_block/sb_community.dart';
import 'package:PiliPlus/services/sponsor_block/sb_device.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

class CommunitySettings extends StatelessWidget {
  const CommunitySettings({super.key, required this.device});
  final SbDevice device;

  Future<void> _choose(BuildContext context) async {
    final mixed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('标记来源'),
        content: const Text(
          '本地没有匹配的标记时，可向所选社区服务器查询当前视频的 BV 号和分 P 信息。服务器能看到你的 IP，不会收到账号、进度或识别结果。无痕模式下仅使用本地。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('仅本地'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('本地与社区'),
          ),
        ],
      ),
    );
    if (mixed != null && mixed != device.mixed) await device.save(mixed: mixed);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: device,
    builder: (context, _) {
      final theme = Theme.of(context);
      final active = device.nodes.where((n) => n.enabled).toList();
      final local = !device.mixed;
      return Column(
        children: [
          ListTile(
            title: const Text('标记来源'),
            subtitle: Text(
              local
                  ? '不访问社区服务器'
                  : device.privateMode
                  ? '无痕模式下仅使用本地'
                  : '优先使用已有标记，社区只补缺',
            ),
            trailing: Text(
              local ? '仅本地' : '本地与社区',
              style: theme.textTheme.labelLarge?.copyWith(
                color: theme.colorScheme.primary,
              ),
            ),
            onTap: () => _choose(context),
          ),
          if (!local)
            ListTile(
              title: const Text('社区服务器'),
              subtitle: Text(
                active.isEmpty
                    ? '未启用服务器'
                    : active.map((n) => n.label).join('、'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => _Nodes(device: device)),
              ),
            ),
          if (device.manualUps.isNotEmpty)
            ListTile(
              title: const Text('仅提示的 UP 主'),
              trailing: Text('${device.manualUps.length} 位'),
              onTap: () => showDialog<void>(
                context: context,
                builder: (context) => AlertDialog(
                  title: const Text('仅提示的 UP 主'),
                  content: SizedBox(
                    width: 360,
                    child: ListenableBuilder(
                      listenable: device,
                      builder: (context, _) => ListView(
                        shrinkWrap: true,
                        children: [
                          for (final id in device.manualUps)
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              title: Text('UID $id'),
                              trailing: TextButton(
                                onPressed: () => device.save(
                                  manualUps: {...device.manualUps}..remove(id),
                                ),
                                child: const Text('移除'),
                              ),
                            ),
                          if (device.manualUps.isEmpty) const Text('暂无设置'),
                        ],
                      ),
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('完成'),
                    ),
                  ],
                ),
              ),
            ),
        ],
      );
    },
  );
}

class _Nodes extends StatefulWidget {
  const _Nodes({required this.device});
  final SbDevice device;
  @override
  State<_Nodes> createState() => _NodesState();
}

class _NodesState extends State<_Nodes> {
  SbDevice get device => widget.device;
  final _status = <String, String>{};
  CancelToken? _checking;

  @override
  void dispose() {
    _checking?.cancel();
    super.dispose();
  }

  Future<void> _probe(SbNode node) async {
    if (_checking != null || !device.allowed) return;
    final token = _checking = CancelToken();
    setState(() => _status[node.origin] = '检测中…');
    final ok = await device.client.ready(node, token);
    if (!mounted || !identical(token, _checking)) return;
    setState(() {
      _checking = null;
      _status[node.origin] = ok ? '服务就绪' : '未能确认就绪';
    });
  }

  Future<void> _edit([SbNode? current]) async {
    var address = current?.origin ?? '';
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) {
        String? error;
        return StatefulBuilder(
          builder: (ctx, update) => AlertDialog(
            title: Text(current == null ? '添加服务器' : '编辑服务器'),
            content: TextFormField(
              initialValue: address,
              autofocus: true,
              keyboardType: TextInputType.url,
              autocorrect: false,
              onChanged: (value) => address = value,
              decoration: InputDecoration(
                hintText: 'https://example.com',
                errorText: error,
                helperText: '仅填写 HTTPS 站点，不含路径或参数',
                helperMaxLines: 2,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final origin = SbNode.parse(address);
                  if (origin == null) {
                    update(() => error = '请输入有效的 HTTPS 站点');
                    return;
                  }
                  if (device.nodes.any(
                    (n) => n != current && n.origin == origin,
                  )) {
                    update(() => error = '该服务器已存在');
                    return;
                  }
                  Navigator.pop(ctx, origin);
                },
                child: const Text('保存'),
              ),
            ],
          ),
        );
      },
    );
    if (result == null || result == current?.origin || !mounted) return;
    final next = SbNode(result, enabled: false);
    await device.save(
      nodes: [
        for (final node in device.nodes) node == current ? next : node,
        if (current == null) next,
      ],
    );
  }

  Future<void> _toggle(SbNode node, bool value) async {
    if (value && device.nodes.where((s) => s.enabled).length >= 2) {
      SmartDialog.showToast('最多启用两个服务器，请先关闭一个');
      return;
    }
    if (value && node.origin != SbNode.primary) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('启用第三方服务器？'),
          content: Text(
            '查询时，${node.label} 会收到当前视频的 BV 号和分 P 信息。${node.trusted ? '' : '自定义服务器的标记只作手动提示。'}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('启用'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    await device.save(
      nodes: [
        for (final n in device.nodes)
          n == node ? SbNode(n.origin, enabled: value) : n,
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('社区服务器'),
      actions: [
        IconButton(
          tooltip: '添加服务器',
          icon: const Icon(Icons.add),
          onPressed: _edit,
        ),
      ],
    ),
    body: SafeArea(
      child: ListenableBuilder(
        listenable: device,
        builder: (context, _) {
          final cs = Theme.of(context).colorScheme;
          final active = device.nodes.where((n) => n.enabled).toList();
          return ListView(
            padding: const EdgeInsets.symmetric(vertical: 12),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 14),
                child: Text(
                  '按列表顺序查询，首选不可用时才使用备用。检测只检查服务是否就绪，不发送视频信息。',
                  style: Theme.of(context).textTheme.bodyMedium
                      ?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
              for (final n in device.nodes)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SwitchListTile(
                      title: Text(n.label),
                      subtitle: Text(
                        [
                          if (n.enabled) (n == active.first ? '首选' : '备用'),
                          n.origin == SbNode.primary
                              ? '官方主站'
                              : n.trusted
                              ? '社区镜像'
                              : '自定义 · 仅提示',
                          ?_status[n.origin],
                        ].join(' · '),
                      ),
                      value: n.enabled,
                      onChanged: (v) => _toggle(n, v),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(left: 12),
                      child: Wrap(
                        children: [
                          TextButton(
                            onPressed: _checking != null || !device.allowed
                                ? null
                                : () => _probe(n),
                            child: const Text('检测可用性'),
                          ),
                          if (!n.trusted) ...[
                            TextButton(
                              onPressed: () => _edit(n),
                              child: const Text('编辑'),
                            ),
                            TextButton(
                              onPressed: () => device.save(
                                nodes: [...device.nodes]..remove(n),
                              ),
                              child: Text(
                                '删除',
                                style: TextStyle(color: cs.error),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const Divider(height: 12),
                  ],
                ),
              if (active.isEmpty)
                const ListTile(title: Text('未启用服务器，将继续使用本地标记与当前识别设置')),
            ],
          );
        },
      ),
    ),
  );
}
