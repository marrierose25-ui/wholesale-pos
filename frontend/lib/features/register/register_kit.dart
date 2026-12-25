import 'dart:convert';
import 'dart:typed_data';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';
import 'package:pos_core/register.dart' show workersPayByPerson, workersPayTotal;

import '../../core/feedback/feedback.dart';
import '../../core/history/history.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/templates/workers_pay_print.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/proof_photo.dart';

/// Round 3 register pieces shared by the Register tab (C6), Register
/// history (C7) and the movement preview (C8).

/// "Credit" for money in (DEPOSIT), "Debit" for money out.
String movementKind(CashMovement m) => m.isDeposit ? 'Cash in' : 'Cash out';

/// Signed amount text: "+5,000.00" / "−1,500.00".
String movementAmount(CashMovement m) =>
    '${m.isDeposit ? '+' : '−'}${formatMoney(m.amountMinorUnits)}';

Uint8List? decodePhoto(String? photo) {
  if (photo == null || photo.isEmpty) return null;
  try {
    final comma = photo.indexOf(',');
    return base64Decode(
      photo.startsWith('data:') && comma > 0
          ? photo.substring(comma + 1)
          : photo,
    );
  } on FormatException {
    return null;
  }
}

/// Round +/− avatar tinted green (credit) or red (debit).
class MovementAvatar extends StatelessWidget {
  final bool deposit;
  final double size;

  const MovementAvatar({super.key, required this.deposit, this.size = 34});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: deposit ? AppDesign.chipGreenFill : AppDesign.chipRedFill,
        shape: BoxShape.circle,
      ),
      child: Text(
        deposit ? '+' : '−',
        style: TextStyle(
          color: deposit ? AppDesign.chipGreenText : AppDesign.chipRedText,
          fontSize: size * 0.5,
          fontWeight: FontWeight.w700,
          fontFamily: AppDesign.fontBody,
        ),
      ),
    );
  }
}

/// One credit / debit card (mockup 16): reason bold, "Debit · Sara · 13:02",
/// photo thumbnail, signed amount; voided → struck + red note; pending void
/// → amber "Void waiting" chip.
class CashMovementCard extends StatelessWidget {
  final CashMovement movement;
  final VoidCallback? onTap;

  const CashMovementCard({super.key, required this.movement, this.onTap});

