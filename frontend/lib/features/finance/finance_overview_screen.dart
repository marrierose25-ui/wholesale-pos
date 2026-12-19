import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/theme/app_theme.dart';
import 'finance_person_screen.dart';
import 'finance_recycle_bin_screen.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// Owner-only overview of people tracked in the private money area. Cashier
/// access is blocked in [FinanceRepository] at the data layer, not just here.
class FinanceOverviewScreen extends StatefulWidget {
  final FinanceRepository financeRepository;
  final User currentUser;

  const FinanceOverviewScreen({
    super.key,
    required this.financeRepository,
    required this.currentUser,
  });

  @override
  State<FinanceOverviewScreen> createState() => FinanceOverviewScreenState();
}

class FinanceOverviewScreenState extends State<FinanceOverviewScreen> {
  List<Map<String, dynamic>> _summaries = [];
  bool _isLoading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    load();
  }

  /// Pulls the latest per-person summaries. [silent] (the shell's tab-select
  /// hook) repaints in the background without the loading spinner.
  Future<void> load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _isLoading = true;
        _error = null;
      });
    }
    try {
      final summaries = await widget.financeRepository.getCategorySummaries(
        widget.currentUser.id,
      );
      if (!mounted) return;
      setState(() {
        _summaries = summaries;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = friendlyError(e);
      });
    }
  }

  Future<void> _showAddPersonDialog() async {
    final name = await showDialog<String>(
      context: context,
      builder: (context) => const _NameDialog(title: 'Add Person'),
    );
    if (name == null || name.trim().isEmpty) return;
    try {
      await widget.financeRepository.createCategory(
        ownerId: widget.currentUser.id,
        name: name,
      );
      await load();
    } catch (e) {
      if (mounted) _showError(e);
    }
  }

  Future<void> _showRenameDialog(Map<String, dynamic> summary) async {
    final name = await showDialog<String>(
      context: context,
      builder: (context) => _NameDialog(
        title: 'Rename Person',
        initial: summary['name'] as String,
      ),
    );
    if (name == null || name.trim().isEmpty) return;
    try {
      await widget.financeRepository.renameCategory(
        ownerId: widget.currentUser.id,
        categoryId: summary['id'] as String,
        newName: name,
      );
      await load();
    } catch (e) {
      if (mounted) _showError(e);
    }
  }

  void _showError(Object e) {
    showResult(context, ok: false, title: 'Not saved', detail: friendlyError(e));
  }

  Future<void> _confirmDelete(Map<String, dynamic> summary) async {
    final name = summary['name'] as String;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Move to recycle bin?'),
        content: Text(
          'Move "$name" to the recycle bin? Their entries stay saved and can '
          'be restored later, or deleted for good from the recycle bin.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Move to bin'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await widget.financeRepository.deleteCategory(
        ownerId: widget.currentUser.id,
        categoryId: summary['id'] as String,
      );
      await load();
    } catch (e) {
      if (mounted) _showError(e);
    }
  }

  Future<void> _openRecycleBin() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => FinanceRecycleBinScreen(
          financeRepository: widget.financeRepository,
          currentUser: widget.currentUser,
        ),
      ),
    );
    load();
  }

  Future<void> _openPerson(Map<String, dynamic> summary) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => FinancePersonScreen(
          financeRepository: widget.financeRepository,
          currentUser: widget.currentUser,
          categoryId: summary['id'] as String,
          personName: summary['name'] as String,
        ),
      ),
    );
    load();
  }

  String? _selectedId;

  Map<String, dynamic>? get _selected {
    for (final s in _summaries) {
      if (s['id'] == _selectedId) return s;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final totalPending = _summaries.fold<int>(
      0,
      (sum, row) => sum + (row['pending_total'] as int? ?? 0),
    );
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Money tracking',
        showBack: false,
        actions: [
          TopBarPill(
            key: const ValueKey('finance_add_person'),
            icon: CupertinoIcons.person_badge_plus,
            label: 'Add person',
            onTap: _showAddPersonDialog,
          ),
          MoreMenu(
            items: [
              MoreMenuItem(label: 'Recycle bin', onTap: _openRecycleBin),
              MoreMenuItem(label: 'Refresh', onTap: load),
            ],
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CupertinoActivityIndicator())
          : _error != null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_error!, style: TextStyle(color: AppDesign.danger)),
                  const SizedBox(height: 8),
                  TextButton(onPressed: load, child: const Text('Retry')),
                ],
              ),
            )
          : LayoutBuilder(
              builder: (context, constraints) {
                final wide = constraints.maxWidth >= 900;
                final list = _peopleList(totalPending, wide: wide);
                if (!wide) return list;
                final selected =
                    _selected ?? (_summaries.isEmpty ? null : _summaries.first);
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(width: 320, child: list),
                    VerticalDivider(width: 1, color: AppDesign.hairline),
                    Expanded(
                      child: selected == null
                          ? const EmptyState('No people yet')
                          : FinancePersonPanel(
                              key: ValueKey('finance_panel_${selected['id']}'),
                              financeRepository: widget.financeRepository,
                              currentUser: widget.currentUser,
                              categoryId: selected['id'] as String,
                              personName: selected['name'] as String,
                              onRename: () => _showRenameDialog(selected),
                              onMoveToBin: () => _confirmDelete(selected),
                              onOpenRecycleBin: _openRecycleBin,
                              onChanged: () => load(silent: true),
                            ),
                    ),
                  ],
                );
              },
            ),
    );
  }

  Widget _peopleList(int totalPending, {required bool wide}) {
    final selectedId =
        _selectedId ??
        (wide && _summaries.isNotEmpty ? _summaries.first['id'] : null);
    return RefreshIndicator(
      onRefresh: load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 18, 16, 28),
        children: [
          KpiLetterTile(
            key: const ValueKey('finance_pending_total'),
            letter: 'P',
            label: 'Pending across everyone',
            value: MoneyUtils.formatBr(totalPending),
            caption:
                '${_summaries.length} ${_summaries.length == 1 ? 'person' : 'people'}',
            tone: StatusTone.amber,
          ),
          const SizedBox(height: 14),
          if (_summaries.isEmpty)
            const SizedBox(height: 160, child: EmptyState('No people yet'))
          else
            for (final s in _summaries)
              _personCard(s, selected: wide && s['id'] == selectedId),
        ],
      ),
    );
  }

  Widget _personCard(Map<String, dynamic> summary, {required bool selected}) {
    final name = summary['name'] as String;
    final pendingCount = summary['pending_count'] as int? ?? 0;
    final pendingTotal = summary['pending_total'] as int? ?? 0;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: ValueKey('finance_person_${summary['id']}'),
          borderRadius: BorderRadius.circular(AppDesign.cardRadius),
          onTap: () => _onPersonTap(summary),
          child: Container(
            padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
            decoration: BoxDecoration(
              color: AppDesign.card,
              borderRadius: BorderRadius.circular(AppDesign.cardRadius),
              border: Border.all(
                color: selected ? AppDesign.accent : AppDesign.cardBorder,
                width: selected ? 1.5 : 1,
              ),
              boxShadow: AppDesign.softCardShadow,
            ),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: AppDesign.accent.withValues(alpha: 0.12),
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    name.isEmpty ? '?' : name[0].toUpperCase(),
                    style: TextStyle(
                      color: AppDesign.accent,
                      fontWeight: FontWeight.w700,
                      fontSize: 14,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        name,
                        style: TextStyle(
                          color: AppDesign.textStrong,
                          fontWeight: FontWeight.w600,
                          fontSize: 14,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        pendingCount == 0
                            ? 'Nothing pending'
                            : '$pendingCount pending',
                        style: TextStyle(
                          color: AppDesign.textMuted,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                if (pendingTotal > 0)
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Text(
                        MoneyUtils.formatBr(pendingTotal),
                        style: TextStyle(
                          color: AppDesign.amountAmber,
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ),
                MoreMenu(
                  items: [
                    MoreMenuItem(
                      label: 'Rename',
                      onTap: () => _showRenameDialog(summary),
                    ),
                    MoreMenuItem(
                      label: 'Move to recycle bin',
                      danger: true,
                      onTap: () => _confirmDelete(summary),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _onPersonTap(Map<String, dynamic> summary) {
    final wide = MediaQuery.sizeOf(context).width >= 900;
    if (wide) {
      setState(() => _selectedId = summary['id'] as String);
    } else {
      _openPerson(summary);
    }
  }
}

class _NameDialog extends StatefulWidget {
  final String title;
  final String? initial;

  const _NameDialog({required this.title, this.initial});

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initial ?? '');
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'A name is required.');
      return;
    }
    Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            decoration: InputDecoration(labelText: 'Name', errorText: _error),
            onSubmitted: (_) => _submit(),
          ),

        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Save')),
      ],
    );
  }
}
