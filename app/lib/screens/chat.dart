import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../ai/api.dart';
import '../ai/block_view.dart';
import '../ai/blocks.dart';
import '../components.dart';
import '../mascot.dart';
import '../paste.dart';
import '../phone.dart';
import '../sound.dart';
import '../state.dart';
import '../theme.dart';
import 'memory.dart';

Future<void> openChat(BuildContext context, {String? prompt}) => Navigator.of(context).push(
  PageRouteBuilder(
    transitionDuration: const Duration(milliseconds: 550),
    reverseTransitionDuration: const Duration(milliseconds: 450),
    // Swiping up without a prompt brings back a chat that was swiped away mid-task, as it was.
    pageBuilder: (_, _, _) => ChatScreen(prompt: prompt, session: prompt == null ? parked.value : null),
    transitionsBuilder: (_, a, _, child) => FadeTransition(
      opacity: CurvedAnimation(parent: a, curve: const Interval(0.3, 1)),
      child: child,
    ),
  ),
);

class _Turn {
  _Turn(this.prompt, this.attachments);

  /// A turn from an earlier visit, shown finished.
  _Turn.past(PastTurn p) : prompt = p.prompt, attachments = const [] {
    steps.addAll([for (final l in p.steps) StepData('', l, kind: StepKind.done)]);
    answer = p.answer;
    if (p.answer == null) error = 'This one didn\'t finish.';
    words = p.answer?.headline.split(' ').length ?? 0;
    blocks = p.answer?.blocks.length ?? 0;
  }

  final String prompt;
  final List<Picked> attachments;
  final started = DateTime.now();
  final key = GlobalKey();
  final steps = <StepData>[];
  final codes = <String>[];
  final approvals = <ApprovalEvent>[];
  Answer? answer;
  String? error;
  int words = 0, blocks = 0;

  bool get working => answer == null && error == null;
  String get elapsed {
    final s = DateTime.now().difference(started).inSeconds;
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }
}

/// A chat swiped away while Duou was still on it: it keeps running, and Home brings it back.
final parked = ValueNotifier<ChatSession?>(null);

/// Chats Duou is working on, by id: a screen that opens one (from the sidebar over Settings, say) shows that same
/// session, with its message, steps and approvals, instead of a blank wait.
final _running = <String, ChatSession>{};

/// One chat's turns and its running request. Lives apart from the screen, so swiping the chat
/// away doesn't stop it.
class ChatSession extends ChangeNotifier {
  ChatSession(this.chatId);

  final turns = <_Turn>[];
  String? chatId;

  /// Where this thread's commands run: cloud or pc (temp for a /temp chat). Tapping the pill switches it.
  String? where = 'cloud';
  bool busy = false;

  /// How many screens show it; beeps only play while one does.
  int views = 0;
  bool get visible => views > 0;

  void _setBusy(bool b) {
    busy = b;
    final id = chatId;
    if (id == null) return;
    if (b) {
      _running[id] = this;
    } else if (identical(_running[id], this)) {
      _running.remove(id);
    }
  }

  /// What Home says about it while parked.
  String get status {
    final t = turns.lastOrNull;
    if (t == null) return '';
    if (t.approvals.isNotEmpty && t.working) return 'Needs your OK. Swipe up';
    if (t.working) return '${t.steps.isEmpty ? 'Thinking it over' : t.steps.last.title}. Swipe up to watch';
    return t.answer != null ? 'Done. Swipe up to see it' : 'It stopped. Swipe up to see why';
  }

  void _changed() => notifyListeners();

