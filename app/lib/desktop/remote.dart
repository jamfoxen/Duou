import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dbus/dbus.dart';

import 'keymap.dart';

/// Seeing and controlling this PC through the desktop's remote desktop portal (KDE asks the user once), or on an X11
/// session, where desktops like Cinnamon and MATE have no such portal, straight through X with xdotool and ximagesrc.
/// shortcut: one screen, the one the user picks in KDE's dialog; add more streams if multi-screen work is needed.
class Remote {
  Remote(this.restoreToken, {required this.onClosed});

  /// The user ended sharing from the desktop itself (KDE's tray indicator).
  final void Function() onClosed;
  StreamSubscription<DBusSignal>? _closed;

  /// KDE's "remember this" token, so the dialog only shows the first time.
  String? restoreToken;

  final _bus = DBusClient.session();
  late final _portal = DBusRemoteObject(_bus, name: 'org.freedesktop.portal.Desktop', path: DBusObjectPath('/org/freedesktop/portal/desktop'));
  String? _session;
  int _stream = 0, _w = 0, _h = 0, _n = 0;

  /// X11: no portal needed, any app may read the screen and send input. The primary monitor's corner is (_x, _y).
  final _x11 = Platform.environment['XDG_SESSION_TYPE'] == 'x11';
  int _x = 0, _y = 0;
  bool _x11Started = false;

  /// The size screenshots are sent at: the screen scaled to fit 1366x768, which models read well.
  (int, int) get shotSize {
    final s = min(1, min(1366 / _w, 768 / _h));
    return ((_w * s).round(), (_h * s).round());
  }

  bool get started => _session != null || _x11Started;

  /// Calls a portal method and waits for its Request's Response.
  Future<Map<String, DBusValue>> _request(String iface, String method, List<DBusValue> args, Map<String, DBusValue> options) async {
    if (_bus.uniqueName.isEmpty) await _bus.ping();
    final token = 'duou${_n++}${Random().nextInt(1 << 30)}';
    final path = DBusObjectPath('/org/freedesktop/portal/desktop/request/${_bus.uniqueName.substring(1).replaceAll('.', '_')}/$token');
    // Listening adds the match rule before the call goes out on the same connection, so the Response can't be missed.
    final response = DBusSignalStream(_bus, interface: 'org.freedesktop.portal.Request', name: 'Response', path: path).first;
    await _portal.callMethod(iface, method, [...args, DBusDict.stringVariant({...options, 'handle_token': DBusString(token)})],
        replySignature: DBusSignature('o'));
    final r = await response;
    final code = r.values[0].asUint32();
    if (code != 0) throw RemoteError(code == 1 ? 'The user said no in the desktop\'s dialog.' : 'The desktop couldn\'t start remote control.');
    return r.values[1].asStringVariantDict();
  }

  /// Opens the session: KDE asks which screen to share and whether to allow control, unless it remembers.
  Future<void> start() async {
    if (started) return;
    if (_x11) return _startX11();
    const rd = 'org.freedesktop.portal.RemoteDesktop';
    final created = await _request(rd, 'CreateSession', [], {'session_handle_token': DBusString('duou${Random().nextInt(1 << 30)}')});
    final session = DBusObjectPath(created['session_handle']!.asString());
    await _request(rd, 'SelectDevices', [session], {
      'types': const DBusUint32(3), // keyboard and pointer
      'persist_mode': const DBusUint32(2), // until the user revokes it
      if (restoreToken != null) 'restore_token': DBusString(restoreToken!),
    });
    await _request('org.freedesktop.portal.ScreenCast', 'SelectSources', [session], {
      'types': const DBusUint32(1), // a monitor
      'multiple': const DBusBoolean(false),
      'cursor_mode': const DBusUint32(2), // the pointer drawn into frames, so the model sees where it is
    });
    final r = await _request(rd, 'Start', [session, const DBusString('')], {});
    if (r['restore_token'] case final t?) restoreToken = t.asString();
    final streams = r['streams']?.asArray() ?? [];
    if (streams.isEmpty) throw const RemoteError('No screen was shared.');
    final stream = streams.first.asStruct();
    final props = stream[1].asStringVariantDict();
    final size = props['size']!.asStruct();
    _stream = stream[0].asUint32();
    _w = size[0].asInt32();
    _h = size[1].asInt32();
    _session = session.value;
    _closed = DBusSignalStream(_bus, interface: 'org.freedesktop.portal.Session', name: 'Closed', path: session).listen((_) {
      _session = null;
      _closed?.cancel();
      onClosed();
    });
  }

