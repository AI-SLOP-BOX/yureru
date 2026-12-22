import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../app_state.dart';
import '../../platform/keyboard_shortcuts.dart';
import '../../platform/window_utils.dart';
import '../../playback/playback_engine.dart';
import '../i18n.dart';
import '../theme.dart';
import 'picture_in_picture_button.dart';
import 'temporary_space_drop_target.dart';
import 'yureru_logo.dart';

/// Top bar: logo-home + global search + window/panel icon actions.
class TopBar extends ConsumerStatefulWidget {
  final VoidCallback onOpenSearch;
  final ValueChanged<String> onSubmitSearch;
  final VoidCallback? onOpenFile;
  final VoidCallback? onSaveTemporary;
  final VoidCallback? onOpenSpace;
  final VoidCallback? onToggleSidebar;
  final VoidCallback? onSidebarHover;
  final VoidCallback? onSidebarHoverEnd;
  final bool sidebarPinned;
  final bool sidebarRevealed;
  final VoidCallback? onToggleQueuePin;
  final bool queuePinned;
  final bool showMenuButton;
  final double leadingBrandSpace;
  final bool ambient;
  final double leadingInset;
  const TopBar({
    super.key,
    required this.onOpenSearch,
    required this.onSubmitSearch,
    this.onOpenFile,
    this.onSaveTemporary,
    this.onOpenSpace,
    this.onToggleSidebar,
    this.onSidebarHover,
    this.onSidebarHoverEnd,
    this.sidebarPinned = false,
    this.sidebarRevealed = false,
    this.onToggleQueuePin,
    this.queuePinned = false,
    this.showMenuButton = true,
    this.leadingBrandSpace = 0,
    this.ambient = false,
    this.leadingInset = 0,
  });

  @override
  ConsumerState<TopBar> createState() => _TopBarState();
}

