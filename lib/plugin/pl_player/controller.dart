import 'dart:async' show StreamController, StreamSubscription, Timer;
import 'dart:convert' show ascii, utf8;
import 'dart:io' show Platform;
import 'dart:math' show max, min;
import 'dart:ui' as ui;

import 'package:PiliPlus/common/assets.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/models/common/audio_normalization.dart';
import 'package:PiliPlus/models/common/super_resolution_type.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/user/danmaku_rule.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/video/video_shot/data.dart';
import 'package:PiliPlus/pages/danmaku/danmaku_model.dart';
import 'package:PiliPlus/pages/sponsor_block/block_mixin.dart';
import 'package:PiliPlus/services/sponsor_block/sb_scan_scheduler.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_status.dart';
import 'package:PiliPlus/plugin/pl_player/models/double_tap_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/duration.dart';
import 'package:PiliPlus/plugin/pl_player/models/fullscreen_mode.dart';
import 'package:PiliPlus/plugin/pl_player/models/heart_beat_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_repeat.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/plugin/pl_player/models/playback_output.dart';
import 'package:PiliPlus/plugin/pl_player/models/video_fit_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/vod_recovery.dart';
import 'package:PiliPlus/plugin/pl_player/models/vod_stall.dart';
import 'package:PiliPlus/plugin/pl_player/models/vod_startup.dart';
import 'package:PiliPlus/plugin/pl_player/utils/danmaku_options.dart';
import 'package:PiliPlus/plugin/pl_player/utils/fullscreen.dart';
import 'package:PiliPlus/plugin/pl_player/utils/vod_clocks.dart';
import 'package:PiliPlus/plugin/pl_player/utils/vod_trace.dart';
import 'package:PiliPlus/services/multi_thread_proxy.dart';
import 'package:PiliPlus/plugin/pl_player/widgets/screenshot_layout.dart';
import 'package:PiliPlus/services/service_locator.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/android/android_helper.dart';
import 'package:PiliPlus/utils/android/bindings.g.dart';
import 'package:PiliPlus/utils/asset_utils.dart';
import 'package:PiliPlus/utils/desktop/window_controller.dart';
import 'package:PiliPlus/utils/device_utils.dart';
import 'package:PiliPlus/utils/duration_utils.dart';
import 'package:PiliPlus/utils/extension/box_ext.dart';
import 'package:PiliPlus/utils/extension/native_geometry_ext.dart';
import 'package:PiliPlus/utils/extension/num_ext.dart';
import 'package:PiliPlus/utils/feed_back.dart';
import 'package:PiliPlus/utils/global_data.dart';
import 'package:PiliPlus/utils/image_utils.dart';
import 'package:PiliPlus/utils/ios/pip_helper.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:archive/archive.dart' show getCrc32;
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/services.dart'
    show DeviceOrientation, HapticFeedback, KeyDownEvent;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:native_device_orientation/native_device_orientation.dart';
import 'package:nativeapi/nativeapi.dart' as nativeapi show Size, Rectangle;
import 'package:path/path.dart' as path;
import 'package:screen_brightness_platform_interface/screen_brightness_platform_interface.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';

typedef PlayCallback = Future<void>? Function();
typedef PlayOwner = ({String tag, Type? type});

class PlPlayerController with BlockConfigMixin, AudioNormalizationMixin {
  Player? _videoPlayerController;
  VideoController? _videoController;

  static PlPlayerController? _instance;

  PlayerStatus playerStatus = .paused;

  final Rx<DataStatus> dataStatus = Rx(.none);

  Duration? seekToPos;
  bool hasToasted = false;
  final RxBool isSeeking = false.obs;

  final RxInt position = RxInt(0);
  final RxInt seekPosition = RxInt(0);
  int get progress =>
      isSeeking.value && hoverDx == null ? seekPosition.value : position.value;

  int get positionInMilliseconds =>
      videoPlayerController?.state.position.inMilliseconds ?? 0;

  final RxInt buffered = RxInt(0);

  final RxInt duration = RxInt(0);

  int durationInMilliseconds = 0;

  void updateDuration(Duration value) {
    duration.value = value.inSeconds;
    durationInMilliseconds = value.inMilliseconds;
  }

  int _playerCount = 0;

  late double lastPlaybackSpeed = 1.0;
  final RxDouble _playbackSpeed = Pref.playSpeedDefault.obs;
  late final RxDouble _longPressSpeed = Pref.longPressSpeedDefault.obs;

  final RxDouble volume = RxDouble(
    PlatformUtils.isDesktop ? Pref.desktopVolume : 1.0,
  );
  final setSystemBrightness = Pref.setSystemBrightness;

  final RxDouble brightness = (-1.0).obs;

  final RxBool showControls = false.obs;

  final RxBool showBrightnessStatus = false.obs;

  final RxBool longPressStatus = false.obs;

  final RxBool controlsLock = false.obs;

  final RxBool isFullScreen = false.obs;
  bool isLive = false;

  bool _isVertical = false;

  final Rx<VideoFitType> videoFit = Rx(.contain);

  late final RxBool continuePlayInBackground =
      Pref.continuePlayInBackground.obs;

  bool _autoPlay = false;

  // 记录历史记录
  int? _aid;
  String? _bvid;
  int? cid;
  int? _epid;
  int? _seasonId;
  int? _pgcType;
  VideoType _videoType = VideoType.ugc;
  int _heartDuration = 0;
  int? width;
  int? height;

  late final tryLook = !Accounts.get(AccountType.video).isLogin && Pref.p1080;

  late DataSource dataSource;

  Timer? _timer;

  Box setting = GStorage.setting;

  // final Durations durations;

  String get bvid => _bvid!;

  /// 视频播放速度
  double get playbackSpeed => _playbackSpeed.value;

  // 长按倍速
  double get longPressSpeed => _longPressSpeed.value;

  /// [videoPlayerController] instance of Player
  Player? get videoPlayerController => _videoPlayerController;

  /// [videoController] instance of Player
  VideoController? get videoController => _videoController;

  bool isMuted = false;

  /// 听视频
  late final RxBool onlyPlayAudio = false.obs;

  /// 镜像
  late final RxBool flipX = false.obs;

  late final RxBool flipY = false.obs;

  final RxBool isBuffering = true.obs;

  /// 全屏方向
  // ignore: unnecessary_getters_setters
  bool get isVertical => _isVertical;

  set isVertical(bool value) {
    _isVertical = value;
  }

  /// 弹幕开关
  late final RxBool enableShowDanmaku = Pref.enableShowDanmaku.obs;
  late final RxBool enableShowLiveDanmaku = Pref.enableShowLiveDanmaku.obs;
  RxBool get enableShowDanmakuAdaptive =>
      isLive ? enableShowLiveDanmaku : enableShowDanmaku;

  late final bool autoPiP = Pref.autoPiP;
  bool get isPipMode =>
      (Platform.isAndroid && AndroidHelper.isPipMode) ||
      (PlatformUtils.isDesktop && isDesktopPip);
  late bool isDesktopPip = false;
  late nativeapi.Rectangle _lastWindowBounds;
  static nativeapi.Rectangle? _lastPipBounds;

  nativeapi.Rectangle _adjustPipBounds(
    nativeapi.Rectangle lastRect,
    nativeapi.Size size,
    double aspectRatio,
  ) {
    final lastSize = lastRect.size;
    final lastOrientation = lastSize.orientation;
    final orientation = size.orientation;

    if (lastOrientation != orientation) {
      final double width, height;
      switch (orientation) {
        case .portrait:
          if (lastSize.width > size.height) {
            height = min(lastSize.width, _lastWindowBounds.size.height);
            width = height * aspectRatio;
          } else {
            height = size.height;
            width = size.width;
          }
        case .landscape:
          if (lastSize.height > size.width) {
            width = lastSize.height;
            height = width / aspectRatio;
          } else {
            height = size.height;
            width = size.width;
          }
      }

      return _lastPipBounds = nativeapi.Rectangle(
        x: lastRect.x,
        y: lastRect.y,
        width: width,
        height: height,
      );
    }
    return _lastPipBounds = nativeapi.Rectangle(
      x: lastRect.x,
      y: lastRect.y,
      width: lastSize.width,
      height: lastSize.width / aspectRatio,
    );
  }

  bool updatePipBounds(Window window) {
    if (isDesktopPip) {
      _lastPipBounds = window.bounds;
      return true;
    }
    return false;
  }

  late final showWindowTitleBar = Pref.showWindowTitleBar;
  late final RxBool isAlwaysOnTop = false.obs;
  void setAlwaysOnTop(bool value, {Window? window}) {
    window ??= WindowController.instance.window;
    if (window == null) return;

    isAlwaysOnTop.value = value;
    window.isAlwaysOnTop = value;
  }

  void exitDesktopPip() {
    final window = WindowController.instance.window;
    if (window == null) return;

    isDesktopPip = false;
    isFullScreen.value = false;
    if (showWindowTitleBar) window.titleBarStyle = .normal;
    window
      ..aspectRatio = 0
      ..minimumSize = DeviceUtils.desktopMinSize
      ..bounds = _lastWindowBounds;
    setAlwaysOnTop(false, window: window);
  }