  Future<void> send(String prompt, List<Picked> attachments) async {
    final t = _Turn(prompt, attachments);
    _setBusy(true);
    turns.add(t);
    _changed();
    try {
      await for (final e in ai.chat(prompt, chatId: chatId, attachments: t.attachments, where: where == 'pc' || where == 'cloud' ? where : null)) {
        switch (e) {
          case ChatStarted(chatId: final id, where: final w):
            chatId = id ?? chatId;
            where = w;
            _setBusy(true); // a new chat has its id now
          case StepEvent(:final label, :final code):
            t.steps.add(StepData(t.elapsed, label, kind: StepKind.done));
            if (code != null) t.codes.add('\$ $code');
          case ApprovalEvent():
            t.approvals.add(e);
          case PhoneEvent(:final id, :final args):
            final r = await onPhone(args);
            if (chatId != null) ai.phoneResult(chatId!, id, r.ok, r.text).ignore(); // the server times out on its own
          case ErrorEvent(:final message):
            t.error = message;
          case AnswerEvent(:final answer):
            t.answer = answer;
            await _reveal(t, answer);
        }
        _changed();
      }
    } on Exception {
      // The phone locked or the network dropped: the server carries on, so wait below for the turn it saves.
    }
    if (t.working && chatId != null && where != 'temp') await _catchUp(t);
    if (t.working) t.error = 'Lost the connection to the server.';
    _setBusy(false);
    _changed();
  }

  Future<void> _catchUp(_Turn t) async {
    t.steps.add(StepData(t.elapsed, 'Reconnecting', kind: StepKind.done));
    _changed();
    // shortcut: polls every 3 s for up to an hour; a resumable stream if this ever feels slow.
    for (var i = 0; i < 1200 && t.working; i++) {
      await Future<void>.delayed(const Duration(seconds: 3));
      try {
        final h = await ai.history(chatId!);
        if (h.busy) continue;
        final last = h.turns.lastOrNull;
        // Not saved: the server restarted mid-turn, or it failed or was stopped before saving.
        if (last == null || last.prompt != t.prompt) {
          t.error = 'Duou stopped before it finished, maybe because the server restarted. Try again.';
          return;
        }
        if (last.answer == null) t.error = 'This one didn\'t finish.';
        t.steps
          ..clear()
          ..addAll([for (final l in last.steps) StepData('', l, kind: StepKind.done)]);
        if (last.answer case final a?) {
          t.answer = a;
          await _reveal(t, a);
        }
        return;
      } on Exception {
        // still offline, like while the phone is locked: try again
      }
    }
  }

  /// Opened while a turn sent from elsewhere still runs (another device, or this app before it restarted): show
  /// [prompt] with Duou working and any approval it waits for, then the turns saved after the first [known].
  Future<void> resume(int known, String prompt, List<ApprovalEvent> approvals) async {
    final t = _Turn(prompt, const [])..approvals.addAll(approvals);
    _setBusy(true);
    turns.add(t);
    _changed();
    // Same pace and limit as _catchUp.
    for (var i = 0; i < 1200 && t.working; i++) {
      await Future<void>.delayed(const Duration(seconds: 3));
      try {
        final h = await ai.history(chatId!);
        if (h.busy) {
          // New approvals show up; answered ones stay, marked as answered on their card.
          final seen = {for (final a in t.approvals) a.id};
          if (h.approvals.any((a) => !seen.contains(a.id))) {
            t.approvals.addAll(h.approvals.where((a) => !seen.contains(a.id)));
            _changed();
          }
          continue;
        }
        turns
          ..remove(t)
          ..addAll(h.turns.skip(known).map(_Turn.past));
        t.error = ''; // done: the placeholder is gone, this just ends the loop
      } on Exception {
        // offline for now: try again
      }
    }
    if (t.working) t.error = 'Lost the connection to the server.';
    _setBusy(false);
    _changed();
  }

