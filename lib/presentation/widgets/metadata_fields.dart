import 'package:flutter/material.dart';

import '../../domain/creator_names.dart';
import 'unsaved_changes_guard.dart';

class MetadataField extends StatelessWidget {
  const MetadataField({
    super.key,
    required this.label,
    required this.controller,
    required this.textColor,
    required this.labelColor,
    required this.borderColor,
    required this.isDark,
    this.autofocus = false,
    this.keyboardType,
    this.enabled = true,
  });

  final String label;
  final TextEditingController controller;
  final Color textColor;
  final Color labelColor;
  final Color borderColor;
  final bool isDark;
  final bool autofocus;
  final TextInputType? keyboardType;
  final bool enabled;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.only(left: 2, bottom: 7),
        child: Text(
          label,
          style: TextStyle(
            color: labelColor,
            fontSize: 12,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.2,
          ),
        ),
      ),
      TextField(
        controller: controller,
        autofocus: autofocus,
        keyboardType: keyboardType,
        enabled: enabled,
        style: TextStyle(color: textColor, fontSize: 15),
        decoration: InputDecoration(
          hintText: label,
          filled: true,
          fillColor: isDark
              ? Colors.white.withValues(alpha: 0.035)
              : const Color(0xFFF7F7F7),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 13,
            vertical: 13,
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(color: borderColor),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(color: labelColor.withValues(alpha: 0.8)),
          ),
        ),
      ),
    ],
  );
}

class CreatorNamesField extends StatefulWidget {
  const CreatorNamesField({
    super.key,
    required this.initialValue,
    required this.textColor,
    required this.labelColor,
    required this.borderColor,
    required this.isDark,
    required this.onChanged,
    this.suggestions = const [],
    this.strings,
    this.autofocusEntry = false,
  });

  final String? initialValue;
  final Color textColor;
  final Color labelColor;
  final Color borderColor;
  final bool isDark;
  final ValueChanged<List<String>> onChanged;
  final List<String> suggestions;
  final String Function(String key)? strings;
  final bool autofocusEntry;

  String text(String key, String fallback) => strings?.call(key) ?? fallback;

  @override
  State<CreatorNamesField> createState() => CreatorNamesFieldState();
}

