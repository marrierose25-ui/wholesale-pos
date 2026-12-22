import 'package:material_ui/material_ui.dart';
import 'package:pos_local_engine/pos_local_engine.dart';

import '../../core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import '../auth/auth_frame.dart';

class ActivationScreen extends StatefulWidget {
  final VoidCallback onActivated;
  final String? errorMessage;
  final Future<String> Function() hardwareIdProvider;

  /// Mobile-only: validates a typed/pasted license code, persists it on success
  /// and returns null; returns an error message on failure (nothing persisted).
  final Future<String?> Function(String code)? onActivateWithCode;

  /// When true (phones/tablets) show the manual code-entry UI instead of the
  /// desktop "place the license.key file next to the app" instruction.
  final bool showCodeEntry;

  const ActivationScreen({
    super.key,
    required this.onActivated,
    this.errorMessage,
    this.hardwareIdProvider = LicenseValidator.getHardwareId,
    this.onActivateWithCode,
    this.showCodeEntry = false,
  });

  @override
  State<ActivationScreen> createState() => _ActivationScreenState();
}

class _ActivationScreenState extends State<ActivationScreen> {
  String _hardwareId = 'Loading...';
  final _codeController = TextEditingController();
  String? _submitError;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    widget.hardwareIdProvider().then((id) {
      if (mounted) setState(() => _hardwareId = id);
    });
  }

  @override
  void dispose() {
    _codeController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final onActivateWithCode = widget.onActivateWithCode;
    if (onActivateWithCode == null) return;
    setState(() {
      _submitting = true;
      _submitError = null;
    });
    final error = await onActivateWithCode(_codeController.text);
    if (!mounted) return;
    setState(() {
      _submitting = false;
      _submitError = null;
    });
    if (error != null) {
      await showResult(
        context,
        ok: false,
        title: 'Activation failed',
        detail: error,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final displayError = _submitError ?? widget.errorMessage;
    return AuthFrame(
      title: 'Activate this device',
      tagline: 'One activation code per shop. This device joins it once.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'This software requires a valid license to run.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppDesign.textSecondary, fontSize: 13),
          ),
          if (displayError != null) ...[
            const SizedBox(height: 12),
            Text(
              displayError,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: AppDesign.danger,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          const SizedBox(height: 18),
          if (widget.showCodeEntry)
            ..._buildCodeEntry(context)
          else
            ..._buildDesktopInstructions(context),
        ],
      ),
    );
  }

  List<Widget> _buildCodeEntry(BuildContext context) {
    return [
      const KitLabel('Enter your activation code:'),
      KitTextField(
        controller: _codeController,
        hint:
            'Your provider sends this code once per shop, e.g. '
            'MERCA-7Q2F-9K3X-4D8M-BN',
        maxLines: 3,
        enabled: !_submitting,
        fieldKey: const ValueKey('activation_code'),
      ),
      const SizedBox(height: 16),
      BusyButton(
        key: const ValueKey('activation_submit'),
        label: 'Activate',
        big: true,
        onPressed: _submit,
      ),
    ];
  }

  List<Widget> _buildDesktopInstructions(BuildContext context) {
    return [
      const Text(
        'Your Device Hardware ID:',
        style: TextStyle(fontWeight: FontWeight.bold),
      ),
      const SizedBox(height: 8),
      Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.grey.withValues(alpha: 0.2),
          borderRadius: BorderRadius.circular(8),
        ),
        child: SelectableText(
          _hardwareId,
          style: const TextStyle(
            fontFamily: 'monospace',
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
      const SizedBox(height: 24),
      const Text(
        'Send this ID to your provider. Place the license.key file next to the '
        'app and click Retry.',
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 12),
      ),
      const SizedBox(height: 24),
      SizedBox(
        width: double.infinity,
        height: 50,
        child: FilledButton(
          onPressed: widget.onActivated,
          child: const Text('Retry Activation'),
        ),
      ),
    ];
  }
}