  @override
  Widget build(BuildContext context) {
    final m = movement;
    final voided = m.isVoidApproved;
    final photo = decodePhoto(m.photo);
    return Material(
      color: AppDesign.card,
      borderRadius: BorderRadius.circular(AppDesign.cardRadius),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppDesign.cardRadius),
            border: Border.all(color: AppDesign.cardBorder),
            boxShadow: AppDesign.softCardShadow,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  MovementAvatar(deposit: m.isDeposit),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          m.reason,
                          softWrap: true,
                          style: TextStyle(
                            color: AppDesign.textStrong,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                        Text(
                          [
                            movementKind(m),
                            if ((m.userName ?? '').isNotEmpty) m.userName!,
                            formatAddisTime(m.createdAt),
                          ].join(' · '),
                          style: TextStyle(
                            color: AppDesign.textMuted,
                            fontSize: 11.5,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (m.isVoidPending) ...[
                    const StatusChip('Void waiting', tone: StatusTone.amber),
                    const SizedBox(width: 10),
                  ],
                  if (photo != null) ...[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.memory(
                        photo,
                        width: 44,
                        height: 44,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) =>
                            const SizedBox(width: 44, height: 44),
                      ),
                    ),
                    const SizedBox(width: 12),
                  ],
                  Text(
                    movementAmount(m),
                    style:
                        AppDesign.data(
                          fontSize: 16,
                          weight: FontWeight.w700,
                          color: voided
                              ? AppDesign.textMuted
                              : m.isDeposit
                              ? AppDesign.amountGreen
                              : AppDesign.amountRed,
                        ).copyWith(
                          decoration: voided
                              ? TextDecoration.lineThrough
                              : null,
                        ),
                  ),
                ],
              ),
              if (voided)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'Voided by owner${(m.voidReason ?? '').isEmpty ? '' : ': ${m.voidReason}'}',
                    style: TextStyle(
                      color: AppDesign.amountRed,
                      fontSize: 12,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// New credit / debit dialog (mockup 18 left). Saves through [save] with
/// runAction; returns true when saved. [drawerNow] feeds the "Drawer after"
/// line (a debit bigger than the drawer shows the line in amber).
Future<bool> showNewMovementDialog(
  BuildContext context, {
  required bool deposit,
  required int drawerNow,
  required Future<void> Function(int amount, String reason, String? photo) save,
}) async {
  final saved = await showDialog<bool>(
    context: context,
    builder: (_) => _NewMovementDialog(
      deposit: deposit,
      drawerNow: drawerNow,
      save: save,
    ),
  );
  return saved == true;
}

class _NewMovementDialog extends StatefulWidget {
  final bool deposit;
  final int drawerNow;
  final Future<void> Function(int amount, String reason, String? photo) save;

  const _NewMovementDialog({
    required this.deposit,
    required this.drawerNow,
    required this.save,
  });

  @override
  State<_NewMovementDialog> createState() => _NewMovementDialogState();
}

class _NewMovementDialogState extends State<_NewMovementDialog> {
  final amount = TextEditingController();
  final reason = TextEditingController();
  String? photo;
  var picking = false;

  @override
  void dispose() {
    amount.dispose();
    reason.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final deposit = widget.deposit;
    final drawerNow = widget.drawerNow;
    final save = widget.save;
    final value = MoneyUtils.stringToMinorUnits(amount.text.trim());
    final after = drawerNow + (deposit ? 1 : -1) * (value ?? 0);
    final bytes = decodePhoto(photo);
    Future<void> pick() async {
      if (picking) return;
      setState(() => picking = true);
      try {
        final picked = await pickProofPhoto(context);
        if (picked != null) photo = picked;
      } catch (_) {
        // The photo is optional: a denied camera never blocks saving.
      }
      if (mounted) setState(() => picking = false);
    }

    final ready =
        value != null && value > 0 && reason.text.trim().isNotEmpty;
    return KitDialog(
      title: deposit ? 'Cash in' : 'Cash out',
      badge: MovementAvatar(deposit: deposit, size: 30),
      body: [
        const KitLabel('Amount (Br)'),
        KitTextField(
          fieldKey: const Key('movement_amount'),
          controller: amount,
          numeric: true,
          bold: true,
          height: 48,
          autofocus: true,
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
        const KitLabel('Reason / Reference'),
        KitTextField(
          fieldKey: const Key('movement_reason'),
          controller: reason,
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
        if (bytes == null)
          Align(
            alignment: Alignment.centerLeft,
            child: BusyButton(
              label: picking ? 'Opening…' : 'Add photo',
              icon: CupertinoIcons.camera,
              style: BusyButtonStyle.outline,
              onPressed: picking ? null : pick,
            ),
          )
        else
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Image.memory(
                  bytes,
                  width: 72,
                  height: 72,
                  fit: BoxFit.cover,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Photo attached',
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        BusyButton(
                          label: 'Retake',
                          style: BusyButtonStyle.outline,
                          onPressed: pick,
                        ),
                        BusyButton(
                          label: 'Remove',
                          style: BusyButtonStyle.outline,
                          onPressed: () async => setState(() => photo = null),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        const SizedBox(height: 12),
        SummaryRow(
          'Drawer after',
          formatMoney(after),
          bold: true,
          tone: after < 0 ? SummaryTone.amber : SummaryTone.normal,
        ),
      ],
      actions: [
        BusyButton(
          label: 'Cancel',
          style: BusyButtonStyle.outline,
          onPressed: () async => Navigator.of(context).pop(false),
        ),
        BusyButton(
          key: const Key('movement_save'),
          label: deposit ? 'Save cash in' : 'Save cash out',
          style: deposit ? BusyButtonStyle.primary : BusyButtonStyle.danger,
          onPressed: !ready
              ? null
              : () async {
                  final ok = await runAction<bool>(
                    context,
                    action: () async {
                      await save(value, reason.text.trim(), photo);
                      return true;
                    },
                    successTitle: deposit ? 'Cash in saved' : 'Cash out saved',
                    successDetail: (_) => MoneyUtils.formatBr(value),
                    failTitle: deposit
                        ? 'Cash in not saved'
                        : 'Cash out not saved',
                  );
                  if (ok == true && context.mounted) {
                    Navigator.of(context).pop(true);
                  }
                },
        ),
      ],
    );
  }
}

/// Reason dialog for voiding a credit / debit. Cashier → request; owner →
/// immediate void (the repository decides by role). Returns true on save.
Future<bool> showVoidMovementDialog(
  BuildContext context, {
  required CashMovement movement,
  required ShiftRepository shifts,
  required User currentUser,
}) async {
  final reason = TextEditingController();
  final owner = currentUser.role == 'OWNER';
  final kind = movementKind(movement).toLowerCase();
  final saved = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setLocal) => KitDialog(
        title: 'Void $kind',
        badge: owner
            ? null
            : const StatusChip('Owner approves', tone: StatusTone.amber),
        body: [
          SummaryRow(movement.reason, movementAmount(movement), bold: true),
          const SizedBox(height: 10),
          const KitLabel('Reason (required)'),
          KitTextField(
            fieldKey: const Key('movement_void_reason'),
            controller: reason,
            maxLines: 3,
            autofocus: true,
            onChanged: (_) => setLocal(() {}),
          ),
        ],
        actions: [
          BusyButton(
            label: 'Cancel',
            style: BusyButtonStyle.outline,
            onPressed: () async => Navigator.of(dialogContext).pop(false),
          ),
          BusyButton(
            key: const Key('movement_void_send'),
            label: owner ? 'Void $kind' : 'Send to owner',
            style: BusyButtonStyle.danger,
            onPressed: reason.text.trim().isEmpty
                ? null
                : () async {
                    final ok = await runAction<bool>(
                      dialogContext,
                      action: () async {
                        await shifts.requestCashMovementVoid(
                          movement.id,
                          reason.text.trim(),
                          userId: currentUser.id,
                        );
                        return true;
                      },
                      successTitle: owner
                          ? '${movementKind(movement)} voided'
                          : 'Void sent to owner',
                      successDetail: (_) =>
                          MoneyUtils.formatBr(movement.amountMinorUnits),
                      failTitle: 'Void not sent',
                    );
                    if (ok == true && dialogContext.mounted) {
                      Navigator.of(dialogContext).pop(true);
                    }
                  },
          ),
        ],
      ),
    ),
  );
  return saved == true;
}

/// Credit / debit preview (C8, mockup 18 right): details grid, the photo
/// large below (tap → zoom), ⋮ Void.
class CashMovementPreviewScreen extends StatefulWidget {
  final CashMovement movement;
  final ShiftRepository shifts;
  final User currentUser;

  /// Shows what a workers' pay cash out was for; null hides it.
  final WorkersPayRepository? workersPay;
  final VoidCallback? onChanged;

  const CashMovementPreviewScreen({
    super.key,
    required this.movement,
    required this.shifts,
    required this.currentUser,
    this.workersPay,
    this.onChanged,
  });

  @override
  State<CashMovementPreviewScreen> createState() =>
      _CashMovementPreviewScreenState();
}

class _CashMovementPreviewScreenState extends State<CashMovementPreviewScreen> {
  late CashMovement _m = widget.movement;
  WorkersPayPrintModel? _paidFor;
  String? _paidForError;

  @override
  void initState() {
    super.initState();
    if (_m.purpose == 'WORKERS_PAY') _loadPaidFor();
  }

  Future<void> _loadPaidFor() async {
    try {
      final p = await widget.workersPay?.payment(_m.id);
      if (p == null || !mounted) return;
      final left = p.before + workersPayTotal(p.earned) - p.paid;
      setState(
        () => _paidFor = WorkersPayPrintModel.of(
          p.earned,
          totals: {
            if (p.before != 0) 'Left from before': p.before,
            'Paid': p.paid,
            if (left != 0) 'Left after this payment': left,
          },
        ),
      );
    } catch (e) {
      if (mounted) setState(() => _paidForError = friendlyError(e));
    }
  }

  Future<void> _void() async {
    final saved = await showVoidMovementDialog(
      context,
      movement: _m,
      shifts: widget.shifts,
      currentUser: widget.currentUser,
    );
    if (!saved) return;
    widget.onChanged?.call();
    try {
      final created = _m.createdAt;
      final day = DateTime(created.year, created.month, created.day);
      final rows = await widget.shifts.getCashMovements(
        userId: widget.currentUser.id,
        period: DateRange(start: day, end: day.add(const Duration(days: 1))),
      );
      for (final r in rows) {
        if (r.id == _m.id && mounted) setState(() => _m = r);
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final m = _m;
    final photo = decodePhoto(m.photo);
    final status = m.isVoidApproved
        ? const StatusChipData('Voided', tone: StatusTone.red)
        : m.isVoidPending
        ? const StatusChipData('Void waiting', tone: StatusTone.amber)
        : const StatusChipData('Active', tone: StatusTone.green);
    final paidFor = _paidFor;
    return HistoryPreviewScaffold(
      below: _paidForError != null
          ? Text(_paidForError!)
          : paidFor == null
          ? null
          : KitCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'What this paid for',
                          style: TextStyle(
                            color: AppDesign.textStrong,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                      ),
                      _workersPayPrint(paidFor),
                    ],
                  ),
                  WorkersPayBreakdown(paidFor),
                  const SizedBox(height: 8),
                  for (final t in paidFor.totals.entries)
                    SummaryRow(
                      t.key,
                      formatMoney(t.value),
                      bold: t.key == 'Paid',
                    ),
                ],
              ),
            ),
      title: '${movementKind(m)} · ${MoneyUtils.formatBr(m.amountMinorUnits)}',
      chips: [status],
      moreItems: [
        if (!m.isVoidApproved && !m.isVoidPending)
          MoreMenuItem(
            label: 'Void ${movementKind(m).toLowerCase()}',
            danger: true,
            onTap: _void,
          ),
      ],
      details: [
        HistoryDetail(
          'Type',
          m.isDeposit ? 'Cash in' : 'Cash out',
          tone: m.isDeposit ? AppDesign.amountGreen : AppDesign.amountRed,
        ),
        HistoryDetail('Amount', MoneyUtils.formatBr(m.amountMinorUnits)),
        HistoryDetail('Recorded by', m.userName ?? '—'),
        HistoryDetail('Date', formatAddisDateTime(m.createdAt)),
        HistoryDetail('Reason', m.reason),
        HistoryDetail('Status', status.text),
        if (m.isVoidApproved || m.isVoidPending)
          HistoryDetail('Void reason', m.voidReason ?? '—'),
      ],
      tabs: [
        if (photo != null)
          HistoryTab(
            'Photo',
            (context) => GestureDetector(
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => _PhotoZoomScreen(bytes: photo),
                ),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(AppDesign.cardRadius),
                child: Image.memory(photo, fit: BoxFit.contain),
              ),
            ),
          ),
      ],
    );
  }
}

