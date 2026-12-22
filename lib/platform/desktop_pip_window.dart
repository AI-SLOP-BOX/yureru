import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

import 'desktop_pip_platform.dart';
import 'desktop_pip_trace.dart';
import '../playback/media_kit_engine.dart';
import '../playback/audio_effects_model.dart';
import '../playback/playback_engine.dart';
import '../presentation/widgets/pip_window_icon.dart';
import '../presentation/widgets/semantics_safe_slider.dart';

const _pipChannelName = 'dev.yureru/picture_in_picture';
const _collapsedHandleWidth = 34.0;
const _collapsedHandleHeight = 150.0;
const _pipReferenceVideoEdge = 1920.0;

double _pipWidthForVideo({
  required Size screenSize,
  required double aspectRatio,
  double? videoWidth,
  double? videoHeight,
}) {
  final referenceEdge = math.max(videoWidth ?? 0, videoHeight ?? 0);
  final desiredEdge = referenceEdge > 0
      ? 400 * referenceEdge / _pipReferenceVideoEdge
      : 400.0;
  final maximumWidth = math.min(
    screenSize.width * 0.72,
    screenSize.height * 0.72 * aspectRatio,
  );
  final minimumWidth = math.min(160.0, maximumWidth);
  return desiredEdge.clamp(minimumWidth, maximumWidth).toDouble();
}

Future<void> _configurePipResizeLimits({double? videoAspectRatio}) async {
  final screenSize = await _visibleScreenSizeForCurrentWindow();
  if (screenSize.width <= 0 || screenSize.height <= 0) return;

  final ratio =
      videoAspectRatio != null &&
          videoAspectRatio.isFinite &&
          videoAspectRatio > 0
      ? videoAspectRatio
      : 16 / 9;
  // Keep the PiP window locked to the loaded video's display ratio. This
  // makes the actual window follow the source instead of revealing a black
  // canvas around a differently shaped video while resizing.
  final maxWidth = math.min(
    screenSize.width * 0.96,
    screenSize.height * 0.96 * ratio,
  );
  final minWidth = math.min(160.0, maxWidth);
  await windowManager.setAspectRatio(ratio);
  await windowManager.setMinimumSize(Size(minWidth, minWidth / ratio));
  await windowManager.setMaximumSize(Size(maxWidth, maxWidth / ratio));
}

Future<bool> _setPipWindowPosition(
  Offset target, {
  bool animate = false,
}) async {
  await windowManager.setPosition(target, animate: animate);
  for (var attempt = 0; attempt < (animate ? 24 : 1); attempt++) {
    if (animate) await Future<void>.delayed(const Duration(milliseconds: 16));
    final actual = await windowManager.getBounds();
    if ((actual.topLeft - target).distance <= 2) return true;
  }
  return false;
}

Future<Size> _visibleScreenSizeForCurrentWindow() async {
  try {
    final displays = await screenRetriever.getAllDisplays();
    if (displays.isEmpty) {
      final primary = await screenRetriever.getPrimaryDisplay();
      return primary.visibleSize ?? primary.size;
    }
    final bounds = await windowManager.getBounds();
    final center = bounds.center;
    Display? nearest;
    var nearestDistance = double.infinity;
    for (final display in displays) {
      final origin = display.visiblePosition ?? Offset.zero;
      final size = display.visibleSize ?? display.size;
      final rect = origin & size;
      if (rect.contains(center)) return size;
      final dx = center.dx < rect.left
          ? rect.left - center.dx
          : center.dx > rect.right
          ? center.dx - rect.right
          : 0.0;
      final dy = center.dy < rect.top
          ? rect.top - center.dy
          : center.dy > rect.bottom
          ? center.dy - rect.bottom
          : 0.0;
      final distance = dx * dx + dy * dy;
      if (distance < nearestDistance) {
        nearestDistance = distance;
        nearest = display;
      }
    }
    final target = nearest ?? await screenRetriever.getPrimaryDisplay();
    return target.visibleSize ?? target.size;
  } catch (_) {
    final primary = await screenRetriever.getPrimaryDisplay();
    return primary.visibleSize ?? primary.size;
  }
}

class DesktopPipWindowBridge {
  DesktopPipWindowBridge._();

  static final DesktopPipWindowBridge instance = DesktopPipWindowBridge._();
  static const _channel = WindowMethodChannel(
    _pipChannelName,
    mode: ChannelMode.bidirectional,
  );

  WindowController? _window;
  Completer<bool>? _ready;
  Completer<void>? _restoring;
  bool get isOpen => _window != null;

  void beginRestore() {
    _restoring ??= Completer<void>();
  }

  void endRestore() {
    final restoring = _restoring;
    _restoring = null;
    if (restoring != null && !restoring.isCompleted) restoring.complete();
  }

  Future<bool> open(
    Map<String, Object?> initialState, {
    required Future<Object?> Function(MethodCall call) onMessage,
  }) async {
    final restoring = _restoring;
    if (restoring != null) await restoring.future;
    traceDetachedPip('open requested open=$isOpen');
    if (!supportsDetachedDesktopPip) return false;
    _ready = Completer<bool>();
    await _channel.setMethodCallHandler((call) async {
      if (call.method == 'ready') {
        if (!(_ready?.isCompleted ?? true)) {
          _ready!.complete(call.arguments == true);
        }
        return true;
      }
      if (call.method == 'closed') {
        _window = null;
        await _channel.setMethodCallHandler(null);
        return onMessage(call);
      }
      return onMessage(call);
    });

    try {
      final existingWindow = _window;
      if (existingWindow != null) {
        try {
          final resumed = await _channel
              .invokeMethod<bool>('resume', initialState)
              .timeout(const Duration(seconds: 8));
          if (resumed == true) {
            traceDetachedPip('reused detached PiP window');
            return true;
          }
          traceDetachedPip('existing PiP window did not resume');
        } catch (error) {
          traceDetachedPip('existing PiP resume failed error=$error');
        }
        try {
          // Do not retain a dead child controller forever: every future PiP
          // request would otherwise retry this same failed window.
          await _channel
              .invokeMethod<bool>('close')
              .timeout(const Duration(seconds: 5));
          _window = null;
          await _channel.setMethodCallHandler(null);
          return await open(initialState, onMessage: onMessage);
        } catch (error) {
          traceDetachedPip('stale PiP window could not be closed error=$error');
          return false;
        }
      }
      _window = await WindowController.create(
        WindowConfiguration(
          arguments: jsonEncode({'kind': 'detached_pip', ...initialState}),
          hiddenAtLaunch: false,
        ),
      );
      traceDetachedPip('child window created id=${_window!.windowId}');
      final loaded = await _ready!.future.timeout(const Duration(seconds: 12));
      if (!loaded) {
        throw StateError('Detached PiP player failed to load its media');
      }
      traceDetachedPip('child window ready');
      return true;
    } catch (error) {
      traceDetachedPip('open failed error=$error');
      final window = _window;
      if (window != null) {
        try {
          await _channel
              .invokeMethod<void>('close')
              .timeout(const Duration(seconds: 2));
          _window = null;
          await _channel.setMethodCallHandler(null);
        } catch (_) {
          try {
            await window.hide();
          } catch (_) {}
        }
      } else {
        await _channel.setMethodCallHandler(null);
      }
      return false;
    } finally {
      _ready = null;
    }
  }

  Future<void> update(Map<String, Object?> state) async {
    if (_window == null) return;
    try {
      await _channel.invokeMethod<void>('sync', state);
    } catch (_) {
      // A PiP window can close between the active check and this update.
    }
  }

  Future<void> seekTo(Duration position) async {
    if (_window == null) return;
    try {
      await _channel.invokeMethod<void>('seekTo', position.inMilliseconds);
    } catch (_) {
      // The PiP window may close while a seek is being forwarded.
    }
  }

  Future<void> setVolume(double volume) async {
    if (_window == null) return;
    try {
      await _channel.invokeMethod<void>('setVolume', volume);
    } catch (_) {
      // The PiP window may close while a volume change is being forwarded.
    }
  }

  Future<void> setPlaying(bool playing) async {
    if (_window == null) return;
    try {
      await _channel.invokeMethod<void>('setPlaying', playing);
    } catch (_) {
      // The PiP window may close while a transport change is being forwarded.
    }
  }

  Future<void> setSpeed(double speed) async {
    if (_window == null) return;
    try {
      await _channel.invokeMethod<void>('setSpeed', speed);
    } catch (_) {
      // The PiP window may close while a speed change is being forwarded.
    }
  }

  Future<Map<String, Object?>?> close() async {
    final window = _window;
    if (window == null) return null;
    try {
      final result = await _channel
          .invokeMethod<Object?>('suspend')
          .timeout(const Duration(seconds: 2));
      if (result is Map) return Map<String, Object?>.from(result);
    } catch (_) {
      // Hiding remains a safe fallback if the child is busy releasing its
      // decoder. Keep the controller so the next PiP request can reuse it.
      try {
        await window.hide();
      } catch (_) {}
    }
    return null;
  }

  Future<void> markClosed() async {
    _window = null;
    await _channel.setMethodCallHandler(null);
  }
}

Map<String, Object?>? detachedPipArguments(String arguments) {
  if (arguments.isEmpty) return null;
  try {
    final decoded = jsonDecode(arguments);
    if (decoded is Map && decoded['kind'] == 'detached_pip') {
      return Map<String, Object?>.from(decoded);
    }
  } catch (_) {}
  return null;
}