  /// The primary monitor (or the first) from xrandr: what the portal's "pick a screen" gives on KDE.
  Future<void> _startX11() async {
    final which = await Process.run('which', ['xdotool']);
    if (which.exitCode != 0) throw const RemoteError('Computer use on this PC needs xdotool. Install it with: sudo apt install xdotool');
    final r = await Process.run('xrandr', ['--listactivemonitors']);
    final lines = '${r.stdout}'.split('\n');
    final geometry = RegExp(r'(\d+)/\d+x(\d+)/\d+\+(\d+)\+(\d+)');
    final m = geometry.firstMatch(lines.firstWhere((l) => l.contains('*'), orElse: () => lines.skip(1).firstOrNull ?? ''));
    if (m == null) throw const RemoteError('Couldn\'t find the screen with xrandr.');
    _w = int.parse(m[1]!);
    _h = int.parse(m[2]!);
    _x = int.parse(m[3]!);
    _y = int.parse(m[4]!);
    _x11Started = true;
  }

  Future<void> _xdo(List<String> args) async {
    final r = await Process.run('xdotool', args);
    if (r.exitCode != 0) throw RemoteError('xdotool failed: ${'${r.stderr}'.trim()}');
  }

  /// Screenshot pixels to X's, on the primary monitor.
  List<String> _at(num x, num y) {
    final (w, h) = shotSize;
    return ['${(_x + x * _w / w).round()}', '${(_y + y * _h / h).round()}'];
  }

  Future<void> stop() async {
    _x11Started = false;
    final s = _session;
    _session = null;
    await _closed?.cancel();
    if (s == null) return;
    await DBusRemoteObject(_bus, name: 'org.freedesktop.portal.Desktop', path: DBusObjectPath(s))
        .callMethod('org.freedesktop.portal.Session', 'Close', [], replySignature: DBusSignature(''))
        .catchError((Object _) => DBusMethodSuccessResponse());
  }

  Future<void> _rd(String method, List<DBusValue> args) => _portal.callMethod(
      'org.freedesktop.portal.RemoteDesktop', method, [DBusObjectPath(_session!), DBusDict.stringVariant({}), ...args],
      replySignature: DBusSignature(''));