  void enterDesktopPip() {
    final window = WindowController.instance.window;
    if (window == null) return;

    if (isFullScreen.value) return;

    isDesktopPip = true;
    isFullScreen.value = true;

    _lastWindowBounds = window.bounds;

    if (showWindowTitleBar) window.titleBarStyle = .hidden;

    const shortSide = 280.0;
    const minShortSide = 160.0;
    final nativeapi.Size size;
    final nativeapi.Size minimumSize;
    final state = videoPlayerController!.state;
    int width = state.width;
    int height = state.height;
    if (width == 0) width = this.width ?? 16;
    if (height == 0) height = this.height ?? 9;
    final aspectRatio = width / height;
    if (height > width) {
      size = nativeapi.Size(width: shortSide, height: shortSide / aspectRatio);
      minimumSize = nativeapi.Size(
        width: minShortSide,
        height: minShortSide / aspectRatio,
      );
    } else {
      size = nativeapi.Size(width: shortSide * aspectRatio, height: shortSide);
      minimumSize = nativeapi.Size(
        width: minShortSide * aspectRatio,
        height: minShortSide,
      );
    }

    window.minimumSize = minimumSize;
    setAlwaysOnTop(true, window: window);
    if (_lastPipBounds != null) {
      window.bounds = _adjustPipBounds(_lastPipBounds!, size, aspectRatio);
    } else {
      window.contentSize = size;
    }
    window.aspectRatio = aspectRatio;
  }

  void toggleDesktopPip() {
    if (isDesktopPip) {
      exitDesktopPip();
    } else {
      enterDesktopPip();
    }
  }

  late bool _isAutoEnterPip = false;
  bool get isAutoEnterPip => _isAutoEnterPip;

  static bool get _isCurrVideoPage {
    final routing = Get.routing;
    if (routing.route is! GetPageRoute) {
      return false;
    }
    return _isVideoPage(routing.current);
  }

  static bool _isVideoPage(String routeName) {
    return routeName == '/videoV' || routeName == '/liveRoom';
  }

  void enterPip({bool autoEnter = false}) {
    if (videoPlayerController case NativePlayer(:final state)) {
      if (Platform.isIOS) {
        if (videoController?.id.value case final textureId?) {
          IOSPipHelper.enter(
            textureId,
            width: state.width == 0 ? width : state.width,
            height: state.height == 0 ? height : state.height,
            autoEnter: autoEnter,
            state: _iosPipState(state),
          );
        }
        return;
      }
      PageUtils.enterPip(
        autoEnter: autoEnter,
        width: state.width == 0 ? width : state.width,
        height: state.height == 0 ? height : state.height,
        isLive: isLive,
        isPlaying: playerStatus.isPlaying,
      );
    }
  }

  void _disableAutoEnterPip() {
    if (_isAutoEnterPip) {
      if (Platform.isIOS) {
        IOSPipHelper.disableAutoEnter();
      } else {
        PiliAndroidHelper.disableAutoEnterPip();
      }
    }
  }

  Map<String, Object> _iosPipState(PlayerState state, [Duration? position]) {
    return {
      'isPlaying': playerStatus.isPlaying,
      'isBuffering': isBuffering.value,
      'isLive': isLive,
      'position': (position ?? state.position).inMilliseconds,
      'duration': durationInMilliseconds,
      'speed': state.rate,
    };
  }

  void _updateIOSPip([Duration? position]) {
    if (Platform.isIOS && IOSPipHelper.needsUpdate) {
      if (_videoPlayerController case final player?) {
        IOSPipHelper.update(_iosPipState(player.state, position));
      }
    }
  }

  // 弹幕相关配置
  late final enableTapDm = PlatformUtils.isMobile && Pref.enableTapDm;
  late final enableTwoFingerDoubleTapDm =
      PlatformUtils.isMobile && Pref.enableTwoFingerDoubleTapDm;
  late RuleFilter filters = Pref.danmakuFilterRule;
  // 关联弹幕控制器
  DanmakuController<DanmakuExtra>? danmakuController;
  bool showDanmaku = true;
  Set<int> dmState = <int>{};
  late final mergeDanmaku = Pref.mergeDanmaku;
  late final String midHash = getCrc32(
    ascii.encode(Accounts.main.mid.toString()),
    0,
  ).toRadixString(16);
  late final RxDouble danmakuOpacity = Pref.danmakuOpacity.obs;

  late List<double> speedList = Pref.speedList;
  late bool enableAutoLongPressSpeed = Pref.enableAutoLongPressSpeed;
  late final showControlDuration = Pref.enableLongShowControl
      ? const Duration(seconds: 30)
      : const Duration(seconds: 3);
  // 字幕
  late double subtitleFontScale = Pref.subtitleFontScale;
  late double subtitleFontScaleFS = Pref.subtitleFontScaleFS;
  late int subtitlePaddingH = Pref.subtitlePaddingH;
  int? tmpSubtitlePaddingB;
  late int subtitlePaddingB = Pref.subtitlePaddingB;
  late double subtitleBgOpacity = Pref.subtitleBgOpacity;
  final bool showVipDanmaku = Pref.showVipDanmaku; // loop unswitching
  late double subtitleStrokeWidth = Pref.subtitleStrokeWidth;
  late int subtitleFontWeight = Pref.subtitleFontWeight;

  // settings
  late final showFSActionItem = Pref.showFSActionItem;
  late final enableShrinkVideoSize = Pref.enableShrinkVideoSize;
  late final darkVideoPage = Pref.darkVideoPage;
  late final enableSlideVolumeBrightness = Pref.enableSlideVolumeBrightness;
  late final enableSlideFS = Pref.enableSlideFS;
  late final enableScrollVolume = Pref.enableScrollVolume;
  late final enableDragSubtitle = Pref.enableDragSubtitle;
  late final fastForBackwardInSeconds = Pref.fastForBackwardDuration;
  late final fastForBackwardDuration = Duration(
    seconds: fastForBackwardInSeconds,
  );

  late final horizontalSeasonPanel = Pref.horizontalSeasonPanel;
  late final preInitPlayer = Pref.preInitPlayer;
  late final showRelatedVideo = Pref.showRelatedVideo;
  late final showVideoReply = Pref.showVideoReply;
  late final showBangumiReply = Pref.showBangumiReply;
  late final reverseFromFirst = Pref.reverseFromFirst;
  late final horizontalPreview = Pref.horizontalPreview;
  late final showDmChart = Pref.showDmChart;
  late final showViewPoints = Pref.showViewPoints;
  late final showFsScreenshotBtn = Pref.showFsScreenshotBtn;
  late final showFsLockBtn = Pref.showFsLockBtn;
  late final keyboardControl = Pref.keyboardControl;
  late final uiScale = Pref.uiScale;

  late final bool autoEnterFullScreen = Pref.autoEnterFullScreen;
  late final bool autoExitFullscreen = Pref.autoExitFullscreen;
  late final bool autoPlayEnable = Pref.autoPlayEnable;
  late final bool enableVerticalExpand = Pref.enableVerticalExpand;
  late final bool pipNoDanmaku = Pref.pipNoDanmaku;

  late final bool tempPlayerConf = Pref.tempPlayerConf;

  late int? cacheVideoQa = PlatformUtils.isMobile || Platform.isLinux
      ? null
      : Pref.defaultVideoQa;
  late int cacheAudioQa = Pref.defaultAudioQa;
  bool enableHeart = true;
  late final String? hwdec = Pref.enableHA ? Pref.hardwareDecoding : null;

  late final progressType = Pref.btmProgressBehavior;
  late final enableQuickDouble = Pref.enableQuickDouble;
  late final fullScreenGestureReverse = Pref.fullScreenGestureReverse;

  late final isRelative = Pref.useRelativeSlide;
  late final offset = isRelative
      ? Pref.sliderDuration / 100
      : Pref.sliderDuration * 1000;

  num get sliderScale => isRelative ? durationInMilliseconds * offset : offset;

  // 播放顺序相关
  late PlayRepeat playRepeat = Pref.playRepeat;

  TextStyle get subTitleStyle => TextStyle(
    height: 1.5,
    fontSize:
        16 * (isFullScreen.value ? subtitleFontScaleFS : subtitleFontScale),
    letterSpacing: 0.1,
    wordSpacing: 0.1,
    color: Colors.white,
    fontWeight: FontWeight.values[subtitleFontWeight],
    backgroundColor: subtitleBgOpacity == 0
        ? null
        : Colors.black.withValues(alpha: subtitleBgOpacity),
  );

  late final Rx<SubtitleViewConfiguration> subtitleConfig = getSubConfig.obs;

  SubtitleViewConfiguration get getSubConfig {
    final subTitleStyle = this.subTitleStyle;
    return SubtitleViewConfiguration(
      style: subTitleStyle,
      strokeStyle: subtitleBgOpacity == 0
          ? subTitleStyle.copyWith(
              color: null,
              background: null,
              backgroundColor: null,
              foreground: Paint()
                ..color = Colors.black
                ..style = PaintingStyle.stroke
                ..strokeWidth = subtitleStrokeWidth,
            )
          : null,
      padding: EdgeInsets.only(
        left: subtitlePaddingH.toDouble(),
        right: subtitlePaddingH.toDouble(),
        bottom: subtitlePaddingB.toDouble(),
      ),
      textScaleFactor: 1,
    );
  }

  void updateSubtitleStyle() {
    subtitleConfig.value = getSubConfig;
  }