  Future<void> _reveal(_Turn t, Answer a) async {
    final words = a.headline.split(' ');
    for (var i = 1; i <= words.length; i++) {
      // About token pace: longer words take a little longer, like they would streaming in.
      await Future<void>.delayed(Duration(milliseconds: 20 + 6 * words[i - 1].length.clamp(1, 12)));
      if (app.sounds && visible) babble(); // one beep per word, rate-capped in babble()
      t.words = i;
      _changed();
    }
    for (final b in a.blocks) {
      await Future<void>.delayed(const Duration(milliseconds: 240));
      if (b is LearnedBlock && app.learn && !app.facts.contains(b.fact)) app.facts.insert(0, b.fact); // the server saved it
      t.blocks++;
      _changed();
    }
  }
}

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, this.prompt, this.chatId, this.session, this.embedded = false});
  final String? prompt;

  /// Reopens an earlier chat and carries on in the same session.
  final String? chatId;

  /// A parked chat to show again as it was.
  final ChatSession? session;

  /// Inside the PC app's window, beside its sidebar: no wordmark, history or close button of its own.
  final bool embedded;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _pending = <Picked>[];
  final _input = CommandController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  late final ChatSession _s;
  bool _closing = false;

  List<_Turn> get _turns => _s.turns;
  bool get _busy => _s.busy;
  String? get _chatId => _s.chatId;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    if (app.sounds) warmUpSounds();
    _input.addListener(() => setState(() {}));
    _focus.addListener(() => setState(() {}));
    // The parked chat, when that's the one being opened (from Home, a notification or the history).
    final p = parked.value;
    final resumed = widget.session ?? (widget.chatId == null ? null : _running[widget.chatId]);
    if (identical(resumed, p)) parked.value = null;
    _s = (resumed ?? ChatSession(widget.chatId))
      ..views += 1
      ..addListener(_changed);
    if (resumed != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scroll.hasClients ? _scroll.jumpTo(_scroll.position.maxScrollExtent) : null);
    } else if (widget.chatId case final id?) {
      _loading = true;
      ai.history(id).whenComplete(() => mounted ? setState(() => _loading = false) : null).then((past) {
        if (!mounted) return;
        setState(() {
          _turns.insertAll(0, past.turns.map(_Turn.past)); // before a prompt sent meanwhile
          _s.where = past.where;
        });
        if (past.busy && !_s.busy) _s.resume(past.turns.length, past.prompt, past.approvals).ignore();
        WidgetsBinding.instance.addPostFrameCallback((_) => _scroll.hasClients ? _scroll.jumpTo(_scroll.position.maxScrollExtent) : null);
      }, onError: (Object e) => mounted ? toast(context, '$e') : null);
    }
    if (widget.prompt != null) {
      Future.delayed(const Duration(milliseconds: 450), () => mounted ? _send(widget.prompt) : null);
    } else if (resumed == null) {
      // After the dome finishes rising, so the keyboard doesn't fight the transition.
      Future.delayed(const Duration(milliseconds: 500), () => mounted ? _focus.requestFocus() : null);
    }
  }

  void _changed() => mounted ? setState(() {}) : null;

  @override
  void dispose() {
    _s
      ..removeListener(_changed)
      ..views -= 1;
    // Swiped away mid-task: it carries on, and Home can bring it back.
    if (!_closing && _s.busy && !_s.visible) parked.value = _s;
    _input.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Puts the newest message at the top of the list, with room below for the answer to grow into.
  void _scrollToLatest() => WidgetsBinding.instance.addPostFrameCallback((_) {
    final ctx = _turns.last.key.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(ctx, duration: const Duration(milliseconds: 380), curve: Curves.easeOutCubic);
    } else if (_scroll.hasClients) {
      // A tall earlier answer keeps the new turn unbuilt: jump near it, then line it up.
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
      _scrollToLatest();
    }
  });

  /// Switches where this thread's commands run; the next message carries it to the server.
  void _switchWhere() {
    setState(() => _s.where = _s.where == 'pc' ? 'cloud' : 'pc');
    toast(context, _s.where == 'pc' ? 'Commands here now run on your PC, from its home folder.' : 'Commands here now run in the cloud sandbox.');
  }

  Future<void> _send([String? text]) async {
    final prompt = (text ?? _input.text).trim();
    if (prompt.isEmpty || _busy) return;
    final attachments = List.of(_pending);
    _input.clear();
    _pending.clear();
    final sending = _s.send(prompt, attachments);
    _scrollToLatest();
    await sending;
  }

  /// Sends a failed message again, in place of the failed try.
  Future<void> _retry(_Turn t) async {
    setState(() => _turns.remove(t));
    final sending = _s.send(t.prompt, t.attachments);
    _scrollToLatest();
    await sending;
  }

  /// The X: ends the chat for good, so while Duou is still working it asks first and then stops it.
  Future<void> _close() async {
    if (_busy) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Close this thread?'),
          content: const Text('Duou will stop working on it. Swipe down instead to let it carry on in the background.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Keep it')),
            TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Close and stop')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
      if (_chatId != null) ai.stopChat(_chatId!).ignore();
    }
    _closing = true;
    if (mounted) Navigator.pop(context);
  }

  Future<void> _attach() async {
    _focus.unfocus();
    final picked = await showModalBottomSheet<List<Picked>>(
      context: context,
      backgroundColor: C.surface,
      showDragHandle: true,
      builder: (_) => const _AttachSheet(),
    );
    if (picked != null) setState(() => _pending.addAll(picked));
  }

  @override
  Widget build(BuildContext context) {
    final w = MediaQuery.sizeOf(context).width;
    final top = MediaQuery.paddingOf(context).top;
    // A readable column on a wide window; a phone keeps its 24 at the edges.
    final side = w > 768 ? (w - 720) / 2 : 24.0;
    final gaze = !_busy && _focus.hasFocus && _input.text.isNotEmpty ? Gaze.down : Gaze.ahead;
    // Thinking until the answer arrives, then its face, until you start typing the next message.
    final answer = _turns.lastOrNull?.answer;
    final mood = _input.text.isNotEmpty ? Mood.neutral : (answer?.mood ?? (_busy ? Mood.thinking : Mood.neutral));

    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _close},
      child: PopScope(
        child: Scaffold(
          // White under the keyboard: swiping it away uncovers that strip a frame before the chat grows back into it.
          backgroundColor: C.surface,
          body: ColoredBox(
            color: C.panel,
            child: Stack(
            children: [
              Positioned(
                // At night a wider, flatter hill, so the chat column stays on it right to its edges.
                top: top + (C.night ? 120 : 64),
                left: -w * (C.night ? 0.8 : 0.22),
                right: -w * (C.night ? 0.8 : 0.22),
                bottom: 0,
                child: Hero(
                  tag: 'dome',
                  child: C.night ? NightHill(gaze: gaze, mood: mood) : Mascot(gaze: gaze, mood: mood),
                ),
              ),
              Column(
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(24, top + 8, 16, 0),
                    child: SizedBox(
                      height: 56,
                      child: Row(
                        children: [
                          if (!widget.embedded) Text('duou', style: display(28, color: Colors.white)),
                          if (_s.where case final where?) ...[const SizedBox(width: 10), _WherePill(where, onTap: where == 'temp' ? null : _switchWhere)],
                          const Spacer(),
                          if (!widget.embedded) ...[
                            _RoundButton(Icons.history_rounded, () {
                              Navigator.push(context, MaterialPageRoute(builder: (_) => const MemoryScreen()));
                            }),
                            const SizedBox(width: 8),
                            _RoundButton(Icons.close_rounded, _close),
                          ],
                        ],
                      ),
                    ),
                  ),
                  // Duou's eyes: swipe down to go back home; a chat still working carries on in the background.
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onVerticalDragEnd: (d) => (d.primaryVelocity ?? 0) > 150 ? Navigator.maybePop(context) : null,
                    child: const SizedBox(height: 118, width: double.infinity),
                  ),
                  Expanded(
                    child: ShaderMask(
                      shaderCallback: (r) => const LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.transparent, Colors.black],
                        stops: [0, 0.04],
                      ).createShader(r),
                      blendMode: BlendMode.dstIn,
                      child: LayoutBuilder(
                        // Built lazily: a long chat only lays out the turns on screen.
                        builder: (context, box) => ListView.builder(
                          controller: _scroll,
                          padding: EdgeInsets.fromLTRB(side, 16, side, 16),
                          itemCount: _turns.isEmpty ? 1 : _turns.length,
                          itemBuilder: (_, i) {
                            // An earlier chat still loading shows nothing, not the new-chat greeting.
                            if (_turns.isEmpty) return _loading ? const SizedBox.shrink() : _empty();
                            final t = _turns[i];
                            // Each turn keeps its own key so its state never moves to another turn.
                            return ConstrainedBox(
                              key: t.key,
                              constraints: BoxConstraints(minHeight: i == _turns.length - 1 ? box.maxHeight - 32 : 0),
                              child: _turn(t),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                  Container(
                    color: C.surface,
                    padding: EdgeInsets.fromLTRB(side - 8, 6, side - 8, 10 + MediaQuery.paddingOf(context).bottom),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_pending.isNotEmpty)
                          SizedBox(
                            height: 64,
                            child: ListView(
                              scrollDirection: Axis.horizontal,
                              children: [
                                for (final a in _pending)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 8, bottom: 8),
                                    child: AttachmentTile(a.name, a.meta, photo: a.photo, onRemove: () => setState(() => _pending.remove(a))),
                                  ),
                              ],
                            ),
                          ),
                        Composer(controller: _input, focus: _focus, onSend: _send, onAttach: _attach, onFiles: (f) => setState(() => _pending.addAll(f)), busy: _busy),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
          ),
        ),
      ),
    );
  }

  Widget _empty() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const SizedBox(height: 40),
      Text('What can I take off your plate?', style: display(26)),
      const SizedBox(height: 6),
      Text('Ask for anything.', style: body(15, color: C.muted)),
    ],
  );

  Widget _turn(_Turn t) {
    final a = t.answer;
    final steps = t.steps;
    return Padding(
      padding: const EdgeInsets.only(bottom: 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final att in t.attachments)
            Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: AttachmentTile(att.name, att.meta, photo: att.photo),
              ),
            ),
          // No prompt: a turn still running from before this screen opened, until it's saved.
          if (t.prompt.isNotEmpty) _Reveal(
            child: Align(
              alignment: Alignment.centerRight,
              child: Container(
                constraints: const BoxConstraints(maxWidth: 290),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                  color: C.cobalt,
                  borderRadius: BorderRadius.only(
                    topLeft: Radius.circular(22),
                    topRight: Radius.circular(22),
                    bottomLeft: Radius.circular(22),
                    bottomRight: Radius.circular(6),
                  ),
                ),
                child: Text.rich(
                  commandSpan(t.prompt, body(16, weight: FontWeight.w500, color: Colors.white), C.yellow) ??
                      TextSpan(
                        text: t.prompt,
                        style: body(16, weight: FontWeight.w500, color: Colors.white),
                      ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          if (a?.recall case final recall?) ...[
            _Reveal(
              child: RecallChip(
                recall,
                onTap: () {
                  Navigator.push(context, MaterialPageRoute(builder: (_) => const MemoryScreen()));
                },
              ),
            ),
            const SizedBox(height: 10),
          ],
          _Reveal(
            child: WorkTrail(
              live: t.working,
              label: t.working ? (t.steps.isEmpty ? 'Thinking it over' : t.steps.last.title) : (a?.done ?? 'Stopped'),
              steps: steps,
              code: t.codes.isEmpty ? null : t.codes.join('\n'),
            ),
          ),
          for (final req in t.approvals) ...[
            const SizedBox(height: 12),
            _Reveal(
              child: ApprovalCard(
                ApprovalBlock(req.title, req.detail, yes: 'Allow', no: 'Deny', doneText: 'Allowed'),
                noText: 'Denied',
                onDecide: (allow) => ai.approve(_chatId!, req.id, allow),
              ),
            ),
          ],
          if (t.error case final error?) ...[
            const SizedBox(height: 12),
            _Reveal(
              child: CardBox(
                color: C.dangerSoft,
                child: Row(
                  children: [
                    Icon(Icons.error_outline_rounded, color: C.danger, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(error, style: body(15, weight: FontWeight.w600)),
                    ),
                    if (identical(t, _turns.last) && !_busy && t.prompt.isNotEmpty)
                      TextButton(onPressed: () => _retry(t), child: const Text('Try again')),
                  ],
                ),
              ),
            ),
          ],
          if (a != null && t.words > 0) ...[
            const SizedBox(height: 12),
            _Reveal(child: Text(a.headline.split(' ').take(t.words).join(' '), style: display(24))),
          ],
          if (a != null)
            for (final b in a.blocks.take(t.blocks)) ...[const SizedBox(height: 14), _Reveal(child: BlockView(b, onSend: _send))],
        ],
      ),
    );
  }
}