  /// A JPEG of the shared screen at [shotSize], read from its PipeWire stream.
  /// With [region] (x0, y0, x1, y1 in screenshot pixels), only that part, as large as fits the same size.
  Future<String> screenshot([List<num>? region]) async {
    var (w, h) = shotSize;
    final crop = <String>[];
    if (region != null) {
      final sx = _w / w, sy = _h / h;
      final x0 = (region[0] * sx).clamp(0, _w - 2).round(), y0 = (region[1] * sy).clamp(0, _h - 2).round();
      final x1 = (region[2] * sx).clamp(x0 + 2, _w).round(), y1 = (region[3] * sy).clamp(y0 + 2, _h).round();
      crop.addAll(['videocrop', 'left=$x0', 'top=$y0', 'right=${_w - x1}', 'bottom=${_h - y1}', '!']);
      final s = min(1366 / (x1 - x0), 768 / (y1 - y0));
      (w, h) = (((x1 - x0) * s).round(), ((y1 - y0) * s).round());
    }
    final file = '${Directory.systemTemp.path}/duou-shot-$pid.jpg';
    final r = await Process.run('gst-launch-1.0', [
      '-q',
      ...(_x11
          ? ['ximagesrc', 'startx=$_x', 'starty=$_y', 'endx=${_x + _w - 1}', 'endy=${_y + _h - 1}', 'use-damage=false', 'num-buffers=1']
          : ['pipewiresrc', 'path=$_stream', 'num-buffers=1', 'always-copy=true']),
      '!', 'videoconvert', '!', ...crop, 'videoscale', '!',
      'video/x-raw,width=$w,height=$h', '!', 'jpegenc', 'quality=80', '!', 'filesink', 'location=$file',
    ]).timeout(const Duration(seconds: 10));
    if (r.exitCode != 0) throw RemoteError('Couldn\'t take a screenshot: ${'${r.stderr}'.trim()}');
    final bytes = await File(file).readAsBytes();
    await File(file).delete();
    return base64Encode(bytes);
  }

  /// Moves the pointer to (x, y) in screenshot pixels.
  Future<void> move(num x, num y) {
    if (_x11) return _xdo(['mousemove', ..._at(x, y)]);
    final (w, h) = shotSize;
    return _rd('NotifyPointerMotionAbsolute', [DBusUint32(_stream), DBusDouble(x * _w / w), DBusDouble(y * _h / h)]);
  }

  static const _buttons = {'left': 0x110, 'right': 0x111, 'middle': 0x112}; // evdev BTN_*

  Future<void> click(num x, num y, {String button = 'left', int count = 1}) async {
    await move(x, y);
    if (_x11) return _xdo(['click', '--repeat', '$count', {'right': '3', 'middle': '2'}[button] ?? '1']);
    for (var i = 0; i < count; i++) {
      await _rd('NotifyPointerButton', [DBusInt32(_buttons[button] ?? 0x110), const DBusUint32(1)]);
      await _rd('NotifyPointerButton', [DBusInt32(_buttons[button] ?? 0x110), const DBusUint32(0)]);
    }
  }

  /// Scrolls at (x, y): positive steps go down (or right).
  Future<void> scroll(num x, num y, int steps, {bool horizontal = false}) async {
    await move(x, y);
    // X scrolls with buttons: 4 up, 5 down, 6 left, 7 right.
    if (_x11) return _xdo(['click', '--repeat', '${steps.abs()}', horizontal ? (steps > 0 ? '7' : '6') : (steps > 0 ? '5' : '4')]);
    await _rd('NotifyPointerAxisDiscrete', [DBusUint32(horizontal ? 1 : 0), DBusInt32(steps)]);
  }

  Future<void> _code(int evdev, bool down) => _rd('NotifyKeyboardKeycode', [DBusInt32(evdev), DBusUint32(down ? 1 : 0)]);
  Future<void> _sym(int keysym, bool down) => _rd('NotifyKeyboardKeysym', [DBusInt32(keysym), DBusUint32(down ? 1 : 0)]);

  final _keymaps = <String, Keymap>{};

  /// The keymap of the layout the user has on right now (KDE can switch between several).
  Future<Keymap> _keymap() async {
    var (layout, variant) = ('us', '');
    try {
      final kb = DBusRemoteObject(_bus, name: 'org.kde.keyboard', path: DBusObjectPath('/Layouts'));
      final i = (await kb.callMethod('org.kde.KeyboardLayouts', 'getLayout', [], replySignature: DBusSignature('u'))).values[0].asUint32();
      final list = (await kb.callMethod('org.kde.KeyboardLayouts', 'getLayoutsList', [], replySignature: DBusSignature('a(sss)')))
          .values[0]
          .asArray();
      final l = list[i].asStruct();
      (layout, variant) = (l[0].asString(), l[1].asString());
    } on Object {
      // Not KDE: assume US.
    }
    return _keymaps['$layout:$variant'] ??= Keymap(layout, variant);
  }

