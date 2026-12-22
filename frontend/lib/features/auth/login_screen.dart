import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../../core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'auth_frame.dart';

class LoginScreen extends StatefulWidget {
  final UserRepository userRepository;
  final Function(User) onLoginSuccess;

  /// Optional hook fired with the just-verified credentials so the shell can
  /// mint a sync actor grant (Request 3). Implementations must be
  /// fire-and-forget: a failed grant never blocks or fails the login itself.
  final void Function(User user, String username, String password)?
  onGrantRequest;

  /// WEB-02: asked before offering "create the first owner" on a device with
  /// no accounts. It tries to download the shop's accounts and answers
  /// whether that worked. A licensed till joining an existing shop must not
  /// create a duplicate owner just because its first download failed, so a
  /// false answer shows "connect to the internet" with Retry instead.
  final Future<bool> Function()? confirmCloudChecked;

  /// Web only: removes the remembered shop code from this browser (for a
  /// shared computer). Null hides the "Forget this shop" button.
  final Future<void> Function()? onForgetShop;

  /// Optional: reads the saved shop name for the brand panel. Falls back to
  /// "Wholesale POS" when null, empty or failing.
  final Future<String?> Function()? shopNameLoader;

  const LoginScreen({
    super.key,
    required this.userRepository,
    required this.onLoginSuccess,
    this.onGrantRequest,
    this.confirmCloudChecked,
    this.onForgetShop,
    this.shopNameLoader,
  });

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _confirmController = TextEditingController();
  bool _checkingFirstRun = true;
  bool _isFirstRun = false;
  bool _needsConnection = false;
  bool _obscurePassword = true;
  String? _shopName;

  @override
  void initState() {
    super.initState();
    _checkFirstRun();
    _loadShopName();
  }

  Future<void> _loadShopName() async {
    final loader = widget.shopNameLoader;
    if (loader == null) return;
    try {
      final name = await loader();
      if (mounted && (name ?? '').trim().isNotEmpty) {
        setState(() => _shopName = name!.trim());
      }
    } catch (_) {
      // The brand panel falls back to the default name.
    }
  }

  /// Errors go through the shared ✓/✗ card (Round 3 S1).
  Future<void> _fail(String message) async {
    if (!mounted) return;
    await showResult(
      context,
      ok: false,
      title: _isFirstRun ? 'Account not created' : 'Sign in failed',
      detail: message,
    );
  }

