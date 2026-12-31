import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../feedback/feedback.dart';
import '../theme/ui_kit/ui_kit.dart';

/// Set by the app shell. Null where the backend has no requests.
ActionRequestRepository? actionRequests;

const _askLabels = {
  'sale_lower': 'Ask to make it smaller',
  'sale_return': 'Ask to return',
  'pickup_refund': 'Ask to refund',
  'stock_lower': 'Ask to lower the stock',
  'purchase_lower': 'Ask to make it smaller',
};

/// A step that was refused only for want of a yes can be asked for instead.
/// True when the request was sent; false: the caller shows [error] as usual.
Future<bool> offerToAsk(
  BuildContext context,
  Object error, {
  required String action,
  required String targetId,
  required Map<String, Object?> wanted,
  required String line,
  required String userId,
}) async {
  final requests = actionRequests;
  if (requests == null || !'$error'.contains('needs a yes')) return false;
  final ask = await confirmAction(
    context,
    title: 'This needs a yes',
    message: 'Nothing changes until someone says yes.',
    confirmLabel: _askLabels[action]!,
  );
  if (!ask || !context.mounted) return false;
  try {
    await requests.ask(
      action: action,
      targetId: targetId,
      wanted: wanted,
      line: line,
      userId: userId,
    );
  } catch (e) {
    if (context.mounted) {
      await showResult(
        context,
        ok: false,
        title: 'Not sent',
        detail: friendlyError(e),
      );
    }
    return false;
  }
  if (context.mounted) {
    await showResult(
      context,
      ok: true,
      title: 'Sent',
      detail: 'Nothing changes until someone says yes.',
    );
  }
  return true;
}

/// One's own requests, and those one may answer. Empty: nothing is drawn.
class RequestsCard extends StatefulWidget {
  final String userId;

  /// Only the requests about this sale, product or purchase.
  final String? targetId;
  final VoidCallback? onAnswered;

  const RequestsCard({
    super.key,
    required this.userId,
    this.targetId,
    this.onAnswered,
  });

  @override
  State<RequestsCard> createState() => _RequestsCardState();
}

class _RequestsCardState extends State<RequestsCard> {
  List<ActionRequest> _list = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(RequestsCard old) {
    super.didUpdateWidget(old);
    _load();
  }

  Future<void> _load() async {
    try {
      final all = await actionRequests?.list(widget.userId) ?? const [];
      final recent = DateTime.now().subtract(const Duration(days: 2));
      final list = [
        for (final r in all)
          if ((widget.targetId == null || r.targetId == widget.targetId) &&
              (r.open || r.status == 'REJECTED' && r.askedAt.isAfter(recent)))
            r,
      ];
      if (mounted) setState(() => _list = list);
    } catch (_) {
      // An older server has no requests; the page still shows.
    }
  }

  Future<void> _do(Future<void> Function() action, String done) async {
    final ok = await runAction<bool>(
      context,
      action: () async {
        await action();
        return true;
      },
      successTitle: done,
      failTitle: 'Not done',
    );
    await _load();
    if (ok == true) widget.onAnswered?.call();
  }

  Future<void> _refuse(ActionRequest r) async {
    var note = '';
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Say no'),
        content: TextField(
          autofocus: true,
          maxLength: 200,
          decoration: const InputDecoration(labelText: 'Why (they see this)'),
          onChanged: (v) => note = v,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Say no'),
          ),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    await _do(
      () => actionRequests!.decide(
        r.id,
        yes: false,
        note: note.trim().isEmpty ? null : note.trim(),
        userId: widget.userId,
      ),
      'Refused',
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_list.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: KitCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Requests (${_list.length})',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            for (final r in _list) ...[
              const SizedBox(height: 10),
              Text(r.line),
              Text(
                !r.open
                    ? '${r.decidedByName ?? 'Someone'} said no'
                          '${r.note == null ? '' : ': ${r.note}'}'
                    : r.askedBy == widget.userId
                    ? 'Waiting for a yes'
                    : 'Asked by ${r.askedByName ?? 'someone'}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (r.open)
                Wrap(
                  spacing: 8,
                  children: r.askedBy == widget.userId
                      ? [
                          TextButton(
                            onPressed: () => _do(
                              () => actionRequests!.takeBack(
                                r.id,
                                widget.userId,
                              ),
                              'Taken back',
                            ),
                            child: const Text('Take back'),
                          ),
                        ]
                      : [
                          TextButton(
                            onPressed: () => _do(
                              () => actionRequests!.decide(
                                r.id,
                                yes: true,
                                userId: widget.userId,
                              ),
                              'Done',
                            ),
                            child: const Text('Yes'),
                          ),
                          TextButton(
                            onPressed: () => _refuse(r),
                            child: const Text('No…'),
                          ),
                        ],
                ),
            ],
          ],
        ),
      ),
    );
  }
}