  /// Holds the real keys for [keysyms] in order, with the Shift and AltGr their levels need, then lets go in reverse.
  Future<void> _press(List<int> keysyms) async {
    final km = await _keymap();
    final shift = km.find(0xffe1)?.$1 ?? 42, altGr = km.find(0xfe03)?.$1 ?? 100;
    final codes = <int>[];
    for (final s in keysyms) {
      final k = km.find(s);
      if (k == null) {
        if (keysyms.length > 1) throw const RemoteError('The keyboard layout has no key for one of those keys.');
        // Not on this layout (an emoji, say): let KDE type it, then lift the Shift it can leave held.
        await _sym(s, true);
        await _sym(s, false);
        await _sym(0xffe1, true);
        await _sym(0xffe1, false);
        return;
      }
      codes.addAll([if (k.$2 & 1 != 0) shift, if (k.$2 & 2 != 0) altGr, k.$1]);
    }
    final unique = codes.toSet().toList();
    for (final c in unique) {
      await _code(c, true);
    }
    for (final c in unique.reversed) {
      await _code(c, false);
    }
  }

  Future<void> type(String text) async {
    if (_x11) return _xdo(['type', '--delay', '12', '--', text]);
    for (final c in text.runes) {
      await _press([c == 10 ? 0xff0d : c == 9 ? 0xff09 : Keymap.keysymOf(c)]);
    }
  }

  /// Presses a combination like "ctrl+l", "alt+tab" or "Return".
  Future<void> key(String combo) => _x11
      ? _xdo(['key', '--', [for (final k in combo.split('+')) _xNames[k.trim().toLowerCase()] ?? k.trim()].join('+')])
      : _press([for (final k in combo.split('+')) keysym(k.trim())]);

  /// The names the model uses, as X keysym names for xdotool. Letters, digits and F1-F12 are the same in both.
  static const _xNames = {
    'control': 'ctrl', 'meta': 'super', 'win': 'super', 'enter': 'Return', 'return': 'Return', 'tab': 'Tab',
    'escape': 'Escape', 'esc': 'Escape', 'backspace': 'BackSpace', 'delete': 'Delete', 'space': 'space', 'up': 'Up',
    'down': 'Down', 'left': 'Left', 'right': 'Right', 'home': 'Home', 'end': 'End', 'pageup': 'Prior', 'page_up': 'Prior',
    'pagedown': 'Next', 'page_down': 'Next', 'insert': 'Insert',
  };

  static const _named = {
    'ctrl': 0xffe3, 'control': 0xffe3, 'shift': 0xffe1, 'alt': 0xffe9, 'super': 0xffeb, 'meta': 0xffeb, 'win': 0xffeb,
    'enter': 0xff0d, 'return': 0xff0d, 'tab': 0xff09, 'escape': 0xff1b, 'esc': 0xff1b, 'backspace': 0xff08, 'delete': 0xffff,
    'space': 0x20, 'up': 0xff52, 'down': 0xff54, 'left': 0xff51, 'right': 0xff53, 'home': 0xff50, 'end': 0xff57,
    'pageup': 0xff55, 'page_up': 0xff55, 'pagedown': 0xff56, 'page_down': 0xff56, 'insert': 0xff63,
  };

  static int keysym(String k) {
    final low = k.toLowerCase();
    if (_named[low] case final s?) return s;
    final f = RegExp(r'^f(\d{1,2})$').firstMatch(low);
    if (f != null) return 0xffbe + int.parse(f[1]!) - 1;
    if (k.runes.length == 1) return k.runes.first < 0x100 ? low.runes.first : 0x1000000 + k.runes.first;
    throw RemoteError('Unknown key: $k');
  }
}

class RemoteError implements Exception {
  const RemoteError(this.message);
  final String message;
  @override
  String toString() => message;
}