Future<void> runDetachedPipWindow(Map<String, Object?> initialState) async {
  traceDetachedPip('pip bootstrap initializing window manager');
  await windowManager.ensureInitialized();
  if (Platform.isMacOS) {
    try {
      await const MethodChannel('dev.yureru/pip_native_window')
          .invokeMethod<bool>('allowOffscreenPlacement')
          .timeout(const Duration(seconds: 2));
      traceDetachedPip('macOS PiP offscreen placement enabled');
    } catch (error) {
      traceDetachedPip(
        'macOS PiP offscreen placement unavailable error=$error',
      );
    }
  }
  final ratioValue =
      (initialState['aspectRatio'] as num?)?.toDouble() ?? 16 / 9;
  final ratio = ratioValue.isFinite && ratioValue > 0 ? ratioValue : 16 / 9;
  final display = await screenRetriever.getPrimaryDisplay();
  traceDetachedPip('pip bootstrap display ready');
  final screenSize = display.visibleSize ?? display.size;
  final width = _pipWidthForVideo(
    screenSize: screenSize,
    aspectRatio: ratio,
    videoWidth: (initialState['videoWidth'] as num?)?.toDouble(),
    videoHeight: (initialState['videoHeight'] as num?)?.toDouble(),
  );
  final height = width / ratio;
  final options = WindowOptions(
    size: Size(width, height),
    minimumSize: Size(100, 100 / ratio),
    center: true,
    backgroundColor: Colors.transparent,
    // window_manager implements skipTaskbar through NSApplication's
    // activation policy on macOS, which hides the app's Dock icon globally.
    skipTaskbar: !Platform.isMacOS,
    titleBarStyle: TitleBarStyle.hidden,
    windowButtonVisibility: false,
  );
  await windowManager.waitUntilReadyToShow(options, () async {
    traceDetachedPip('pip bootstrap window ready callback');
    await windowManager.setTitle('Yureru PiP');
    await windowManager.setResizable(true);
    await _configurePipResizeLimits(videoAspectRatio: ratio);
    await windowManager.setAlwaysOnTop(true);
    if (!Platform.isMacOS) await windowManager.setSkipTaskbar(true);
    // desktop_multi_window creates and shows this window before the child
    // engine starts. Calling show()/focus() here activates the child window
    // and makes the main Yureru window appear to disappear behind it.
  });
  traceDetachedPip('pip bootstrap window shown');
  final channel = WindowMethodChannel(
    _pipChannelName,
    mode: ChannelMode.bidirectional,
  );
  final windowBehavior = DetachedPipWindowBehavior(channel);
  windowBehavior.videoAspectRatio = ratio;
  await channel.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'sync':
        return call.arguments;
      case 'suspend':
        await windowBehavior.suspend();
        return true;
      case 'close':
        await windowBehavior.closeLocally();
        return true;
      default:
        throw MissingPluginException(
          'Unknown detached PiP method: ${call.method}',
        );
    }
  });
  traceDetachedPip('pip bootstrap channel ready');
  await windowManager.setPreventClose(true);
  windowManager.addListener(windowBehavior);
  runApp(
    DetachedPipApp(
      initialState: initialState,
      channel: channel,
      windowBehavior: windowBehavior,
    ),
  );
}

class DetachedPipWindowBehavior extends WindowListener {
  DetachedPipWindowBehavior(this.channel);
  final WindowMethodChannel channel;
  Future<void> Function()? beforeClose;
  Future<void> Function()? beforeSuspend;
  final ValueNotifier<bool> isCollapsed = ValueNotifier(false);
  final ValueNotifier<bool> isCollapsedOnRight = ValueNotifier(true);
  final ValueNotifier<bool> isNearScreenEdge = ValueNotifier(false);
  double videoAspectRatio = 16 / 9;
  Timer? _moveTimer;
  Timer? _edgePreviewTimer;
  bool _positioning = false;
  bool _closing = false;
  bool _userDragging = false;
  bool _dragPumpRunning = false;
  bool _samplingNativeMove = false;
  bool _nativeMoveSamplePending = false;
  Offset? _dragPointerOrigin;
  Offset? _dragWindowOrigin;
  Offset? _latestDragPointer;
  Offset? _lastAppliedDragPointer;
  Offset? _lastNativeMovePosition;
  Offset _nativeMoveVelocity = Offset.zero;
  Offset? _dragReleaseVelocity;
  DateTime? _lastNativeMoveAt;
  Completer<void>? _dragPumpCompletion;
  DateTime? _ignoreMoveUntil;
  VoidCallback? onResize;
  VoidCallback? onResized;
  Future<void> Function()? onCollapsed;
  VoidCallback? onExpanded;
  Offset? _restorePosition;
  Size? _restoreSize;

  @override
  void onWindowMove() {
    if (_positioning ||
        _userDragging ||
        (_ignoreMoveUntil?.isAfter(DateTime.now()) ?? false)) {
      return;
    }
    _queueNativeMoveSample();
    // macOS native dragging does not emit Flutter pointer updates, so use
    // window move notifications for the screen-edge preview.
    _scheduleEdgePreview();
    if (isCollapsed.value) {
      _moveTimer?.cancel();
      _moveTimer = Timer(
        const Duration(milliseconds: 100),
        _settleCollapsedDrag,
      );
      return;
    }
    _moveTimer?.cancel();
    _moveTimer = Timer(const Duration(milliseconds: 100), _snapToScreenEdge);
  }

  @override
  void onWindowMoved() => onWindowMove();

  Future<bool> _deferUntilNativeDragEnds() async {
    if (!Platform.isMacOS) return false;
    try {
      final dragging = await const MethodChannel('dev.yureru/pip_native_window')
          .invokeMethod<bool>('isPiPDragActive')
          .timeout(const Duration(milliseconds: 250));
      if (dragging != true) return false;
      _moveTimer?.cancel();
      _moveTimer = Timer(const Duration(milliseconds: 100), () {
        if (isCollapsed.value) {
          unawaited(_settleCollapsedDrag());
        } else {
          unawaited(_snapToScreenEdge());
        }
      });
      return true;
    } catch (_) {
      return false;
    }
  }

  void _queueNativeMoveSample() {
    if (_samplingNativeMove) {
      _nativeMoveSamplePending = true;
      return;
    }
    unawaited(_drainNativeMoveSamples());
  }

  Future<void> _drainNativeMoveSamples() async {
    if (_samplingNativeMove) return;
    _samplingNativeMove = true;
    try {
      do {
        _nativeMoveSamplePending = false;
        final position = (await windowManager.getBounds()).topLeft;
        final now = DateTime.now();
        final previousPosition = _lastNativeMovePosition;
        final previousAt = _lastNativeMoveAt;
        if (previousPosition != null && previousAt != null) {
          final elapsed = now.difference(previousAt).inMicroseconds;
          if (elapsed >= 4000 &&
              elapsed <= 250000 &&
              (position - previousPosition).distance >= 1) {
            final seconds = elapsed / Duration.microsecondsPerSecond;
            _nativeMoveVelocity = (position - previousPosition) / seconds;
          }
        }
        _lastNativeMovePosition = position;
        _lastNativeMoveAt = now;
      } while (_nativeMoveSamplePending);
    } catch (_) {
      // A window can disappear while the native drag is being sampled.
    } finally {
      _samplingNativeMove = false;
      if (_nativeMoveSamplePending) _queueNativeMoveSample();
    }
  }

  @override
  void onWindowResize() => onResize?.call();

  @override
  void onWindowResized() => onResized?.call();

  void beginUserDrag(Offset globalPosition) {
    _userDragging = true;
    _moveTimer?.cancel();
    isNearScreenEdge.value = false;
    _dragPointerOrigin = globalPosition;
    _latestDragPointer = null;
    _lastAppliedDragPointer = null;
    _dragWindowOrigin = null;
    unawaited(_drainDragUpdates());
  }

  void moveUserDrag(Offset globalPosition) {
    if (!_userDragging) return;
    _latestDragPointer = globalPosition;
    _scheduleEdgePreview();
    unawaited(_drainDragUpdates());
  }

  void _scheduleEdgePreview() {
    if (_edgePreviewTimer?.isActive ?? false) return;
    _edgePreviewTimer = Timer(const Duration(milliseconds: 45), () async {
      // A macOS native drag never sets _userDragging; gate only on the
      // collapsed state so edge preview works for both drag mechanisms.
      if (isCollapsed.value) {
        isNearScreenEdge.value = false;
        return;
      }
      try {
        final bounds = await windowManager.getBounds();
        final displays = await screenRetriever.getAllDisplays();
        final nearEdge = displays.any((display) {
          final origin = display.visiblePosition ?? Offset.zero;
          final visibleSize = display.visibleSize ?? display.size;
          final top = origin.dy;
          final bottom = top + visibleSize.height;
          if (bounds.bottom < top || bounds.top > bottom) return false;
          final left = origin.dx;
          final right = left + visibleSize.width;
          const previewDistance = 72.0;
          final nearLeft =
              bounds.left <= left + previewDistance &&
              bounds.right >= left - previewDistance;
          final nearRight =
              bounds.right >= right - previewDistance &&
              bounds.left <= right + previewDistance;
          return nearLeft || nearRight;
        });
        isNearScreenEdge.value = nearEdge;
      } catch (_) {
        isNearScreenEdge.value = false;
      }
    });
  }

  Future<void> _drainDragUpdates() async {
    if (_dragPumpRunning) return;
    _dragPumpRunning = true;
    final completion = Completer<void>();
    _dragPumpCompletion = completion;
    try {
      _dragWindowOrigin ??= (await windowManager.getBounds()).topLeft;
      while (_latestDragPointer != null &&
          _latestDragPointer != _lastAppliedDragPointer) {
        final pointerOrigin = _dragPointerOrigin;
        final pointer = _latestDragPointer!;
        if (pointerOrigin == null) break;
        final next = _dragWindowOrigin! + (pointer - pointerOrigin);
        await windowManager.setPosition(next);
        _lastAppliedDragPointer = pointer;
      }
    } catch (_) {
      // A disappearing window or display change should not strand dragging.
      _lastAppliedDragPointer = _latestDragPointer;
    } finally {
      _dragPumpRunning = false;
      if (!completion.isCompleted) completion.complete();
      if (_latestDragPointer != _lastAppliedDragPointer && _userDragging) {
        unawaited(_drainDragUpdates());
      }
    }
  }

  Future<void> endUserDrag([Offset? velocity]) async {
    if (!_userDragging) return;
    while (_dragPumpRunning || _latestDragPointer != _lastAppliedDragPointer) {
      if (!_dragPumpRunning) unawaited(_drainDragUpdates());
      await _dragPumpCompletion?.future;
    }
    _userDragging = false;
    _dragReleaseVelocity = velocity;
    _dragPointerOrigin = null;
    _latestDragPointer = null;
    _lastAppliedDragPointer = null;
    _dragWindowOrigin = null;
    isNearScreenEdge.value = false;
    _moveTimer?.cancel();
    // Window move notifications can arrive after the final drag update. Ignore
    // those delayed events while the settle/snap operation chooses the final
    // position, or they can start a second, competing reposition.
    _ignoreMoveUntil = DateTime.now().add(const Duration(milliseconds: 700));
    if (isCollapsed.value) {
      _moveTimer = Timer(
        const Duration(milliseconds: 100),
        _settleCollapsedDrag,
      );
      return;
    }
    _moveTimer = Timer(const Duration(milliseconds: 100), _snapToScreenEdge);
  }

