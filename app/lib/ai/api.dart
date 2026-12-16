import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:geolocator/geolocator.dart';

import '../desktop/remote.dart';
import 'blocks.dart';

/// What happens during one turn, from the server or the fake brain.
sealed class AiEvent {
  const AiEvent();
}

class ChatStarted extends AiEvent {
  const ChatStarted(this.chatId, this.where);
  final String? chatId;

  /// pc, cloud or fake.
  final String where;
}

class StepEvent extends AiEvent {
  const StepEvent(this.label, {this.code});
  final String label;
  final String? code;
}

class ApprovalEvent extends AiEvent {
  const ApprovalEvent(this.id, this.title, this.detail, {this.chatId = ''});
  final String id, title, detail;

  /// Set when it comes from Home rather than the chat it belongs to.
  final String chatId;
}

/// Something Duou wants done on this phone (open an app, set an alarm…); see phone.dart.
class PhoneEvent extends AiEvent {
  const PhoneEvent(this.id, this.args);
  final String id;
  final Map<String, dynamic> args;
}

class AnswerEvent extends AiEvent {
  const AnswerEvent(this.answer);
  final Answer answer;
}

class ErrorEvent extends AiEvent {
  const ErrorEvent(this.message);
  final String message;
}

/// A photo or file picked for the next message.
class Picked {
  const Picked(this.name, this.meta, this.mime, this.bytes, {this.photo = false});
  final String name, meta, mime;
  final Uint8List bytes;
  final bool photo;
}

class ApiError implements Exception {
  const ApiError(this.message);
  final String message;
  @override
  String toString() => message;
}

typedef NewsItem = ({String title, String link, String source, String topic, String reason});
/// A sentence of the Home brief, with an optional thing Duou offers to do.
typedef Sentence = ({String text, ({String label, String prompt, String? chatId})? chip});
typedef HomeData = ({
  List<ApprovalEvent> approvals,
  List<Sentence> brief,
  List<({String chatId, String done, String headline})> done,
  List<NewsItem> news,
});
typedef PastTurn = ({String prompt, Answer? answer, List<String> steps});

/// Talks to the Duou server. Swap the global [ai] for a fake in tests.
class DuouApi {
  static const base = String.fromEnvironment('DUOU_API', defaultValue: 'http://127.0.0.1:8787');
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  static const _silence = Duration(seconds: 60);
  final _store = const FlutterSecureStorage();
  String? _token;

  /// Flips to false when the server stops accepting this phone's sign-in.
  final signedIn = ValueNotifier(false);

  /// Flips to false after 3 calls in a row can't reach the server; the unreachable screen flips it back.
  final reachable = ValueNotifier(true);
  int _fails = 0;

  void _failed() {
    if (++_fails >= 3) reachable.value = false;
  }

  Future<bool> health() async {
    try {
      final res = await _send('GET', '/health').timeout(const Duration(seconds: 4));
      await res.drain<void>();
      if (res.statusCode == 200) _fails = 0;
      return res.statusCode == 200;
    } on Exception {
      return false;
    }
  }

  // Cloudflare answers these when the tunnel is up but the server behind it isn't.
  static bool _down(int status) => status == 502 || status == 503 || status == 504 || status == 530;

  /// Reads a saved sign-in from the phone's keystore.
  Future<bool> restore() async {
    _token = await _store.read(key: 'token');
    if (_token != null) unawaited(_link());
    return signedIn.value = _token != null;
  }

  Future<void> signIn(String email, String password, {bool create = false}) async {
    final r = await _call('POST', create ? '/auth/signup' : '/auth/login', {'email': email.trim(), 'password': password});
    _token = '${r['token']}';
    await _store.write(key: 'token', value: _token);
    signedIn.value = true;
    unawaited(_link());
  }

  /// This phone's push token, so signing out also stops that account's notifications here.
  String? device;

  Future<void> registerDevice(String token) => _call('POST', '/device', {'token': device = token});

