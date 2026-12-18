import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/feedback/feedback.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// One person's money-tracking entries as a pushed page (phone).
class FinancePersonScreen extends StatelessWidget {
  final FinanceRepository financeRepository;
  final User currentUser;
  final String categoryId;
  final String personName;
  final VoidCallback? onRename;
  final VoidCallback? onMoveToBin;
  final VoidCallback? onOpenRecycleBin;

  const FinancePersonScreen({
    super.key,
    required this.financeRepository,
    required this.currentUser,
    required this.categoryId,
    required this.personName,
    this.onRename,
    this.onMoveToBin,
    this.onOpenRecycleBin,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(title: personName),
      body: FinancePersonPanel(
        financeRepository: financeRepository,
        currentUser: currentUser,
        categoryId: categoryId,
        personName: personName,
        showHeader: false,
        onRename: onRename,
        onMoveToBin: onMoveToBin,
        onOpenRecycleBin: onOpenRecycleBin,
      ),
    );
  }
}

/// Money tracking person detail (Round 3, E3, mockup 28): header with
/// "+ Add entry" and ⋮, KPI tiles Pending / Taken, SearchBox + pills
/// All / Pending / Taken, and the entries table with a ⋮ per row.
class FinancePersonPanel extends StatefulWidget {
  final FinanceRepository financeRepository;
  final User currentUser;
  final String categoryId;
  final String personName;
  final bool showHeader;
  final VoidCallback? onRename;
  final VoidCallback? onMoveToBin;
  final VoidCallback? onOpenRecycleBin;

  /// Fired after any change so the people list refreshes its totals.
  final VoidCallback? onChanged;

  const FinancePersonPanel({
    super.key,
    required this.financeRepository,
    required this.currentUser,
    required this.categoryId,
    required this.personName,
    this.showHeader = true,
    this.onRename,
    this.onMoveToBin,
    this.onOpenRecycleBin,
    this.onChanged,
  });

  @override
  State<FinancePersonPanel> createState() => _FinancePersonPanelState();
}

class _FinancePersonPanelState extends State<FinancePersonPanel> {
  List<FinanceEntry> _entries = [];
  Map<String, int> _totals = {'pending_total': 0, 'completed_total': 0};
  bool _isLoading = true;
  String? _error;
  int _pill = 0;