  @override
  void dispose() {
    _usernameController.dispose();
    _passwordController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  Future<void> _checkFirstRun() async {
    if (mounted && !_checkingFirstRun) {
      setState(() => _checkingFirstRun = true);
    }
    try {
      var hasUsers = await widget.userRepository.hasUsers();
      var needsConnection = false;
      final confirm = widget.confirmCloudChecked;
      if (!hasUsers && confirm != null) {
        final checked = await confirm();
        hasUsers = await widget.userRepository.hasUsers();
        needsConnection = !checked && !hasUsers;
      }
      if (!mounted) return;
      setState(() {
        _isFirstRun = !hasUsers;
        _needsConnection = needsConnection;
        _checkingFirstRun = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _checkingFirstRun = false);
      await _fail(friendlyError(e));
    }
  }

  Future<void> _submit() async {
    final username = _usernameController.text.trim();
    final password = _passwordController.text;

    if (username.isEmpty) {
      await _fail('Please enter your phone number.');
      return;
    }
    if (password.isEmpty) {
      await _fail('Please enter a password.');
      return;
    }
    if (_isFirstRun) {
      final min = UserRepository.minPasswordLengthFor('OWNER');
      if (password.length < min) {
        await _fail('Password must be at least $min characters.');
        return;
      }
      if (password != _confirmController.text) {
        await _fail('Passwords do not match.');
        return;
      }
    }

    try {
      final User? user;
      if (_isFirstRun) {
        user = await widget.userRepository.createFirstOwner(username, password);
        // Seed the training demo account immediately so it is usable without a
        // restart. For the cloud repo this is a no-op (pos-api seeds on login).
        await widget.userRepository.ensureDemoUser();
      } else {
        user = await widget.userRepository.authenticate(username, password);
      }

      if (!mounted) return;
      if (user == null) {
        await _fail('Wrong username or password.');
        return;
      }
      // A backend that mints the demo password hands it over exactly once. Show
      // it before leaving the screen, or it is lost until the owner resets it.
      final demoPassword = await widget.userRepository.takeDemoPassword();
      if (!mounted) return;
      if (demoPassword != null) {
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Training demo login'),
            content: SelectableText(
              'The demo account (username "demo") has a new password:\n\n'
              '$demoPassword\n\n'
              'Write it down now — it is shown only once. You can change it '
              'any time from Users > Reset Password.',
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('I saved it'),
              ),
            ],
          ),
        );
        if (!mounted) return;
      }
      widget.onLoginSuccess(user);
      // The grant request re-sends these credentials to pos-api, which
      // re-verifies both before minting. It runs after login succeeds and is
      // always safe to ignore — see ActorGrantService.
      widget.onGrantRequest?.call(user, username, password);
    } catch (e) {
      await _fail(friendlyError(e));
    }
  }

  Future<void> _confirmForgetShop() async {
    final forget = widget.onForgetShop;
    if (forget == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Forget this shop?'),
        content: const Text(
          'This browser will stop remembering the shop code. Anyone who '
          'signs in here next will need to enter the shop code again. Use '
          'this on a shared computer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Forget'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await forget();
  }

  @override
  Widget build(BuildContext context) {
    if (_checkingFirstRun) {
      return const Scaffold(
        body: AppBackground(child: Center(child: CircularProgressIndicator())),
      );
    }

    if (_needsConnection) {
      return Scaffold(
        body: AppBackground(
          child: SafeArea(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      'Connect to the internet to finish setting up this till.',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: _checkFirstRun,
                      child: const Text('Retry'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    final title = _isFirstRun ? 'Create owner account' : 'Sign in';
    final buttonLabel = _isFirstRun ? 'Create account' : 'Sign in';

    return AuthFrame(
      title: title,
      shopName: _shopName,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          const KitLabel('Username'),
          KitTextField(
            controller: _usernameController,
            hint: 'e.g. 0912345678 or demo',
            fieldKey: const ValueKey('login_username'),
            autofocus: false,
          ),
          const SizedBox(height: 14),
          const KitLabel('Password'),
          KitTextField(
            controller: _passwordController,
            hint: 'Your password',
            obscureText: _obscurePassword,
            fieldKey: const ValueKey('login_password'),
            suffix: IconButton(
              tooltip: _obscurePassword ? 'Show password' : 'Hide password',
              icon: Icon(
                _obscurePassword
                    ? CupertinoIcons.eye
                    : CupertinoIcons.eye_slash,
                size: 18,
                color: AppDesign.textMuted,
              ),
              onPressed: () =>
                  setState(() => _obscurePassword = !_obscurePassword),
            ),
            onSubmitted: (_) {
              if (!_isFirstRun) _submit();
            },
          ),
          if (_isFirstRun) ...[
            const SizedBox(height: 14),
            const KitLabel('Confirm password'),
            KitTextField(
              controller: _confirmController,
              hint: 'Repeat the password',
              obscureText: _obscurePassword,
              fieldKey: const ValueKey('login_confirm'),
              onSubmitted: (_) => _submit(),
            ),
          ],
          const SizedBox(height: 20),
          BusyButton(
            key: const ValueKey('login_submit'),
            label: buttonLabel,
            big: true,
            onPressed: _submit,
          ),
          if (widget.onForgetShop != null) ...[
            const SizedBox(height: 10),
            Center(
              child: TextButton(
                onPressed: _confirmForgetShop,
                child: const Text('Forget this shop'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