  Future<void> signOut() async {
    try {
      await _call('POST', '/auth/logout', {'device': device});
    } on Exception {
      // Signing out locally is what matters.
    }
    await _forget();
  }

  Future<void> _forget() async {
    _token = null;
    await _store.delete(key: 'token');
    signedIn.value = false;
  }

  Future<HttpClientResponse> _send(String method, String path, [Object? body]) async {
    final req = await _http.openUrl(method, Uri.parse('$base$path'));
    req.headers.contentType = ContentType.json;
    if (_token != null) req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    if (body != null) req.add(utf8.encode(jsonEncode(body)));
    return req.close();
  }

  /// JSON in, JSON out. Throws [ApiError] with a message fit for the screen.
  Future<Map<String, dynamic>> _call(String method, String path, [Object? body]) async {
    final HttpClientResponse res;
    try {
      res = await _send(method, path, body);
    } on IOException {
      _failed();
      throw const ApiError('Can\'t reach the Duou server. Is it running?');
    }
    if (_down(res.statusCode)) {
      _failed();
      throw const ApiError('Can\'t reach the Duou server. Is it running?');
    }
    _fails = 0;
    final text = await res.transform(utf8.decoder).join();
    final json = text.isEmpty ? <String, dynamic>{} : jsonDecode(text);
    if (res.statusCode == 401 && _token != null) await _forget();
    if (res.statusCode >= 400) throw ApiError(json is Map && json['error'] is String ? json['error'] as String : 'Server said ${res.statusCode}');
    return json as Map<String, dynamic>;
  }