class _PhotoZoomScreen extends StatelessWidget {
  final Uint8List bytes;

  const _PhotoZoomScreen({required this.bytes});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: const AppTopBar(title: 'Photo'),
      body: InteractiveViewer(
        maxScale: 6,
        child: Center(child: Image.memory(bytes, fit: BoxFit.contain)),
      ),
    );
  }
}

/// History source for one day's credits or debits (Register history tabs).
class CashMovementHistorySource implements HistorySource {
  final List<CashMovement> movements;
  final ShiftRepository shifts;
  final User currentUser;
  final WorkersPayRepository? workersPay;
  final VoidCallback? onChanged;

  CashMovementHistorySource({
    required this.movements,
    required this.shifts,
    required this.currentUser,
    this.workersPay,
    this.onChanged,
  });

  @override
  List<HistoryFilter> get filters => const [];

  static HistoryEntry entryFor(CashMovement m) {
    final time = toAddisAbabaTime(m.createdAt);
    return HistoryEntry(
      id: m.id,
      partyName: m.reason,
      partyInitial: m.isDeposit ? '+' : '−',
      partySub: [
        movementKind(m),
        if (m.userName != null) m.userName!,
      ].join(' · '),
      docNo: '',
      time: time,
      chips: [
        if (m.isVoidPending)
          const StatusChipData('Void waiting', tone: StatusTone.amber),
        if ((m.photo ?? '').isNotEmpty) const StatusChipData('Photo'),
      ],
      totalMinor: m.isDeposit ? m.amountMinorUnits : -m.amountMinorUnits,
      totalTone: m.isVoidApproved
          ? HistoryTotalTone.greyStruck
          : m.isDeposit
          ? HistoryTotalTone.green
          : HistoryTotalTone.red,
      voidNote: m.isVoidApproved
          ? 'Voided by owner${(m.voidReason ?? '').isEmpty ? '' : ': ${m.voidReason}'}'
          : null,
      searchText: '${m.reason} ${m.userName ?? ''}'.toLowerCase(),
      day: DateTime(time.year, time.month, time.day),
    );
  }