  void onUpdatePadding(EdgeInsets padding) {
    tmpSubtitlePaddingB = null;
    subtitlePaddingB = padding.bottom.round().clamp(0, 200);
    updateSubtitleStyle();
    putSubtitleSettings();
  }

  static PlPlayerController? get instance => _instance;

  static bool instanceExists() {
    return _instance != null;
  }

  static void setPlayCallBack(
    PlayCallback? playCallBack, {
    PlayOwner? playOwner,
    VoidCallback? onExternalPause,
  }) {
    _externalPause = onExternalPause;
    _playCallBack = playCallBack;
    _playOwner = playOwner;
  }

  static PlayOwner? _playOwner;
  static PlayOwner? get playOwner => _playOwner;
  static PlayCallback? _playCallBack;
  static VoidCallback? _externalPause;

  static Future<void>? playIfExists() {
    return _playCallBack?.call();
  }

  // try to get PlayerStatus
  static PlayerStatus? getPlayerStatusIfExists() {
    return _instance?.playerStatus;
  }

  static Future<void>? pauseIfExists({
    bool notify = true,
    bool isInterrupt = false,
  }) {
    final controller = _instance;
    if (controller == null) return null;
    if (notify) _externalPause?.call();
    if (controller.playerStatus.isPlaying ||
        (controller.pendingAutoPlay && controller._networkVideo) ||
        controller._startup.pending) {
      return controller.pause(notify: notify, isInterrupt: isInterrupt);
    }
    // A failed player is already paused while the page fetches a replacement.
    if (notify) {
      controller._pauseRevision++;
      controller._recovery.cancelRetry();
    }
    return null;
  }

  static Future<void>? seekToIfExists(Duration position) {
    return _instance?.seekTo(position);
  }

  static double? getVolumeIfExists() {
    return _instance?.volume.value;
  }

  static Future<void>? setVolumeIfExists(
    double volumeNew, {
    bool showIndicator = true,
  }) {
    return _instance?.setVolume(volumeNew, showIndicator: showIndicator);
  }

  Box video = GStorage.video;

  bool _visible = true;
  bool get visible => _visible;
  set visible(bool value) {
    if (_visible != value) _stall.interrupt();
    _visible = value;
  }

  DeviceOrientation? _orientation;
  late final checkIsAutoRotate = Platform.isAndroid && mode != .gravity;
  StreamSubscription<OrientationParams>? _orientationListener;

  void _stopOrientationListener() {
    _orientationListener?.cancel();
    _orientationListener = null;
  }

  void _onOrientationChanged(OrientationParams param) {
    _orientation = param.orientation;
    if (Platform.isIOS && !visible) return;
    if (controlsLock.value) return;
    final orientation = param.orientation;
    final isFullScreen = this.isFullScreen.value;
    if (checkIsAutoRotate &&
        param.isAutoRotate != true &&
        (!isFullScreen ||
            _isVertical ||
            orientation == .portraitUp ||
            orientation == .portraitDown)) {
      return;
    }
    switch (orientation) {
      case .portraitUp:
        if (!horizontalScreen && !_isVertical && isFullScreen) {
          if (!isManualFS) {
            triggerFullScreen(status: false, orientation: orientation);
          }
        } else {
          portraitUpMode();
        }
      case .portraitDown:
        if (!horizontalScreen) return;
        portraitDownMode();
      case .landscapeLeft:
        if (!horizontalScreen && !isFullScreen) {
          triggerFullScreen(orientation: orientation, isManualFS: false);
        } else {
          landscapeLeftMode();
        }
      case .landscapeRight:
        if (!horizontalScreen && !isFullScreen) {
          triggerFullScreen(orientation: orientation, isManualFS: false);
        } else {
          landscapeRightMode();
        }
    }
  }

  // 添加一个私有构造函数
  PlPlayerController._() {
    if (PlatformUtils.isMobile && !DeviceUtils.isChromeOS) {
      _orientationListener = NativeDeviceOrientationPlatform.instance
          .onOrientationChanged(
            checkIsAutoRotate: checkIsAutoRotate,
            angleDegrees: Platform.isAndroid ? Pref.angleDegrees : null,
          )
          .listen(_onOrientationChanged);
    }

    if (!Accounts.heartbeat.isLogin || Pref.historyPause) {
      enableHeart = false;
    }

    if (Platform.isAndroid && autoPiP) {
      if (DeviceUtils.sdkInt < 31) {
        final func = Runnable.implement($Runnable(run: _onUserLeaveHint));
        AndroidHelper$ToDart.onUserLeaveHint = func;
        func.release();
      } else {
        _isAutoEnterPip = true;
      }
    } else if (Platform.isIOS && autoPiP && IOSPipHelper.isAvailable) {
      _isAutoEnterPip = true;
    }
  }

  void _onUserLeaveHint() {
    if (playerStatus.isPlaying && _isCurrVideoPage) {
      enterPip();
    }
  }

  // 获取实例 传参
  static PlPlayerController getInstance({bool isLive = false}) {
    // 如果实例尚未创建，则创建一个新实例
    return (_instance ??= PlPlayerController._())
      ..isLive = isLive
      .._playerCount += 1;
  }

  Object? _setup;
  Future<void> Function(Duration?, bool?)? _onExpired;
  PlayOwner? _sourceOwner;
  PlayOwner? get sourceOwner => _sourceOwner;
  int? _reopening;
  bool get pendingAutoPlay =>
      (_processing || _reopening != null) && _autoPlay && _sourceOwner == _playOwner;
  bool Function()? _sourceCurrent;
  bool Function()? _pageShowing;
  final _recovery = VodRecovery();
  VodStartup get _startup => _recovery.startup;
  VodStall get _stall => _recovery.stall;
  final _stallClock = Stopwatch()..start();
  TrackDelivery? _delivery;
  int _lastFailures = 0;
  int _lastRepairs = 0;
  bool _reportedMissingClock = false;
  int _seekRevision = 0;
  int? _seeking;
  int _pauseRevision = 0;
  int get pauseRevision => _pauseRevision;
  // An interruption belongs to one open, not to the shared controller.
  Object get interruptionKey => (_setup, _timeline.source, _pauseRevision);
  late final _output = PlaybackOutput(hwdec: hwdec);
  ValueChanged<Duration>? _onStartupFailure;

  bool _ownsSource(int source) =>
      _playerCount > 0 &&
      _timeline.current(source) &&
      _sourceOwner == _playOwner &&
      (_sourceCurrent?.call() ?? true);

  bool get _networkVideo =>
      !isLive && dataSource is NetworkSource && !onlyPlayAudio.value;

  bool get _foregroundVideo =>
      _networkVideo && visible && (_pageShowing?.call() ?? true);

  bool get canSkipPosition =>
      !_processing && _reopening == null && !dataStatus.error &&
      !isSeeking.value && _seeking == null &&
      _timeline.pending?.userInitiated != true &&
      !(positionInMilliseconds == 0 && _timeline.suppressOpenReset);

  bool ownsPlaybackFor(String tag) =>
      _sourceOwner?.tag == tag && _ownsSource(_timeline.source);

  // A settings page only detaches the view. A video/live room can reuse the
  // same native player for *different* media, so player identity is not enough.
  int? loadedSourceFor(String tag) {
    final player = _videoPlayerController;
    if (isLive ||
        !dataStatus.loaded ||
        _processing ||
        _reopening != null ||
        _videoController == null ||
        player == null ||
        player.disposed ||
        !ownsPlaybackFor(tag) ||
        player.current.isEmpty ||
        _expired ||
        MultiThreadProxy.invalidated(dataSource.videoSource) ||
        MultiThreadProxy.invalidated(dataSource.audioSource)) {
      return null;
    }
    return _timeline.source;
  }

  Duration? pendingPositionFor(String tag) {
    if (!ownsPlaybackFor(tag)) return null;
    return _timeline.pending?.position ?? (_startup.pending ? _startup.start : null);
  }

  void _watchStartup(int source, Duration start, {bool retry = false}) {
    _startup.begin(
      source,
      start,
      enabled: _autoPlay && _networkVideo,
      retry: retry,
      readVideo: () {
        final player = _videoPlayerController;
        if (player == null ||
            player.disposed ||
            !_ownsSource(source) ||
            !_autoPlay ||
            !_networkVideo ||
            _processing ||
            _reopening != null ||
            isSeeking.value ||
            _seeking != null) {
          return null;
        }
        final times = readVideoTimes(player);
        return (
          reader: times?.reader,
          end: times?.end,
          delivered: _delivery?.startupBytes ?? 0,
        );
      },
      onExtended: () => _traceTrack(source, VodEvent.startupExtended),
      onTimeout: () {
        if (!_ownsSource(source) || !_autoPlay || !_networkVideo) return;
        _failStartup(source, _startup.start, VodEvent.timeout);
      },
    );
  }

  void setOnlyPlayAudio(
    bool enabled, {
    required void Function(Duration position, bool playing) reopen,
  }) {
    final player = _videoPlayerController;
    final source = _timeline.source;
    if (player == null ||
        isLive ||
        dataStatus.error ||
        !_ownsSource(source) ||
        _timeline.beforeOpen ||
        onlyPlayAudio.value == enabled) {
      return;
    }
    _recovery.stop();
    onlyPlayAudio.value = enabled;
    if (!enabled && player.state.tracks.video.length <= 2) {
      // Audio-only opens may have no video track. The new source owns its timer.
      reopen(resumePosition, _autoPlay && !playerStatus.isCompleted);
      return;
    }
    player.setProperty('file-local-options/vid', enabled ? 'no' : 'auto');
    if (!enabled && !playerStatus.isCompleted) {
      _watchStartup(source, resumePosition);
    }
  }