  /// [where]: run this thread's commands in the cloud sandbox or on the user's PC.
  Stream<AiEvent> chat(String message, {String? chatId, List<Picked> attachments = const [], String? where}) async* {
    final HttpClientResponse res;
    try {
      res = await _send('POST', '/chat', {
        'chat_id': chatId,
        'message': message,
        'attachments': [for (final a in attachments) {'name': a.name, 'media_type': a.mime, 'data': base64Encode(a.bytes)}],
        'context': await _context(),
        'where': ?where,
      });
    } on IOException {
      _failed();
      yield const ErrorEvent('Can\'t reach the Duou server. Is it running?');
      return;
    }
    if (_down(res.statusCode)) {
      _failed();
      yield const ErrorEvent('Can\'t reach the Duou server. Is it running?');
      return;
    }
    _fails = 0;
    if (res.statusCode != 200) {
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode == 401) await _forget();
      final msg = (jsonDecode(body.isEmpty ? '{}' : body) as Map)['error'];
      yield ErrorEvent(msg is String ? msg : 'Server said ${res.statusCode}');
      return;
    }
    // The server pings every 25 s: a minute of silence is a dead connection (the PC slept, Wi-Fi changed), so give up
    // and let the caller catch up on the saved turn instead of thinking forever.
    await for (final line in res.transform(utf8.decoder).transform(const LineSplitter()).timeout(_silence)) {
      if (!line.startsWith('data: ')) continue;
      final e = parseEvent(jsonDecode(line.substring(6)) as Map<String, dynamic>);
      if (e != null) yield e;
    }
  }

  /// The owner's Claude subscription limits: session and week, each {percent, resets} or null.
  /// What this Duou spent on models in the last 30 days, in US cents by brain. Owner only.
  Future<Map<String, dynamic>> spend() => _call('GET', '/spend');
  Future<Map<String, dynamic>> usage() => _call('GET', '/usage');

  /// My Claude's login on the server (owner only): check it, start one (its link), and finish it with the code.
  Future<Map<String, dynamic>> claudeLogin() => _call('GET', '/claude/login');
  Future<String> startClaudeLogin() async => '${(await _call('POST', '/claude/login'))['url']}';
  Future<Map<String, dynamic>> finishClaudeLogin(String code) => _call('POST', '/claude/login/code', {'code': code});
  Future<Map<String, dynamic>> me() => _call('GET', '/me');
  Future<Map<String, dynamic>> memory() => _call('GET', '/memory');
  Future<Map<String, dynamic>> saveSettings(Map<String, dynamic> patch) => _call('PUT', '/settings', patch);
  Future<void> forget(String fact) => _call('DELETE', '/facts', {'text': fact});
  Future<void> remember(String fact) => _call('POST', '/facts', {'text': fact});
  Future<List<Map<String, dynamic>>> secrets() async =>
      [for (final s in (await _call('GET', '/secrets'))['secrets'] as List) s as Map<String, dynamic>];
  Future<void> saveSecret(String kind, String label, Map<String, String> fields, {bool merge = false}) =>
      _call('PUT', '/secrets', {'kind': kind, 'label': label, 'fields': fields, 'merge': merge});
  Future<void> deleteSecret(String kind, String label) => _call('DELETE', '/secrets', {'kind': kind, 'label': label});
  Future<List<Map<String, dynamic>>> mailAccounts() async =>
      [for (final a in (await _call('GET', '/mail'))['accounts'] as List) a as Map<String, dynamic>];
  Future<void> addMail(Map<String, Object> account) => _call('POST', '/mail', account);
  Future<void> deleteMail(String label) => _call('DELETE', '/mail', {'label': label});
  Future<void> deleteChat(String chatId) => _call('DELETE', '/chats/$chatId');
  Future<void> keepThread(String chatId) => _call('PATCH', '/threads', {'chat_id': chatId, 'kept': true});
  Future<void> doneThread(String chatId) => _call('PATCH', '/threads', {'chat_id': chatId, 'done': true});
  Future<String> export() async => const JsonEncoder.withIndent('  ').convert(await _call('GET', '/export'));
  Future<void> deleteAccount() async {
    await _call('DELETE', '/account');
    await _forget();
  }

  /// Unanswered after a few minutes, the server counts it as a no.
  /// Ends a chat's running turn on the server, like when the chat is closed mid-task.
  Future<void> stopChat(String chatId) => _call('POST', '/chat/stop', {'chat_id': chatId});

  Future<void> approve(String chatId, String id, bool allow) => _call('POST', '/approve', {'chat_id': chatId, 'id': id, 'allow': allow});

  /// Tells the server what came of a [PhoneEvent].
  Future<void> phoneResult(String chatId, String id, bool ok, String text) =>
      _call('POST', '/phone', {'chat_id': chatId, 'id': id, 'ok': ok, 'text': text});


  /// A thread's turns, where its commands run (cloud or pc), and whether a turn is still running there.
  /// Mid-turn, also the message it's on ([prompt]) and the approvals it waits for.
  Future<({List<PastTurn> turns, String where, bool busy, String prompt, List<ApprovalEvent> approvals})> history(String chatId) async {
    final r = await _call('GET', '/chats/$chatId');
    return (
      where: _s(r['where']).isEmpty ? 'cloud' : _s(r['where']),
      busy: r['busy'] == true,
      prompt: _s(r['prompt']),
      approvals: [
        for (final a in (r['approvals'] as List? ?? const []).cast<Map<String, dynamic>>())
          ApprovalEvent(_s(a['id']), _s(a['title']), _s(a['detail']), chatId: chatId),
      ],
      turns: [
      for (final t in (r['turns'] as List).cast<Map<String, dynamic>>())
        (
          prompt: _s(t['prompt']),
          answer: t['answer'] is Map<String, dynamic> ? answerFromJson(t['answer'] as Map<String, dynamic>) : null,
          steps: [for (final s in (t['steps'] as List? ?? const [])) '$s'],
        ),
      ],
    );
  }

  Future<HomeData> home() async {
    final r = await _call('GET', '/home');
    List<Map<String, dynamic>> list(String k) => (r[k] as List? ?? const []).cast<Map<String, dynamic>>();
    return (
      approvals: [for (final a in list('approvals')) ApprovalEvent(_s(a['id']), _s(a['title']), _s(a['detail']), chatId: _s(a['chat_id']))],
      brief: [
        for (final s in list('brief'))
          (
            text: _s(s['text']),
            chip: s['chip'] is Map<String, dynamic>
                ? (label: _s(s['chip']['label']), prompt: _s(s['chip']['prompt']), chatId: _o(s['chip']['chat_id']))
                : null,
          ),
      ],
      done: [for (final t in list('done')) (chatId: _s(t['chat_id']), done: _s(t['done']), headline: _s(t['headline']))],
      news: [for (final m in list('news')) _news(m)],
    );
  }

  static NewsItem _news(Map<String, dynamic> m) =>
      (title: _s(m['title']), link: _s(m['link']), source: _s(m['source']), topic: _s(m['topic']), reason: _s(m['reason']));

  Future<Map<String, Object?>> _context() async {
    final now = DateTime.now(), off = now.timeZoneOffset;
    final sign = off.isNegative ? '-' : '+';
    final hh = off.inHours.abs().toString().padLeft(2, '0'), mm = (off.inMinutes.abs() % 60).toString().padLeft(2, '0');
    // Capped as a whole: on Linux, GeoClue's permission and last-known calls can hang with no time limit of their own.
    final pos = await _where().timeout(const Duration(seconds: 5), onTimeout: () => _pos);
    return {
      'now': '${now.toIso8601String().split('.').first}$sign$hh:$mm',
      'timezone': now.timeZoneName,
      if (pos != null) 'location': {'lat': pos.latitude, 'lon': pos.longitude, 'accuracy_m': pos.accuracy.round()},
      'device': await deviceInfo(),
    };
  }

  Map<String, Object?>? _device;

  /// Which device this is, for Duou's context and its list of online devices.
  Future<Map<String, Object?>> deviceInfo() async => _device ??= {
        'kind': isPhone ? 'phone' : 'pc',
        'os': Platform.operatingSystem,
        // Linux's is the kernel build; the distro says more.
        if (!Platform.isLinux) 'os_version': Platform.operatingSystemVersion,
        if (Platform.isLinux) 'distro': await _distro(),
        if (!isPhone) 'name': Platform.localHostname,
      };

  static bool get isPhone => Platform.isAndroid || Platform.isIOS;

  static Future<String?> _distro() async {
    try {
      final line = (await File('/etc/os-release').readAsLines()).firstWhere((l) => l.startsWith('PRETTY_NAME='));
      return line.substring(12).replaceAll('"', '');
    } on Object {
      return null;
    }
  }

  // ---------- The link: Duou reaching this app from any chat ----------

  /// This app's id among the user's online devices, while linked.
  String? linkSession;

  /// True while Duou is using this computer. The PC app shows it, big.
  final computerUse = ValueNotifier(false);
  bool _linking = false;

  /// Keeps GET /link open while signed in, reconnecting with backoff.
  Future<void> _link() async {
    if (_linking) return;
    _linking = true;
    var wait = 2;
    while (signedIn.value || _token != null) {
      try {
        final res = await _send('GET', '/link?device=${Uri.encodeQueryComponent(jsonEncode(await deviceInfo()))}');
        if (res.statusCode == 401) {
          await res.drain<void>();
          await _forget();
          break;
        }
        if (res.statusCode != 200) {
          await res.drain<void>();
          throw ApiError('Server said ${res.statusCode}');
        }
        wait = 2;
        // Pings every 25 s come through as lines too, so a sign-out ends this soon.
        await for (final line in res.transform(utf8.decoder).transform(const LineSplitter()).timeout(_silence)) {
          if (_token == null) break;
          if (line.startsWith('data: ')) _onLink(jsonDecode(line.substring(6)) as Map<String, dynamic>);
        }
      } on Exception {
        // Offline or the server restarted: try again.
      }
      linkSession = null;
      computerUse.value = false; // without the link Duou can't act here, so the sign goes too
      await _remote?.stop();
      if (_token == null) break;
      await Future<void>.delayed(Duration(seconds: wait));
      wait = min(wait * 2, 60);
    }
    _linking = false;
  }

  void _onLink(Map<String, dynamic> e) {
    if (e['type'] == 'hello') linkSession = e['session'] as String?;
    if (e['type'] == 'command') unawaited(_command(e));
    if (e['type'] == 'notify' && !isPhone && Platform.isLinux) unawaited(_notify(e));
  }

  /// Set by the PC app: what clicking a notification opens.
  void Function(Map<String, dynamic> data)? onNotificationTap;

  /// Set by the PC app: whether its window is in front, where a finished reply is already seen.
  Future<bool> Function()? inFront;

  /// A notification on the PC's desktop, through notify-send (the phone gets its own through Firebase).
  Future<void> _notify(Map<String, dynamic> e) async {
    if (e['kind'] == 'done' && await (inFront?.call() ?? Future.value(false))) return;
    final icon = '${File(Platform.resolvedExecutable).parent.path}/data/icon.png';
    // The body may be shown as markup.
    String plain(Object? s) => '${s ?? ''}'.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
    try {
      final r = await Process.run('notify-send', [
        '--app-name=Duou',
        if (File(icon).existsSync()) '--icon=$icon',
        '--action=default=Open',
        plain(e['title']),
        plain(e['body']),
      ]);
      if ('${r.stdout}'.trim() == 'default') onNotificationTap?.call(e);
    } on ProcessException {
      // no notify-send on this desktop: nothing to show it with
    }
  }

  Remote? _remote;

  Future<void> _command(Map<String, dynamic> e) async {
    var ok = true;
    String text;
    String? jpeg;
    try {
      switch (e['action']) {
        case 'start_computer_use' when !isPhone && Platform.isLinux:
          final r = _remote ??= Remote(await _store.read(key: 'remote_token'), onClosed: () => stopComputerUse().ignore());
          await r.start();
          if (r.restoreToken case final t?) await _store.write(key: 'remote_token', value: t);
          computerUse.value = true;
          final (w, h) = r.shotSize;
          jpeg = await r.screenshot();
          text = 'Started. Screenshots are $w x $h pixels; this is the screen now.';
        case 'computer' when computerUse.value && _remote != null:
          (text, jpeg) = await _act(_remote!, e);
        case 'bash' when !isPhone && !Platform.isWindows:
          text = await _bash('${e['command']}', (e['timeout'] as num?)?.toInt() ?? 120);
        case 'open' when !isPhone && Platform.isLinux:
          text = await _open('${e['app'] ?? ''}'.trim(), '${e['target'] ?? ''}'.trim());
        case 'stop_computer_use':
          computerUse.value = false;
          await _remote?.stop();
          text = 'Handed back.';
        default:
          (ok, text) = (false, isPhone || !Platform.isLinux ? 'This device can\'t do that yet.' : 'Computer use isn\'t on: start it first.');
      }
    } on Exception catch (x) {
      (ok, text) = (false, '$x');
    }
    _call('POST', '/link/result', {'id': e['id'], 'ok': ok, 'text': text, 'jpeg': ?jpeg}).ignore();
  }

  /// Opens an installed app (by its name, as in the app menu), with a link or file in it if [target] is given,
  /// or just [target] in its default app. Through gio, so it starts as if picked from the menu.
  static Future<String> _open(String app, String target) async {
    if (app.isEmpty) {
      if (target.isEmpty) throw const FormatException('Give an app, a link or a file to open.');
      await Process.start('xdg-open', [target], mode: ProcessStartMode.detached);
      return 'Opened $target.';
    }
    final home = Platform.environment['HOME'] ?? '';
    final dirs = ['$home/.local/share/applications', '$home/.local/share/flatpak/exports/share/applications',
        '/var/lib/flatpak/exports/share/applications', '/usr/local/share/applications', '/usr/share/applications'];
    final apps = <String, String>{}; // menu name -> .desktop file; the first found wins, like the menu
    for (final d in dirs) {
      final dir = Directory(d);
      if (!dir.existsSync()) continue;
      for (final f in dir.listSync().whereType<File>().where((f) => f.path.endsWith('.desktop'))) {
        final lines = f.readAsLinesSync();
        if (lines.any((l) => l == 'NoDisplay=true' || l == 'Hidden=true')) continue;
        final name = lines.firstWhere((l) => l.startsWith('Name='), orElse: () => '').replaceFirst('Name=', '');
        if (name.isNotEmpty) apps.putIfAbsent(name, () => f.path);
      }
    }
    final want = app.toLowerCase();
    final hit = apps.entries.where((a) => a.key.toLowerCase() == want).firstOrNull ??
        apps.entries.where((a) => a.key.toLowerCase().contains(want) || a.value.toLowerCase().contains(want)).firstOrNull;
    if (hit == null) {
      final names = apps.keys.toList()..sort();
      return 'No app called "$app". Installed: ${names.join(', ')}';
    }
    await Process.start('gio', ['launch', hit.value, if (target.isNotEmpty) target], mode: ProcessStartMode.detached);
    return 'Opened ${hit.key}${target.isEmpty ? '' : ' with $target'}.';
  }

  /// A command Duou runs on this PC, as the user, from their home folder: "exit N" and what it printed.
  static Future<String> _bash(String command, int seconds) async {
    // timeout(1) ends it when it runs long; stdin is closed so nothing waits for input.
    final p = await Process.start('timeout', ['--kill-after=5', '$seconds', 'bash', '-lc', command],
        workingDirectory: Platform.environment['HOME']);
    await p.stdin.close();
    final out = StringBuffer();
    const text = Utf8Decoder(allowMalformed: true);
    await Future.wait([p.stdout.transform(text).forEach(out.write), p.stderr.transform(text).forEach(out.write)]);
    final code = await p.exitCode;
    var s = out.toString();
    if (s.length > 30000) s = '${s.substring(0, 15000)}\n… cut …\n${s.substring(s.length - 15000)}';
    return 'exit ${code == 124 ? '124 (timed out after ${seconds}s)' : code}\n${s.isEmpty ? '(no output)' : s}';
  }

  /// One computer action, then a screenshot once the screen has had a moment to change.
  Future<(String, String)> _act(Remote r, Map<String, dynamic> e) async {
    num n(String k) => e[k] is num ? e[k] as num : throw RemoteError('$k is required');
    switch (e['command']) {
      case 'zoom':
        final region = [for (final v in (e['region'] as List? ?? const [])) v as num];
        if (region.length != 4) throw const RemoteError('region is x0, y0, x1, y1');
        return ('Zoomed in on $region. Coordinates still refer to the full screenshot.', await r.screenshot(region));
      case 'click' || 'double_click' || 'right_click':
        await r.click(n('x'), n('y'), button: e['command'] == 'right_click' ? 'right' : 'left', count: e['command'] == 'double_click' ? 2 : 1);
      case 'move':
        await r.move(n('x'), n('y'));
      case 'type':
        await r.type('${e['text'] ?? ''}');
      case 'key':
        await r.key('${e['keys'] ?? ''}');
      case 'scroll':
        await r.scroll(n('x'), n('y'), n('amount').toInt());
      case 'screenshot':
        break;
      default:
        throw RemoteError('Unknown action ${e['command']}');
    }
    if (e['command'] != 'screenshot') await Future<void>.delayed(const Duration(milliseconds: 700));
    return ('Done.', await r.screenshot());
  }

  /// The user pressed Stop, or ended sharing from the desktop: Duou lets go of this computer at once.
  Future<void> stopComputerUse() async {
    computerUse.value = false;
    await _remote?.stop();
    if (linkSession case final s?) await _call('POST', '/link/stop', {'session': s});
  }

  Position? _pos;
  DateTime? _posAt;

  /// The phone's position, at most 10 minutes old. Null if location is off or refused; asks once.
  Future<Position?> _where() async {
    if (_pos != null && DateTime.now().difference(_posAt!) < const Duration(minutes: 10)) return _pos;
    try {
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) perm = await Geolocator.requestPermission();
      if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) return null;
      Position? p;
      try {
        p = await Geolocator.getCurrentPosition(
            locationSettings: const LocationSettings(accuracy: LocationAccuracy.medium, timeLimit: Duration(seconds: 4)));
      } on Exception {
        p = await Geolocator.getLastKnownPosition(); // timed out indoors, or location services off
      }
      if (p != null) {
        _pos = p;
        _posAt = DateTime.now();
      }
      return _pos;
    } on Exception {
      return _pos;
    }
  }
}