class _WherePill extends StatelessWidget {
  const _WherePill(this.where, {this.onTap});
  final String where;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final (icon, label) = switch (where) {
      'pc' => (Icons.desktop_windows_outlined, 'Your PC'),
      'cloud' => (Icons.cloud_outlined, 'Cloud'),
      'temp' => (Icons.timer_outlined, 'Temporary'),
      _ => (Icons.cloud_off_outlined, 'Offline'),
    };
    final pill = Container(
      padding: const EdgeInsets.fromLTRB(8, 4, 10, 4),
      decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(12)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: Colors.white),
          const SizedBox(width: 5),
          Text(
            label,
            style: body(12, weight: FontWeight.w700, color: Colors.white),
          ),
          if (onTap != null) ...[const SizedBox(width: 2), const Icon(Icons.swap_horiz_rounded, size: 14, color: Colors.white)],
        ],
      ),
    );
    if (onTap == null) return pill;
    return Tooltip(
      message: where == 'pc' ? 'Commands run on your PC. Tap to run them in the cloud' : 'Commands run in the cloud. Tap to run them on your PC',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(onTap: onTap, child: pill),
      ),
    );
  }
}

class _Reveal extends StatelessWidget {
  const _Reveal({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(begin: 0, end: 1),
    duration: const Duration(milliseconds: 320),
    curve: Curves.easeOutCubic,
    builder: (_, v, c) => Opacity(
      opacity: v,
      child: Transform.translate(offset: Offset(0, 12 * (1 - v)), child: c),
    ),
    child: child,
  );
}

class _RoundButton extends StatelessWidget {
  const _RoundButton(this.icon, this.onTap);
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.white.withValues(alpha: 0.16),
    shape: const CircleBorder(),
    child: InkWell(
      customBorder: const CircleBorder(),
      onTap: onTap,
      child: SizedBox(width: 40, height: 40, child: Icon(icon, color: Colors.white, size: 22)),
    ),
  );
}

