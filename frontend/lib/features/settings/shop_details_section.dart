import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart' show ShopProfile;

import '../../core/backend/app_backend.dart';
import '../../core/theme/app_design.dart';
import '../../core/utils/shop_logo_picker.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';

/// Owner-only "Shop details" section: optional header printed on documents.
class ShopDetailsSection extends StatefulWidget {
  final AppBackend backend;
  final String userId;

  const ShopDetailsSection({
    super.key,
    required this.backend,
    required this.userId,
  });

  @override
  State<ShopDetailsSection> createState() => _ShopDetailsSectionState();
}

class _ShopDetailsSectionState extends State<ShopDetailsSection> {
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _address = TextEditingController();
  final _tin = TextEditingController();
  final _footer = TextEditingController();
  String? _logoBase64;
  bool _loading = true;
  bool _loadError = false;
  bool _saving = false;
  bool _expanded = false;

  Future<void> _load() async {
    final repo = widget.backend.shopProfile;
    ShopProfile? profile;
    var failed = false;
    if (repo != null) {
      try {
        profile = await repo.get();
      } catch (_) {
        failed = true;
      }
    }
    if (!mounted) return;
    setState(() {
      _loadError = failed;
      if (!failed && profile != null) {
        _name.text = profile.name ?? '';
        _phone.text = profile.phone ?? '';
        _address.text = profile.address ?? '';
        _tin.text = profile.tin ?? '';
        _footer.text = profile.footerNote ?? '';
        _logoBase64 = profile.logoBase64;
      }
      _loading = false;
    });
  }

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _address.dispose();
    _tin.dispose();
    _footer.dispose();
    super.dispose();
  }

  Future<void> _pickLogo() async {
    try {
      final logo = await pickShopLogo();
      if (logo == null || !mounted) return;
      setState(() => _logoBase64 = logo);
    } catch (e) {
      if (!mounted) return;
      showResult(
        context,
        ok: false,
        title: 'Could not load the logo',
        detail: friendlyError(e),
      );
    }
  }

  Future<void> _save() async {
    final repo = widget.backend.shopProfile;
    if (repo == null || _saving) return;
    setState(() => _saving = true);
    try {
      await repo.save(
        ShopProfile(
          name: _name.text.trim(),
          phone: _phone.text.trim(),
          address: _address.text.trim(),
          tin: _tin.text.trim(),
          footerNote: _footer.text.trim(),
          logoBase64: _logoBase64,
          // The Banks section writes the same row.
          banks: (await repo.get())?.banks ?? const [],
          updatedAt: DateTime.now(),
        ),
        userId: widget.userId,
      );
      if (!mounted) return;
      await showResult(
        context,
        ok: true,
        title: 'Shop details saved',
        detail: 'Shop details saved.',
      );
    } catch (e) {
      if (!mounted) return;
      showResult(
        context,
        ok: false,
        title: 'Shop details not saved',
        detail: friendlyError(e),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_expanded) {
      return GlassCard(
        padding: const EdgeInsets.all(16),
        child: Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed: () {
              setState(() => _expanded = true);
              _load();
            },
            icon: const Icon(Icons.edit_outlined, size: 18),
            label: const Text('Edit'),
          ),
        ),
      );
    }
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }
    if (_loadError) {
      return GlassCard(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Could not load the shop details.'),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: () {
                setState(() {
                  _loading = true;
                  _loadError = false;
                });
                _load();
              },
              child: const Text('Try again'),
            ),
          ],
        ),
      );
    }
    return GlassCard(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _name,
            decoration: const InputDecoration(labelText: 'Name'),
          ),
          TextField(
            controller: _phone,
            decoration: const InputDecoration(labelText: 'Phone'),
          ),
          TextField(
            controller: _address,
            decoration: const InputDecoration(labelText: 'Address'),
          ),
          TextField(
            controller: _tin,
            decoration: const InputDecoration(labelText: 'TIN'),
          ),
          TextField(
            controller: _footer,
            decoration: const InputDecoration(labelText: 'Footer note'),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              if (_logoBase64 != null && _logoBase64!.isNotEmpty) ...[
                Container(
                  width: 56,
                  height: 56,
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    border: Border.all(color: AppDesign.textLo),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Image.memory(
                    base64Decode(_logoBase64!),
                    fit: BoxFit.contain,
                  ),
                ),
                const SizedBox(width: 12),
              ],
              OutlinedButton.icon(
                onPressed: _pickLogo,
                icon: const Icon(Icons.image_outlined, size: 18),
                label: const Text('Logo'),
              ),
              if (_logoBase64 != null && _logoBase64!.isNotEmpty) ...[
                const SizedBox(width: 8),
                TextButton(
                  onPressed: () => setState(() => _logoBase64 = null),
                  child: const Text('Remove'),
                ),
              ],
            ],
          ),
          const SizedBox(height: 16),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              onPressed: _saving ? null : _save,
              child: _saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Save'),
            ),
          ),
        ],
      ),
    );
  }
}