DuouApi ai = DuouApi();

String _s(Object? v) => v is String ? v : (v?.toString() ?? '');
String? _o(Object? v) => v is String && v.isNotEmpty ? v : null;

AiEvent? parseEvent(Map<String, dynamic> m) => switch (m['type']) {
      'chat' => ChatStarted(_o(m['chat_id']), _s(m['where'])),
      'step' => StepEvent(_s(m['label']), code: _o(m['code'])),
      'approval' => ApprovalEvent(_s(m['id']), _s(m['title']), _s(m['detail'])),
      'phone' => PhoneEvent(_s(m['id']), m),
      'answer' => AnswerEvent(answerFromJson(m)),
      'error' => ErrorEvent(_s(m['message'])),
      _ => null,
    };

Answer answerFromJson(Map<String, dynamic> m) {
  final thread = m['thread'];
  return Answer(
    done: _o(m['done']) ?? 'Done',
    headline: _s(m['headline']),
    mood: Mood.values.asNameMap()[m['mood']] ?? (_s(m['headline']).trim().endsWith('?') ? Mood.question : Mood.neutral),
    recall: _o(m['recall']),
    blocks: [
      if (m['blocks'] case final List bs)
        for (final b in bs.whereType<Map<String, dynamic>>()) ?blockFromJson(b),
    ],
    thread: thread is Map<String, dynamic> && _o(thread['title']) != null
        ? (_s(thread['title']), _s(thread['summary']), _o(thread['loose_end']))
        : null,
  );
}