class _AttachSheet extends StatelessWidget {
  const _AttachSheet();

  static String _size(int bytes) => sizeText(bytes);

  // Photos are shrunk on the phone: plenty for Claude to read, and small enough to send.
  static Future<Picked> _photo(XFile f) async {
    final bytes = await f.readAsBytes();
    final ext = f.name.split('.').last.toLowerCase();
    final mime = switch (ext) {
      'png' => 'image/png',
      'webp' => 'image/webp',
      'gif' => 'image/gif',
      _ => 'image/jpeg',
    };
    return Picked(f.name, 'Photo, ${_size(bytes.length)}', mime, bytes, photo: true);
  }

  @override
  Widget build(BuildContext context) {
    final picker = ImagePicker();
    Future<void> done(Future<List<Picked>> Function() pick) async {
      try {
        final got = await pick();
        if (context.mounted) Navigator.pop(context, got.isEmpty ? null : got);
      } on Exception catch (e) {
        if (context.mounted) toast(context, 'Couldn\'t open that: $e');
      }
    }

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Add to your message', style: display(22)),
            const SizedBox(height: 8),
            RowTile(
              icon: Icons.photo_camera_outlined,
              title: 'Camera',
              subtitle: 'Take a photo now',
              onTap: () => done(() async {
                final f = await picker.pickImage(source: ImageSource.camera, maxWidth: 1600, maxHeight: 1600, imageQuality: 80);
                return f == null ? <Picked>[] : [await _photo(f)];
              }),
            ),
            RowTile(
              icon: Icons.image_outlined,
              title: 'Photos',
              subtitle: 'Up to 5 from your library',
              onTap: () => done(() async {
                final fs = await picker.pickMultiImage(maxWidth: 1600, maxHeight: 1600, imageQuality: 80, limit: 5);
                return [for (final f in fs.take(5)) await _photo(f)];
              }),
            ),
            RowTile(
              icon: Icons.description_outlined,
              title: 'Files',
              subtitle: 'PDFs and text files, up to 10 MB',
              onTap: () => done(() async {
                final fs = await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: const ['pdf', 'txt', 'md', 'csv']);
                final out = <Picked>[];
                for (final f in fs) {
                  final bytes = await f.readAsBytes();
                  if (bytes.length > 10 << 20) throw const FileSystemException('Files over 10 MB are too big to send');
                  final mime = f.name.toLowerCase().endsWith('.pdf') ? 'application/pdf' : 'text/plain';
                  out.add(Picked(f.name, '${mime == 'application/pdf' ? 'PDF' : 'Text'}, ${_size(bytes.length)}', mime, bytes));
                }
                return out;
              }),
            ),
          ],
        ),
      ),
    );
  }
}