  Future<void> _settleCollapsedDrag() async {
    if (!isCollapsed.value || _positioning || _userDragging) return;
    if (await _deferUntilNativeDragEnds()) return;
    try {
      final bounds = await windowManager.getBounds();
      final settledBounds = bounds;
      final displays = await screenRetriever.getAllDisplays();
      Display? target;
      var nearest = double.infinity;
      for (final display in displays) {
        final origin = display.visiblePosition ?? Offset.zero;
        final size = display.visibleSize ?? display.size;
        final rect = origin & size;
        final center = settledBounds.center;
        final dx = center.dx < rect.left
            ? rect.left - center.dx
            : center.dx > rect.right
            ? center.dx - rect.right
            : 0.0;
        final dy = center.dy < rect.top
            ? rect.top - center.dy
            : center.dy > rect.bottom
            ? center.dy - rect.bottom
            : 0.0;
        final distance = dx * dx + dy * dy;
        if (distance < nearest) {
          nearest = distance;
          target = display;
        }
      }
      final display = target;
      if (display == null) return;
      final origin = display.visiblePosition ?? Offset.zero;
      final visibleSize = display.visibleSize ?? display.size;
      final left = origin.dx;
      final right = left + visibleSize.width;
      const dockDistance = 58.0;
      final restoreSize = _restoreSize;
      if (restoreSize == null) return;

      final leftDistance = (settledBounds.left - left).abs();
      final rightDistance = (settledBounds.right - right).abs();
      final onLeft = leftDistance <= dockDistance;
      final onRight = rightDistance <= dockDistance;
      final y = settledBounds.top
          .clamp(
            origin.dy,
            math.max(origin.dy, origin.dy + visibleSize.height - bounds.height),
          )
          .toDouble();
      final shouldStayCollapsed = onLeft || onRight;
      final dockOnRight = onRight && (!onLeft || rightDistance < leftDistance);
      final maxExpandedTop = math.max(
        origin.dy,
        origin.dy + visibleSize.height - restoreSize.height,
      );
      final expandedTop = y.clamp(origin.dy, maxExpandedTop).toDouble();
      _restorePosition = Offset(
        dockOnRight ? right - restoreSize.width : left,
        expandedTop,
      );

      if (shouldStayCollapsed) {
        _positioning = true;
        _ignoreMoveUntil = DateTime.now().add(
          const Duration(milliseconds: 700),
        );
        try {
          final target = Offset(
            dockOnRight ? right - _collapsedHandleWidth : left,
            y,
          );
          await _setPipWindowPosition(target, animate: true);
          isCollapsedOnRight.value = dockOnRight;
          if (bounds.size !=
              Size(
                _collapsedHandleWidth,
                math.min(_collapsedHandleHeight, bounds.height),
              )) {
            final resized = await _resizeToCollapsedHandle(bounds.height);
            if (!resized) {
              // Some macOS window backends refuse a tiny frame. Keep the
              // collapsed Flutter tree and move the full native window past
              // the display edge so only its handle remains visible.
              await _keepOnlyHandleVisible(
                displayOriginX: left,
                displayRight: right,
                top: y,
                expandedSize: restoreSize,
                onRight: dockOnRight,
              );
              return;
            }
          }
          if (!await _setPipWindowPosition(target)) {
            await _keepOnlyHandleVisible(
              displayOriginX: left,
              displayRight: right,
              top: y,
              expandedSize: restoreSize,
              onRight: dockOnRight,
            );
            return;
          }
        } finally {
          _positioning = false;
        }
      } else {
        // Expanding from a compact window keeps the dragged handle under the
        // pointer by growing away from the selected screen edge.
        final expandedLeft = isCollapsedOnRight.value
            ? settledBounds.left - restoreSize.width + bounds.width
            : settledBounds.left;
        _restorePosition = Offset(expandedLeft, expandedTop);
        await expand();
      }
    } catch (error) {
      traceDetachedPip('collapsed PiP drag recovery error=$error');
      final size = _restoreSize;
      final position = _restorePosition;
      if (!isCollapsed.value || size == null || position == null) return;
      try {
        await _restoreExpandedWindowSize(size);
        await _setCollapsedWindowShadow(false);
        await windowManager.setPosition(position);
        isCollapsed.value = false;
        isNearScreenEdge.value = false;
        _restorePosition = null;
        _restoreSize = null;
        onExpanded?.call();
      } catch (_) {}
    }
  }

  Future<void> _snapToScreenEdge() async {
    if (_positioning || _userDragging || isCollapsed.value) return;
    if (await _deferUntilNativeDragEnds()) return;
    _positioning = true;
    Rect? originalBounds;
    try {
      final bounds = await windowManager.getBounds();
      originalBounds = bounds;
      final displays = await screenRetriever.getAllDisplays();
      if (displays.isEmpty) return;
      Display? target;
      var nearest = double.infinity;
      final center = bounds.center;
      for (final display in displays) {
        final origin = display.visiblePosition ?? Offset.zero;
        final size = display.visibleSize ?? display.size;
        final rect = origin & size;
        if (rect.contains(center)) {
          target = display;
          break;
        }
        final dx = center.dx < rect.left
            ? rect.left - center.dx
            : center.dx > rect.right
            ? center.dx - rect.right
            : 0.0;
        final dy = center.dy < rect.top
            ? rect.top - center.dy
            : center.dy > rect.bottom
            ? center.dy - rect.bottom
            : 0.0;
        final distance = dx * dx + dy * dy;
        if (distance < nearest) {
          nearest = distance;
          target = display;
        }
      }
      final selectedTarget = target;
      if (selectedTarget == null) return;
      final origin = selectedTarget.visiblePosition ?? Offset.zero;
      final visibleSize = selectedTarget.visibleSize ?? selectedTarget.size;
      final left = origin.dx;
      final right = left + visibleSize.width;
      const snapDistance = 22.0;
      final leftGap = bounds.left - left;
      final rightGap = right - bounds.right;
      final nearLeft = leftGap.abs() <= snapDistance;
      final nearRight = rightGap.abs() <= snapDistance;
      final passedLeft = leftGap < -snapDistance;
      final passedRight = rightGap < -snapDistance;
      final velocity = _dragReleaseVelocity ?? _nativeMoveVelocity;
      const fastFlingSpeed = 1500.0;
      const shortCoastSeconds = 0.07;
      final predictedLeft =
          velocity.dx < 0 &&
          bounds.left + velocity.dx * shortCoastSeconds <= left + snapDistance;
      final predictedRight =
          velocity.dx > 0 &&
          bounds.right + velocity.dx * shortCoastSeconds >=
              right - snapDistance;
      final fastFling = velocity.distance >= fastFlingSpeed;
      final dockLeft = nearLeft && velocity.dx <= 120;
      final dockRight = nearRight && velocity.dx >= -120;

      // Fast flings and moves that actually crossed the edge rebound just
      // inside it. They never become an accidental edge dock.
      if (passedLeft ||
          passedRight ||
          (fastFling && (predictedLeft || predictedRight))) {
        final bounceRight =
            passedRight || (predictedRight && !passedLeft && !predictedLeft);
        final maxTop = origin.dy + visibleSize.height - bounds.height;
        final top = bounds.top.clamp(origin.dy, math.max(origin.dy, maxTop));
        final wallPosition = Offset(
          bounceRight ? right - bounds.width : left,
          top.toDouble(),
        );
        final reboundPosition = Offset(
          bounceRight ? right - bounds.width - 22 : left + 22,
          top.toDouble(),
        );
        await _setPipWindowPosition(wallPosition, animate: true);
        await Future<void>.delayed(const Duration(milliseconds: 70));
        await _setPipWindowPosition(reboundPosition, animate: true);
        isNearScreenEdge.value = false;
        return;
      }
      if (!dockLeft && !dockRight) return;

      final hideOnRight =
          dockRight && (!dockLeft || rightGap.abs() <= leftGap.abs());
      final maxTop = origin.dy + visibleSize.height - bounds.height;
      final top = maxTop < origin.dy
          ? origin.dy
          : bounds.top.clamp(origin.dy, maxTop).toDouble();
      final visibleHandleWidth = _collapsedHandleWidth;
      final restorePosition = Offset(
        hideOnRight ? right - bounds.width : left,
        top,
      );
      final targetPosition = Offset(
        hideOnRight ? right - visibleHandleWidth : left,
        top,
      );
      _restorePosition = restorePosition;
      _restoreSize = bounds.size;
      _ignoreMoveUntil = DateTime.now().add(const Duration(milliseconds: 700));
      isCollapsedOnRight.value = hideOnRight;
      isNearScreenEdge.value = false;
      await _setPipWindowPosition(targetPosition, animate: true);
      // Unmount the video widget before shrinking its native host. The media
      // decoder remains active, while no stale texture can paint black across
      // the area around the edge handle during the resize.
      isCollapsed.value = true;
      // ValueListenableBuilder only schedules the unmount for the next Flutter
      // frame. Resizing the NSWindow immediately races that frame and can leave
      // the old native video surface painting as a large black rectangle.
      await WidgetsBinding.instance.endOfFrame;
      await onCollapsed?.call();
      // Hide the child NSWindow while replacing its expanded backing surface
      // with the narrow handle. On macOS a successful frame resize alone can
      // leave the old full-size video surface composited as a black slab.
      await windowManager.hide();
      try {
        await _setCollapsedWindowShadow(true);
        if (!await _resizeToCollapsedHandle(bounds.height) ||
            !await _setPipWindowPosition(targetPosition)) {
          traceDetachedPip(
            'PiP edge dock using offscreen full-window fallback target=$targetPosition',
          );
          await _keepOnlyHandleVisible(
            displayOriginX: left,
            displayRight: right,
            top: top,
            expandedSize: bounds.size,
            onRight: hideOnRight,
          );
        }
      } finally {
        await windowManager.show();
        traceDetachedPip('PiP edge dock window reshown after surface reset');
      }
    } catch (error) {
      traceDetachedPip('PiP edge dock failed error=$error');
      final size = _restoreSize ?? originalBounds?.size;
      final original = originalBounds;
      if (size != null && original != null) {
        try {
          await _restoreExpandedWindowSize(size);
          await _setCollapsedWindowShadow(false);
          await windowManager.setPosition(original.topLeft);
          isCollapsed.value = false;
          isNearScreenEdge.value = false;
          _restorePosition = null;
          _restoreSize = null;
          onExpanded?.call();
        } catch (_) {}
      }
    } finally {
      _positioning = false;
      _dragReleaseVelocity = null;
      _nativeMoveVelocity = Offset.zero;
      _lastNativeMoveAt = null;
      _lastNativeMovePosition = null;
    }
  }