  void _failStartup(int source, Duration start, VodEvent reason) {
    _recovery.stop();
    _timeline.invalidate();
    dataStatus.value = .error;
    if (!_networkVideo) return;
    VodTrace.log(source, reason);
    if (_autoPlay) {
      _autoPlay = false;
      // A late successful open must not start behind the retry button.
      _videoPlayerController?.pause();
    }
    _onStartupFailure?.call(start);
  }

  Duration get resumePosition => _timeline.resumeAt(
    _videoPlayerController?.state.position ?? Duration.zero,
  );

  void _beginObservation(int source, {required bool automatic}) {
    _recovery.open(source, automatic: automatic);
    _seeking = null;
    _reportedMissingClock = false;
    _delivery = _networkVideo ? MultiThreadProxy.delivery(dataSource.videoSource) : null;
    _delivery?.beginOpen();
    _lastFailures = _delivery?.failures ?? 0;
    _lastRepairs = _delivery?.repairs ?? 0;
  }

  void _traceTrack(int source, VodEvent event, {int? lagMs}) {
    if (!VodTrace.enabled) return;
    VodTrace.log(
      source,
      event,
      track: VodTrack.video,
      idleMs: _delivery?.idleMs,
      failures: _delivery?.failures,
      repairs: _delivery?.repairs,
      lagMs: lagMs,
    );
  }

  // Stream errors can arrive a long time before the user reaches the gap.
  // Only sample the native demux state after an error, never on every frame.
  void _checkVideoTrack(int source, Player player, Duration sample) {
    final delivery = _delivery;
    if (delivery != null) {
      if (_lastRepairs != delivery.repairs) {
        _lastRepairs = delivery.repairs;
        _traceTrack(source, VodEvent.gapRepair);
      }
      if (_lastFailures != delivery.failures) {
        _lastFailures = delivery.failures;
        _stall.deliveryFailed(source);
        _traceTrack(source, VodEvent.trackError);
      }
    }
    if (!_stall.suspect || !_startup.confirmed(source)) return;
    final state = player.state;
    final eligible = _ownsSource(source) &&
        _foregroundVideo &&
        dataSource.audioSource?.isNotEmpty == true &&
        _autoPlay && !_processing && _reopening == null &&
        !isSeeking.value && _seeking == null && _timeline.pending == null &&
        state.playing && !state.completed && !state.buffering &&
        (state.videoParams.dw ?? 0) > 0 && (state.videoParams.dh ?? 0) > 0;
    VodClocks? clocks;
    final action = _stall.observe(
      source: source,
      now: _stallClock.elapsed,
      position: sample,
      duration: state.duration,
      eligible: eligible,
      delivered: delivery?.bytes ?? 0,
      read: () {
        clocks = readVodClocks(player);
        if (clocks == null && !_reportedMissingClock) {
          _reportedMissingClock = true;
          _traceTrack(source, VodEvent.clockUnavailable);
        }
        return clocks;
      },
    );
    if (action == null) return;
    final lag = ((clocks!.audio - clocks!.videoEnd) * 1000).round();
    final start = resumePosition;
    final decision = _recovery.decide(
      source,
      confirmedStall: action,
      expired: _expired,
      reusable: player.current.isNotEmpty &&
          !MultiThreadProxy.invalidated(dataSource.videoSource) &&
          !MultiThreadProxy.invalidated(dataSource.audioSource),
    );
    if (decision == VodAction.reopen) {
      _traceTrack(source, VodEvent.stallReopen, lagMs: lag);
      _refreshAt(player, player.current.last.copyWith(start: start), start, true);
    } else {
      // Never loop on a second failure or keep opening a known stale URL.
      _traceTrack(source, VodEvent.stallManual, lagMs: lag);
      _failStartup(source, start, VodEvent.failed);
    }
  }
  bool _processing = false;
  bool get processing => _processing;

  // offline
  bool get isFileSource => dataSource is FileSource;

  // 初始化资源
  Future<void> setDataSource(
    DataSource dataSource, {
    bool isLive = false,
    bool autoplay = true,
    // 初始化播放位置
    Duration? seekTo,
    // 初始化播放速度
    double speed = 1.0,
    int? width,
    int? height,
    Duration? duration,
    // 方向
    bool? isVertical,
    // 记录历史记录
    int? aid,
    String? bvid,
    int? cid,
    int? epid,
    int? seasonId,
    int? pgcType,
    VideoType? videoType,
    VoidCallback? onInit,
    Volume? volume,
    bool autoFullScreenFlag = false,
    int? rotate,
    Future<void> Function(Duration?, bool?)? onExpired,
    ValueChanged<Duration>? onStartupFailure,
    bool Function()? isCurrent,
    bool Function()? pageShowing,
  }) async {
    if (_playerCount == 0) return;
    final owner = _sourceOwner = _playOwner;
    _sourceCurrent = isCurrent;
    _pageShowing = pageShowing;
    _onExpired = onExpired;
    _onStartupFailure = onStartupFailure;
    final setup = _setup = Object();
    final source = _timeline.beginOpen(
      seekTo ?? Duration.zero,
      positionInMilliseconds,
    );
    bool current() =>
        identical(setup, _setup) &&
        _timeline.current(source) &&
        owner == _playOwner &&
        (isCurrent?.call() ?? true);
    try {
      _processing = true;
      this.isLive = isLive;
      _videoType = videoType ?? VideoType.ugc;
      this.width = width;
      this.height = height;
      this.dataSource = dataSource;
      _autoPlay = autoplay;
      _reopening = null;
      _beginObservation(source, automatic: false);
      // 初始化数据加载状态
      dataStatus.value = DataStatus.loading;
      _watchStartup(source, seekTo ?? Duration.zero);
      // 初始化全屏方向
      _isVertical = isVertical ?? false;
      _aid = aid;
      _bvid = bvid;
      this.cid = cid;
      _seeks.add(_timeline.pending!);
      _epid = epid;
      _seasonId = seasonId;
      _pgcType = pgcType;

      if (showSeekPreview) {
        _clearPreview();
      }
      cancelLongPressTimer();
      if (_videoPlayerController != null &&
          _videoPlayerController!.state.playing) {
        await pause(notify: false);
      }

      if (_playerCount == 0) {
        return;
      }
      if (!current()) return;
      // 配置Player 音轨、字幕等等
      await _createVideoController(
        dataSource,
        seekTo,
        volume,
        rotate,
        source,
        current,
      );

      if (_playerCount == 0) {
        _removeListeners();
        _videoPlayerController?.dispose();
        _videoPlayerController = null;
        _videoController = null;
        return;
      }

      if (!current()) return;
      _observeOpenedSource(source, _videoPlayerController!);
      updateDuration(duration ?? _videoPlayerController!.state.duration);
      position.value = buffered.value = seekTo?.inSeconds ?? 0;

      dataStatus.value = .loaded;

      if (autoFullScreenFlag && autoEnterFullScreen) {
        triggerFullScreen(status: true);
      }

      await _initializePlayer(current);
      if (current()) onInit?.call();
    } catch (err, stackTrace) {
      if (!current()) return;
      _failStartup(source, seekTo ?? Duration.zero, VodEvent.failed);
      if (kDebugMode) {
        debugPrint(stackTrace.toString());
        debugPrint('plPlayer err:  $err');
      }
    } finally {
      if (identical(setup, _setup)) _processing = false;
    }
  }

  String? shadersDirPath;
  Future<String> get copyShadersToExternalDirectory async {
    if (shadersDirPath != null) {
      return shadersDirPath!;
    }

    return shadersDirPath = await AssetUtils.getOrCopy(
      'assets/shaders',
      Assets.mpvAnime4KShaders.followedBy(Assets.mpvAnime4KShadersLite),
      path.join(appSupportDirPath, 'anime_shaders'),
    );
  }

  late final isAnim = _pgcType == 1 || _pgcType == 4;
  late final Rx<SuperResolutionType> superResolutionType =
      (isAnim ? Pref.superResolutionType : SuperResolutionType.disable).obs;
  Future<void> setShader([SuperResolutionType? type, NativePlayer? pp]) async {
    if (type == null) {
      type = superResolutionType.value;
    } else {
      superResolutionType.value = type;
      if (isAnim && !tempPlayerConf) {
        setting.put(SettingBoxKey.superResolutionType, type.index);
      }
    }
    pp ??= _videoPlayerController!;
    switch (type) {
      case SuperResolutionType.disable:
        return pp.command(const ['change-list', 'glsl-shaders', 'clr', '']);
      case SuperResolutionType.efficiency:
        return pp.command([
          'change-list',
          'glsl-shaders',
          'set',
          PathUtils.buildShadersAbsolutePath(
            await copyShadersToExternalDirectory,
            Assets.mpvAnime4KShadersLite,
          ),
        ]);
      case SuperResolutionType.quality:
        return pp.command([
          'change-list',
          'glsl-shaders',
          'set',
          PathUtils.buildShadersAbsolutePath(
            await copyShadersToExternalDirectory,
            Assets.mpvAnime4KShaders,
          ),
        ]);
    }
  }

  Future<void>? _creatingPlayer;

