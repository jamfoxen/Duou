import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'ai/api.dart';
import 'desktop/computer_use.dart';
import 'desktop/home.dart';
import 'desktop/pc_prefs.dart';
import 'desktop/sidebar.dart';
import 'desktop/sign_in.dart';
import 'desktop/splash.dart';
import 'state.dart';
import 'theme.dart';

/// The PC app: its own entry point, so the phone's push and Firebase setup stay out of it.
/// Run with: flutter run -d linux -t lib/desktop.dart --dart-define=DUOU_API=https://your.duou.server
Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final signedIn = await ai.restore();
  final navigator = GlobalKey<NavigatorState>();
  // Signed out anywhere (expired, deleted, signed out in the sidebar): back to the sign-in screen.
  ai.signedIn.addListener(() {
    if (ai.signedIn.value) return;
    app.clear();
    navigator.currentState?.pushAndRemoveUntil(MaterialPageRoute(builder: (_) => const DesktopSignIn()), (_) => false);
  });
  // A clicked notification: the window comes up, on its chat if it has one.
  ai.onNotificationTap = (e) async {
    await pcPrefs.show();
    final chat = '${e['chat_id'] ?? ''}', context = navigator.currentContext;
    if (chat.isNotEmpty && context != null && context.mounted) unawaited(openDesktopChat(context, chatId: chat));
  };
  ai.inFront = pcPrefs.inFront;
  await looks.load();
  await pcPrefs.load();
  // Started at login: straight to the tray when there is one, so it's there for computer use without a window in the way.
  if (args.contains('--background') && pcPrefs.tray) WidgetsBinding.instance.addPostFrameCallback((_) => pcPrefs.close());
  runApp(
    LookScope(
      builder: (_) => MaterialApp(
        title: 'Duou',
        debugShowCheckedModeBanner: false,
        theme: duouTheme(),
        navigatorKey: navigator,
        home: DesktopSplash(next: signedIn ? _loadedHome() : Future.value(const DesktopSignIn())),
        builder: (context, child) => ComputerUseSign(child: child!),
      ),
    ),
  );
}

/// Home with its brief and threads loaded, for the splash to wait on; at most 10 s, then Home loads on its own.
Future<Widget> _loadedHome() async {
  try {
    final (home, _) = await (ai.home(), app.load()).wait.timeout(const Duration(seconds: 10));
    return DesktopHome(initial: home);
  } on Object {
    return const DesktopHome(); // offline or slow: it shows its own state and retries
  }
}
