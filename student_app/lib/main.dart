import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter/material.dart';

import 'config.dart';
import 'screens/home_screen.dart';
import 'screens/login_screen.dart';
import 'services/api.dart';
import 'services/app_shortcuts.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  if (kReleaseMode &&
      (!AppConfig.hasApiBase || !AppConfig.apiBase.startsWith('https://'))) {
    throw StateError(
      'Release builds must pass --dart-define=API_BASE_URL=https://<host> '
      '(cleartext traffic is blocked).',
    );
  }

  // Listen for Android launcher shortcuts before the first frame so a cold
  // launch via shortcut is queued and handled once the student is signed in.
  await AppShortcuts.instance.initialize();

  runApp(const StudentApp());
}

class StudentApp extends StatelessWidget {
  const StudentApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Hostel SOS',
      navigatorKey: AppShortcuts.instance.navigatorKey,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.red,
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xFF0B1120),
      ),
      home: const AuthGate(),
    );
  }
}

class AuthGate extends StatefulWidget {
  const AuthGate({super.key});

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  bool? _loggedIn;

  @override
  void initState() {
    super.initState();
    _restoreSession();
  }

  Future<void> _restoreSession() async {
    final hasSession = await ApiService.hasSession();

    if (!mounted) return;
    setState(() => _loggedIn = hasSession);
  }

  @override
  Widget build(BuildContext context) {
    if (_loggedIn == null) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator(color: Colors.redAccent)),
      );
    }

    return _loggedIn! ? const HomeScreen() : const LoginScreen();
  }
}
