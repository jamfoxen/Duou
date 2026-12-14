import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:material_ui/material_ui.dart';

import 'ai/api.dart';
import 'ai/blocks.dart';
import 'components.dart';
import 'screens/chat.dart';
import 'screens/header.dart';
import 'theme.dart';

final navigator = GlobalKey<NavigatorState>();

/// The notification that launched the app; Home opens it once the splash has made way.
RemoteMessage? launchedFrom;

void openLaunchNotification() {
  if (launchedFrom case final m?) {
    launchedFrom = null;
    _open(m);
  }
}

bool _ready = false;

/// Registers this phone for notifications and handles taps on them. Quietly does nothing
/// before google-services.json is in android/app/. Called on every sign-in.
Future<void> setupPush() async {
  try {
    await Firebase.initializeApp();
  } on Exception {
    return;
  }
  final fm = FirebaseMessaging.instance;
  await fm.requestPermission();
  if (_ready) {
    // ignore: deprecated_member_use
    if (await fm.getToken() case final token?) await ai.registerDevice(token).catchError((_) {});
    return;
  }
  _ready = true;
  // shortcut: register()/onRegistered return an installation ID for FCM's newer direct-send, which the server
  // doesn't speak yet; the classic token still works with the v1 send API. Move over when tokens stop working.
  // ignore: deprecated_member_use
  if (await fm.getToken() case final token?) await ai.registerDevice(token).catchError((_) {});
  // ignore: deprecated_member_use
  fm.onTokenRefresh.listen((t) => ai.registerDevice(t).catchError((_) {}));
  FirebaseMessaging.onMessageOpenedApp.listen(_open);
  launchedFrom = await fm.getInitialMessage();
}

void _open(RemoteMessage m) {
  final d = m.data, chatId = d['chat_id'] ?? '';
  // Anything with a chat opens it (alerts come with one to ask about them); briefs just open Home.
  if (d['kind'] != 'approval' && chatId.isNotEmpty) {
    navigator.currentState?.push(MaterialPageRoute(builder: (_) => ChatScreen(chatId: chatId)));
    return;
  }
  if (d['kind'] != 'approval' || chatId.isEmpty || d['id'] == null) return;
  navigator.currentState?.push(MaterialPageRoute(
    builder: (_) => ApprovalScreen(chatId: d['chat_id']!, id: d['id']!, title: d['title'] ?? 'Needs your OK', detail: d['detail'] ?? ''),
  ));
}

/// A "Needs your OK" from a notification, when the chat itself isn't open.
class ApprovalScreen extends StatelessWidget {
  const ApprovalScreen({super.key, required this.chatId, required this.id, required this.title, required this.detail});
  final String chatId, id, title, detail;

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: C.bg,
        body: Column(children: [
          const NavBar(),
          Padding(
            padding: const EdgeInsets.all(20),
            child: ApprovalCard(
              ApprovalBlock(title, detail, yes: 'Allow', no: 'Deny', doneText: 'Allowed. I\'ll carry on.'),
              noText: 'Denied',
              onDecide: (allow) => ai.approve(chatId, id, allow),
            ),
          ),
        ]),
      );
}