  // Fast route changes can start a second setup before native creation ends.
  // Share only the player; each caller still has to own its media before open.
  Future<void> _preparePlayer() async {
    final player = await _initPlayer();
    if (_playerCount == 0) {
      _removeListeners();
      player.dispose();
      _videoController = null;
      return;
    }
    _videoPlayerController = player;
    if (isAnim && superResolutionType.value != .disable) await setShader();
  }

  Future<Player> _initPlayer() async {
    assert(_videoPlayerController == null);
    final opt = {
      'video-sync': Pref.videoSync,
      if (Platform.isAndroid) 'ao': Pref.audioOutput,
    };
    final autosync = Pref.autosync;
    if (autosync != '0') {
      opt['autosync'] = autosync;
    }

    final player = await Player.create(
      configuration: PlayerConfiguration(
        logLevel: kDebugMode ? .warn : .error,
        options: opt,
      ),
    );

    // >100% 的音量走 af 增益+限幅，避免直接放大 mpv volume 导致削波
    await setVolumeCapped(
      player,
      PlatformUtils.isMobile ? Pref.playerVolume / 100 : volume.value,
    );

    assert(_videoController == null);

    if (Platform.isAndroid) {
      player.onLoadHooks.add(() {
        _output.onLoad(
          player.current.lastOrNull,
          () => player.getProperty('path'),
        );
        if (VodTrace.enabled && _networkVideo) {
          VodTrace.log(
            _timeline.source,
            VodEvent.surface,
            deferred: _output.androidAttachSurfaceAfterVideoParameters,
          );
        }
      });
    }
    _videoController = await VideoController.create(
      player,
      configuration: _output,
    );

    if (Platform.isAndroid) {
      // Avoid sizing the surface using mpv's idle window between media loads.
      player.setProperty('force-window', 'no');
    }

    player.setMediaHeader(userAgent: BrowserUa.pc, referer: HttpString.baseUrl);

    _startListeners(player);

    return player;
  }

  late final buffer = Pref.initBuffer(_playbackSpeed.value);
  late final liveBuffer = Pref.initLiveBuffer();

  void _prepareOutput(Media media) {
    final source = dataSource;
    final video = Platform.isAndroid &&
        !isLive &&
        !onlyPlayAudio.value &&
        !(source is FileSource && source.audioOnly);
    final previous = video ? _videoController?.rect.value : null;
    _output.prepare(
      media: media,
      pausedVideo: !_autoPlay,
      hasTexture: previous?.isEmpty == false,
      // Cache metadata may only have a 1x1 placeholder. Keep the existing
      // paused-frame policy for local files, not the network resize heuristic.
      previous: source is NetworkSource ? previous : null,
      width: width,
      height: height,
    );
  }

  // 配置播放器
  Future<void> _createVideoController(
    DataSource dataSource,
    Duration? seekTo,
    Volume? volume,
    int? rotate,
    int source,
    bool Function() current,
  ) async {
    isBuffering.value = false;
    _heartDuration = 0;
    danmakuController?.clear();

    if (_videoPlayerController == null) {
      await (_creatingPlayer ??= _preparePlayer().whenComplete(
        () => _creatingPlayer = null,
      ));
    }
    final player = _videoPlayerController;
    if (player == null || !current()) return;

    final Map<String, String> extras = {
      if (dataSource is FileSource)
        'cache': 'no'
      else if (isLive)
        ...liveBuffer
      else
        ...buffer,
      'video-rotate': ?rotate?.toString(),
    };

    String video = dataSource.videoSource;
    if (dataSource.audioSource case final audio? when (audio.isNotEmpty)) {
      if (onlyPlayAudio.value) {
        video = audio;
      } else {
        // dely_open need provide length
        video =
            ('edl://'
            '!no_chapters;'
            // '!delay_open,media_type=video;'
            '%${isFileSource ? utf8.encode(video).length : video.length}%$video;'
            '!new_stream;!no_chapters;'
            // '!delay_open,media_type=audio;'
            '%${isFileSource ? utf8.encode(audio).length : audio.length}%$audio');
      }
      audioFilterExtras(volume, map: extras);
    }

    if (!current()) return;
    assert(!isLive || seekTo == null);
    final media = Media(
      video,
      start: seekTo,
      extras: extras.isEmpty ? null : extras,
    );
    _prepareOutput(media);
    if (VodTrace.enabled && _networkVideo) {
      VodTrace.log(
        source,
        VodEvent.open,
        videoProxy: MultiThreadProxy.status(dataSource.videoSource) != null,
        audioProxy: MultiThreadProxy.status(dataSource.audioSource) != null,
      );
    }
    _timeline.startingPlayerOpen(source);
    await player.open(media, play: false);
  }

  bool get _expired =>
      _onExpired != null &&
      (MultiThreadProxy.expired(dataSource.videoSource) ||
          MultiThreadProxy.expired(dataSource.audioSource));

  Future<void>? refreshPlayer({bool automatic = false}) {
    if (_sourceOwner != _playOwner ||
        dataSource is FileSource ||
        ((_processing || _reopening != null || dataStatus.error) && _networkVideo) ||
        _timeline.beforeOpen) {
      return null;
    }
    final source = _timeline.source;
    final expired = _expired;
    final player = _videoPlayerController;
    final media = !expired && (isLive || (_sourceCurrent?.call() ?? true))
        ? player?.current.lastOrNull
        : null;
    switch (_recovery.decide(
      source,
      automatic: automatic && _networkVideo,
      expired: expired,
      reusable: media != null,
    )) {
      case .wait:
        return null;
      case .renew:
        _startup.cancel();
        VodTrace.log(source, VodEvent.renew);
        return _onExpired!(null, null);
      case .manual:
        _failStartup(source, resumePosition, VodEvent.stallManual);
        return null;
      case .reopen:
        if (player == null || media == null) return null;
        if (isLive) return player.open(media, play: true);
        final start = _startup.pending ? _startup.start : resumePosition;
        return _refreshAt(player, media.copyWith(start: start), start, automatic);
    }
  }

  Future<void> _refreshAt(
    Player player,
    Media media,
    Duration start,
    bool automatic,
  ) async {
    final source = _timeline.beginOpen(start, positionInMilliseconds);
    _seeks.add(_timeline.pending!);
    _autoPlay = true;
    _reopening = source;
    _beginObservation(source, automatic: automatic);
    _watchStartup(source, start, retry: automatic);
    _prepareOutput(media);
    VodTrace.log(source, VodEvent.retry);
    try {
      _timeline.startingPlayerOpen(source);
      await player.open(media, play: false);
      if (!_ownsSource(source)) return;
      _observeOpenedSource(source, player);
      if (_autoPlay) await player.play();
    } catch (error) {
      if (!_ownsSource(source)) return;
      _failStartup(source, start, VodEvent.failed);
      if (kDebugMode) debugPrint('Video retry failed: ${error.runtimeType}');
    } finally {
      if (_reopening == source) _reopening = null;
    }
  }

  // 开始播放
  Future<void> _initializePlayer(bool Function() current) async {
    if (_instance == null) return;
    // 设置倍速
    if (_videoPlayerController != null) {
      final speed = isLive ? 1.0 : playbackSpeed;
      if (_videoPlayerController!.state.rate != speed) {
        await setPlaybackSpeed(speed);
      }
    }
    if (!current()) return;
    _initVideoFit();

    // An external pause while open was pending cancels autoplay.
    if (_autoPlay && current()) {
      playIfExists();
    }
  }

  List<StreamSubscription>? _subscriptions;
  final Set<ValueChanged<Duration>> _positionListeners = {};
  final Set<ValueChanged<PlayerStatus>> _statusListeners = {};

  Timer? _wakeLockTimer;

  void _startWakeLockTimer() {
    _wakeLockTimer?.cancel();
    _wakeLockTimer = Timer(
      const Duration(milliseconds: 500),
      _stopWakeLock,
    );
  }

  void _stopWakeLockTimer() {
    _wakeLockTimer?.cancel();
    _wakeLockTimer = null;
  }

  void _stopWakeLock() {
    WakelockPlus.disable();
    _updatePlaybackState(debugLabel: 'onVideoPaused');
  }

  void _updatePlaybackState({Duration? position, String? debugLabel}) {
    videoPlayerServiceHandler?.onUpdateState(
      playerStatus,
      isBuffering.value,
      isLive,
      position: position ?? _videoPlayerController!.state.position,
      speed: playbackSpeed,
      debugLabel: debugLabel,
    );
    _updateIOSPip(position);
  }

