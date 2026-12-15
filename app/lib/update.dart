import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'ai/api.dart';
import 'components.dart';
import 'phone.dart';
import 'theme.dart';

/// The build this app is, from build.sh. Empty in dev builds, which never offer updates.
const thisBuild = String.fromEnvironment('DUOU_BUILD');

/// The server's latest build when it's not this one, else null.
Future<String?> newerBuild() async {
  if (thisBuild.isEmpty) return null;
  try {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    final res = await (await client.getUrl(Uri.parse('${DuouApi.base}/download/version'))).close();
    if (res.statusCode != 200) return null;
    final latest = (await res.transform(const SystemEncoding().decoder).join()).trim().split(' ').first;
    return latest.isNotEmpty && latest != thisBuild ? latest : null;
  } on Exception {
    return null;
  }
}

/// PC: runs the installer, which closes this app, swaps in the new one and opens it.
/// Phone: downloads the APK and hands it to Android's installer. Says why when it can't.
Future<String?> installUpdate() async {
  if (Platform.isLinux) {
    await Process.start('bash', ['-c', r'curl -fsSL "$1/install.sh" | bash', 'duou-update', DuouApi.base],
        mode: ProcessStartMode.detached);
    return null;
  }
  final client = HttpClient();
  final res = await (await client.getUrl(Uri.parse('${DuouApi.base}/download/duou.apk?v=${await newerBuild()}'))).close();
  if (res.statusCode != 200) return 'Couldn\'t download the update.';
  final file = File('${Directory.systemTemp.path}/duou-update.apk');
  await res.pipe(file.openWrite());
  final r = await onPhone({'action': 'install_apk', 'path': file.path});
  if (!r.ok) return r.text;
  return r.text == 'allow' ? 'Allow Duou to install apps, then tap Update again.' : null;
}

/// "Update" in the Home header while the server has a newer build. Checks hourly, as the PC app runs for days.
class UpdatePill extends StatefulWidget {
  const UpdatePill({super.key});

  @override
  State<UpdatePill> createState() => _UpdatePillState();
}

class _UpdatePillState extends State<UpdatePill> {
  String? _latest;
  bool _busy = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _check();
    _timer = Timer.periodic(const Duration(hours: 1), (_) => _check());
  }

  Future<void> _check() async {
    final latest = await newerBuild();
    if (mounted) setState(() => _latest = latest);
  }

  Future<void> _update() async {
    if (_busy) return;
    setState(() => _busy = true);
    final problem = await installUpdate().catchError((Object e) => '$e');
    if (!mounted) return;
    if (problem != null) {
      setState(() => _busy = false);
      return toast(context, problem);
    }
    // Started: the installer closes this app (PC) or Android's installer is open (phone). Until then a second tap
    // would start a second install, so it stays Updating; free again after a minute, like when the install was cancelled.
    await Future<void>.delayed(const Duration(minutes: 1));
    if (mounted) setState(() => _busy = false);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_latest == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(left: 8),
      child: Tappable(
        color: C.yellow,
        radius: 16,
        onTap: _busy ? null : _update,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            _busy
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: C.navy))
                : const Icon(Icons.download_rounded, size: 16, color: C.navy),
            const SizedBox(width: 6),
            Text(_busy ? 'Updating' : 'Update', style: body(14, weight: FontWeight.w700, color: C.navy)),
          ]),
        ),
      ),
    );
  }
}