  final _searchController = TextEditingController();
  Timer? _searchDebounce;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant FinancePersonPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.categoryId != widget.categoryId) _load();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      final entries = await widget.financeRepository.searchEntries(
        ownerId: widget.currentUser.id,
        categoryId: widget.categoryId,
        searchQuery: _searchController.text.trim().isEmpty
            ? null
            : _searchController.text.trim(),
        status: 'ALL',
      );
      final totals = await widget.financeRepository.getPersonTotals(
        widget.currentUser.id,
        widget.categoryId,
      );
      if (!mounted) return;
      final ordered = [...entries]
        ..sort((a, b) => b.entryDate.compareTo(a.entryDate));
      setState(() {
        _entries = ordered;
        _totals = totals;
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

  void _changed() {
    widget.onChanged?.call();
    _load();
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 350), _load);
  }

  Future<void> _showAddEntryDialog({FinanceEntry? editing}) async {
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => _EntryDialog(initial: editing),
    );
    if (result == null || !mounted) return;
    final ok = await runAction<bool>(
      context,
      action: () async {
        if (editing == null) {
          await widget.financeRepository.addEntry(
            ownerId: widget.currentUser.id,
            categoryId: widget.categoryId,
            source: result['source'] as String,
            amountMinorUnits: result['amount'] as int,
            description: result['description'] as String?,
            entryDate: result['date'] as DateTime,
            paymentMethod: result['paymentMethod'] as String?,
          );
        } else {
          await widget.financeRepository.updateEntry(
            ownerId: widget.currentUser.id,
            entryId: editing.id,
            source: result['source'] as String,
            amountMinorUnits: result['amount'] as int,
            description: result['description'] as String?,
            entryDate: result['date'] as DateTime,
            paymentMethod: result['paymentMethod'] as String?,
          );
        }
        return true;
      },
      successTitle: editing == null ? 'Entry added' : 'Entry saved',
      successDetail: (_) =>
          MoneyUtils.formatBr(result['amount'] as int),
      failTitle: 'Entry not saved',
    );
    if (ok == true) _changed();
  }

  Future<void> _markCompleted(FinanceEntry entry) async {
    final confirmed = await confirmAction(
      context,
      title: 'Mark as taken?',
      message:
          '${entry.source} · ${MoneyUtils.formatBr(entry.amountMinorUnits)}'
          '${entry.isCash ? '\nThe cash is added to the register.' : ''}',
      confirmLabel: 'Mark taken',
    );
    if (!confirmed || !mounted) return;
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.financeRepository.markCompleted(
          ownerId: widget.currentUser.id,
          entryId: entry.id,
        );
        return true;
      },
      successTitle: 'Marked as taken',
      failTitle: 'Not saved',
    );
    if (ok == true) _changed();
  }

  Future<void> _deleteEntry(FinanceEntry entry) async {
    final reversesCash = entry.isCompleted && entry.isCash;
    final confirmed = await confirmAction(
      context,
      title: 'Delete entry?',
      message:
          '${entry.source} · ${MoneyUtils.formatBr(entry.amountMinorUnits)}. '
          'This cannot be undone.'
          '${reversesCash ? '\nThe cash is taken back out of the register.' : ''}',
      confirmLabel: 'Delete',
      danger: true,
    );
    if (!confirmed || !mounted) return;
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.financeRepository.deleteEntry(
          ownerId: widget.currentUser.id,
          entryId: entry.id,
        );
        return true;
      },
      successTitle: 'Entry deleted',
      failTitle: 'Not deleted',
    );
    if (ok == true) _changed();
  }

  String _formatDate(DateTime date) =>
      '${date.day.toString().padLeft(2, '0')}/'
      '${date.month.toString().padLeft(2, '0')}/${date.year}';

  String _method(FinanceEntry e) => switch (e.paymentMethod) {
    'CASH' => 'Cash',
    'BANK' => 'Bank',
    _ => '—',
  };

  List<FinanceEntry> get _visible => [
    for (final e in _entries)
      if (_pill == 0 ||
          (_pill == 1 && !e.isCompleted) ||
          (_pill == 2 && e.isCompleted))
        e,
  ];

  List<MoreMenuItem> _rowMenu(FinanceEntry e) => [
    if (!e.isCompleted) ...[
      MoreMenuItem(label: 'Mark as taken', onTap: () => _markCompleted(e)),
      MoreMenuItem(
        label: 'Edit',
        onTap: () => _showAddEntryDialog(editing: e),
      ),
    ],
    MoreMenuItem(label: 'Delete', danger: true, onTap: () => _deleteEntry(e)),
  ];

  Widget _status(FinanceEntry e) => StatusChip(
    e.isCompleted ? 'Taken' : 'Pending',
    tone: e.isCompleted ? StatusTone.green : StatusTone.amber,
  );

  @override
  Widget build(BuildContext context) {
    final pendingCount = _entries.where((e) => !e.isCompleted).length;
    final visible = _visible;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 18, 16, 28),
        children: [
          Row(
            children: [
              if (widget.showHeader)
                Expanded(
                  child: Text(
                    widget.personName,
                    style: TextStyle(
                      color: AppDesign.textStrong,
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                )
              else
                const Spacer(),
              TopBarPill(
                key: const ValueKey('finance_add_entry'),
                icon: CupertinoIcons.add,
                label: 'Add entry',
                onTap: () => _showAddEntryDialog(),
              ),
              MoreMenu(
                items: [
                  if (widget.onRename != null)
                    MoreMenuItem(label: 'Rename', onTap: widget.onRename!),
                  if (widget.onMoveToBin != null)
                    MoreMenuItem(
                      label: 'Move to recycle bin',
                      danger: true,
                      onTap: widget.onMoveToBin!,
                    ),
                  if (widget.onOpenRecycleBin != null)
                    MoreMenuItem(
                      label: 'Recycle bin',
                      onTap: widget.onOpenRecycleBin!,
                    ),
                  MoreMenuItem(label: 'Refresh', onTap: _load),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),
          LayoutBuilder(
            builder: (context, c) {
              final w = c.maxWidth >= 520 ? (c.maxWidth - 12) / 2 : c.maxWidth;
              return Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  SizedBox(
                    width: w,
                    child: KpiLetterTile(
                      letter: 'P',
                      label: 'Pending',
                      value: MoneyUtils.formatBr(_totals['pending_total'] ?? 0),
                      tone: StatusTone.amber,
                    ),
                  ),
                  SizedBox(
                    width: w,
                    child: KpiLetterTile(
                      letter: 'T',
                      label: 'Taken',
                      value: MoneyUtils.formatBr(
                        _totals['completed_total'] ?? 0,
                      ),
                      tone: StatusTone.green,
                    ),
                  ),
                ],
              );
            },
          ),
          const SizedBox(height: 14),
          LayoutBuilder(
            builder: (context, c) {
              final search = SearchBox(
                controller: _searchController,
                hint: 'Search source or description',
                onChanged: _onSearchChanged,
                onClear: () {
                  _searchController.clear();
                  _load();
                },
              );
              final pills = AppPillBar(
                items: [
                  AppPillItem('All', count: _entries.length),
                  AppPillItem('Pending', count: pendingCount),
                  AppPillItem(
                    'Taken',
                    count: _entries.length - pendingCount,
                  ),
                ],
                selectedIndex: _pill,
                onSelect: (i) => setState(() => _pill = i),
              );
              if (c.maxWidth < 640) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [search, const SizedBox(height: 10), pills],
                );
              }
              return Row(
                children: [
                  SizedBox(width: 300, child: search),
                  const SizedBox(width: 14),
                  Expanded(child: pills),
                ],
              );
            },
          ),
          const SizedBox(height: 14),
          if (_isLoading)
            const Padding(
              padding: EdgeInsets.all(40),
              child: Center(child: CupertinoActivityIndicator()),
            )
          else if (_error != null)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.danger),
              ),
            )
          else
            LinesTable(
              key: const ValueKey('finance_entries_table'),
              columns: const [
                LinesTableColumn('Date', width: 92),
                LinesTableColumn('Source', flex: 2),
                LinesTableColumn('Description', flex: 3),
                LinesTableColumn('Method', width: 62),
                LinesTableColumn('Amount', width: 120, align: TextAlign.right),
                LinesTableColumn('Status', width: 80),
                LinesTableColumn('', width: 40),
              ],
              rowCount: visible.length,
              emptyText: 'No entries',
              cells: (i) {
                final e = visible[i];
                return [
                  LineTextCell(_formatDate(e.entryDate)),
                  LineTextCell(e.source),
                  LineTextCell(e.description ?? '—'),
                  LineTextCell(_method(e)),
                  LineAmountCell(
                    MoneyUtils.formatBr(e.amountMinorUnits),
                    bold: true,
                  ),
                  Align(alignment: Alignment.centerLeft, child: _status(e)),
                  MoreMenu(items: _rowMenu(e)),
                ];
              },
              phoneRow: (i) {
                final e = visible[i];
                return Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            e.source,
                            style: TextStyle(
                              color: AppDesign.textStrong,
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            [
                              _formatDate(e.entryDate),
                              _method(e),
                              if ((e.description ?? '').isNotEmpty)
                                e.description!,
                            ].join(' · '),
                            style: TextStyle(
                              color: AppDesign.textMuted,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 6),
                          _status(e),
                        ],
                      ),
                    ),
                    Text(
                      MoneyUtils.formatBr(e.amountMinorUnits),
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    MoreMenu(items: _rowMenu(e)),
                  ],
                );
              },
            ),
        ],
      ),
    );
  }
}

