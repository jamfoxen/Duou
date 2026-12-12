import 'package:material_ui/material_ui.dart';

import '../ai/api.dart';
import '../ai/blocks.dart';
import '../components.dart';
import '../mascot.dart';
import '../push.dart';
import '../state.dart';
import '../theme.dart';
import '../update.dart';
import 'chat.dart';
import 'memory.dart';
import 'settings.dart';

const _days = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
const _months = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  HomeData? _home;
  String? _error;
  late final _life = AppLifecycleListener(onResume: _load);

  @override
  void initState() {
    super.initState();
    _life;
    _load();
    WidgetsBinding.instance.addPostFrameCallback((_) => openLaunchNotification());
  }

  @override
  void dispose() {
    _life.dispose();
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

  void _openChat(String chatId, {String? prompt}) => Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => ChatScreen(chatId: chatId, prompt: prompt),
    ),
  ).then((_) => _load());

  /// A brief chip: carry on in the chat it came from, or start a new one.
  void _act(({String label, String prompt, String? chatId}) c) =>
      c.chatId != null ? _openChat(c.chatId!, prompt: c.prompt) : openChat(context, prompt: c.prompt).then((_) => _load());

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final greet = now.hour < 12 ? 'Morning' : (now.hour < 18 ? 'Afternoon' : 'Evening');
    final text = display(30, color: Colors.white, height: 1.38);
    final pad = MediaQuery.paddingOf(context);
    final h = _home;
    final quiet = h != null && h.approvals.isEmpty && h.brief.isEmpty && h.news.isEmpty;

    final domeH = (MediaQuery.sizeOf(context).height * 0.26).clamp(170.0, 250.0) + pad.bottom;

    final w = MediaQuery.sizeOf(context).width;
    return Scaffold(
      // Nighttime on the phone: dark, with Duou peeking over a dark hill as in a chat.
      backgroundColor: C.night ? C.bg : C.panel,
      body: Column(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(24, pad.top + 12, 24, 0),
            child: SizedBox(
              height: 40,
              child: Row(
                children: [
                  GestureDetector(
                    onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen())).then((_) => _load()),
                    child: Text('duou', style: display(28, color: Colors.white)),
                  ),
                  const Spacer(),
                  if (h != null && h.done.isNotEmpty)
                    Flexible(child: Tappable(
                      color: Colors.white.withValues(alpha: 0.14),
                      radius: 16,
                      onTap: () => _whileAway(context, h),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.check_rounded, size: 16, color: C.yellow),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                '${h.done.length} done while you were away',
                                overflow: TextOverflow.ellipsis,
                                style: body(14, weight: FontWeight.w600, color: Colors.white),
                              ),
                            ),
                          ],
                        ),
                      ),
                    )),
                  const UpdatePill(),
                ],
              ),
            ),
          ),
          Expanded(
            // Text fades out into Duou instead of being cut off at the edge, like the chat.
            child: ShaderMask(
              blendMode: BlendMode.dstIn,
              shaderCallback: (r) => LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: const [Colors.transparent, Colors.black, Colors.black, Colors.transparent],
                stops: [0, 16 / r.height, 1 - 56 / r.height, 1],
              ).createShader(r),
              child: RefreshIndicator(
                onRefresh: _load,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(24, 22, 24, 56), // the last line can scroll clear of the fade
                  children: [
                    Text(
                      '${_days[now.weekday - 1]}, ${now.day} ${_months[now.month - 1]}',
                      style: body(15, weight: FontWeight.w500, color: const Color(0xFFA9B4FF)),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _error != null
                          ? '$greet. I can\'t reach my server right now.'
                          : h == null
                          ? '$greet.'
                          : quiet
                          ? '$greet. Nothing needs you right now.'
                          : '$greet.',
                      style: text,
                    ),
                    if (_error case final e?) ...[const SizedBox(height: 8), Text(e, style: body(15, color: C.rail))],
                    // What only you can decide comes first.
                    for (final a in h?.approvals ?? const <ApprovalEvent>[]) ...[
                      const SizedBox(height: 18),
                      ApprovalCard(
                        ApprovalBlock(a.title, a.detail, yes: 'Allow', no: 'Deny', doneText: 'Allowed'),
                        key: ValueKey('${a.chatId}:${a.id}'),
                        noText: 'Denied',
                        onDecide: (allow) => ai.approve(a.chatId, a.id, allow).catchError((Object e) {
                          if (context.mounted) toast(context, '$e');
                        }),
                      ),
                    ],
                    for (final s in h?.brief ?? const <Sentence>[]) ...[
                      const SizedBox(height: 18),
                      GestureDetector(
                        // Long-press a sentence about a chat to delete that thread, and the sentence with it.
                        onLongPress: s.chip?.chatId == null
                            ? null
                            : () => confirmDeleteThread(context, s.chip!.chatId!, s.text).then((_) => _load()),
                        child: Text.rich(
                          TextSpan(
                            style: text,
                            children: [
                              TextSpan(text: s.chip == null ? s.text : '${s.text} '),
                              if (s.chip case final c?) _chip(_InlineChip(c.label, onTap: () => _act(c))),
                            ],
                          ),
                        ),
                      ),
                    ],
                    if (h != null && h.news.isNotEmpty) ...[
                      const SizedBox(height: 30),
                      Text(
                        'From your feeds',
                        style: body(15, weight: FontWeight.w500, color: const Color(0xFFA9B4FF)),
                      ),
                      const SizedBox(height: 10),
                      for (final n in h.news) _NewsTile(n),
                    ],
                  ],
                ),
              ),
            ),
          ),
          SizedBox(
            height: domeH,
            child: GestureDetector(
              onTap: () => openChat(context).then((_) => _load()),
              behavior: HitTestBehavior.opaque,
              onVerticalDragEnd: (d) => (d.primaryVelocity ?? 0) < -150 ? openChat(context).then((_) => _load()) : null,
              child: Stack(
                children: [
                  // A chat swiped away mid-task: Duou keeps thinking here, and says where it's at.
                  ValueListenableBuilder(
                    valueListenable: parked,
                    builder: (_, session, _) => ListenableBuilder(
                      listenable: session ?? parked,
                      builder: (_, _) => Stack(
                        children: [
                          Positioned(
                            // At night the same wide, flat hill as a chat's, lower so Duou has room to peek over it.
                            top: C.night ? domeH * 0.5 : 0,
                            left: C.night ? -w * 0.8 : 0,
                            right: C.night ? -w * 0.8 : 0,
                            bottom: 0,
                            child: Hero(
                              tag: 'dome',
                              child: C.night
                                  ? NightHill(mood: session?.busy ?? false ? Mood.thinking : Mood.neutral)
                                  : Mascot(mood: session?.busy ?? false ? Mood.thinking : Mood.neutral),
                            ),
                          ),
                          Positioned(
                            left: 24,
                            right: 24,
                            bottom: domeH * 0.2 + pad.bottom * 0.6,
                            child: Text(
                              session?.status ?? 'Ask me to handle something',
                              textAlign: TextAlign.center,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: body(15, weight: FontWeight.w500, color: session == null ? C.placeholder : C.cobalt),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  WidgetSpan _chip(Widget w) => WidgetSpan(alignment: PlaceholderAlignment.middle, child: w);

  void _whileAway(BuildContext context, HomeData h) => showModalBottomSheet(
    context: context,
    backgroundColor: C.surface,
    showDragHandle: true,
    builder: (sheet) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: Text('Done while you were away', style: display(24)),
            ),
            for (final d in h.done)
              RowTile(
                icon: Icons.check_circle_outline_rounded,
                title: d.done,
                subtitle: d.headline,
                trailing: chevron,
                onTap: () {
                  Navigator.pop(sheet);
                  _openChat(d.chatId);
                },
              ),
          ],
        ),
      ),
    ),
  );
}

class _InlineChip extends StatelessWidget {
  const _InlineChip(this.text, {this.onTap});
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 2),
    child: Tappable(
      color: C.yellow,
      radius: 20,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
        child: Text(text, style: display(28, color: C.navy, height: 1.2)),
      ),
    ),
  );
}

class _NewsTile extends StatelessWidget {
  const _NewsTile(this.item);
  final NewsItem item;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Tappable(
      color: Colors.white.withValues(alpha: 0.12),
      radius: 18,
      onTap: () => openChat(context, prompt: 'Tell me more about this: ${item.title} (${item.link})'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 13, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              item.title,
              style: body(16, weight: FontWeight.w600, color: Colors.white, height: 1.3),
            ),
            const SizedBox(height: 5),
            Text('${item.source}. ${item.reason}', style: body(13, color: const Color(0xFFC7CEFF))),
          ],
        ),
      ),
    ),
  );
}