  /// 播放事件监听
  void _startListeners(NativePlayer player) {
    assert(_subscriptions == null);
    final stream = player.stream;
    _subscriptions = [
      /// playing
      stream.playing.listen((bool playing) {
        if (playing) {
          playerStatus = .playing;
          _stopWakeLockTimer();
          _updatePlaybackState();
          WakelockPlus.enable();

          if (_isAutoEnterPip) {
            if (_isCurrVideoPage) {
              enterPip(autoEnter: true);
            } else {
              _disableAutoEnterPip();
            }
          }
        } else {
          playerStatus = .paused;
          _startWakeLockTimer();
          _disableAutoEnterPip();
          _updateIOSPip();
        }

        for (final element in _statusListeners) {
          element(playing ? .playing : .paused);
        }

        final seconds = videoPlayerController!.state.position.inSeconds;
        if (seconds != 0) {
          makeHeartBeat(seconds, type: .status);
        }
      }),

      ///completed
      stream.completed.listen((bool completed) {
        if (completed) {
          _stall.interrupt();
          if (player.state.completed && !_timeline.beforeOpen) _startup.cancel();
          playerStatus = .completed;
          _startWakeLockTimer();

          for (final element in _statusListeners) {
            element(.completed);
          }

          makeHeartBeat(-1, type: .completed);
        }
      }),

      /// position
      stream.position.listen((Duration position) {
        if (position == Duration.zero && _timeline.suppressOpenReset) return;
        final posInSeconds = position.inSeconds;

        if (posInSeconds != this.position.value) {
          if (posInSeconds == 0 && playerStatus.isPlaying) {
            _updatePlaybackState(position: position);
          }

          this.position.value = posInSeconds;

          makeHeartBeat(posInSeconds);
        }

        for (final element in _positionListeners) {
          element(position);
        }
      }),
      stream.duration.listen((Duration duration) {
        if (duration == Duration.zero && _timeline.suppressOpenReset) return;
        updateDuration(duration);
        _updateIOSPip();
      }),
      stream.buffer.listen((Duration buffer) {
        buffered.value = buffer.inSeconds;
      }),
      stream.buffering.listen((bool buffering) {
        isBuffering.value = buffering;
        if (!playerStatus.isCompleted) {
          _stopWakeLockTimer();
          _updatePlaybackState();
        }
      }),
      if (VodTrace.enabled)
        stream.videoParams.listen((params) {
          if (_networkVideo && (params.dw ?? 0) > 0 && (params.dh ?? 0) > 0) {
            VodTrace.log(
              _timeline.source,
              VodEvent.output,
              width: params.dw,
              height: params.dh,
            );
          }
        }),
      if (kDebugMode)
        stream.log.listen(((PlayerLog log) {
          if (log.level == 'error' || log.level == 'fatal') {
            Utils.reportError(
              '${log.level}: ${log.prefix}: ${log.text}\n${player.state.playlist}',
              null,
            );
          } else {
            debugPrint(log.toString());
          }
        })),
      stream.error.listen((String event) {
        final source = _timeline.source;
        if (dataSource is FileSource &&
            event.startsWith("Failed to open file")) {
          return;
        }
        if (isLive) {
          if (event.startsWith('tcp: ffurl_read returned ') ||
              event.startsWith("Failed to open https://") ||
              event.startsWith("Can not open external file https://")) {
            Timer(const Duration(milliseconds: 3000), () {
              if (_timeline.current(source) &&
                  _sourceOwner == _playOwner &&
                  _autoPlay) {
                refreshPlayer();
              }
            });
          }
          return;
        }
        if (_networkVideo && _stall.signal(source, event)) {
          VodTrace.log(source, VodEvent.trackError, track: VodTrack.unknown);
        }
        if (VodRecovery.isStreamError(
          event,
          proxyActive: MultiThreadProxy.isRunning,
        )) {
          if (VodTrace.enabled) {
            final audio = dataSource.audioSource;
            VodTrace.log(
              source,
              event.startsWith('tcp:') ? VodEvent.readError : VodEvent.openError,
              track: audio != null && audio.isNotEmpty && event.contains(audio)
                  ? VodTrack.audio
                  : event.contains(dataSource.videoSource)
                  ? VodTrack.video
                  : VodTrack.unknown,
            );
          }
          _recovery.schedule(
            source,
            video: _networkVideo,
            now: _stallClock.elapsed,
            retry: () {
              if (!_ownsSource(source) || !_autoPlay) return;
              if (_networkVideo &&
                  (!_foregroundVideo || isSeeking.value ||
                      _seeking != null || _reopening != null)) {
                return;
              }
              if (!_expired &&
                  !(isBuffering.value && (buffered.value == 0 || _startup.pending))) {
                return;
              }
              if (refreshPlayer(automatic: true) != null) {
                SmartDialog.showToast(
                  '视频链接打开失败，重试中',
                  displayTime: const Duration(milliseconds: 500),
                );
              }
            },
          );
        } else if (event.startsWith('Could not open codec')) {
          SmartDialog.showToast('无法加载解码器, $event，可能会切换至软解');
        } else if (!onlyPlayAudio.value) {
          if (event.startsWith("error running") ||
              event.startsWith("Failed to open .") ||
              event.startsWith("Cannot open") ||
              event.startsWith("Can not open")) {
            return;
          }
          if (!kDebugMode) {
            Utils.reportError('$event\n${player.state.playlist}');
          }
          // SmartDialog.showToast('视频加载错误, $event');
        }
      }),
    ];
  }

  /// 移除事件监听
  void _removeListeners() {
    _subscriptions?.forEach((e) => e.cancel());
    _subscriptions?.clear();
    _subscriptions = null;
  }

  final _seeks = StreamController<SbSeekTarget>.broadcast(sync: true);
  final _timeline = SbSeekTimeline();
  StreamSubscription<Duration>? _scanPositions;

  void _observeOpenedSource(int source, Player player) {
    _scanPositions?.cancel();
    _timeline.opened(source);
    // Do not reuse the UI listener: it also receives queued old-source events.
    _scanPositions = player.stream.position.listen(
      (sample) {
        _timeline.observe(source, sample.inMilliseconds);
        if (!_timeline.current(source)) return;
        if (!_startup.pending) {
          _checkVideoTrack(source, player, sample);
          return;
        }
        final state = player.state;
        if (_startup.observe(
          source,
          sample,
          hasVideo: state.playing &&
              !state.buffering &&
              (state.videoParams.dw ?? 0) > 0 &&
              (state.videoParams.dh ?? 0) > 0,
        )) {
          _delivery?.finishOpen();
          VodTrace.log(source, VodEvent.progress);
        }
      },
    );
  }

  @override
  int? nativePositionFor(String bvid, int cid) =>
      _bvid == bvid && this.cid == cid ? positionInMilliseconds : null;

  @override
  SbSeekTarget? initialSeekFor(String bvid, int cid) =>
      _bvid == bvid && this.cid == cid ? _timeline.pending : null;

  @override
  Stream<SbSeekTarget> seeksFor(String bvid, int cid) =>
      _seeks.stream.where((_) => _bvid == bvid && this.cid == cid);

  /// 跳转至指定位置。只通知最后一次成功提交的落点，不跟随拖动预览。
  Future<void> seekTo(Duration position, {bool requireCommit = false, bool userInitiated = true}) async {
    final player = _videoPlayerController;
    if (_playerCount == 0 || player == null || player.disposed) {
      if (requireCommit) throw StateError('播放器尚未就绪');
      return;
    }
    final request = _timeline.request();
    final origin = positionInMilliseconds;
    final seek = _seeking = ++_seekRevision;
    _recovery.cancelRetry();
    _stall.interrupt();

    _heartDuration = position.inSeconds;

    danmakuController?.clear();
    try {
      await player.seek(position);
      final target = player == _videoPlayerController
          ? _timeline.commit(request, position, origin, userInitiated:userInitiated)
          : null;
      if (target == null) {
        if (requireCommit) throw StateError('跳转目标已变更');
        return;
      }
      _startup.seek(
        request.$1,
        position,
        landingPending: () => !target.confirmed && !target.expired,
      );
      _seeks.add(target);
      _updateIOSPip(position);
    } catch (e) {
      if (requireCommit) rethrow;
      if (kDebugMode) debugPrint('seek failed: $e');
    } finally {
      if (_seeking == seek) _seeking = null;
    }
  }

  /// 设置倍速
  Future<void> setPlaybackSpeed(double speed) async {
    lastPlaybackSpeed = playbackSpeed;

    if (speed == _videoPlayerController?.state.rate) return;

    await _videoPlayerController?.setRate(speed);
    if (!isLive) _playbackSpeed.value = speed;
    _updatePlaybackState();
    if (danmakuController != null) {
      try {
        danmakuController?.updateOption(
          danmakuController!.option.copyWith(
            duration: DanmakuOptions.danmakuDuration / speed,
            staticDuration: DanmakuOptions.danmakuStaticDuration / speed,
          ),
        );
      } catch (_) {}
    }
  }

  /// 播放视频
  Future<void> play({bool repeat = false, bool hideControls = true}) async {
    if (_playerCount == 0 || _playOwner == null || _sourceOwner != _playOwner) {
      return;
    }
    if (dataStatus.error && _networkVideo) return;
    if (!_processing && _expired) {
      return _onExpired!(repeat ? Duration.zero : null, true);
    }
    _autoPlay = true;
    // Pre-initialized media can be opened paused until the user presses play.
    if (!_startup.pending &&
        _networkVideo &&
        !_startup.confirmed(_timeline.source)) {
      _watchStartup(_timeline.source, resumePosition);
    }
    // 播放时自动隐藏控制条
    if (hideControls) controls = false;
    // During pre-init the native instance may still hold the previous file.
    // _initializePlayer consumes the intent once this open is ready.
    if (_processing && dataStatus.loading && !isLive) return;
    final player = _videoPlayerController;
    if (player == null || player.disposed) return;
    final source = _timeline.source;
    if (repeat) {
      await seekTo(Duration.zero, userInitiated:false);
      // A different episode can reuse the same native player during seek.
      if (!_autoPlay ||
          !_ownsSource(source) ||
          player != _videoPlayerController ||
          player.disposed) {
        return;
      }
    }

    await player.play();
    if (!_autoPlay || !_timeline.current(source) || player.disposed) return;

    audioSessionHandler?.setActive(true);

    playerStatus = .playing;
  }

