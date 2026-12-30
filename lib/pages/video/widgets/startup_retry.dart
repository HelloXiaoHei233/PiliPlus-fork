import 'package:material_ui/material_ui.dart';

class VideoStartupRetry extends StatelessWidget {
  const VideoStartupRetry({
    super.key,
    required this.loading,
    required this.onRetry,
    this.toolbar,
  });

  final bool loading;
  final VoidCallback onRetry;
  final Widget? toolbar;

  @override
  Widget build(BuildContext context) {
    final button = Center(
      child: loading
          ? const CircularProgressIndicator(
              color: Colors.white,
              semanticsLabel: '正在重新加载视频',
            )
          : FilledButton.tonalIcon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh),
              label: const Text('视频加载失败，点击重试'),
            ),
    );
    if (toolbar == null) return button;
    return Stack(
      fit: StackFit.expand,
      children: [
        button,
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: kToolbarHeight,
          child: toolbar!,
        ),
      ],
    );
  }
}