Block? blockFromJson(Map<String, dynamic> j) {
  List<Map<String, dynamic>> list(Object? v) => v is List ? v.whereType<Map<String, dynamic>>().toList() : const [];
  return switch (j['type']) {
    'text' => TextBlock(_s(j['text'])),
    'steps' => StepsBlock([
        for (final x in list(j['steps']))
          StepData(_s(x['time']), _s(x['title']),
              detail: _o(x['detail']), kind: StepKind.values.asNameMap()[x['kind']] ?? StepKind.stop, line: _o(x['line'])),
      ]),
    'rows' => RowsBlock([
        for (final x in list(j['rows']))
          RowData(RowIcon.values.asNameMap()[x['icon']] ?? RowIcon.star, _s(x['title']), _s(x['subtitle']),
              value: _o(x['value']), button: _o(x['button'])),
      ]),
    'table' => TableBlock(_s(j['title']), [
        for (final x in list(j['rows']))
          GradeRow(_s(x['label']), _s(x['values']), _s(x['total']), isNew: x['highlight'] == true),
      ]),
    'stat' => StatBlock(_s(j['label']), _s(j['value']), _s(j['note'])),
    'reminder' => ReminderBlock(_s(j['month']), _s(j['day']), _s(j['title']), _s(j['subtitle'])),
    'actions' => ActionsBlock([
        for (final x in list(j['actions']))
          ActionData(_s(x['label']),
              kind: switch (x['kind']) {
                'primary' => ActionKind.primary,
                'needs_you' => ActionKind.needsYou,
                _ => ActionKind.secondary,
              },
              send: _o(x['send'])),
      ]),
    'learned' => _o(j['fact']) == null ? null : LearnedBlock(_s(j['fact'])),
    'sources' => SourcesBlock([
        for (final x in list(j['sources']))
          if (_o(x['name']) case final name?) (name[0].toUpperCase(), name, _s(x['meta'])),
      ]),
    _ => null,
  };
}
