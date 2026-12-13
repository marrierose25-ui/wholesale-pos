import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../../core/theme/app_design.dart';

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

  const LoginScreen({
    super.key,
    required this.userRepository,
    required this.onLoginSuccess,
    this.onGrantRequest,
    this.confirmCloudChecked,
    this.onForgetShop,
  });

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _confirmController = TextEditingController();
  String? _errorMessage;
  bool _isLoading = false;
  bool _checkingFirstRun = true;
  bool _isFirstRun = false;
  bool _needsConnection = false;
  bool _obscurePassword = true;

  @override
  void initState() {
    super.initState();
    _checkFirstRun();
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
      setState(() {
        _checkingFirstRun = false;
        _errorMessage = e.toString().replaceAll('Exception: ', '');
      });
    }
  }

  Future<void> _submit() async {
    final username = _usernameController.text.trim();
    final password = _passwordController.text;

    if (username.isEmpty) {
      setState(() => _errorMessage = 'Please enter your phone number.');
      return;
    }
    if (password.isEmpty) {
      setState(() => _errorMessage = 'Please enter a password.');
      return;
    }
    if (_isFirstRun) {
      final min = UserRepository.minPasswordLengthFor('OWNER');
      if (password.length < min) {
        setState(
          () => _errorMessage = 'Password must be at least $min characters.',
        );
        return;
      }
      if (password != _confirmController.text) {
        setState(() => _errorMessage = 'Passwords do not match.');
        return;
      }
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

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
        setState(() => _errorMessage = 'Invalid phone number or password.');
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
      if (!mounted) return;
      setState(
        () => _errorMessage = e.toString().replaceAll('Exception: ', ''),
      );
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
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

    final title = _isFirstRun ? 'Create Owner Account' : 'Welcome back';
    final subtitle = _isFirstRun
        ? 'Set up the first owner account for this business.'
        : 'Sign in to your account';
    final buttonLabel = _isFirstRun ? 'Create Account' : 'Sign In';

    return Scaffold(
      body: AppBackground(
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: GlassCard(
                  padding: const EdgeInsets.all(32),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 74,
                        height: 74,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: AppDesign.buttonGradient,
                          boxShadow: [AppDesign.blueGlow()],
                        ),
                        child: const Icon(
                          CupertinoIcons.bag_fill,
                          size: 34,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 22),
                      Text(
                        title,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: AppDesign.textHi,
                          fontSize: 23,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.5,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        subtitle,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: AppDesign.textLo,
                          fontSize: 13.5,
                        ),
                      ),
                      const SizedBox(height: 30),
                      TextField(
                        controller: _usernameController,
                        style: TextStyle(color: AppDesign.textHi),
                        // Not TextInputType.phone: that keypad cannot type the
                        // training account's `demo` identifier at all.
                        keyboardType: TextInputType.text,
                        autocorrect: false,
                        enableSuggestions: false,
                        autofillHints: const [AutofillHints.telephoneNumber],
                        decoration: const InputDecoration(
                          labelText: 'Phone Number',
                          hintText: 'e.g. 0912345678 or demo',
                        ),
                        textInputAction: TextInputAction.next,
                      ),
                      const SizedBox(height: 16),
                      TextField(
                        controller: _passwordController,
                        obscureText: _obscurePassword,
                        style: TextStyle(color: AppDesign.textHi),
                        decoration: InputDecoration(
                          labelText: 'Password',
                          suffixIcon: IconButton(
                            tooltip: _obscurePassword
                                ? 'Show password'
                                : 'Hide password',
                            icon: Icon(
                              _obscurePassword
                                  ? CupertinoIcons.eye
                                  : CupertinoIcons.eye_slash,
                              size: 20,
                            ),
                            onPressed: () => setState(
                              () => _obscurePassword = !_obscurePassword,
                            ),
                          ),
                        ),
                        onSubmitted: (_) {
                          if (!_isFirstRun) _submit();
                        },
                      ),
                      if (_isFirstRun) ...[
                        const SizedBox(height: 16),
                        TextField(
                          controller: _confirmController,
                          obscureText: _obscurePassword,
                          style: TextStyle(color: AppDesign.textHi),
                          decoration: const InputDecoration(
                            labelText: 'Confirm Password',
                          ),
                          onSubmitted: (_) => _submit(),
                        ),
                      ],
                      if (_errorMessage != null) ...[
                        const SizedBox(height: 16),
                        Text(
                          _errorMessage!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: AppDesign.danger,
                            fontSize: 13,
                          ),
                        ),
                      ],
                      const SizedBox(height: 26),
                      if (_isLoading)
                        const SizedBox(
                          height: 52,
                          child: Center(
                            child: SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.4,
                              ),
                            ),
                          ),
                        )
                      else
                        GlowButton(
                          label: buttonLabel,
                          icon: CupertinoIcons.square_arrow_right,
                          onPressed: _submit,
                        ),
                      if (widget.onForgetShop != null) ...[
                        const SizedBox(height: 12),
                        Center(
                          child: TextButton(
                            onPressed: _isLoading ? null : _confirmForgetShop,
                            child: const Text('Forget this shop'),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
