import 'package:material_ui/material_ui.dart';

import '../ai/api.dart';
import '../ai/blocks.dart';
import '../components.dart';
import '../mascot.dart';
import '../state.dart';
import '../theme.dart';
import '../update.dart';
import 'sidebar.dart';
import 'window_frame.dart';

const _days = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
const _months = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

/// Desktop Home, after the Desktop page in duou.jdb: a sidebar, the brief on cobalt with the mascot rising
/// under it, and what needs you on the right. Same data as the phone's Home.
class DesktopHome extends StatefulWidget {
  const DesktopHome({super.key, this.initial});

  /// Home as the splash already loaded it, so it opens full instead of empty.
  final HomeData? initial;

  @override
  State<DesktopHome> createState() => _DesktopHomeState();
}

class _DesktopHomeState extends State<DesktopHome> {
  late HomeData? _home = widget.initial;
  String? _error;
  final _composer = CommandController(); // /temp and /computer show in colour, like in a chat
  late final _life = AppLifecycleListener(onResume: _load);

  @override
  void initState() {
    super.initState();
    _life;
    if (_home == null) _load();
  }

  @override
  void dispose() {
    _life.dispose();
    _composer.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final home = await ai.home();
      await app.load();
      if (mounted) {
        setState(() {
          _home = home;
          _error = null;
        });
      }
    } on Exception catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  /// Opens a chat beside the sidebar, and refreshes Home on the way back.
  void _chat({String? chatId, String? prompt}) =>
      openDesktopChat(context, chatId: chatId, prompt: prompt).then((_) => _load());