class _TopBarState extends ConsumerState<TopBar> {
  late final TextEditingController _ctrl;
  late final FocusNode _searchFocusNode;
  Timer? _debounceTimer;
  bool _searchHasFocus = false;
  bool _showExpandedSearchOnVeryCompact = false;
  bool _backButtonPressed = false;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: ref.read(searchQueryProvider));
    _searchFocusNode = FocusNode();
    _searchFocusNode.addListener(_onFocusChange);
    _searchFocusNode.onKeyEvent = (node, event) {
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.escape) {
        if (_ctrl.text.isNotEmpty) {
          _clearSearch();
        } else {
          _searchFocusNode.unfocus();
          if (mounted && _showExpandedSearchOnVeryCompact) {
            setState(() => _showExpandedSearchOnVeryCompact = false);
          }
        }
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    };
  }

  void _onFocusChange() {
    if (mounted && _searchHasFocus != _searchFocusNode.hasFocus) {
      final losingFocus = !_searchFocusNode.hasFocus;
      setState(() {
        _searchHasFocus = _searchFocusNode.hasFocus;
        if (losingFocus && _ctrl.text.isEmpty) {
          _showExpandedSearchOnVeryCompact = false;
        }
      });
    }
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _searchFocusNode.removeListener(_onFocusChange);
    _searchFocusNode.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  void _onSearchChanged(String v) {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(milliseconds: 200), () {
      if (mounted) {
        ref.read(searchQueryProvider.notifier).state = v;
      }
    });
  }

  void _onSearchSubmitted(String v) {
    _debounceTimer?.cancel();
    ref.read(searchQueryProvider.notifier).state = v;
    _searchFocusNode.unfocus();
    if (v.trim().isNotEmpty) widget.onSubmitSearch(v.trim());
  }

  void _clearSearch() {
    _debounceTimer?.cancel();
    _ctrl.clear();
    ref.read(searchQueryProvider.notifier).state = '';
  }

  @override
  Widget build(BuildContext context) {
    final collapsed = ref.watch(sidebarCollapsedProvider);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    // Listen to external searchQueryProvider changes safely:
    // Protect IME composition and user active editing from being clobbered or resetting cursor.
    ref.listen<String>(searchQueryProvider, (previous, next) {
      _debounceTimer?.cancel();
      // If user is actively typing in the field or IME is composing, do not overwrite controller
      if (_searchFocusNode.hasFocus || _ctrl.value.isComposingRangeValid) {
        return;
      }
      if (_ctrl.text != next) {
        _ctrl.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: next.length),
        );
      }
    });

    final iconColor = themeTextSub(context);
    // Keep the global search available while playing, but don't paint an
    // opaque surface over the sampled ambient glow. That solid pill made the
    // toolbar look like two unrelated color bands in ambient mode.
    final searchBgColor = widget.ambient
        ? (isDark
              ? Colors.white.withValues(alpha: 0.08)
              : Colors.black.withValues(alpha: 0.025))
        : theme.colorScheme.surfaceContainer;
    final searchBorderColor = _searchHasFocus
        ? (isDark
              ? themeAccentHighlight(context).withValues(alpha: 0.7)
              : themeAccent(context).withValues(alpha: 0.6))
        : widget.ambient
        ? (isDark
              ? Colors.white.withValues(alpha: 0.18)
              : Colors.black.withValues(alpha: 0.10))
        : (isDark ? kGlassBorder : const Color(0x1A000000));

    final hintColor = themeTextSub(context);
    final inputTextColor = isDark ? kTextPrimary : Colors.black87;
    final shortcutBadgeBg = isDark
        ? kGlassHighlight
        : Colors.black.withValues(alpha: 0.06);
    final shortcutTextColor = isDark ? kTextSub : Colors.black54;

    final isMacOS = defaultTargetPlatform == TargetPlatform.macOS;
    final shortcuts = ref.watch(keyboardShortcutsProvider);
    final focusSearchShortcut = shortcuts[AppShortcutAction.focusSearch]!;
    final openFileShortcut = shortcuts[AppShortcutAction.openFile]!;
    final globalSearchShortcut = shortcuts[AppShortcutAction.globalSearch]!;
    final isDesktop =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux);
    final supportsPictureInPicture =
        isDesktop ||
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    final canPictureInPicture = ref.watch(
      queueProvider.select((queue) => queue.hasCurrent),
    );
    final currentId = ref.watch(
      queueProvider.select((queue) => queue.currentId),
    );
    final currentIsTemporary =
        currentId != null &&
        ref.watch(
          libraryProvider.select(
            (library) => library.byId(currentId)?.isTemporary ?? false,
          ),
        );

    return LayoutBuilder(
      builder: (context, constraints) {
        final isCompact = constraints.maxWidth < 740;
        final isVeryCompact = constraints.maxWidth < 560;
        final menuMarkSize = isCompact ? 32.0 : 22.0;

        // Keep a compact search field beside Space on phone-sized layouts.
        // The expanded mode remains available from the keyboard shortcut.
        final isCompactExpanded =
            isVeryCompact && _showExpandedSearchOnVeryCompact;
        final inlineCompactSearch =
            isVeryCompact && !_showExpandedSearchOnVeryCompact;

        void closeCompactSearch() {
          _searchFocusNode.unfocus();
          _clearSearch();
          if (mounted && _showExpandedSearchOnVeryCompact) {
            setState(() => _showExpandedSearchOnVeryCompact = false);
          }
        }

        final content = CallbackShortcuts(
          bindings: {
            // ⌘F / Ctrl+F: Focus the in-page search bar
            // Scoped: Only trigger if the current route is active (prevents hijacking modal / sub-view Ctrl+F)
            SingleActivator(
              focusSearchShortcut.key ?? LogicalKeyboardKey.keyF,
              meta: focusSearchShortcut.meta,
              control: focusSearchShortcut.control,
              alt: focusSearchShortcut.alt,
              shift: focusSearchShortcut.shift,
            ): () {
              if (ModalRoute.of(context)?.isCurrent != true) return;
              if (isVeryCompact) {
                setState(() => _showExpandedSearchOnVeryCompact = true);
              }
              _searchFocusNode.requestFocus();
            },
            SingleActivator(
              openFileShortcut.key ?? LogicalKeyboardKey.keyO,
              meta: openFileShortcut.meta,
              control: openFileShortcut.control,
              alt: openFileShortcut.alt,
              shift: openFileShortcut.shift,
            ): () {
              if (ModalRoute.of(context)?.isCurrent != true) return;
              widget.onOpenFile?.call();
            },
          },
          child: AnimatedPadding(
            key: const ValueKey('shell-topbar-chrome-insets'),
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
            padding: EdgeInsets.fromLTRB(16 + widget.leadingInset, 12, 16, 8),
            child: Row(
              children: [
                if (!isCompactExpanded && widget.showMenuButton) ...[
                  Builder(
                    builder: (bContext) {
                      final scaffold = Scaffold.maybeOf(bContext);
                      final hasDrawer = scaffold?.hasDrawer == true;
                      if (widget.onToggleSidebar != null && !hasDrawer) {
                        return MouseRegion(
                          onEnter: (_) => widget.onSidebarHover?.call(),
                          onExit: (_) => widget.onSidebarHoverEnd?.call(),
                          child: YureruMarkButton(
                            buttonKey: const ValueKey('desktop-sidebar-toggle'),
                            size: menuMarkSize,
                            revealed: widget.sidebarRevealed,
                            active: widget.sidebarPinned,
                            tooltip: ref.tr(
                              widget.sidebarPinned
                                  ? 'unpin_sidebar'
                                  : 'pin_sidebar',
                            ),
                            onPressed: widget.onToggleSidebar!,
                          ),
                        );
                      }
                      if (hasDrawer) {
                        return YureruMarkButton(
                          buttonKey: const ValueKey('mobile-drawer-toggle'),
                          tooltip: ref.tr('menu'),
                          size: menuMarkSize,
                          revealed: widget.sidebarRevealed,
                          onPressed: () {
                            if (scaffold?.isDrawerOpen == true) {
                              scaffold?.closeDrawer();
                            } else {
                              scaffold?.openDrawer();
                            }
                          },
                        );
                      }
                      return IconButton(
                        key: widget.onToggleSidebar == null
                            ? null
                            : const ValueKey('desktop-sidebar-toggle'),
                        tooltip: widget.onToggleSidebar != null
                            ? ref.tr(
                                widget.sidebarPinned
                                    ? 'unpin_sidebar'
                                    : 'pin_sidebar',
                              )
                            : (collapsed
                                  ? ref.tr('show_sidebar')
                                  : ref.tr('hide_sidebar')),
                        icon: YureruMark(size: menuMarkSize),
                        onPressed: () {
                          if (widget.onToggleSidebar != null) {
                            widget.onToggleSidebar!();
                          } else {
                            ref.read(sidebarCollapsedProvider.notifier).state =
                                !collapsed;
                          }
                        },
                      );
                    },
                  ),
                  const SizedBox(width: 12),
                ] else if (!isCompactExpanded &&
                    widget.leadingBrandSpace > 0) ...[
                  SizedBox(width: widget.leadingBrandSpace),
                ] else if (isCompactExpanded) ...[
                  // Back button when search is expanded full-width on very small screens
                  IconButton(
                    tooltip: ref.tr('close'),
                    icon: Icon(
                      Icons.arrow_back_rounded,
                      size: 22,
                      color: iconColor,
                    ),
                    onPressed: closeCompactSearch,
                  ),
                  const SizedBox(width: 4),
                ],

                // Search uses the otherwise empty toolbar space on very small
                // screens, while keeping the Space shortcut visible.
                if (inlineCompactSearch) ...[
                  Expanded(
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        Positioned.fill(
                          child: AnimatedOpacity(
                            duration: const Duration(milliseconds: 180),
                            curve: Curves.easeOut,
                            opacity: _searchHasFocus ? 1 : 0,
                            child: Container(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(22),
                                boxShadow: [
                                  BoxShadow(
                                    color: themeAccent(
                                      context,
                                    ).withValues(alpha: isDark ? 0.28 : 0.18),
                                    blurRadius: 10,
                                    spreadRadius: 1,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        AnimatedContainer(
                          duration: const Duration(milliseconds: 180),
                          height: 42,
                          decoration: BoxDecoration(
                            color: searchBgColor,
                            borderRadius: BorderRadius.circular(22),
                            border: Border.all(
                              color: searchBorderColor,
                              width: _searchHasFocus ? 1.5 : 1,
                            ),
                          ),
                          child: Row(
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(
                                  left: 12,
                                  right: 7,
                                ),
                                child: Icon(
                                  Icons.search_rounded,
                                  size: 18,
                                  color: iconColor,
                                ),
                              ),
                              Expanded(
                                child: Semantics(
                                  label: ref.tr('search_library'),
                                  textField: true,
                                  child: TextField(
                                    key: const ValueKey(
                                      'compact-inline-search',
                                    ),
                                    controller: _ctrl,
                                    focusNode: _searchFocusNode,
                                    onChanged: _onSearchChanged,
                                    textInputAction: TextInputAction.search,
                                    onSubmitted: _onSearchSubmitted,
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: inputTextColor,
                                    ),
                                    decoration: InputDecoration(
                                      hintText: ref.tr('search'),
                                      filled: false,
                                      fillColor: Colors.transparent,
                                      hintStyle: TextStyle(
                                        fontSize: 13,
                                        color: hintColor,
                                      ),
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                      isDense: true,
                                      contentPadding:
                                          const EdgeInsets.symmetric(
                                            vertical: 10,
                                          ),
                                    ),
                                  ),
                                ),
                              ),
                              if (constraints.maxWidth >= 360)
                                Consumer(
                                  builder: (context, ref, _) {
                                    final hasText = ref.watch(
                                      searchQueryProvider.select(
                                        (query) => query.isNotEmpty,
                                      ),
                                    );
                                    if (hasText) {
                                      return IconButton(
                                        tooltip: ref.tr('clear'),
                                        visualDensity: VisualDensity.compact,
                                        iconSize: 17,
                                        onPressed: _clearSearch,
                                        icon: Icon(
                                          Icons.clear_rounded,
                                          size: 17,
                                          color: iconColor,
                                        ),
                                      );
                                    }
                                    return Padding(
                                      padding: const EdgeInsets.only(right: 8),
                                      child: Tooltip(
                                        message: ref.tr('global_search_tip'),
                                        child: InkWell(
                                          onTap: widget.onOpenSearch,
                                          borderRadius: BorderRadius.circular(
                                            6,
                                          ),
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 7,
                                              vertical: 3,
                                            ),
                                            decoration: BoxDecoration(
                                              color: shortcutBadgeBg,
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                              border: Border.all(
                                                color: shortcutBadgeBg,
                                              ),
                                            ),
                                            child: Icon(
                                              Icons.manage_search_rounded,
                                              size: 17,
                                              color: shortcutTextColor,
                                            ),
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ] else ...[
                  Expanded(
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 580),
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => _searchFocusNode.requestFocus(),
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              // Fixed static blur layer with opacity transition:
                              // Avoids expensive per-frame Gaussian blur re-rasterization spikes on GPU
                              Positioned.fill(
                                child: AnimatedOpacity(
                                  duration: const Duration(milliseconds: 180),
                                  curve: Curves.easeOut,
                                  opacity: _searchHasFocus ? 1.0 : 0.0,
                                  child: Container(
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(24),
                                      boxShadow: [
                                        BoxShadow(
                                          color: themeAccent(context)
                                              .withValues(
                                                alpha: isDark ? 0.28 : 0.18,
                                              ),
                                          blurRadius: 10,
                                          spreadRadius: 1,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              AnimatedContainer(
                                duration: const Duration(milliseconds: 180),
                                height: 42,
                                decoration: BoxDecoration(
                                  color: searchBgColor,
                                  borderRadius: BorderRadius.circular(24),
                                  border: Border.all(
                                    color: searchBorderColor,
                                    width: _searchHasFocus ? 1.5 : 1,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.only(
                                        left: 14,
                                        right: 10,
                                      ),
                                      child: Icon(
                                        Icons.search_rounded,
                                        size: 20,
                                        color: isDark
                                            ? kTextSub
                                            : Colors.black45,
                                      ),
                                    ),
                                    Expanded(
                                      child: Semantics(
                                        label: ref.tr('search_library'),
                                        textField: true,
                                        child: TextField(
                                          controller: _ctrl,
                                          focusNode: _searchFocusNode,
                                          onChanged: _onSearchChanged,
                                          textInputAction:
                                              TextInputAction.search,
                                          onSubmitted: _onSearchSubmitted,
                                          contextMenuBuilder:
                                              (context, editableTextState) {
                                                return AdaptiveTextSelectionToolbar.editableText(
                                                  editableTextState:
                                                      editableTextState,
                                                );
                                              },
                                          style: TextStyle(
                                            fontSize: 14,
                                            color: inputTextColor,
                                          ),
                                          decoration: InputDecoration(
                                            hintText: isVeryCompact
                                                ? ref.tr('search')
                                                : ref.tr('search_hint'),
                                            // Do not inherit the platform's
                                            // filled text-field surface here:
                                            // it becomes a white rectangle over
                                            // the ambient glass search pill.
                                            filled: false,
                                            fillColor: Colors.transparent,
                                            hintStyle: TextStyle(
                                              fontSize: 14,
                                              color: hintColor,
                                            ),
                                            border: InputBorder.none,
                                            enabledBorder: InputBorder.none,
                                            focusedBorder: InputBorder.none,
                                            isDense: true,
                                            contentPadding:
                                                const EdgeInsets.symmetric(
                                                  vertical: 10,
                                                ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    // Localized Consumer: only rebuilds this trailing icon button on empty/non-empty change
                                    Consumer(
                                      builder: (context, ref, _) {
                                        final hasText = ref.watch(
                                          searchQueryProvider.select(
                                            (q) => q.isNotEmpty,
                                          ),
                                        );
                                        if (hasText) {
                                          return IconButton(
                                            tooltip: '${ref.tr('clear')} (Esc)',
                                            splashRadius: 18,
                                            icon: Icon(
                                              Icons.clear_rounded,
                                              size: 18,
                                              color: isDark
                                                  ? kTextSub
                                                  : Colors.black54,
                                            ),
                                            onPressed: _clearSearch,
                                          );
                                        }
                                        if (isCompact) {
                                          return IconButton(
                                            tooltip: ref.tr(
                                              'global_search_tip',
                                            ),
                                            splashRadius: 18,
                                            icon: Icon(
                                              Icons.manage_search_rounded,
                                              size: 17,
                                              color: isDark
                                                  ? kTextSub
                                                  : Colors.black54,
                                            ),
                                            onPressed: widget.onOpenSearch,
                                          );
                                        }
                                        return Padding(
                                          padding: const EdgeInsets.only(
                                            right: 8,
                                          ),
                                          child: Tooltip(
                                            message: ref.tr(
                                              'global_search_tip',
                                            ),
                                            child: InkWell(
                                              onTap: widget.onOpenSearch,
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                              child: Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 7,
                                                      vertical: 3,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: shortcutBadgeBg,
                                                  borderRadius:
                                                      BorderRadius.circular(6),
                                                  border: Border.all(
                                                    color: shortcutBadgeBg,
                                                  ),
                                                ),
                                                child: Text(
                                                  globalSearchShortcut.label(
                                                    macOS: isMacOS,
                                                  ),
                                                  style: TextStyle(
                                                    fontFamily: isMacOS
                                                        ? '.AppleSystemUIFont'
                                                        : defaultTargetPlatform ==
                                                              TargetPlatform
                                                                  .windows
                                                        ? 'Segoe UI Variable Text'
                                                        : null,
                                                    fontFamilyFallback: const [
                                                      'Segoe UI',
                                                      'Roboto',
                                                      'Cantarell',
                                                      'Noto Sans',
                                                      'sans-serif',
                                                    ],
                                                    fontSize: 11,
                                                    fontWeight: FontWeight.w600,
                                                    color: shortcutTextColor,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],

                if (isCompactExpanded && supportsPictureInPicture)
                  StreamBuilder<PlaybackSnapshot>(
                    stream: ref.read(engineProvider).snapshots,
                    initialData: ref.read(engineProvider).snapshot,
                    builder: (context, _) => PictureInPictureButton(
                      engine: ref.read(engineProvider),
                      iconSize: 21,
                      color: iconColor,
                      enabled: canPictureInPicture,
                      handleExternalRequests: true,
                    ),
                  ),

                // Hide other action icons when search is expanded full-width on tiny screens (<560px)
                if (!isCompactExpanded) ...[
                  const SizedBox(width: 8),

                  if (widget.onOpenSpace != null)
                    TemporarySpaceDropTarget(
                      child: IconButton(
                        tooltip: ref.tr('temporary_space'),
                        icon: Icon(
                          Icons.space_dashboard_outlined,
                          size: 20,
                          color: iconColor,
                        ),
                        onPressed: widget.onOpenSpace,
                      ),
                    ),

                  if (widget.onOpenFile != null &&
                      (!inlineCompactSearch || constraints.maxWidth >= 400))
                    IconButton(
                      tooltip:
                          '${ref.tr('open_file')} (${openFileShortcut.label(macOS: isMacOS)})',
                      icon: Icon(
                        Icons.folder_open_rounded,
                        size: 20,
                        color: iconColor,
                      ),
                      onPressed: widget.onOpenFile,
                    ),
                  if (!inlineCompactSearch &&
                      currentIsTemporary &&
                      widget.onSaveTemporary != null)
                    IconButton(
                      tooltip: ref.tr('save_library'),
                      icon: Icon(
                        Icons.library_add_rounded,
                        size: 20,
                        color: iconColor,
                      ),
                      onPressed: widget.onSaveTemporary,
                    ),

                  IconButton(
                    tooltip: ref.tr(!isDark ? 'dark_mode' : 'light_mode'),
                    icon: Icon(
                      !isDark
                          ? Icons.dark_mode_rounded
                          : Icons.light_mode_rounded,
                      size: 20,
                      color: iconColor,
                    ),
                    onPressed: () =>
                        ref.read(themeModeProvider.notifier).toggle(),
                  ),
                  if (supportsPictureInPicture &&
                      (!inlineCompactSearch || constraints.maxWidth >= 320))
                    StreamBuilder<PlaybackSnapshot>(
                      stream: ref.read(engineProvider).snapshots,
                      initialData: ref.read(engineProvider).snapshot,
                      builder: (context, _) {
                        final engine = ref.read(engineProvider);
                        return PictureInPictureButton(
                          engine: engine,
                          iconSize: 21,
                          color: iconColor,
                          enabled: canPictureInPicture,
                          handleExternalRequests: true,
                        );
                      },
                    ),
                  if (isDesktop && !isCompact)
                    IconButton(
                      tooltip: ref.tr('fullscreen'),
                      icon: Icon(
                        Icons.fullscreen_rounded,
                        size: 26,
                        color: iconColor,
                      ),
                      onPressed: toggleFullscreen,
                    ),
                  if (widget.onToggleQueuePin != null)
                    IconButton(
                      key: const ValueKey('desktop-queue-pin-toggle'),
                      tooltip: ref.tr(
                        widget.queuePinned ? 'unpin_queue' : 'pin_queue',
                      ),
                      icon: const Icon(Icons.queue_music_rounded, size: 21),
                      style: IconButton.styleFrom(
                        foregroundColor: widget.queuePinned
                            ? Theme.of(context).colorScheme.primary
                            : iconColor,
                        backgroundColor: widget.queuePinned
                            ? Theme.of(
                                context,
                              ).colorScheme.primary.withValues(alpha: 0.18)
                            : null,
                        side: widget.queuePinned
                            ? BorderSide(
                                color: Theme.of(
                                  context,
                                ).colorScheme.primary.withValues(alpha: 0.52),
                              )
                            : BorderSide.none,
                      ),
                      onPressed: widget.onToggleQueuePin,
                    ),
                ],
              ],
            ),
          ),
        );

        final chromeSurface = themePanel(context);
        final header = Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(
              top: 0,
              bottom: 0,
              left: -8,
              right: 0,
              child: widget.ambient
                  ? const SizedBox.expand()
                  : ColoredBox(color: chromeSurface),
            ),
            content,
          ],
        );

        // When expanded full width on compact screens:
        // 1. Trap focus within an active FocusScope with canRequestFocus: true
        // 2. Intercept mouse back button (kBackMouseButton) on pointer release (OS-standard Up event)
        if (isCompactExpanded) {
          return Listener(
            onPointerDown: (event) {
              if ((event.buttons & kBackMouseButton) != 0) {
                _backButtonPressed = true;
              }
            },
            onPointerUp: (event) {
              if (_backButtonPressed) {
                _backButtonPressed = false;
                closeCompactSearch();
              }
            },
            onPointerCancel: (_) => _backButtonPressed = false,
            child: FocusScope(
              autofocus: true,
              canRequestFocus: true,
              child: header,
            ),
          );
        }

        return header;
      },
    );
  }
}