  @override
  Future<List<HistoryEntry>> load(DateRange range) async => [
    for (final m in movements) entryFor(m),
  ];

  @override
  HistorySummary summarize(List<HistoryEntry> visible) =>
      const HistorySummary([]);

  @override
  Future<void> open(BuildContext context, HistoryEntry entry) async {
    for (final m in movements) {
      if (m.id != entry.id) continue;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => CashMovementPreviewScreen(
            movement: m,
            shifts: shifts,
            currentUser: currentUser,
            workersPay: workersPay,
            onChanged: onChanged,
          ),
        ),
      );
    }
  }
}

/// Round 4 H2: the workers' pay dialog behind the Register "Workers' pay"
/// pill. Summarizes what the workers earned since the last moment the
/// running balance was 0 and lets the owner pay all or part from the
/// register. Purchase opens its items; Faktur opens the customers, and a
/// customer opens what was loaded for them.
Future<bool> showWorkersPayDialog(
  BuildContext context, {
  required bool isOwner,
  required int balance,
  required List<WorkersPayEntry> entries,
  required String userId,
  required Future<void> Function(int amountMinor) pay,
}) async {
  final saved = await showDialog<bool>(
    context: context,
    builder: (_) => _WorkersPayDialog(
      isOwner: isOwner,
      balance: balance,
      entries: entries,
      userId: userId,
      pay: pay,
    ),
  );
  return saved == true;
}