class _EntryDialog extends StatefulWidget {
  final FinanceEntry? initial;

  const _EntryDialog({this.initial});

  @override
  State<_EntryDialog> createState() => _EntryDialogState();
}

class _EntryDialogState extends State<_EntryDialog> {
  late final TextEditingController _sourceController;
  late final TextEditingController _amountController;
  late final TextEditingController _descriptionController;
  late DateTime _selectedDate;
  late String _paymentMethod;
  String? _error;
  bool _isSaving = false;
  int _step = 0;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _sourceController = TextEditingController(text: initial?.source ?? '');
    _amountController = TextEditingController(
      text: initial == null
          ? ''
          : MoneyUtils.minorUnitsToString(initial.amountMinorUnits),
    );
    _descriptionController = TextEditingController(
      text: initial?.description ?? '',
    );
    _selectedDate = initial?.entryDate ?? DateTime.now();
    _paymentMethod = initial?.paymentMethod ?? 'CASH';
  }

  @override
  void dispose() {
    _sourceController.dispose();
    _amountController.dispose();
    _descriptionController.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked != null) {
      setState(() => _selectedDate = picked);
    }
  }

  void _nextStep() {
    final source = _sourceController.text.trim();
    if (source.isEmpty) {
      setState(() => _error = 'A source is required (e.g., a bank name).');
      return;
    }
    final amount = MoneyUtils.stringToMinorUnits(_amountController.text);
    if (amount == null || amount <= 0) {
      setState(() => _error = 'Enter a valid amount in Br.');
      return;
    }
    setState(() {
      _error = null;
      _step = 1;
    });
  }

  void _submit() {
    final source = _sourceController.text.trim();
    final amount = MoneyUtils.stringToMinorUnits(_amountController.text);
    if (source.isEmpty || amount == null || amount <= 0) return;

    setState(() => _isSaving = true);
    Navigator.of(context).pop({
      'source': source,
      'amount': amount,
      'description': _descriptionController.text.trim(),
      'date': _selectedDate,
      'paymentMethod': _paymentMethod,
    });
  }

  @override
  Widget build(BuildContext context) {
    // The on-screen keyboard lifts the dialog, so the body must be capped to
    // the space that is left above it and scroll, otherwise the action row is
    // pushed off a small phone and the Column overflows.
    final media = MediaQuery.of(context);
    final keyboard = media.viewInsets.bottom;
    final maxBodyHeight = (media.size.height - keyboard - 200).clamp(
      120.0,
      460.0,
    );
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: Text(
        widget.initial == null
            ? (_step == 0 ? 'Add Entry (1/2)' : 'Select Payment (2/2)')
            : (_step == 0 ? 'Edit Entry (1/2)' : 'Select Payment (2/2)'),
      ),
      content: MediaQuery(
        data: media.copyWith(viewInsets: EdgeInsets.zero),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 420, maxHeight: maxBodyHeight),
          child: SingleChildScrollView(
            clipBehavior: Clip.none,
            padding: const EdgeInsets.only(top: 8),
            child: _step == 0 ? _buildDetailsStep() : _buildPaymentStep(),
          ),
        ),
      ),
      actions: _step == 0
          ? [
              TextButton(
                onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
                child: const Text('Cancel'),
              ),
              FilledButton(onPressed: _nextStep, child: const Text('Next')),
            ]
          : [
              TextButton(
                onPressed: _isSaving ? null : () => setState(() => _step = 0),
                child: const Text('Back'),
              ),
              FilledButton(
                onPressed: _isSaving ? null : _submit,
                child: _isSaving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Complete'),
              ),
            ],
    );
  }

  Widget _buildDetailsStep() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _amountController,
          autofocus: widget.initial == null,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(labelText: 'Amount (Br)'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _sourceController,
          decoration: const InputDecoration(
            labelText: 'Source (e.g., CBE Bank)',
          ),
        ),
        const SizedBox(height: 12),
        InkWell(
          onTap: _pickDate,
          borderRadius: BorderRadius.circular(6),
          child: InputDecorator(
            decoration: const InputDecoration(
              labelText: 'Date',
              suffixIcon: Icon(CupertinoIcons.calendar, size: 18),
            ),
            child: Text(
              '${_selectedDate.year}-'
              '${_selectedDate.month.toString().padLeft(2, '0')}-'
              '${_selectedDate.day.toString().padLeft(2, '0')}',
            ),
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            style: const TextStyle(color: AppTheme.danger, fontSize: 13),
          ),
        ],
      ],
    );
  }

  Widget _buildPaymentStep() {
    final source = _sourceController.text.trim();
    final amountStr = _amountController.text.trim();

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppDesign.cardSoft.withValues(alpha: 0.3),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Source: $source',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 4),
              Text(
                'Amount: $amountStr Br',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        AppPillBar(
          items: const [AppPillItem('Cash'), AppPillItem('Bank Transfer')],
          selectedIndex: _paymentMethod == 'CASH'
              ? 0
              : (_paymentMethod == 'BANK' ? 1 : -1),
          onSelect: (i) => setState(() {
            _paymentMethod = i == 0 ? 'CASH' : 'BANK';
          }),
        ),
        const SizedBox(height: 16),
        if (_paymentMethod == 'CASH')
          Text(
            'Cash collections are added to the register when marked taken.',
            style: TextStyle(fontSize: 12, color: AppTheme.muted),
          ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            style: const TextStyle(color: AppTheme.danger, fontSize: 13),
          ),
        ],
      ],
    );
  }
}