  Future<void> expand() async {
    if (!isCollapsed.value || _positioning) return;
    _positioning = true;
    try {
      final position = _restorePosition;
      final size = _restoreSize;
      if (size == null) return;
      await _restoreExpandedWindowSize(size);
      await _setCollapsedWindowShadow(false);
      if (position != null) await windowManager.setPosition(position);
      isCollapsed.value = false;
      isNearScreenEdge.value = false;
      _restorePosition = null;
      _restoreSize = null;
      _ignoreMoveUntil = DateTime.now().add(const Duration(milliseconds: 700));
      onExpanded?.call();
    } finally {
      _positioning = false;
    }
  }

  Future<bool> _resizeToCollapsedHandle(double previousHeight) async {
    final collapsedHeight = math.min(_collapsedHandleHeight, previousHeight);
    final size = Size(_collapsedHandleWidth, collapsedHeight);
    try {
      // A compact native window clips both the Flutter controls and the video
      // texture to the same bounds. Moving a full-size window off-screen lets
      // some macOS video surfaces escape that clipping boundary.
      await windowManager.setAspectRatio(0);
      await windowManager.setMaximumSize(
        Size(math.max(4096, size.width), math.max(4096, size.height)),
      );
      await windowManager.setMinimumSize(size);
      await windowManager.setMaximumSize(size);
      await windowManager.setSize(size);
      var actual = await windowManager.getSize();
      Size? nativeActual;
      if (Platform.isMacOS) {
        try {
          final nativeResult =
              await const MethodChannel(
                'dev.yureru/pip_native_window',
              ).invokeMapMethod<String, Object?>('setCollapsedWindowSize', {
                'width': size.width,
                'height': size.height,
              });
          final nativeWidth = nativeResult?['width'];
          final nativeHeight = nativeResult?['height'];
          if (nativeWidth is num && nativeHeight is num) {
            nativeActual = Size(
              nativeWidth.toDouble(),
              nativeHeight.toDouble(),
            );
          }
          actual = await windowManager.getSize();
        } catch (error) {
          // Keep the offscreen full-window fallback if AppKit rejects resizing.
          traceDetachedPip('native PiP resize failed error=$error');
        }
      }
      final verified = Platform.isMacOS ? nativeActual : actual;
      final resized =
          verified != null &&
          (verified.width - size.width).abs() <= 2 &&
          (verified.height - size.height).abs() <= 2;
      traceDetachedPip(
        'PiP collapse resize requested=${size.width}x${size.height} '
        'flutter=${actual.width}x${actual.height} '
        'native=${nativeActual?.width}x${nativeActual?.height} '
        'resized=$resized',
      );
      return resized;
    } catch (_) {
      return false;
    }
  }

  Future<void> _keepOnlyHandleVisible({
    required double displayOriginX,
    required double displayRight,
    required double top,
    required Size expandedSize,
    required bool onRight,
  }) async {
    await _restoreExpandedWindowSize(expandedSize);
    final x = onRight
        ? displayRight - _collapsedHandleWidth
        : displayOriginX - expandedSize.width + _collapsedHandleWidth;
    final fallback = Offset(x, top);
    final positioned = await _setPipWindowPosition(fallback);
    await _setCollapsedWindowShadow(true);
    if (positioned) {
      traceDetachedPip(
        'PiP kept collapsed with full-size native frame onRight=$onRight',
      );
    } else {
      traceDetachedPip(
        'PiP offscreen fallback position rejected target=$fallback',
      );
    }
  }

  Future<void> _setCollapsedWindowShadow(bool collapsed) async {
    if (!Platform.isMacOS) return;
    try {
      await const MethodChannel(
        'dev.yureru/pip_native_window',
      ).invokeMethod<bool>('setCollapsedShadow', {'collapsed': collapsed});
    } catch (error) {
      traceDetachedPip(
        'PiP shadow update failed collapsed=$collapsed error=$error',
      );
    }
  }

  Future<void> _restoreExpandedWindowSize(Size size) async {
    await _configurePipResizeLimits(videoAspectRatio: videoAspectRatio);
    await windowManager.setSize(size);
  }

  Future<void> closeLocally() async {
    if (_closing) return;
    _closing = true;
    _moveTimer?.cancel();
    _edgePreviewTimer?.cancel();
    await beforeClose?.call();
    await windowManager.setPreventClose(false);
    await windowManager.close();
  }

  Future<void> suspend({bool hideWindow = true}) async {
    if (_closing) return;
    _moveTimer?.cancel();
    await beforeSuspend?.call();
    if (hideWindow) await windowManager.hide();
  }

  Future<void> hideWindow() => windowManager.hide();

  @override
  void onWindowClose() async {
    if (_closing) return;
    _closing = true;
    _moveTimer?.cancel();
    _edgePreviewTimer?.cancel();
    // Release the PiP decoder before notifying the host to resume its player.
    // Keep the native window alive until the host has had a chance to hide its
    // main window, or AppKit may bring Yureru to the front during the handoff.
    await beforeClose?.call();
    try {
      await channel.invokeMethod<void>('closed');
    } catch (_) {}
    await windowManager.setPreventClose(false);
    await windowManager.close();
  }
}

class DetachedPipApp extends StatelessWidget {
  const DetachedPipApp({
    super.key,
    required this.initialState,
    required this.channel,
    required this.windowBehavior,
  });
  final Map<String, Object?> initialState;
  final WindowMethodChannel channel;
  final DetachedPipWindowBehavior windowBehavior;

  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData.dark(useMaterial3: true),
    home: _DetachedPipPlayer(
      initialState: initialState,
      channel: channel,
      windowBehavior: windowBehavior,
    ),
  );
}

class _DetachedPipPlayer extends StatefulWidget {
  const _DetachedPipPlayer({
    required this.initialState,
    required this.channel,
    required this.windowBehavior,
  });
  final Map<String, Object?> initialState;
  final WindowMethodChannel channel;
  final DetachedPipWindowBehavior windowBehavior;

  @override
  State<_DetachedPipPlayer> createState() => _DetachedPipPlayerState();
}

class _DetachedPipPlayerState extends State<_DetachedPipPlayer> {
  late Map<String, Object?> _state = Map.of(widget.initialState);
  MediaKitPlaybackEngine? _engine;
  bool? _playbackIntentOverride;
  bool _applyingPlaybackIntent = false;
  bool _loading = false;
  double _speed = 1;
  bool _controlsVisible = false;
  bool _edgeHandleHovered = false;
  bool _closing = false;
  bool _transitionPresented = false;
  bool _suspended = false;
  bool _isLiveResizing = false;
  StreamSubscription<PlaybackSnapshot>? _snapshotSubscription;
  Future<void>? _playerDisposal;
  MediaKitPlaybackEngine? _videoSurfaceEngine;
  Widget? _videoSurface;
  DateTime? _lastPositionReportAt;
  DateTime? _lastControlsRefreshAt;
  bool _completionReported = false;
  double? _scrubPositionMs;
  String? _loadedMediaId;
  String? _loadedUri;
  bool? _loadedArtworkMode;
  int? _loadedTimelineOffsetMs;
  int? _loadedTrimEndMs;
  int? _videoOutputWidth;
  int? _videoOutputHeight;
  Timer? _videoOutputResizeTimer;
  Future<void> _loadQueue = Future<void>.value();

  String? get _mediaId => _state['mediaId'] as String?;
  String? get _uri => _state['uri'] as String?;
  bool get _artworkMode => _state['artworkMode'] == true;
  String? get _artworkPath => _state['artworkPath'] as String?;
  int get _timelineOffsetMs =>
      (_state['timelineOffsetMs'] as num?)?.toInt() ?? 0;
  int? get _trimEndMs => (_state['trimEndMs'] as num?)?.toInt();
  bool get _playing => _state['playing'] == true;
  int get _positionMs => (_state['positionMs'] as num?)?.toInt() ?? 0;
  int get _durationMs => (_state['durationMs'] as num?)?.toInt() ?? 0;

  Future<void> _applyAudioProcessing(
    MediaKitPlaybackEngine engine,
    Map<String, Object?> state,
  ) async {
    if (engine.supportsVolumeNormalization) {
      await engine.setVolumeNormalizationEnabled(
        state['normalizationEnabled'] == true,
      );
    }
    await engine.setAudioEffects(
      AudioEffectsSettings.fromJson(state['audioEffects']),
    );
    final rawGains = state['equalizerGains'];
    final gains = rawGains is List
        ? [
            for (final value in rawGains.take(5))
              if (value is num) value.toDouble(),
          ]
        : const <double>[];
    await engine.setEqualizerGains(
      gains.length == 5 ? gains : const [0, 0, 0, 0, 0],
    );
  }

  @override
  void initState() {
    super.initState();
    widget.windowBehavior.beforeClose = _disposePlayerWithTransition;
    widget.windowBehavior.beforeSuspend = _suspendPlayerWithTransition;
    widget.windowBehavior.onResize = _handleLiveWindowResize;
    widget.windowBehavior.onResized = _handleWindowResizeComplete;
    widget.windowBehavior.onCollapsed = _handleWindowCollapsed;
    widget.windowBehavior.onExpanded = _handleWindowExpanded;
    widget.channel.setMethodCallHandler(_handleHostMessage);
    unawaited(
      _loadCurrent().then((loaded) async {
        if (loaded && mounted) {
          setState(() => _transitionPresented = true);
          await WidgetsBinding.instance.endOfFrame;
        }
        try {
          await widget.channel.invokeMethod<void>('ready', loaded);
        } catch (_) {}
      }),
    );
  }

  Future<void> _disposePlayer() {
    final existing = _playerDisposal;
    if (existing != null) return existing;
    final disposal = _disposePlayerOnce();
    _playerDisposal = disposal;
    return disposal.whenComplete(() {
      if (identical(_playerDisposal, disposal)) _playerDisposal = null;
    });
  }