  /// 暂停播放
  Future<void> pause({bool notify = true, bool isInterrupt = false}) async {
    if (notify) {
      _pauseRevision++;
      if (_startup.pending) VodTrace.log(_timeline.source, VodEvent.pause);
      _recovery.stop();
      _autoPlay = false;
    }
    await _videoPlayerController?.pause();
    playerStatus = .paused;

    // 主动暂停时让出音频焦点
    if (!isInterrupt) {
      audioSessionHandler?.setActive(false);
    }
  }

  bool tripling = false;

  /// 隐藏控制条
  void hideTaskControls() {
    _timer?.cancel();
    _timer = Timer(showControlDuration, () {
      if (!isSeeking.value && !tripling && hoverDx == null) {
        controls = false;
      }
      _timer = null;
    });
  }

  void onSeekStart(int seekFrom) {
    seekPosition.value = seekFrom;
    isSeeking.value = true;
  }

  void onSeekEnd() {
    hidePreviewIfNeeded();
    hasToasted = false;
    isSeeking.value = false;
    hideTaskControls();
  }

  final RxBool volumeIndicator = false.obs;
  Timer? volumeTimer;
  bool volumeInterceptEventStream = false;

  final double maxVolume = PlatformUtils.isDesktop ? Pref.maxVolume : 1.0;
  Future<void> setVolume(double volume, {bool showIndicator = true}) async {
    if (this.volume.value != volume) {
      this.volume.value = volume;
      try {
        if (PlatformUtils.isDesktop) {
          await setVolumeCapped(_videoPlayerController, volume);
        } else {
          FlutterVolumeController.updateShowSystemUI(false);
          await FlutterVolumeController.setVolume(volume);
        }
      } catch (err) {
        if (kDebugMode) debugPrint(err.toString());
      }
    }
    if (showIndicator) {
      volumeIndicator.value = true;
    }
    volumeInterceptEventStream = true;
    volumeTimer?.cancel();
    volumeTimer = Timer(const Duration(milliseconds: 200), () {
      volumeIndicator.value = false;
      volumeInterceptEventStream = false;
      if (PlatformUtils.isDesktop) {
        setting.put(SettingBoxKey.desktopVolume, volume.toPrecision(3));
      }
    });
  }

  /// Toggle Change the videofit accordingly
  void toggleVideoFit(VideoFitType value) {
    _prefFit = videoFit.value = value;
    video.put(VideoBoxKey.cacheVideoFit, value.index);
  }

  /// 读取fit
  var _prefFit = VideoFitType.values[Pref.cacheVideoFit];
  void _initVideoFit() {
    if (_prefFit == .fill && _isVertical) {
      videoFit.value = .contain;
    } else {
      videoFit.value = _prefFit;
    }
  }

  /// 设置后台播放
  void setBackgroundPlay(bool val) {
    videoPlayerServiceHandler?.enableBackgroundPlay = val;
    if (!tempPlayerConf) {
      setting.put(SettingBoxKey.enableBackgroundPlay, val);
    }
  }

  set controls(bool visible) {
    showControls.value = visible;
    _timer?.cancel();
    if (visible) {
      hideTaskControls();
    }
  }

  Timer? longPressTimer;
  void cancelLongPressTimer() {
    longPressTimer?.cancel();
    longPressTimer = null;
  }

  /// 设置长按倍速状态 live模式下禁用
  Future<void> setLongPressStatus(bool val) async {
    if (isLive) {
      return;
    }
    if (controlsLock.value) {
      return;
    }
    if (longPressStatus.value == val) {
      return;
    }
    if (val) {
      if (playerStatus.isPlaying) {
        longPressStatus.value = val;
        HapticFeedback.lightImpact();
        await setPlaybackSpeed(
          enableAutoLongPressSpeed ? playbackSpeed * 2 : longPressSpeed,
        );
      }
    } else {
      // if (kDebugMode) debugPrint('$playbackSpeed');
      longPressStatus.value = val;
      await setPlaybackSpeed(lastPlaybackSpeed);
    }
  }

  bool get isCompleted {
    // The overlay can rebuild before the native player exists or after disposal.
    final player = _videoPlayerController;
    if (player == null || player.disposed) return false;
    return player.state.completed ||
        (durationInMilliseconds > 0 &&
            durationInMilliseconds - player.state.position.inMilliseconds <=
                50);
  }

  void toggleDanmaku() {
    final newVal = !enableShowDanmakuAdaptive.value;
    enableShowDanmakuAdaptive.value = newVal;
    if (!tempPlayerConf) {
      setting.put(
        isLive
            ? SettingBoxKey.enableShowLiveDanmaku
            : SettingBoxKey.enableShowDanmaku,
        newVal,
      );
    }
  }

  // 双击播放、暂停
  Future<void> onDoubleTapCenter() async {
    // Only explicit play gestures route failures back to the owning page.
    // Lifecycle-driven play() must not silently open a failed link.
    if (!isLive && dataStatus.error && _sourceOwner == _playOwner) {
      await playIfExists();
      return;
    }
    final player = _videoPlayerController;
    if (player == null || player.disposed) return;
    if (!isLive && isCompleted) {
      await play(repeat: true, hideControls: false);
    } else if (player.state.playing) {
      await pause();
    } else {
      await play(hideControls: false);
    }
  }

  final RxBool mountSeekBackwardButton = false.obs;
  final RxBool mountSeekForwardButton = false.obs;

  void onDoubleTapSeekBackward() {
    mountSeekBackwardButton.value = true;
  }

  void onDoubleTapSeekForward() {
    mountSeekForwardButton.value = true;
  }

  void onForward(Duration duration) {
    final player = _videoPlayerController;
    if (player == null || player.disposed) return;
    onForwardBackward(player.state.position + duration);
  }

  void onBackward(Duration duration) => onForward(-duration);

  void multiBackwardStart([_]) {
    isSeeking.value = true;
    seekPosition.value = max(0, seekPosition.value - fastForBackwardInSeconds);
  }

  void multiBackwardEnd() {
    if (isSeeking.value) {
      isSeeking.value = false;
      onForwardBackward(Duration(seconds: seekPosition.value));
    } else {
      onBackward(fastForBackwardDuration);
    }
  }

  void onForwardBackward(Duration duration) {
    final player = _videoPlayerController;
    if (player == null || player.disposed) return;
    final source = _timeline.source;
    final pause = _pauseRevision;
    seekTo(duration.clamp(Duration.zero, player.state.duration)).then((_) {
      if (_ownsSource(source) &&
          pause == _pauseRevision &&
          player == _videoPlayerController &&
          !player.disposed) {
        return play();
      }
    });
  }

  void doubleTapFuc(DoubleTapType type) {
    if (!enableQuickDouble) {
      onDoubleTapCenter();
      return;
    }
    switch (type) {
      case DoubleTapType.left:
        // 双击左边区域 👈
        onDoubleTapSeekBackward();
        break;
      case DoubleTapType.center:
        onDoubleTapCenter();
        break;
      case DoubleTapType.right:
        // 双击右边区域 👈
        onDoubleTapSeekForward();
        break;
    }
  }

  /// 关闭控制栏
  void onLockControl(bool val) {
    feedBack();
    controlsLock.value = val;
    if (!val && showControls.value) {
      showControls.refresh();
    }
    controls = !val;
  }

  void _setFullScreen(bool val) {
    isFullScreen.value = val;
    updateSubtitleStyle();
  }

  double screenRatio = 0.0;
  bool isManualFS = true;
  late final FullScreenMode mode = Pref.fullScreenMode;
  late final horizontalScreen = GlobalData().horizontalScreen;
  late final removeSafeArea = Pref.removeSafeArea;

  Future<void>? changeOrientation({
    required bool isVertical,
    DeviceOrientation? orientation,
  }) {
    if (orientation == null && (mode == .none || mode == .gravity)) {
      return null;
    }
    if (orientation == null &&
        (mode == .vertical ||
            (mode == .auto && isVertical) ||
            (mode == .ratio && (isVertical || screenRatio < kScreenRatio)))) {
      return portraitUpMode();
    } else {
      // https://github.com/flutter/flutter/issues/73651
      // https://github.com/flutter/flutter/issues/183708
      if (Platform.isAndroid) {
        if ((orientation ?? _orientation) == .landscapeRight) {
          return landscapeRightMode();
        } else {
          return landscapeLeftMode();
        }
      } else {
        if (orientation == .landscapeLeft) {
          return landscapeLeftMode();
        } else {
          return landscapeRightMode();
        }
      }
    }
  }

  // 全屏
  bool _fsProcessing = false;
  Future<void> triggerFullScreen({
    bool status = true,
    bool inAppFullScreen = false,
    DeviceOrientation? orientation,
    bool isManualFS = true,
  }) async {
    if (isDesktopPip) return;
    if (isFullScreen.value == status) return;

    if (_fsProcessing) return;
    _fsProcessing = true;
    this.isManualFS = isManualFS;
    try {
      if (status) {
        if (PlatformUtils.isMobile) {
          hideSystemBar();
          await changeOrientation(
            isVertical: isVertical,
            orientation: orientation,
          );
        } else {
          enterDesktopFullScreen(inAppFullScreen: inAppFullScreen);
        }
      } else {
        if (PlatformUtils.isMobile) {
          if (!removeSafeArea) {
            showSystemBar();
          }
          if (orientation == null && mode == .none) {
            return;
          }
          await resetScreenRotation();
        } else {
          exitDesktopFullScreen();
        }
      }
    } finally {
      _setFullScreen(status);
      _fsProcessing = false;
    }
  }