  void _sendComposer() {
    final text = _composer.text.trim();
    _composer.clear();
    _chat(prompt: text.isEmpty ? null : text);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: C.bg,
    body: WindowFrame(
      light: true,
      child: ListenableBuilder(
        listenable: app,
        builder: (context, _) => Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(width: 248, child: DesktopSidebar(home: true)),
            Expanded(
              child: Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: _main()),
            ),
            SizedBox(width: 364, child: _panel()),
          ],
        ),
      ),
    ),
  );

  Widget _main() {
    final now = DateTime.now();
    final greet = now.hour < 12 ? 'Morning' : (now.hour < 18 ? 'Afternoon' : 'Evening');
    final h = _home;
    final quiet = h != null && h.approvals.isEmpty && h.brief.isEmpty && h.news.isEmpty;
    final text = display(34, color: Colors.white, height: 1.38);
    return ClipRRect(
      borderRadius: BorderRadius.circular(28),
      child: ColoredBox(
        // Nighttime: dark, with Duou peeking over a dark hill, as on the phone.
        color: C.night ? C.bg : C.panel,
        child: LayoutBuilder(
          builder: (context, box) {
            // Low enough to leave the brief room, high enough that the eyes clear the message box.
            final domeTop = (box.maxHeight * 0.66).clamp(0.0, box.maxHeight - 290);
            return Stack(
              children: [
                // The brief, scrolling under the dome if it runs long.
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  bottom: box.maxHeight - domeTop - 40,
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(48, 28, 48, 24),
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${_days[now.weekday - 1]}, ${now.day} ${_months[now.month - 1]}',
                              style: body(15, weight: FontWeight.w600, color: const Color(0xFFA9B4FF)),
                            ),
                          ),
                          if (h != null && h.done.isNotEmpty) _awayPill(h),
                          const UpdatePill(),
                        ],
                      ),
                      const SizedBox(height: 22),
                      Text(
                        _error != null
                            ? '$greet. I can\'t reach my server right now.'
                            : quiet
                            ? '$greet. Nothing needs you right now.'
                            : '$greet.',
                        style: text,
                      ),
                      for (final s in h?.brief ?? const <Sentence>[]) ...[
                        const SizedBox(height: 14),
                        Text.rich(
                          TextSpan(
                            style: text,
                            children: [
                              TextSpan(text: s.chip == null ? s.text : '${s.text} '),
                              if (s.chip case final c?)
                                WidgetSpan(
                                  alignment: PlaceholderAlignment.middle,
                                  child: Tappable(
                                    color: C.yellow,
                                    radius: 20,
                                    onTap: () => _chat(chatId: c.chatId, prompt: c.prompt),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                                      child: Text(c.label, style: display(26, color: C.navy, height: 1.2)),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                // The dome is much wider than the panel, so only its gentle top shows.
                Positioned(
                  left: -box.maxWidth * (C.night ? 0.8 : 0.4),
                  right: -box.maxWidth * (C.night ? 0.8 : 0.4),
                  top: C.night ? domeTop + 90 : domeTop,
                  bottom: 0,
                  child: C.night ? const NightHill() : const Mascot(eyeScale: 1.3),
                ),
                Positioned(
                  bottom: 28,
                  left: 24,
                  right: 24,
                  child: Center(
                    // At most 640: a narrow window's panel is smaller than that, and a fixed width spilled past its edges.
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 640),
                      child: Composer(controller: _composer, onSend: _sendComposer, onAttach: _chat),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _awayPill(HomeData h) => Tappable(
    color: Colors.white.withValues(alpha: 0.14),
    radius: 18,
    onTap: () => showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Done while you were away', style: display(22)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final d in h.done)
              RowTile(
                icon: Icons.check_circle_outline_rounded,
                title: d.done,
                subtitle: d.headline,
                onTap: () {
                  Navigator.pop(c);
                  _chat(chatId: d.chatId);
                },
              ),
          ],
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('OK'))],
      ),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.check_rounded, size: 16, color: C.yellow),
          const SizedBox(width: 6),
          Text(
            '${h.done.length} done while you were away',
            style: body(14, weight: FontWeight.w600, color: Colors.white),
          ),
        ],
      ),
    ),
  );

  Widget _panel() {
    final h = _home;
    final open = app.threads.where((t) => t.status == ThreadStatus.open).toList();
    final empty = (h == null || (h.approvals.isEmpty && h.news.isEmpty)) && open.isEmpty;
    return ListView(
      padding: const EdgeInsets.fromLTRB(22, 56, 22, 22),
      children: [
        if (h != null && h.approvals.isNotEmpty) ...[
          const _Label('NEEDS YOU'),
          for (final a in h.approvals) ...[
            ApprovalCard(
              ApprovalBlock(a.title, a.detail, yes: 'Allow', no: 'Deny', doneText: 'Allowed'),
              key: ValueKey('${a.chatId}:${a.id}'),
              noText: 'Denied',
              onDecide: (allow) => ai.approve(a.chatId, a.id, allow).catchError((Object e) {
                if (mounted) toast(context, '$e');
              }),
            ),
            const SizedBox(height: 12),
          ],
          const SizedBox(height: 8),
        ],
        if (h != null && h.news.isNotEmpty) ...[
          const _Label('FROM YOUR FEEDS'),
          for (final n in h.news) ...[
            _NewsCard(n, onTap: () => _chat(prompt: 'Tell me more about this: ${n.title} (${n.link})')),
            const SizedBox(height: 10),
          ],
          const SizedBox(height: 8),
        ],
        if (open.isNotEmpty) ...[
          const _Label('ON MY MIND'),
          for (final t in open) ...[
            ThreadCard(t, onTap: () => _chat(chatId: t.chatId), onDone: () => app.done(t).then((_) => _load())),
            const SizedBox(height: 10),
          ],
        ],
        if (empty && h != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              'Nothing waiting on you. I\'ll put things here when they need you.',
              style: body(14, color: C.muted),
            ),
          ),
      ],
    );
  }
}

class _Label extends StatelessWidget {
  const _Label(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Text(
      text,
      style: body(11, weight: FontWeight.w700, color: C.faint).copyWith(letterSpacing: 1),
    ),
  );
}

class _NewsCard extends StatelessWidget {
  const _NewsCard(this.item, {required this.onTap});
  final NewsItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tappable(
    color: C.surface,
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 13, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(item.title, style: body(15, weight: FontWeight.w600, height: 1.3)),
          const SizedBox(height: 5),
          Text('${item.source}. ${item.reason}', style: body(13, color: C.muted)),
        ],
      ),
    ),
  );
}
