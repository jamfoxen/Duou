// The legacy window_manager and tray_manager APIs: hold-back-close and a simple tray menu.
// ignore_for_file: deprecated_member_use
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:tray_manager/legacy.dart' as t;
import 'package:window_manager/legacy.dart';

/// The PC app's own settings, kept on this PC (they mean nothing on the phone or another PC):
/// open when you log in, and close to the tray so Duou stays reachable for computer use.
class PcPrefs extends ChangeNotifier with WindowListener, t.TrayListener {
  static final _home = Platform.environment['HOME'] ?? '';
  static final _file = File('$_home/.config/duou/pc.json');
  static final _autostart = File('$_home/.config/autostart/duou.desktop');

  bool startup = false, tray = false;

  Future<void> load() async {
    try {
      final m = jsonDecode(await _file.readAsString()) as Map;
      tray = m['tray'] == true;
    } on Object {
      // first run, or an unreadable file: defaults
    }
    startup = _autostart.existsSync();
    windowManager.addListener(this);
    await _applyTray();
  }

  Future<void> setStartup(bool on) async {
    startup = on;
    notifyListeners();
    if (!on) {
      if (_autostart.existsSync()) await _autostart.delete();
      return;
    }
    await _autostart.parent.create(recursive: true);
    final exe = Platform.resolvedExecutable;
    await _autostart.writeAsString('[Desktop Entry]\nType=Application\nName=Duou\nExec="$exe" --background\n'
        'Icon=${File(exe).parent.path}/data/icon.png\nX-GNOME-Autostart-enabled=true\n');
  }

  Future<void> setTray(bool on) async {
    tray = on;
    notifyListeners();
    await _file.parent.create(recursive: true);
    await _file.writeAsString(jsonEncode({'tray': tray}));
    await _applyTray();
  }

  Future<void> _applyTray() async {
    await windowManager.setPreventClose(tray);
    if (!tray) {
      t.trayManager.removeListener(this);
      await t.trayManager.destroy();
      return;
    }
    await t.trayManager.setIcon('${File(Platform.resolvedExecutable).parent.path}/data/icon.png');
    await t.trayManager.setToolTip('Duou');
    await t.trayManager.setContextMenu(t.Menu(items: [
      t.MenuItem(label: 'Open Duou', onClick: (_) => show()),
      t.MenuItem.separator(),
      t.MenuItem(label: 'Quit Duou', onClick: (_) => windowManager.destroy()),
    ]));
    t.trayManager.addListener(this);
  }

  Future<void> show() async {
    await windowManager.show();
    await windowManager.focus();
  }

  /// Whether the window is up and focused, where a finished reply is already seen.
  Future<bool> inFront() async => await windowManager.isVisible() && await windowManager.isFocused();

  /// The close button: to the tray when that's on, else really closes.
  Future<void> close() => tray ? windowManager.hide() : windowManager.destroy();

  @override
  void onWindowClose() => close(); // Alt+F4 and the like, when close is held back for the tray

  @override
  void onTrayIconMouseDown() => show();
}

final pcPrefs = PcPrefs();