  void addPositionListener(ValueChanged<Duration> listener) {
    if (_playerCount == 0) return;
    _positionListeners.add(listener);
  }

  void removePositionListener(ValueChanged<Duration> listener) =>
      _positionListeners.remove(listener);

  void addStatusLister(ValueChanged<PlayerStatus> listener) {
    if (_playerCount == 0) return;
    _statusListeners.add(listener);
  }

  void removeStatusLister(ValueChanged<PlayerStatus> listener) =>
      _statusListeners.remove(listener);

  // 记录播放记录
  Future<void>? makeHeartBeat(
    int progress, {
    HeartBeatType type = .playing,
    bool isManual = false,
    dynamic aid,
    dynamic bvid,
    dynamic cid,
    dynamic epid,
    dynamic seasonId,
    dynamic pgcType,
    VideoType? videoType,
  }) {
    if (isLive ||
        !enableHeart ||
        progress == 0 ||
        (playerStatus.isPaused && !isManual)) {
      return null;
    }

    Future<void> send() {
      return VideoHttp.heartBeat(
        aid: aid ?? _aid,
        bvid: bvid ?? _bvid,
        cid: cid ?? this.cid,
        progress: progress,
        epid: epid ?? _epid,
        seasonId: seasonId ?? _seasonId,
        subType: pgcType ?? _pgcType,
        videoType: videoType ?? _videoType,
      );
    }

    switch (type) {
      case .playing:
        if (progress - _heartDuration >= 5) {
          _heartDuration = progress;
          return send();
        }
      case .status:
        if (progress - _heartDuration >= 2) {
          _heartDuration = progress;
          return send();
        }
      case .completed:
        if (playerStatus.isCompleted &&
            (durationInMilliseconds - positionInMilliseconds) <= 1000) {
          progress = -1;
        }
        return send();
    }
    return null;
  }

  void setPlayRepeat(PlayRepeat type) {
    playRepeat = type;
    if (!tempPlayerConf) video.put(VideoBoxKey.playRepeat, type.index);
  }

  void putSubtitleSettings() {
    setting.putAllNE({
      SettingBoxKey.subtitleFontScale: subtitleFontScale,
      SettingBoxKey.subtitleFontScaleFS: subtitleFontScaleFS,
      SettingBoxKey.subtitlePaddingH: subtitlePaddingH,
      SettingBoxKey.subtitlePaddingB: subtitlePaddingB,
      SettingBoxKey.subtitleBgOpacity: subtitleBgOpacity,
      SettingBoxKey.subtitleStrokeWidth: subtitleStrokeWidth,
      SettingBoxKey.subtitleFontWeight: subtitleFontWeight,
    });
  }

  bool _isCloseAll = false;
  bool get isCloseAll => _isCloseAll;

  Future<void>? resetScreenRotation() {
    if (horizontalScreen) {
      return fullMode();
    } else {
      return portraitUpMode();
    }
  }

  void onCloseAll() {
    _isCloseAll = true;
    if (PlatformUtils.isDesktop) exitDesktopFullScreen();
    dispose();
    Get.until((route) => route.isFirst);
  }

  void dispose() {
    // 每次减1，最后销毁
    resetScreenRotation();
    cancelLongPressTimer();
    if (!_isCloseAll && _playerCount > 1) {
      _playerCount -= 1;
      _heartDuration = 0;
      return;
    }

    _playerCount = 0;
    _reopening = null;
    _delivery = null;
    _recovery.stop();
    _onStartupFailure = null;
    _sourceCurrent = null;
    _pageShowing = null;
    _sourceOwner = null;
    _onExpired = null;
    if (removeSafeArea) {
      showSystemBar();
    }
    danmakuController = null;
    _stopOrientationListener();
    _disableAutoEnterPip();
    setPlayCallBack(null);
    dmState.clear();
    if (showSeekPreview) {
      _clearPreview();
    }
    if (Platform.isAndroid) {
      AndroidHelper$ToDart.onUserLeaveHint = null;
    } else if (Platform.isIOS) {
      IOSPipHelper.dispose();
    }
    _timer?.cancel();
    // _position.close();
    // _playerEventSubs?.cancel();
    // _sliderPosition.close();
    // _sliderTempPosition.close();
    // _isSliderMoving.close();
    // _duration.close();
    // _buffered.close();
    // _showControls.close();
    // _controlsLock.close();

    // playerStatus.close();
    // dataStatus.close();

    if (PlatformUtils.isDesktop && isAlwaysOnTop.value) {
      WindowController.instance.window?.isAlwaysOnTop = false;
    }

    _removeListeners();
    _timeline.invalidate();
    _scanPositions?.cancel();
    _seeks.close();
    _positionListeners.clear();
    _statusListeners.clear();
    _stopWakeLockTimer();
    WakelockPlus.disable();
    if (kDebugMode) {
      debugPrint('dispose player');
    }
    _videoPlayerController?.dispose();
    _videoPlayerController = null;
    _videoController = null;
    _instance = null;
    videoPlayerServiceHandler?.clear();
  }

  static void updatePlayCount() {
    if (_instance?._playerCount == 1) {
      _instance?.dispose();
    } else {
      _instance?._playerCount -= 1;
    }
  }

  void setContinuePlayInBackground() {
    continuePlayInBackground.toggle();
    if (!tempPlayerConf) {
      setting.put(
        SettingBoxKey.continuePlayInBackground,
        continuePlayInBackground.value,
      );
    }
  }

  late final Map<String, ui.Image?> previewCache = {};
  LoadingState<VideoShotData>? videoShot;
  double? hoverDx;
  late final RxBool showPreview = false.obs;
  late final showSeekPreview = Pref.showSeekPreview;
  late final previewIndex = RxnInt();

  void updatePreviewIndex(int seconds) {
    if (videoShot == null) {
      videoShot = LoadingState.loading();
      getVideoShot();
      return;
    }
    if (videoShot case Success(:final response)) {
      showPreview.value = true;
      final index = max(
        0,
        (response.index.where((item) => item <= seconds).length - 2),
      );
      if (previewIndex.value != index) {
        previewIndex.value = index;
      } else if (hoverDx != null) {
        previewIndex.refresh();
      }
    }
  }

  void hidePreviewIfNeeded() {
    if (showSeekPreview) {
      hidePreview();
    }
  }

  void hidePreview() {
    hoverDx = null;
    showPreview.value = false;
  }

  void _clearPreview() {
    hidePreview();
    previewIndex.value = null;
    videoShot = null;
    for (final i in previewCache.values) {
      i?.dispose();
    }
    previewCache.clear();
  }

  Future<void> getVideoShot() async {
    videoShot = await VideoHttp.videoshot(bvid: bvid, cid: cid!);
  }

  int _screenshotState = 0;
  Future<void> takeScreenshot() async {
    if (_screenshotState > 0) return;
    _screenshotState = 1;
    SmartDialog.showToast('截图中');
    final image = await videoPlayerController?.screenshot();
    if (image != null) {
      SmartDialog.showToast('点击弹窗或按 Enter 保存截图');
      await showDialog(
        context: Get.context!,
        requestFocus: true,
        builder: (context) {
          Future<void> save() async {
            if (_screenshotState > 1) return;
            _screenshotState = 2;
            final bytes = await image.toByteData(format: .png);
            if (bytes != null) {
              final time = DurationUtils.formatDuration(
                positionInMilliseconds / 1000,
              ).replaceAll(':', '-');
              ImageUtils.saveByteImg(
                bytes: bytes.buffer.asUint8List(),
                fileName: 'screenshot_${cid}_$time',
              );
            } else {
              SmartDialog.showToast('保存失败');
            }
            Get.back();
          }

          return Focus(
            autofocus: true,
            onKeyEvent: (node, event) {
              if (event is KeyDownEvent) {
                final key = event.logicalKey;
                if (key == .keyS || key == .enter || key == .numpadEnter) {
                  save();
                  return .handled;
                }
              }
              return .ignored;
            },
            child: GestureDetector(
              onTap: save,
              child: ScreenshotLayout(
                color: ColorScheme.of(context).onInverseSurface,
                child: RawImage(image: image),
              ),
            ),
          );
        },
      );
      image.dispose();
    } else {
      SmartDialog.showToast('截图失败');
    }
    _screenshotState = 0;
  }

  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (didPop) {
      if (playerStatus.isPlaying) {
        pause();
      }

      setPlayCallBack(null);

      if (Platform.isAndroid && _playerCount <= 1) {
        _disableAutoEnterPip();
        if (!setSystemBrightness) {
          ScreenBrightnessPlatform.instance.resetApplicationScreenBrightness();
        }
      }

      return;
    }

    if (controlsLock.value) {
      onLockControl(false);
      return;
    }
    if (isDesktopPip) {
      exitDesktopPip();
      return;
    }
    if (isFullScreen.value) {
      triggerFullScreen(status: false);
      return;
    }
    Get.back();
  }
}