  Future<void> _disposePlayerOnce() async {
    await _snapshotSubscription?.cancel();
    _snapshotSubscription = null;
    final engine = _engine;
    _engine = null;
    _videoSurfaceEngine = null;
    _videoSurface = null;
    if (engine != null) await engine.dispose();
  }

  Future<void> _animateTransitionOut() async {
    if (!_transitionPresented || !mounted) return;
    setState(() => _transitionPresented = false);
    await Future<void>.delayed(const Duration(milliseconds: 220));
  }

  Future<void> _suspendPlayerWithTransition() async {
    await _animateTransitionOut();
    await _suspendPlayer();
  }

  Future<void> _disposePlayerWithTransition() async {
    await _animateTransitionOut();
    await _disposePlayer();
  }

  Widget _videoSurfaceFor(MediaKitPlaybackEngine engine) {
    if (!identical(_videoSurfaceEngine, engine) || _videoSurface == null) {
      _videoSurfaceEngine = engine;
      _videoSurface = RepaintBoundary(
        child: SizedBox.expand(child: engine.buildVideoView()),
      );
    }
    return _videoSurface!;
  }

  Future<void> _suspendPlayer() async {
    _suspended = true;
    // Let an in-flight source load finish its final pause/mute work before
    // disposing the decoder. Suspending during load otherwise races native
    // player teardown against mpv opening the file.
    await _loadQueue;
    final engine = _engine;
    if (engine == null) return;
    if (engine.snapshot.initialized) {
      await engine.pause();
      await engine.setVideoTrackEnabled(false);
      await engine.setVolume(0);
    }
    // Release the detached decoder before the host decoder takes over. Reusing
    // a paused media_kit player across PiP sessions can leave its native clock
    // or renderer stale on the second open; the next resume creates a fresh
    // engine from the captured playback state instead.
    await _disposePlayer();
  }

  void _beginHandleDrag(Offset globalPosition) {
    if (Platform.isMacOS) {
      // Flutter consumes the pointer on the video texture and handle, so
      // NSWindow's background-drag behavior never sees these mouse events.
      // Start the native AppKit drag once Flutter recognizes a pan; AppKit
      // then moves the window smoothly without per-frame position updates.
      unawaited(windowManager.startDragging());
      return;
    }
    widget.windowBehavior.beginUserDrag(globalPosition);
  }

  Future<void> _seekBy(int deltaMs) async {
    final engine = _engine;
    if (engine == null || !engine.snapshot.initialized) return;
    final targetMs = (engine.snapshot.position.inMilliseconds + deltaMs).clamp(
      0,
      engine.snapshot.duration.inMilliseconds > 0
          ? engine.snapshot.duration.inMilliseconds
          : 1 << 62,
    );
    await engine.seekTo(Duration(milliseconds: targetMs));
    await _send('seekTo', targetMs);
  }

  Future<Object?> _handleHostMessage(MethodCall call) async {
    if (call.method == 'resume' && call.arguments is Map) {
      traceDetachedPip('resume requested on existing child window');
      _state = Map<String, Object?>.from(call.arguments as Map);
      if (mounted) setState(() => _transitionPresented = false);
      await WidgetsBinding.instance.endOfFrame;
      _playbackIntentOverride = _state['playing'] == true;
      _completionReported = false;
      _closing = false;
      _suspended = false;
      await _configurePipResizeLimits(
        videoAspectRatio: widget.windowBehavior.videoAspectRatio,
      );
      await windowManager.setAlwaysOnTop(true);
      await windowManager.show();
      if (widget.windowBehavior.isCollapsed.value) {
        await widget.windowBehavior.expand();
      }
      final engine = _engine;
      final sourceChanged =
          _loadedMediaId != _mediaId ||
          _loadedUri != _uri ||
          _loadedArtworkMode != _artworkMode;
      if (engine == null || !engine.snapshot.initialized || sourceChanged) {
        if (sourceChanged && engine != null) await _disposePlayer();
        if (mounted) setState(() => _loading = true);
        // Do not report the reused PiP window as ready until its decoder has
        // loaded the new session. Otherwise the host pauses its own player
        // while this window is still reopening, which is most visible on the
        // second PiP launch.
        final loaded = await _loadCurrent();
        if (!loaded) {
          _suspended = true;
          await widget.windowBehavior.hideWindow();
          return false;
        }
      } else {
        final resumed = await _resumeExistingPlayer(engine);
        if (!resumed) {
          await _disposePlayer();
          final loaded = await _loadCurrent();
          if (!loaded) {
            _suspended = true;
            await widget.windowBehavior.hideWindow();
            return false;
          }
        }
      }
      final ratio = (_state['aspectRatio'] as num?)?.toDouble();
      if (ratio != null && ratio.isFinite && ratio > 0) {
        widget.windowBehavior.videoAspectRatio = ratio;
      }
      // A reused PiP window can keep the previous media's size and native
      // texture buffer when the media ID is unchanged. Recompute both on
      // every resume so a prior large/collapsed window cannot leave stale
      // black regions around the video.
      _videoSurfaceEngine = null;
      _videoSurface = null;
      await _applyVideoSize(_state);
      _videoOutputWidth = null;
      _videoOutputHeight = null;
      await _updateVideoOutputSizeFromWindow();
      if (mounted) setState(() => _transitionPresented = true);
      traceDetachedPip(
        'existing child window shown; player ready=${_engine?.snapshot.initialized == true}',
      );
      return true;
    }
    if (call.method == 'suspend') {
      return _suspendAndCapturePosition();
    }
    if (call.method == 'close') {
      await _disposePlayer();
      await widget.windowBehavior.closeLocally();
      return true;
    }
    if (call.method == 'seekTo') {
      final engine = _engine;
      final targetMs = (call.arguments as num?)?.toInt();
      if (engine == null || targetMs == null) return false;
      await engine.seekTo(Duration(milliseconds: targetMs));
      return true;
    }
    if (call.method == 'setVolume') {
      final volume = (call.arguments as num?)?.toDouble();
      if (volume == null) return false;
      await _engine?.setVolume(volume.clamp(0.0, 1.0).toDouble());
      return true;
    }
    if (call.method == 'setPlaying') {
      final engine = _engine;
      final playing = call.arguments == true;
      if (engine == null || !engine.snapshot.initialized) return false;
      _playbackIntentOverride = playing;
      _state = {..._state, 'playing': playing};
      if (playing) {
        await engine.play();
      } else {
        await engine.pause();
      }
      return true;
    }
    if (call.method == 'setSpeed') {
      final speed = (call.arguments as num?)?.toDouble();
      final engine = _engine;
      if (speed == null || engine == null || !engine.snapshot.initialized) {
        return false;
      }
      _speed = speed;
      await engine.setPlaybackRate(speed);
      if (mounted) setState(() {});
      return true;
    }
    if (call.method != 'sync' || call.arguments is! Map) return null;
    final incoming = Map<String, Object?>.from(call.arguments as Map);
    final hasPlaybackCommand = incoming.containsKey('playing');
    final next = <String, Object?>{..._state, ...incoming};
    if (hasPlaybackCommand) {
      _playbackIntentOverride = incoming['playing'] == true;
    } else if (_playbackIntentOverride != null) {
      next['playing'] = _playbackIntentOverride;
    }
    final previousId = _mediaId;
    final previousUri = _uri;
    final previousMode = _artworkMode;
    final previousOffset = _timelineOffsetMs;
    final previousTrimEnd = _trimEndMs;
    final previousRatio = (_state['aspectRatio'] as num?)?.toDouble();
    final previousWidth = (_state['videoWidth'] as num?)?.toDouble();
    final previousHeight = (_state['videoHeight'] as num?)?.toDouble();
    final sourceChanged =
        previousId != next['mediaId'] ||
        previousUri != next['uri'] ||
        previousMode != (next['artworkMode'] == true) ||
        previousOffset != ((next['timelineOffsetMs'] as num?)?.toInt() ?? 0) ||
        previousTrimEnd != (next['trimEndMs'] as num?)?.toInt();
    if (!sourceChanged) {
      // The detached decoder is the source of truth for its playback clock.
      // Periodic host syncs may carry a stale position (especially around an
      // end-of-track repeat); never let that overwrite the PiP position that
      // would be used if the detached player is resumed or reopened.
      final currentPosition = _engine?.snapshot.position.inMilliseconds;
      if (currentPosition != null && _engine?.snapshot.initialized == true) {
        next['positionMs'] = currentPosition;
      }
    }
    final audioProcessingChanged =
        _state['normalizationEnabled'] != next['normalizationEnabled'] ||
        jsonEncode(_state['audioEffects'] ?? const {}) !=
            jsonEncode(next['audioEffects'] ?? const {}) ||
        jsonEncode(_state['equalizerGains'] ?? const []) !=
            jsonEncode(next['equalizerGains'] ?? const []);
    if (sourceChanged) {
      next['videoWidth'] = incoming['videoWidth'];
      next['videoHeight'] = incoming['videoHeight'];
    } else {
      if (incoming['videoWidth'] == null && previousWidth != null) {
        next['videoWidth'] = previousWidth;
      }
      if (incoming['videoHeight'] == null && previousHeight != null) {
        next['videoHeight'] = previousHeight;
      }
    }
    final ratioChanged =
        previousRatio != (next['aspectRatio'] as num?)?.toDouble();
    final videoSizeChanged =
        previousWidth != (next['videoWidth'] as num?)?.toDouble() ||
        previousHeight != (next['videoHeight'] as num?)?.toDouble();
    if (!sourceChanged && _durationMs > 0) {
      // The detached decoder owns the visible timeline. The paused host can
      // report a stale full-source duration, which left a phantom remainder
      // (e.g. the artwork audio offset) at the right edge of the seek bar.
      next['durationMs'] = _durationMs;
    }
    final previousPlaying = _playing;
    _state = next;
    widget.windowBehavior.videoAspectRatio =
        (next['aspectRatio'] as num?)?.toDouble() ?? 16 / 9;
    if (sourceChanged || ratioChanged || previousPlaying != _playing) {
      setState(() {});
    }
    final decoderNeedsLoad =
        sourceChanged ||
        (!_suspended &&
            _uri?.isNotEmpty == true &&
            _engine?.snapshot.initialized != true);
    if (decoderNeedsLoad) {
      if (sourceChanged) _completionReported = false;
      if (!_suspended) {
        final loaded = await _loadCurrent();
        if (loaded &&
            (ratioChanged || videoSizeChanged || sourceChanged) &&
            !widget.windowBehavior.isCollapsed.value) {
          await _applyVideoSize(_state);
        }
      }
    } else {
      final engine = _engine;
      if (audioProcessingChanged && engine != null) {
        await _applyAudioProcessing(engine, next);
      }
      if ((ratioChanged || videoSizeChanged) &&
          !widget.windowBehavior.isCollapsed.value) {
        await _applyVideoSize(next);
      }
      await _synchronizePlayback(next, syncPlayback: hasPlaybackCommand);
    }
    return true;
  }