Widget _workersPayPrint(WorkersPayPrintModel model) => PrintActions(
  buildDocument: () async =>
      buildWorkersPayPrint(model: model, header: await loadPrintHeader()),
  fileName: printFileName('WorkersPay', model.person ?? ''),
);

/// Purchase and Faktur with their totals; each opens its details. Used by the
/// Workers' pay window and by a past payment.
class WorkersPayBreakdown extends StatelessWidget {
  final WorkersPayPrintModel model;

  const WorkersPayBreakdown(this.model, {super.key});

  String signed(int v) =>
      v > 0 ? '+${formatMoney(v)}' : v < 0 ? '−${formatMoney(-v)}' : formatMoney(0);

  static final _uuidInNote = RegExp(
    r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}',
  );

  String what(WorkersPayEntry e) {
    if (e.description != null) return e.description!;
    if (e.kind == 'PAYOUT' || e.kind == 'PAYOUT_VOID') return 'Paid';
    if (e.note != null && e.note!.trim().isNotEmpty) {
      // Round 5 A7: old rows and server rows carry a raw UUID in the note;
      // show the readable document reference instead.
      var note = e.note!;
      final match = _uuidInNote.firstMatch(note);
      if (match != null) {
        final id = match.group(0)!;
        final ref = switch (e.kind) {
          'PURCHASE' || 'PURCHASE_EDIT' =>
            'DP-${id.substring(0, 8).toUpperCase()}',
          'BULK_LOAD' || 'BULK_RETURN' => 'F-${id.substring(0, 6).toUpperCase()}',
          _ => null,
        };
        if (ref != null) note = note.replaceRange(match.start, match.end, ref);
      }
      return note;
    }
    return switch (e.kind) {
      'PURCHASE' || 'PURCHASE_EDIT' => 'Purchase',
      'BULK_LOAD' || 'BULK_RETURN' => 'Faktur',
      _ => e.kind,
    };
  }

  Widget _workersTable(List<WorkersPayEntry> entries) {
    if (entries.isEmpty) return const Text('Nothing earned or paid yet');
    Text amount(WorkersPayEntry e) => Text(signed(e.amountMinorUnits),
      style: TextStyle(color: e.amountMinorUnits < 0 ? AppDesign.amountRed : AppDesign.amountGreen,
        fontFamily: AppDesign.fontBody, fontWeight: FontWeight.w600));
    String qty(WorkersPayEntry e) => e.quantityMilliunits == null
        ? '–' : formatQty(e.quantityMilliunits!, e.unit ?? '');
    String rate(WorkersPayEntry e) => e.rateMinorUnits == null ? '–' : formatMoney(e.rateMinorUnits!);
    return LayoutBuilder(builder: (context, constraints) {
      if (constraints.maxWidth < 600) {
        return Column(children: [
          for (final e in entries)
            Container(
              padding: const EdgeInsets.symmetric(vertical: 10),
              decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AppDesign.hairline))),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(child: Text(e.item == null ? what(e) : '${e.item} · ${qty(e)}',
                    style: TextStyle(fontFamily: AppDesign.fontBody, color: AppDesign.textStrong))),
                  amount(e),
                ]),
                if (e.item != null) Text('${rate(e)} per ${e.unit ?? 'unit'} · ${what(e)}'),
                Text(formatAddisDateTime(e.createdAt)),
              ]),
            ),
        ]);
      }
      Widget cells(List<Widget> values) => Row(children: [
        for (var i = 0; i < values.length; i++) ...[
          if (i > 0) const SizedBox(width: 6),
          Expanded(flex: i == 2 ? 2 : 1, child: values[i]),
        ],
      ]);
      return Column(children: [
        Container(color: AppDesign.headerTint, padding: const EdgeInsets.symmetric(vertical: 10),
          child: cells([for (final h in ['Date','What','Item','Qty','Rate','Amount']) KitHeadCell(h, align: h == 'Qty' || h == 'Rate' || h == 'Amount' ? TextAlign.right : TextAlign.left)])),
        for (final e in entries)
          Container(padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AppDesign.hairline))),
            child: cells([Text(formatAddisDateTime(e.createdAt)), Text(what(e)),
              Text(e.item ?? '–'), Text(qty(e), textAlign: TextAlign.right), Text(rate(e), textAlign: TextAlign.right), Align(alignment: Alignment.centerRight, child: amount(e))])),
      ]);
    });
  }

  Widget _openRow(String label, int total, VoidCallback onTap) => InkWell(
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AppDesign.hairline)),
      ),
      child: Row(
        children: [
          Expanded(child: SummaryRow(label, signed(total), bold: true)),
          const SizedBox(width: 6),
          Icon(
            CupertinoIcons.chevron_right,
            size: 16,
            color: AppDesign.textMuted,
          ),
        ],
      ),
    ),
  );

  /// One level deeper: its own sheet, so Back returns to the one under it.
  Future<void> _open(
    BuildContext context,
    String title,
    int total,
    Widget list,
    WorkersPayPrintModel print,
  ) => showDialog<void>(
    context: context,
    builder: (context) => KitDialog(
      title: title,
      maxWidth: 760,
      badge: _workersPayPrint(print),
      body: [
        list,
        const SizedBox(height: 10),
        SummaryRow('Total', signed(total), bold: true),
      ],
      actions: [
        BusyButton(
          label: 'Back',
          style: BusyButtonStyle.outline,
          onPressed: () async => Navigator.of(context).pop(),
        ),
      ],
    ),
  );

  void _openFakturs(BuildContext context) => _open(
    context,
    'Faktur',
    workersPayTotal(model.fakturs),
    model.fakturs.isEmpty
        ? _workersTable(model.fakturs)
        : Column(
            children: [
              for (final p in workersPayByPerson(model.fakturs))
                _openRow(
                  p.name,
                  p.total,
                  () => _open(
                    context,
                    p.name,
                    p.total,
                    _workersTable(p.entries),
                    WorkersPayPrintModel(fakturs: p.entries, person: p.name),
                  ),
                ),
            ],
          ),
    WorkersPayPrintModel(fakturs: model.fakturs),
  );

  @override
  Widget build(BuildContext context) {
    Widget part(
      String label,
      List<WorkersPayEntry> entries,
      WorkersPayPrintModel print,
    ) {
      final total = workersPayTotal(entries);
      return _openRow(
        label,
        total,
        () => _open(context, label, total, _workersTable(entries), print),
      );
    }

    return Column(
      children: [
        part(
          'Purchase',
          model.purchases,
          WorkersPayPrintModel(purchases: model.purchases),
        ),
        _openRow(
          'Faktur',
          workersPayTotal(model.fakturs),
          () => _openFakturs(context),
        ),
        if (model.paid.isNotEmpty)
          part(
            'Already paid',
            model.paid,
            WorkersPayPrintModel(paid: model.paid),
          ),
      ],
    );
  }
}

