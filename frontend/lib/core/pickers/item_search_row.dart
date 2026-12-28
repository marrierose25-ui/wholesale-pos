import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../feedback/friendly_error.dart';
import '../theme/app_design.dart';

/// One match shown in the [ItemSearchRow] dropdown.
class ItemSearchResult<T> {
  final T value;
  final String title;
  final String subtitle;
  final String? trailing;

  const ItemSearchResult({
    required this.value,
    required this.title,
    required this.subtitle,
    this.trailing,
  });
}

/// The POS-style last row of every item table: a search field
/// ("Scan barcode or type item name, code or SKU") with a dropdown of
/// matches. Tapping a match, or pressing Enter (a barcode scanner sends
/// Enter), picks the best match; the field then clears and keeps focus so
/// the next scan goes straight in. Used by POS, bulk orders, edit items,
/// new purchase and stock operations.
class ItemSearchRow<T extends Object> extends StatefulWidget {
  final Future<List<ItemSearchResult<T>>> Function(String query) search;
  final ValueChanged<T> onPicked;
  final String hint;
  final bool enabled;
  final FocusNode? focusNode;

  /// Shown instead of the field when [enabled] is false (e.g. "Pick a store
  /// first").
  final String? disabledHint;

  const ItemSearchRow({
    super.key,
    required this.search,
    required this.onPicked,
    this.hint = 'Scan barcode or type item name, code or SKU',
    this.enabled = true,
    this.focusNode,
    this.disabledHint,
  });

  @override
  State<ItemSearchRow<T>> createState() => _ItemSearchRowState<T>();
}