  Future<bool> _loadCurrent() {
    final operation = _loadQueue.then((_) async {
      if (_uri?.isNotEmpty == true &&
          _engine?.snapshot.initialized == true &&
          _loadedMediaId == _mediaId &&
          _loadedUri == _uri &&
          _loadedArtworkMode == _artworkMode &&
          _loadedTimelineOffsetMs == _timelineOffsetMs &&
          _loadedTrimEndMs == _trimEndMs) {
        return true;
      }
      return _loadCurrentOnce();
    });
    _loadQueue = operation.then<void>((_) {}, onError: (_, _) {});
    return operation;
  }

  Future<bool> _loadCurrentOnce() async {
    if (_uri == null || _uri!.isEmpty) {
      final old = _engine;
      _engine = null;
      _loadedMediaId = null;
      _loadedUri = null;
      _loadedArtworkMode = null;
      _loadedTimelineOffsetMs = null;
      _loadedTrimEndMs = null;
      await _snapshotSubscription?.cancel();
      _snapshotSubscription = null;
      if (old != null) await old.dispose();
      if (mounted) setState(() => _loading = false);
      return false;
    }
    final requestedState = Map<String, Object?>.from(_state);
    final requestedMediaId = requestedState['mediaId'] as String?;
    final requestedUri = requestedState['uri'] as String?;
    final requestedArtworkMode = requestedState['artworkMode'] == true;
    final requestedPositionMs =
        (requestedState['positionMs'] as num?)?.toInt() ?? 0;
    final requestedTimelineOffsetMs =
        (requestedState['timelineOffsetMs'] as num?)?.toInt() ?? 0;
    final requestedTrimEndMs = (requestedState['trimEndMs'] as num?)?.toInt();
    final requestedPlaying = requestedState['playing'] == true;
    setState(() => _loading = true);
    final engine = _engine ??= MediaKitPlaybackEngine();
    traceDetachedPip(
      'pip load start pos=$_positionMs playing=$_playing art=$_artworkMode',
    );
    _snapshotSubscription ??= engine.snapshots.listen((snapshot) {
      if (!mounted || _suspended || !snapshot.initialized) return;
      // Ignore events from the old source while a replacement is loading.
      if (_loadedMediaId != _mediaId || _loadedUri != _uri) return;
      if (!snapshot.completed &&
          snapshot.position.inMilliseconds <
              snapshot.duration.inMilliseconds - 1000) {
        _completionReported = false;
      }
      final now = DateTime.now();
      final previousPlaying = _playing;
      _state = {
        ..._state,
        'positionMs': snapshot.position.inMilliseconds,
        'durationMs': snapshot.duration.inMilliseconds,
        'playing': _playbackIntentOverride ?? snapshot.isPlaying,
      };
      final desiredPlayback = _playbackIntentOverride;
      if (desiredPlayback != null &&
          desiredPlayback != snapshot.isPlaying &&
          !_applyingPlaybackIntent) {
        _applyingPlaybackIntent = true;
        unawaited(() async {
          try {
            if (desiredPlayback) {
              await engine.play();
            } else {
              await engine.pause();
            }
          } finally {
            _applyingPlaybackIntent = false;
          }
        }());
      }
      final lastControlsRefreshAt = _lastControlsRefreshAt;
      if (_controlsVisible &&
          (previousPlaying != snapshot.isPlaying ||
              lastControlsRefreshAt == null ||
              now.difference(lastControlsRefreshAt).inMilliseconds >= 500)) {
        _lastControlsRefreshAt = now;
        setState(() {});
      }
      final previousReportAt = _lastPositionReportAt;
      if (snapshot.completed && !_completionReported) {
        _completionReported = true;
        _lastPositionReportAt = now;
        unawaited(
          _send('positionUpdate', {
            'mediaId': _mediaId,
            'positionMs': snapshot.position.inMilliseconds,
            'durationMs': snapshot.duration.inMilliseconds,
            'playing': snapshot.isPlaying,
            'completed': true,
          }),
        );
      } else if (previousReportAt == null ||
          now.difference(previousReportAt).inMilliseconds >= 500) {
        _lastPositionReportAt = now;
        unawaited(
          _send('positionUpdate', {
            'mediaId': _mediaId,
            'positionMs': snapshot.position.inMilliseconds,
            'durationMs': snapshot.duration.inMilliseconds,
            'playing': snapshot.isPlaying,
            'completed': snapshot.completed,
          }),
        );
      }
    });
    try {
      await _applyAudioProcessing(engine, requestedState);
      await engine.setVolume(
        ((requestedState['volume'] as num?)?.toDouble() ?? 1).clamp(0.0, 1.0),
      );
      await engine.setVideoTrackEnabled(!requestedArtworkMode);
      _speed = (requestedState['speed'] as num?)?.toDouble() ?? 1;
      await engine.setPlaybackRate(_speed);
      await engine.load(
        PlaybackSource(
          mediaId: requestedMediaId ?? 'pip',
          uri: requestedUri!,
          start: Duration(
            milliseconds: requestedPositionMs + requestedTimelineOffsetMs,
          ),
          timelineOffset: Duration(milliseconds: requestedTimelineOffsetMs),
          end: requestedTrimEndMs == null
              ? null
              : Duration(milliseconds: requestedTrimEndMs),
        ),
        autoplay: requestedPlaying && !_suspended,
      );
      var videoSize = engine.videoSize;
      if (videoSize == null && !requestedArtworkMode) {
        videoSize = await engine.readVideoSize();
      }
      if (videoSize != null && !requestedArtworkMode) {
        final ratio =
            engine.videoAspectRatio ?? videoSize.width / videoSize.height;
        final stillCurrent =
            _mediaId == requestedMediaId &&
            _uri == requestedUri &&
            _artworkMode == requestedArtworkMode;
        if (stillCurrent) {
          _state = {
            ..._state,
            'videoWidth': videoSize.width,
            'videoHeight': videoSize.height,
            'aspectRatio': ratio,
          };
          widget.windowBehavior.videoAspectRatio = ratio;
        }
        if (stillCurrent && !widget.windowBehavior.isCollapsed.value) {
          await _applyVideoSize(_state);
        }
      }
      _loadedMediaId = requestedMediaId;
      _loadedUri = requestedUri;
      _loadedArtworkMode = requestedArtworkMode;
      _loadedTimelineOffsetMs = requestedTimelineOffsetMs;
      _loadedTrimEndMs = requestedTrimEndMs;
      if (_suspended) {
        await engine.pause();
        await engine.setVideoTrackEnabled(false);
        await engine.setVolume(0);
      }
      traceDetachedPip(
        'pip load complete pos=${engine.snapshot.position.inMilliseconds} '
        'playing=${engine.snapshot.isPlaying}',
      );
      return true;
    } catch (error) {
      traceDetachedPip('pip load failed error=$error');
      // Keep the PiP shell open with a useful fallback instead of closing it.
      return false;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _synchronizePlayback(
    Map<String, Object?> next, {
    bool syncPlayback = true,
  }) async {
    final engine = _engine;
    if (_suspended || engine == null || !engine.snapshot.initialized) return;
    final shouldPlay = next['playing'] == true;
    // The PiP decoder owns the running clock. The host must never seek the
    // PiP player from its periodic (possibly stale) position snapshots.
    if (syncPlayback && shouldPlay != engine.snapshot.isPlaying) {
      if (shouldPlay) {
        await engine.play();
      } else {
        await engine.pause();
      }
    }
    final speed = (next['speed'] as num?)?.toDouble() ?? 1;
    if ((speed - _speed).abs() > 0.001) {
      _speed = speed;
      await engine.setPlaybackRate(speed);
    }
    final volume = (next['volume'] as num?)?.toDouble() ?? 1;
    if ((engine.volume - volume).abs() > 0.001) {
      await engine.setVolume(volume.clamp(0.0, 1.0));
    }
  }

  Future<void> _setPlaybackIntent(bool playing) async {
    final engine = _engine;
    if (engine == null) return;
    _playbackIntentOverride = playing;
    _state = {..._state, 'playing': playing};
    if (mounted) setState(() {});
    if (playing) {
      await engine.play();
    } else {
      await engine.pause();
    }
  }

  Future<bool> _resumeExistingPlayer(MediaKitPlaybackEngine engine) async {
    try {
      await engine.setVideoTrackEnabled(!_artworkMode);
      await engine.setVolume(
        ((_state['volume'] as num?)?.toDouble() ?? 1).clamp(0.0, 1.0),
      );
      _speed = (_state['speed'] as num?)?.toDouble() ?? 1;
      await engine.setPlaybackRate(_speed);
      await engine.seekTo(Duration(milliseconds: _positionMs));
      if (_playing) {
        await engine.play();
      } else {
        await engine.pause();
      }
      return true;
    } catch (error) {
      traceDetachedPip('existing PiP player resume failed error=$error');
      return false;
    }
  }

  Future<void> _send(String method, [Object? arguments]) async {
    try {
      await widget.channel.invokeMethod<void>(method, arguments);
    } catch (_) {}
  }

  Future<void> _closePip({bool restore = false}) async {
    if (_closing) return;
    _closing = true;
    try {
      final snapshot = await _suspendAndCapturePosition(hideWindow: restore);
      await widget.channel.invokeMethod<void>(
        restore ? 'restore' : 'closePip',
        snapshot,
      );
      if (!restore) {
        if (Platform.isMacOS) {
          try {
            await const MethodChannel('dev.yureru/pip_native_window')
                .invokeMethod<bool>('hideApplication')
                .timeout(const Duration(seconds: 2));
          } catch (_) {}
        }
        await widget.windowBehavior.hideWindow();
      }
    } catch (_) {}
    _closing = false;
  }

  Future<Map<String, Object?>> _suspendAndCapturePosition({
    bool hideWindow = true,
  }) async {
    final engine = _engine;
    final snapshot = await engine?.readCurrentSnapshot();
    final current = snapshot ?? engine?.snapshot;
    final state = <String, Object?>{
      ..._state,
      'positionMs': current?.position.inMilliseconds ?? _positionMs,
      'durationMs': current?.duration.inMilliseconds ?? _durationMs,
      'playing': current?.isPlaying ?? _playing,
      'completed': current?.completed ?? false,
    };
    _state = state;
    await widget.windowBehavior.suspend(hideWindow: hideWindow);
    return {
      'positionMs': state['positionMs'],
      'durationMs': state['durationMs'],
      'playing': state['playing'],
      'completed': state['completed'],
    };
  }

  @override
  void dispose() {
    _videoOutputResizeTimer?.cancel();
    widget.windowBehavior.onResize = null;
    widget.windowBehavior.onResized = null;
    widget.windowBehavior.onExpanded = null;
    widget.channel.setMethodCallHandler(null);
    unawaited(_disposePlayer());
    super.dispose();
  }

  void _showControls() {
    if (!_controlsVisible && mounted) {
      setState(() => _controlsVisible = true);
    }
  }

  void _hideControls() {
    if (_controlsVisible && mounted) {
      setState(() => _controlsVisible = false);
    }
  }

  String _formatClock(int milliseconds, {bool negative = false}) {
    final seconds = (milliseconds.abs() ~/ 1000);
    final minutes = seconds ~/ 60;
    final remainder = seconds % 60;
    return '${negative ? '-' : ''}$minutes:${remainder.toString().padLeft(2, '0')}';
  }

  void _matchVideoOutputToWindow(Size logicalSize, double devicePixelRatio) {
    final engine = _engine;
    if (engine == null || _artworkMode || logicalSize.isEmpty) return;
    // media_kit otherwise uploads the source's full-resolution frame into
    // Flutter's texture on every frame. PiP is much smaller than the source,
    // so render only enough pixels for the actual window while preserving its
    // physical pixel ratio. This is especially important for 4K/AV1 sources.
    final scale = devicePixelRatio.clamp(1.0, 3.0);
    var width = (logicalSize.width * scale).round().clamp(1, 1280);
    var height = (logicalSize.height * scale).round().clamp(1, 1280);
    final ratioValue = (_state['aspectRatio'] as num?)?.toDouble() ?? 16 / 9;
    final videoRatio = ratioValue.isFinite && ratioValue > 0
        ? ratioValue
        : 16 / 9;
    // The native texture should keep the video's own shape. Sizing its buffer
    // to an arbitrarily wide/tall window can bake black padding into the frame.
    if (width / height > videoRatio) {
      width = (height * videoRatio).round().clamp(1, 1280);
    } else {
      height = (width / videoRatio).round().clamp(1, 1280);
    }
    final maxDimension = width > height ? width : height;
    if (maxDimension > 1280) {
      final downscale = 1280 / maxDimension;
      width = (width * downscale).round().clamp(1, 1280);
      height = (height * downscale).round().clamp(1, 1280);
    }
    if (_videoOutputWidth == width && _videoOutputHeight == height) return;
    _videoOutputWidth = width;
    _videoOutputHeight = height;
    unawaited(
      engine.setVideoOutputSize(width: width, height: height).catchError((_) {
        _videoOutputWidth = null;
        _videoOutputHeight = null;
      }),
    );
  }

  Future<void> _applyVideoSize(Map<String, Object?> state) async {
    final ratio = (state['aspectRatio'] as num?)?.toDouble();
    if (ratio == null || !ratio.isFinite || ratio <= 0) return;
    try {
      final oldSize = await windowManager.getSize();
      final oldPosition = await windowManager.getPosition();
      final screenSize = await _visibleScreenSizeForCurrentWindow();
      final width = _pipWidthForVideo(
        screenSize: screenSize,
        aspectRatio: ratio,
        videoWidth: (state['videoWidth'] as num?)?.toDouble(),
        videoHeight: (state['videoHeight'] as num?)?.toDouble(),
      );
      final nextSize = Size(width, width / ratio);
      await _configurePipResizeLimits(videoAspectRatio: ratio);
      await windowManager.setSize(nextSize);
      await windowManager.setPosition(
        Offset(
          oldPosition.dx + (oldSize.width - nextSize.width) / 2,
          oldPosition.dy + (oldSize.height - nextSize.height) / 2,
        ),
      );
    } catch (_) {
      // Keep the current PiP dimensions if the window is being closed/moved.
    }
  }

  void _scheduleVideoOutputResize() {
    _videoOutputResizeTimer?.cancel();
    _videoOutputResizeTimer = Timer(const Duration(milliseconds: 100), () {
      unawaited(_updateVideoOutputSizeFromWindow());
    });
  }

  void _handleLiveWindowResize() {
    _isLiveResizing = true;
    _videoOutputResizeTimer?.cancel();
  }

  void _handleWindowResizeComplete() {
    _isLiveResizing = false;
    _scheduleVideoOutputResize();
  }

  void _handleWindowExpanded() {
    final engine = _engine;
    if (engine == null || !engine.snapshot.initialized) return;
    unawaited(() async {
      _videoSurfaceEngine = null;
      _videoSurface = null;
      _videoOutputWidth = null;
      _videoOutputHeight = null;
      if (mounted) setState(() {});
      await engine.setVideoTrackEnabled(!_artworkMode);
      await _applyVideoSize(_state);
      await _updateVideoOutputSizeFromWindow();
    }());
  }

  Future<void> _handleWindowCollapsed() async {
    _videoOutputResizeTimer?.cancel();
    // Some macOS video outputs leave a black native surface behind after the
    // Flutter texture is unmounted. Pause only video decoding while the PiP is
    // hidden at the edge; audio and its playback clock continue normally.
    _videoSurfaceEngine = null;
    _videoSurface = null;
    final engine = _engine;
    if (engine != null && !_artworkMode) {
      await engine.setVideoTrackEnabled(false);
    }
    _videoOutputWidth = null;
    _videoOutputHeight = null;
  }

  Future<void> _updateVideoOutputSizeFromWindow() async {
    if (!mounted ||
        _suspended ||
        _isLiveResizing ||
        widget.windowBehavior.isCollapsed.value) {
      return;
    }
    try {
      final size = await windowManager.getSize();
      if (!mounted ||
          _suspended ||
          _isLiveResizing ||
          widget.windowBehavior.isCollapsed.value) {
        return;
      }
      _matchVideoOutputToWindow(size, MediaQuery.devicePixelRatioOf(context));
    } catch (_) {
      // A transient bounds lookup during live resize should not interrupt PiP.
    }
  }

  Widget _glassButton({
    required Widget icon,
    required VoidCallback onPressed,
    required double diameter,
    String? label,
  }) => Semantics(
    button: true,
    label: label,
    child: ClipOval(
      child: Material(
        // A live backdrop blur over a decoded video forces the compositor to
        // resample the video whenever controls repaint. A translucent solid
        // fill keeps controls readable without adding a full-frame blur pass.
        color: const Color(0x66E8EDF2),
        shape: const CircleBorder(
          side: BorderSide(color: Color(0xBFFFFFFF), width: 1.5),
        ),
        child: InkWell(
          onTap: onPressed,
          customBorder: const CircleBorder(),
          child: SizedBox(
            width: diameter,
            height: diameter,
            child: Center(child: icon),
          ),
        ),
      ),
    ),
  );

  Widget _seekBar(double scale) {
    final duration = _durationMs.clamp(1, 1 << 62).toDouble();
    final position = (_scrubPositionMs ?? _positionMs.toDouble())
        .clamp(0, duration)
        .toDouble();
    final remaining = (_durationMs - position.round()).clamp(0, 1 << 62);
    return ClipRRect(
      borderRadius: BorderRadius.circular(30),
      child: Container(
        height: 58 * scale,
        decoration: BoxDecoration(
          color: const Color(0xB3000000),
          borderRadius: BorderRadius.circular(30),
          border: Border.all(color: const Color(0xBFFFFFFF), width: 1.5),
        ),
        padding: EdgeInsets.symmetric(horizontal: 17 * scale),
        child: Row(
          children: [
            Text(
              _formatClock(position.round()),
              style: TextStyle(
                color: Color(0xCCFFFFFF),
                fontSize: 13 * scale,
                fontWeight: FontWeight.w600,
              ),
            ),
            SizedBox(width: 12 * scale),
            Expanded(
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 8 * scale,
                  activeTrackColor: const Color(0xFFF2F2F2),
                  inactiveTrackColor: const Color(0x66FFFFFF),
                  thumbColor: const Color(0xFFF2F2F2),
                  overlayShape: SliderComponentShape.noOverlay,
                  thumbShape: RoundSliderThumbShape(
                    enabledThumbRadius: 7 * scale,
                  ),
                ),
                child: semanticsSafeSlider(
                  Slider(
                    min: 0,
                    max: duration,
                    value: position,
                    onChangeStart: (_) => _showControls(),
                    onChanged: (value) => setState(() {
                      _scrubPositionMs = value;
                    }),
                    onChangeEnd: (value) {
                      _scrubPositionMs = null;
                      unawaited(
                        _engine?.seekTo(Duration(milliseconds: value.round())),
                      );
                      _send('seekTo', value.round());
                    },
                  ),
                ),
              ),
            ),
            SizedBox(width: 12 * scale),
            Text(
              _formatClock(remaining, negative: true),
              style: TextStyle(
                color: Color(0xCCFFFFFF),
                fontSize: 13 * scale,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final art = _artworkPath;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: MouseRegion(
        onEnter: (_) => _showControls(),
        onHover: (_) => _showControls(),
        onExit: (_) => _hideControls(),
        child: ValueListenableBuilder<bool>(
          valueListenable: widget.windowBehavior.isCollapsed,
          builder: (context, collapsed, _) {
            return ValueListenableBuilder<bool>(
              valueListenable: widget.windowBehavior.isCollapsedOnRight,
              builder: (context, onRight, _) => ValueListenableBuilder<bool>(
                valueListenable: widget.windowBehavior.isNearScreenEdge,
                builder: (context, nearScreenEdge, _) => LayoutBuilder(
                  builder: (context, constraints) {
                    // Collapsing removes the video widget, while the decoder
                    // remains alive so audio and playback position continue.
                    final size = constraints.biggest;
                    if (!_loading && !_isLiveResizing && !collapsed) {
                      _matchVideoOutputToWindow(
                        size,
                        MediaQuery.devicePixelRatioOf(context),
                      );
                    }
                    final scale =
                        (size.width / 400 < size.height / 225
                                ? size.width / 400
                                : size.height / 225)
                            .clamp(0.35, 1.5);
                    final iconScale = scale;
                    final pipControlScale = (size.shortestSide / 225).clamp(
                      0.35,
                      1.5,
                    );
                    final handleHeight = math.min(
                      _collapsedHandleHeight,
                      size.height,
                    );
                    return AnimatedOpacity(
                      duration: const Duration(milliseconds: 120),
                      opacity: nearScreenEdge && !collapsed ? 0.42 : 1,
                      child: AnimatedOpacity(
                        duration: const Duration(milliseconds: 220),
                        curve: Curves.easeOutCubic,
                        opacity: _transitionPresented ? 1 : 0,
                        child: AnimatedScale(
                          duration: const Duration(milliseconds: 260),
                          curve: Curves.easeOutCubic,
                          scale: _transitionPresented ? 1 : 0.84,
                          child: ClipRect(
                            child: Stack(
                              fit: StackFit.expand,
                              clipBehavior: Clip.hardEdge,
                              children: [
                                if (!collapsed)
                                  const Positioned.fill(
                                    child: ColoredBox(color: Colors.black),
                                  ),
                                if (!collapsed)
                                  Positioned(
                                    left: 0,
                                    top: 0,
                                    width: size.width,
                                    height: size.height,
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: _showControls,
                                      // On macOS AppKit moves the window natively;
                                      // one setPosition per Flutter pointer event
                                      // makes the video stutter while dragging.
                                      onPanStart: (details) => _beginHandleDrag(
                                        details.globalPosition,
                                      ),
                                      onPanUpdate: Platform.isMacOS
                                          ? null
                                          : (details) => widget.windowBehavior
                                                .moveUserDrag(
                                                  details.globalPosition,
                                                ),
                                      onPanEnd: Platform.isMacOS
                                          ? null
                                          : (details) => unawaited(
                                              widget.windowBehavior.endUserDrag(
                                                details
                                                    .velocity
                                                    .pixelsPerSecond,
                                              ),
                                            ),
                                      onPanCancel: Platform.isMacOS
                                          ? null
                                          : () => unawaited(
                                              widget.windowBehavior
                                                  .endUserDrag(),
                                            ),
                                      child:
                                          _artworkMode &&
                                              art != null &&
                                              File(art).existsSync()
                                          ? Center(
                                              child: Image.file(
                                                File(art),
                                                fit: BoxFit.contain,
                                              ),
                                            )
                                          : _engine != null
                                          ? _videoSurfaceFor(_engine!)
                                          : const Center(
                                              child: Icon(
                                                Icons.video_library_outlined,
                                                size: 42,
                                                color: Colors.white54,
                                              ),
                                            ),
                                    ),
                                  ),
                                if (collapsed)
                                  Align(
                                    alignment: onRight
                                        ? Alignment.centerLeft
                                        : Alignment.centerRight,
                                    child: MouseRegion(
                                      cursor: SystemMouseCursors.click,
                                      onEnter: (_) => setState(
                                        () => _edgeHandleHovered = true,
                                      ),
                                      onExit: (_) => setState(
                                        () => _edgeHandleHovered = false,
                                      ),
                                      child: GestureDetector(
                                        onPanStart: (details) =>
                                            _beginHandleDrag(
                                              details.globalPosition,
                                            ),
                                        onPanUpdate: Platform.isMacOS
                                            ? null
                                            : (details) => widget.windowBehavior
                                                  .moveUserDrag(
                                                    details.globalPosition,
                                                  ),
                                        onPanEnd: Platform.isMacOS
                                            ? null
                                            : (details) => unawaited(
                                                widget.windowBehavior
                                                    .endUserDrag(
                                                      details
                                                          .velocity
                                                          .pixelsPerSecond,
                                                    ),
                                              ),
                                        onPanCancel: Platform.isMacOS
                                            ? null
                                            : () => unawaited(
                                                widget.windowBehavior
                                                    .endUserDrag(),
                                              ),
                                        child: AnimatedContainer(
                                          duration: const Duration(
                                            milliseconds: 180,
                                          ),
                                          curve: Curves.easeOutCubic,
                                          width: _collapsedHandleWidth,
                                          height: handleHeight,
                                          decoration: BoxDecoration(
                                            gradient: LinearGradient(
                                              begin: Alignment.topLeft,
                                              end: Alignment.bottomRight,
                                              colors: _edgeHandleHovered
                                                  ? const [
                                                      Color(0xFF77797D),
                                                      Color(0xFF55575B),
                                                    ]
                                                  : const [
                                                      Color(0xFF66676B),
                                                      Color(0xFF55565A),
                                                    ],
                                            ),
                                            borderRadius:
                                                BorderRadius.horizontal(
                                                  left: Radius.circular(
                                                    onRight ? 16 : 12,
                                                  ),
                                                  right: Radius.circular(
                                                    onRight ? 12 : 16,
                                                  ),
                                                ),
                                            border: Border.all(
                                              color: _edgeHandleHovered
                                                  ? const Color(0xFFE0E0E0)
                                                  : const Color(0xFF929292),
                                              width: _edgeHandleHovered
                                                  ? 2
                                                  : 1.5,
                                            ),
                                            boxShadow: [
                                              BoxShadow(
                                                color: Colors.black.withValues(
                                                  alpha: _edgeHandleHovered
                                                      ? 0.38
                                                      : 0.25,
                                                ),
                                                blurRadius: _edgeHandleHovered
                                                    ? 18
                                                    : 12,
                                                offset: const Offset(0, 2),
                                              ),
                                            ],
                                          ),
                                          clipBehavior: Clip.antiAlias,
                                          child: Material(
                                            type: MaterialType.transparency,
                                            child: InkWell(
                                              onTap:
                                                  widget.windowBehavior.expand,
                                              child: Center(
                                                child: AnimatedSlide(
                                                  duration: const Duration(
                                                    milliseconds: 180,
                                                  ),
                                                  curve: Curves.easeOutCubic,
                                                  offset: Offset(
                                                    _edgeHandleHovered
                                                        ? (onRight
                                                              ? -0.08
                                                              : 0.08)
                                                        : 0,
                                                    0,
                                                  ),
                                                  child: AnimatedScale(
                                                    duration: const Duration(
                                                      milliseconds: 180,
                                                    ),
                                                    curve: Curves.easeOutCubic,
                                                    scale: _edgeHandleHovered
                                                        ? 1.05
                                                        : 1,
                                                    child: Icon(
                                                      onRight
                                                          ? Icons
                                                                .chevron_left_rounded
                                                          : Icons
                                                                .chevron_right_rounded,
                                                      size: math.min(
                                                        18,
                                                        math.max(
                                                          13,
                                                          handleHeight * 0.2,
                                                        ),
                                                      ),
                                                      color: const Color(
                                                        0xFFE5E5E5,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                if (!collapsed && _loading)
                                  const Center(
                                    child: SizedBox.square(
                                      dimension: 26,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    ),
                                  ),
                                if (!collapsed && _controlsVisible) ...[
                                  Positioned(
                                    top: 8 * pipControlScale,
                                    left: 0,
                                    child: SizedBox.square(
                                      dimension: 56,
                                      child: Center(
                                        child: _glassButton(
                                          label: 'Close PiP',
                                          diameter: 34 * pipControlScale,
                                          onPressed: () => _closePip(),
                                          icon: Icon(
                                            Icons.close,
                                            color: Colors.white,
                                            size: 23 * pipControlScale,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  Positioned(
                                    // Keep both window actions at the top corners,
                                    // matching standard floating-player controls.
                                    top: 8 * pipControlScale,
                                    right: 0,
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onPanStart: (details) => _beginHandleDrag(
                                        details.globalPosition,
                                      ),
                                      onPanUpdate: Platform.isMacOS
                                          ? null
                                          : (details) => widget.windowBehavior
                                                .moveUserDrag(
                                                  details.globalPosition,
                                                ),
                                      onPanEnd: Platform.isMacOS
                                          ? null
                                          : (details) => unawaited(
                                              widget.windowBehavior.endUserDrag(
                                                details
                                                    .velocity
                                                    .pixelsPerSecond,
                                              ),
                                            ),
                                      onPanCancel: Platform.isMacOS
                                          ? null
                                          : () => unawaited(
                                              widget.windowBehavior
                                                  .endUserDrag(),
                                            ),
                                      child: SizedBox.square(
                                        dimension: 56,
                                        child: Center(
                                          child: _glassButton(
                                            label: 'Return to Yureru',
                                            diameter: 34 * pipControlScale,
                                            onPressed: () =>
                                                _closePip(restore: true),
                                            icon: PipWindowIcon(
                                              size: 26 * pipControlScale,
                                              isPipActive: true,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  Center(
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        _glassButton(
                                          label: 'Back 10 seconds',
                                          diameter: 60 * scale,
                                          onPressed: () => _seekBy(-10000),
                                          icon: Icon(
                                            Icons.replay_10_rounded,
                                            color: Colors.white,
                                            size: 42 * iconScale,
                                          ),
                                        ),
                                        SizedBox(width: 16 * scale),
                                        _glassButton(
                                          label: _playing ? 'Pause' : 'Play',
                                          diameter: 90 * scale,
                                          onPressed: () {
                                            unawaited(
                                              _setPlaybackIntent(!_playing),
                                            );
                                          },
                                          icon: Icon(
                                            _playing
                                                ? Icons.pause_rounded
                                                : Icons.play_arrow_rounded,
                                            color: Colors.white,
                                            size: 58 * iconScale,
                                          ),
                                        ),
                                        SizedBox(width: 16 * scale),
                                        _glassButton(
                                          label: 'Forward 10 seconds',
                                          diameter: 60 * scale,
                                          onPressed: () => _seekBy(10000),
                                          icon: Icon(
                                            Icons.forward_10_rounded,
                                            color: Colors.white,
                                            size: 42 * iconScale,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (_durationMs > 0)
                                    Positioned(
                                      left: 14 * scale,
                                      right: 14 * scale,
                                      bottom: 12 * scale,
                                      child: _seekBar(scale),
                                    ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