class _WorkersPayDialog extends StatefulWidget {
  final bool isOwner;
  final int balance;
  final List<WorkersPayEntry> entries;
  final String userId;
  final Future<void> Function(int amountMinor) pay;

  const _WorkersPayDialog({
    required this.isOwner,
    required this.balance,
    required this.entries,
    required this.userId,
    required this.pay,
  });

  @override
  State<_WorkersPayDialog> createState() => _WorkersPayDialogState();
}

class _WorkersPayDialogState extends State<_WorkersPayDialog> {
  final TextEditingController amount = TextEditingController();
  var saving = false;
  String? error;

  @override
  void dispose() {
    amount.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final model = WorkersPayPrintModel.of(
      widget.entries,
      totals: {'To pay': widget.balance},
    );
    final value = MoneyUtils.stringToMinorUnits(amount.text.trim());
    final payable = widget.isOwner &&
        value != null &&
        value > 0 &&
        value <= widget.balance;
    return KitDialog(
      title: "Workers' pay",
      maxWidth: 760,
      badge: _workersPayPrint(model),
      actions: const [],
      body: [
        WorkersPayBreakdown(model),
        const SizedBox(height: 8),
        SummaryRow('To pay', formatMoney(widget.balance), bold: true),
        if (widget.isOwner && widget.balance > 0) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              const Expanded(child: KitLabel('Amount to pay (Br)')),
              TextButton(
                key: const Key('workers_pay_all'),
                onPressed: saving
                    ? null
                    : () => setState(
                        () => amount.text = MoneyUtils.minorUnitsToString(
                          widget.balance,
                        ),
                      ),
                child: const Text('All'),
              ),
            ],
          ),
          KitTextField(
            fieldKey: const Key('workers_pay_amount'),
            controller: amount,
            numeric: true,
            bold: true,
            hint: '0',
            height: 48,
            onChanged: (_) => setState(() {}),
          ),
          if (error != null) ...[
            const SizedBox(height: 8),
            Text(
              error!,
              style: TextStyle(
                color: AppDesign.amountRed,
                fontSize: 12.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ],
          const SizedBox(height: 12),
          BusyButton(
            label: saving ? 'Paying…' : 'Pay workers',
            style: BusyButtonStyle.primary,
            key: const Key('workers_pay_button'),
            onPressed: !payable || saving
                ? null
                : () async {
                    final value = MoneyUtils.stringToMinorUnits(
                      amount.text.trim(),
                    );
                    if (value == null || value <= 0) return;
                    setState(() {
                      saving = true;
                      error = null;
                    });
                    // Captured before the await: the navigator stays valid
                    // across the async gap even if this State unmounts.
                    final navigator = Navigator.of(context);
                    try {
                      await widget.pay(value);
                      navigator.pop(true);
                    } catch (e) {
                      if (mounted) {
                        setState(() {
                          saving = false;
                          error = friendlyError(e);
                        });
                      }
                    }
                  },
          ),
        ],
        if (!widget.isOwner) ...[
          const SizedBox(height: 12),
          Text(
            'Only the owner can pay workers.',
            key: const Key('workers_pay_owner_only'),
            style: TextStyle(
              color: AppDesign.textMuted,
              fontSize: 12.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ],
      ],
    );
  }
}