class CreatorNamesFieldState extends State<CreatorNamesField> {
  // splitCreatorNames returns a const empty list for an unset creator. Copy
  // it so the first name can be added just like collaborators can.
  late final List<String> _names = List.of(
    splitCreatorNames(widget.initialValue),
  );
  final _entryController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _entryController.addListener(_onEntryChanged);
  }

  void _onEntryChanged() {
    if (mounted) setState(() {});
  }

  /// Commits text still sitting in the input before the parent form saves.
  void commitPendingInput() => _addName(_entryController.value.text);

  bool get hasPendingInput => _entryController.text.trim().isNotEmpty;

  @override
  void dispose() {
    _entryController.dispose();
    super.dispose();
  }

  void _addName([String? value]) {
    final name = (value ?? _entryController.value.text).trim();
    if (name.isEmpty) return;
    if (_names.any(
      (existing) => existing.toLowerCase() == name.toLowerCase(),
    )) {
      return;
    }
    setState(() {
      _names.add(name);
      _entryController.clear();
    });
    widget.onChanged(List.unmodifiable(_names));
  }

  void _removeName(String name) {
    setState(() => _names.remove(name));
    widget.onChanged(List.unmodifiable(_names));
  }

  List<String> get _matchingSuggestions {
    final query = _normalizeForSuggestion(_entryController.text);
    if (query.isEmpty) return const [];
    final alreadySelected = _names.map(_normalizeForSuggestion).toSet();
    final ranked = <(String, int, double)>[];
    for (final name in widget.suggestions) {
      final candidate = _normalizeForSuggestion(name);
      if (candidate.isEmpty || alreadySelected.contains(candidate)) continue;
      final distance = _editDistance(query, candidate);
      final ratio =
          distance /
          (query.length > candidate.length ? query.length : candidate.length);
      if (candidate == query) continue;
      if (candidate.startsWith(query)) {
        ranked.add((name, 0, ratio));
      } else if (candidate.contains(query)) {
        ranked.add((name, 1, ratio));
      } else if (query.length >= 2 && ratio <= 0.45) {
        ranked.add((name, 2, ratio));
      }
    }
    ranked.sort((a, b) {
      final group = a.$2.compareTo(b.$2);
      if (group != 0) return group;
      final closeness = a.$3.compareTo(b.$3);
      return closeness != 0 ? closeness : a.$1.compareTo(b.$1);
    });
    return ranked.take(5).map((entry) => entry.$1).toList();
  }

  String _normalizeForSuggestion(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'\s+'), '');

  int _editDistance(String left, String right) {
    final a = left.runes.toList();
    final b = right.runes.toList();
    var previous = List<int>.generate(b.length + 1, (index) => index);
    for (var i = 1; i <= a.length; i++) {
      final current = List<int>.filled(b.length + 1, 0)..[0] = i;
      for (var j = 1; j <= b.length; j++) {
        final substitution = previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1);
        current[j] = [
          previous[j] + 1,
          current[j - 1] + 1,
          substitution,
        ].reduce((x, y) => x < y ? x : y);
      }
      previous = current;
    }
    return previous[b.length];
  }

  void _selectSuggestion(String name) {
    setState(() {
      _entryController.value = TextEditingValue(
        text: name,
        selection: TextSelection.collapsed(offset: name.length),
      );
    });
  }

  Future<void> _editName(String original) async {
    final index = _names.indexOf(original);
    if (index < 0) return;
    final controller = TextEditingController(text: original);
    final updated = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          final hasDraft = controller.text != original;
          return PopScope<Object?>(
            canPop: !hasDraft,
            onPopInvokedWithResult: (didPop, _) async {
              if (!didPop &&
                  hasDraft &&
                  await confirmDiscardUnsavedChanges(
                    context,
                    (key) => widget.text(key, key),
                  ) &&
                  dialogContext.mounted) {
                Navigator.pop(dialogContext);
              }
            },
            child: AlertDialog(
              title: Text(widget.text('edit_creator_names', '投稿者名を編集')),
              content: TextField(
                controller: controller,
                autofocus: true,
                textInputAction: TextInputAction.done,
                onSubmitted: (value) => Navigator.pop(dialogContext, value),
                onChanged: (_) => setDialogState(() {}),
                decoration: InputDecoration(
                  labelText: widget.text('enter_creator_names', '投稿者名'),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () async {
                    if (hasDraft &&
                        !await confirmDiscardUnsavedChanges(
                          context,
                          (key) => widget.text(key, key),
                        )) {
                      return;
                    }
                    if (dialogContext.mounted) Navigator.pop(dialogContext);
                  },
                  child: Text(widget.text('cancel', 'キャンセル')),
                ),
                FilledButton(
                  onPressed: () =>
                      Navigator.pop(dialogContext, controller.text),
                  child: Text(widget.text('save', '保存')),
                ),
              ],
            ),
          );
        },
      ),
    );
    controller.dispose();
    final name = updated?.trim();
    if (name == null || name.isEmpty || !mounted) return;
    if (_names.asMap().entries.any(
      (entry) =>
          entry.key != index && entry.value.toLowerCase() == name.toLowerCase(),
    )) {
      return;
    }
    setState(() => _names[index] = name);
    widget.onChanged(List.unmodifiable(_names));
  }

  @override
  Widget build(BuildContext context) {
    final suggestions = _matchingSuggestions;
    final fieldBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: BorderSide(color: widget.borderColor),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 7),
          child: Text(
            widget.text('creator_names', '投稿者（共作可）'),
            style: TextStyle(
              color: widget.labelColor,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.2,
            ),
          ),
        ),
        if (_names.isNotEmpty) ...[
          Wrap(
            spacing: 6,
            runSpacing: 2,
            children: [
              for (final name in _names)
                InputChip(
                  label: Text(name),
                  onPressed: () => _editName(name),
                  onDeleted: () => _removeName(name),
                  tooltip: widget.text('tap_to_edit', 'タップして編集'),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  side: BorderSide(color: widget.borderColor),
                  backgroundColor: widget.isDark
                      ? Colors.white.withValues(alpha: 0.06)
                      : const Color(0xFFF7F7F7),
                  labelStyle: TextStyle(color: widget.textColor, fontSize: 13),
                ),
            ],
          ),
          const SizedBox(height: 6),
        ],
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _entryController,
                style: TextStyle(color: widget.textColor, fontSize: 15),
                autofocus: widget.autofocusEntry,
                textInputAction: TextInputAction.done,
                onSubmitted: _addName,
                decoration: InputDecoration(
                  hintText: _names.isEmpty
                      ? widget.text('name_input', '名前を入力')
                      : widget.text('add_collaborator', '共作者を追加'),
                  filled: true,
                  fillColor: widget.isDark
                      ? Colors.white.withValues(alpha: 0.035)
                      : const Color(0xFFF7F7F7),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 13,
                    vertical: 13,
                  ),
                  enabledBorder: fieldBorder,
                  focusedBorder: fieldBorder.copyWith(
                    borderSide: BorderSide(
                      color: widget.labelColor.withValues(alpha: 0.8),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            FilledButton.icon(
              // Keep the button enabled: on desktop, text can be entered by
              // IME/autofill without the widget's cached pending value being
              // refreshed before the click. Read the controller at click time.
              onPressed: () => _addName(_entryController.text),
              icon: const Icon(Icons.add_rounded, size: 18),
              label: Text(widget.text('add_name', '名前を追加')),
              style: FilledButton.styleFrom(
                foregroundColor: widget.textColor,
                backgroundColor: widget.isDark
                    ? Colors.white.withValues(alpha: 0.08)
                    : const Color(0xFFF0F0F0),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                  side: BorderSide(color: widget.borderColor),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 12),
              ),
            ),
            const SizedBox(width: 4),
            IconButton(
              tooltip: widget.text('save_creator_blank', '著作者を空白にする'),
              onPressed: () => widget.onChanged(const [' ']),
              icon: const Icon(Icons.visibility_off_outlined),
              style: IconButton.styleFrom(
                foregroundColor: widget.textColor,
                side: BorderSide(color: widget.borderColor),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
            ),
          ],
        ),
        if (suggestions.isNotEmpty) ...[
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.only(left: 2, bottom: 4),
            child: Text(
              widget.text('creator_suggestion', 'この人ですか？'),
              style: TextStyle(
                color: widget.labelColor,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final name in suggestions)
                ActionChip(
                  avatar: const Icon(Icons.person_outline_rounded, size: 16),
                  label: Text(name),
                  onPressed: () => _selectSuggestion(name),
                  visualDensity: VisualDensity.compact,
                  side: BorderSide(color: widget.borderColor),
                ),
            ],
          ),
        ],
        const SizedBox(height: 4),
      ],
    );
  }
}