class _ItemSearchRowState<T extends Object> extends State<ItemSearchRow<T>> {
  final TextEditingController _controller = TextEditingController();
  final LayerLink _link = LayerLink();
  late final FocusNode _focus = widget.focusNode ?? FocusNode();
  OverlayEntry? _entry;
  Timer? _debounce;
  int _seq = 0;
  List<ItemSearchResult<T>> _results = const [];
  bool _searching = false;
  String? _error;
  int _highlight = 0;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocus);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _removeOverlay();
    _focus.removeListener(_onFocus);
    if (widget.focusNode == null) _focus.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _onFocus() {
    if (!_focus.hasFocus) {
      // Let a tap on a result land before the panel goes away.
      Future<void>.delayed(const Duration(milliseconds: 150), () {
        if (mounted && !_focus.hasFocus) _removeOverlay();
      });
    } else if (_controller.text.trim().isNotEmpty) {
      _showOverlay();
    }
  }

  void _removeOverlay() {
    _entry?.remove();
    _entry = null;
  }

  void _showOverlay() {
    if (_entry != null) {
      _entry!.markNeedsBuild();
      return;
    }
    final overlay = Overlay.of(context);
    _entry = OverlayEntry(builder: _buildPanel);
    overlay.insert(_entry!);
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    final query = value.trim();
    final seq = ++_seq;
    if (query.isEmpty) {
      setState(() {
        _results = const [];
        _searching = false;
        _error = null;
      });
      _removeOverlay();
      return;
    }
    setState(() => _searching = true);
    _showOverlay();
    _debounce = Timer(const Duration(milliseconds: 220), () async {
      try {
        final results = await widget.search(query);
        if (!mounted || seq != _seq) return;
        setState(() {
          _results = results;
          _searching = false;
          _error = null;
          _highlight = 0;
        });
      } catch (error) {
        if (!mounted || seq != _seq) return;
        setState(() {
          _results = const [];
          _searching = false;
          _error = friendlyError(error);
        });
      }
      _entry?.markNeedsBuild();
    });
    _entry?.markNeedsBuild();
  }

  Future<void> _submit() async {
    final query = _controller.text.trim();
    if (query.isEmpty) return;
    _debounce?.cancel();
    var results = _results;
    if (_searching || results.isEmpty) {
      final seq = ++_seq;
      try {
        results = await widget.search(query);
      } catch (error) {
        if (!mounted) return;
        setState(() => _error = friendlyError(error));
        _entry?.markNeedsBuild();
        return;
      }
      if (!mounted || seq != _seq) return;
    }
    if (results.isEmpty) {
      setState(() {
        _results = const [];
        _searching = false;
      });
      _entry?.markNeedsBuild();
      return;
    }
    _pick(results[_highlight.clamp(0, results.length - 1)].value);
  }

  void _pick(T value) {
    _controller.clear();
    _seq++;
    setState(() {
      _results = const [];
      _searching = false;
      _error = null;
      _highlight = 0;
    });
    _removeOverlay();
    widget.onPicked(value);
  }

  Widget _buildPanel(BuildContext overlayContext) {
    final box = context.findRenderObject() as RenderBox?;
    final width = box?.size.width ?? 420;
    final top = box?.localToGlobal(Offset.zero).dy ?? 0;
    final keyboardTop = MediaQuery.sizeOf(overlayContext).height -
        MediaQuery.viewInsetsOf(overlayContext).bottom;
    final below = keyboardTop - top - (box?.size.height ?? 44) - 4;
    final above = top - MediaQuery.paddingOf(overlayContext).top - 4;
    final opensAbove = below < 160;
    final available = (opensAbove ? above : below).clamp(0.0, 300.0);
    Widget body;
    if (_searching && _results.isEmpty) {
      body = const Padding(
        padding: EdgeInsets.all(16),
        child: Center(
          heightFactor: 1,
          child: CupertinoActivityIndicator(),
        ),
      );
    } else if (_error != null || _results.isEmpty) {
      body = Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          _error ?? 'No matching items',
          style: TextStyle(
            color: AppDesign.textMuted,
            fontSize: 13,
            fontFamily: AppDesign.fontBody,
          ),
        ),
      );
    } else {
      body = ListView.separated(
        padding: const EdgeInsets.symmetric(vertical: 4),
        shrinkWrap: true,
        itemCount: _results.length,
        separatorBuilder: (_, _) =>
            Divider(height: 1, color: AppDesign.hairline),
        itemBuilder: (_, i) {
          final r = _results[i];
          return InkWell(
            key: ValueKey('item_search_result_$i'),
            onTap: () => _pick(r.value),
            child: Container(
              color: i == _highlight ? AppDesign.chipBlueFill : null,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          r.title,
                          softWrap: true,
                          style: TextStyle(
                            color: AppDesign.textStrong,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          r.subtitle,
                          softWrap: true,
                          style: TextStyle(
                            color: AppDesign.textMuted,
                            fontSize: 11.5,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (r.trailing != null) ...[
                    const SizedBox(width: 10),
                    Text(
                      r.trailing!,
                      style: AppDesign.data(
                        fontSize: 13,
                        weight: FontWeight.w600,
                        color: AppDesign.amountGreen,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      );
    }
    return Positioned(
      width: width,
      child: CompositedTransformFollower(
        link: _link,
        showWhenUnlinked: false,
        targetAnchor: opensAbove ? Alignment.topLeft : Alignment.bottomLeft,
        followerAnchor: opensAbove ? Alignment.bottomLeft : Alignment.topLeft,
        offset: Offset(0, opensAbove ? -4 : 4),
        // Part of the field: a press here must not take its focus, or the
        // panel closes under a slow finger and nothing is picked.
        child: TextFieldTapRegion(
          child: Material(
            // A light blue, so the results stand out from the page.
            color: Color.alphaBlend(
              AppDesign.chipBlueFill.withValues(alpha: 0.55),
              AppDesign.card,
            ),
            elevation: 8,
            shadowColor: Colors.black26,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: AppDesign.accent, width: 1.3),
            ),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: available),
              child: body,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) {
      return Container(
        height: 44,
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: AppDesign.headerTint,
          borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
          border: Border.all(color: AppDesign.fieldBorder),
        ),
        child: Text(
          widget.disabledHint ?? widget.hint,
          style: TextStyle(
            color: AppDesign.textMuted,
            fontSize: 13.5,
            fontFamily: AppDesign.fontBody,
          ),
        ),
      );
    }
    return CompositedTransformTarget(
      link: _link,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowDown): () {
            if (_results.isEmpty) return;
            setState(
              () => _highlight = (_highlight + 1).clamp(0, _results.length - 1),
            );
            _entry?.markNeedsBuild();
          },
          const SingleActivator(LogicalKeyboardKey.arrowUp): () {
            if (_results.isEmpty) return;
            setState(
              () => _highlight = (_highlight - 1).clamp(0, _results.length - 1),
            );
            _entry?.markNeedsBuild();
          },
          const SingleActivator(LogicalKeyboardKey.escape): _removeOverlay,
        },
        child: SizedBox(
          height: 44,
          child: TextField(
            key: const Key('item_search_field'),
            controller: _controller,
            focusNode: _focus,
            onChanged: _onChanged,
            onSubmitted: (_) {
              _submit();
              _focus.requestFocus();
            },
            // Item names are not dictionary words: no correcting, no contacts.
            autocorrect: false,
            enableSuggestions: false,
            textInputAction: TextInputAction.search,
            style: TextStyle(
              color: AppDesign.textStrong,
              fontSize: 13.5,
              fontFamily: AppDesign.fontBody,
            ),
            decoration: InputDecoration(
              isDense: true,
              hintText: widget.hint,
              hintStyle: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 13.5,
                fontFamily: AppDesign.fontBody,
              ),
              prefixIcon: Icon(
                CupertinoIcons.search,
                size: 16,
                color: AppDesign.blue,
              ),
              filled: true,
              fillColor: AppDesign.card,
              contentPadding: const EdgeInsets.symmetric(vertical: 12),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
                borderSide: BorderSide(color: AppDesign.blue, width: 1.3),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
                borderSide: BorderSide(color: AppDesign.blue, width: 1.8),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
