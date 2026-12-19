import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import '../ai/api.dart';
import '../ai/blocks.dart';
import '../components.dart';
import '../desktop/sidebar.dart';
import '../mascot.dart';
import '../state.dart';
import '../theme.dart';
import 'header.dart';
import 'memory.dart';
import 'email.dart';
import 'look.dart';
import 'secrets.dart';
import '../desktop/pc_prefs.dart';
import '../phone.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, this.embedded = false});

  /// Inside the PC app's window, beside its sidebar: no back bar, and a readable column.
  final bool embedded;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  Future<void> _save(Future<void> Function() change) async {
    try {
      await change();
    } on Exception catch (e) {
      if (mounted) toast(context, '$e');
    }
  }

  static String _hm(TimeOfDay t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  static TimeOfDay _parse(String? s, TimeOfDay fallback) {
    final p = s?.split(':');
    return p == null || p.length != 2 ? fallback : TimeOfDay(hour: int.parse(p[0]), minute: int.parse(p[1]));
  }

  Future<void> _personality() async {
    final c = TextEditingController(text: app.personality);
    final save = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: C.surface,
      builder: (s) => Padding(
        padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + MediaQuery.viewInsetsOf(s).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('How I should be', style: display(22)),
            const SizedBox(height: 6),
            Text('In your own words. I\'ll keep to it in every chat.', style: body(14, color: C.muted)),
            const SizedBox(height: 14),
            TextField(
              controller: c,
              autofocus: true,
              minLines: 3,
              maxLines: 8,
              maxLength: 600,
              style: body(15, weight: FontWeight.w500),
              decoration: InputDecoration(
                filled: true,
                fillColor: C.bg,
                hintText: 'Call me Jim. Be more to the point in the mornings.',
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
              ),
            ),
            const SizedBox(height: 18),
            DButton('Save', kind: ActionKind.needsYou, expand: true, onTap: () => Navigator.pop(s, true)),
          ],
        ),
      ),
    );
    if (save == true) await _save(() => app.set({'personality': c.text.trim()}));
    c.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final s = app.settings;
          final w = MediaQuery.sizeOf(context).width;
          final side = w > 768 ? (w - 720) / 2 : 16.0; // a readable column on a wide window
          final brief = s['morning_brief'] as String?;
          final (quietFrom, quietTo) = (s['quiet_from'] as String?, s['quiet_to'] as String?);
          return Column(
            children: [
              if (!widget.embedded) const NavBar(),
              Expanded(
                child: ListView(
                  padding: EdgeInsets.zero,
                  children: [
                    const BlueHeader(
                      title: 'Settings',
                      sub: 'What I remember, what I\'m allowed to do, and when I speak up.',
                      peek: Mascot(eyeScale: 0.55, shadow: false),
                    ),
                    Padding(
                      padding: EdgeInsets.fromLTRB(side, 0, side, 40 + MediaQuery.paddingOf(context).bottom), // clear of the navigation bar
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const SectionTitle('Account'),
                          SectionCard(
                            children: [
                              RowTile(
                                icon: Icons.person_outline_rounded,
                                title: app.email,
                                subtitle: app.owner ? 'Owner of this Duou' : 'Member',
                              ),
                              RowTile(title: 'Sign out', titleColor: C.cobalt, onTap: () => ai.signOut()),
                            ],
                          ),
                          const SectionTitle('Sound'),
                          SectionCard(
                            children: [
                              RowTile(
                                icon: Icons.volume_up_rounded,
                                title: 'Sounds',
                                subtitle: 'My little beeps while I talk, and the notification chime',
                                trailing: DSwitch(value: app.sounds, onChanged: (v) => _save(() => app.set({'sounds': v}))),
                              ),
                            ],
                          ),
                          const LookSection(),
                          const SectionTitle('Personality', sub: 'How I talk to you.'),
                          SectionCard(
                            children: [
                              Padding(
                                padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('Humour', style: body(16, weight: FontWeight.w600)),
                                    const SizedBox(height: 8),
                                    _BrainChoice(
                                      value: app.humor,
                                      options: const [('off', 'None'), ('light', 'A little'), ('playful', 'Lots')],
                                      onChanged: (v) => _save(() => app.set({'humor': v})),
                                    ),
                                  ],
                                ),
                              ),
                              RowTile(
                                icon: Icons.edit_note_rounded,
                                title: 'Anything else',
                                subtitle: app.personality.isEmpty ? 'Like "call me Jim" or "keep it shorter"' : app.personality,
                                trailing: chevron,
                                onTap: _personality,
                              ),
                            ],
                          ),
                          if (widget.embedded) ...[
                            const SectionTitle('This PC', sub: 'Kept on this computer only.'),
                            ListenableBuilder(
                              listenable: pcPrefs,
                              builder: (context, _) => SectionCard(
                                children: [
                                  RowTile(
                                    title: 'Open when I log in',
                                    subtitle: pcPrefs.tray ? 'Starts in the tray, ready for computer use' : 'Starts with your desktop session',
                                    trailing: DSwitch(value: pcPrefs.startup, onChanged: pcPrefs.setStartup),
                                  ),
                                  RowTile(
                                    title: 'Close to the tray',
                                    subtitle: 'Closing the window keeps Duou running beside the clock. Quit from its menu there.',
                                    trailing: DSwitch(value: pcPrefs.tray, onChanged: pcPrefs.setTray),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          const SectionTitle('Brain', sub: 'Which model runs your new chats. None of them sees your location.'),
                          SectionCard(
                            children: [
                              Padding(
                                padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                                child: _BrainChoice(
                                  value: app.brain,
                                  options: [
                                    ('claude_api', 'Claude API'),
                                    if (app.owner) ('claude_subscription', 'My Claude'),
                                    if (app.gpt) ('openai', 'GPT'),
                                  ],
                                  onChanged: (v) => _save(() => app.set({'brain': v})),
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('Using your computer', style: body(16, weight: FontWeight.w600)),
                                    Text('Sees your PC\'s screen while it works there.${app.gpt ? ' What goes to GPT may be used by OpenAI to train.' : ''}',
                                        style: body(13, color: C.muted)),
                                    const SizedBox(height: 8),
                                    _BrainChoice(
                                      value: app.computer,
                                      options: [('claude', 'Claude API'), if (app.owner) ('my_claude', 'My Claude'), if (app.gpt) ('openai', 'GPT')],
                                      onChanged: (v) => _save(() => app.set({'computer': v})),
                                    ),
                                  ],
                                ),
                              ),
                              if (app.computer == 'my_claude')
                                RowTile(
                                  title: 'Actions per task',
                                  subtitle: 'Each look, click or key press is one. It stops and reports after this many.',
                                  trailing: Container(
                                    decoration: BoxDecoration(color: C.bg, borderRadius: BorderRadius.circular(18)),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        IconButton(
                                          visualDensity: VisualDensity.compact,
                                          tooltip: 'Fewer',
                                          icon: Icon(Icons.remove_rounded, size: 18, color: C.ink),
                                          onPressed: () => _save(() => app.set({'computer_steps': (app.computerSteps - 20).clamp(20, 1000)})),
                                        ),
                                        Text('${app.computerSteps}', style: body(15, weight: FontWeight.w700)),
                                        IconButton(
                                          visualDensity: VisualDensity.compact,
                                          tooltip: 'More',
                                          icon: Icon(Icons.add_rounded, size: 18, color: C.ink),
                                          onPressed: () => _save(() => app.set({'computer_steps': (app.computerSteps + 20).clamp(20, 1000)})),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          if (app.owner) const _ClaudeLogin(),
                          if (app.owner && app.brain == 'claude_subscription') const _SubscriptionUsage(),
                          if (app.owner) ...[
                            const SectionTitle('AI spend', sub: 'Last 30 days, for everyone on this Duou, at list prices.'),
                            const _Spend(),
                          ],
                          if (app.owner) ...[
                            const SectionTitle(
                              'Advanced',
                              sub:
                                  'Who does the small background jobs, for everyone on this Duou. What goes to GPT may be used by OpenAI to train. '
                                  'My Claude only does your own; everyone else\'s go to the Claude API.',
                            ),
                            SectionCard(
                              children: [
                                if (!app.gpt)
                                  const RowTile(
                                    icon: Icons.info_outline_rounded,
                                    title: 'GPT isn\'t set up',
                                    subtitle: 'Set OPENAI_API_KEY and OPENAI_MODEL in server/.env, then restart the server.',
                                  ),
                                for (final (job, title, what) in [
                                    ('routing', 'Picking the model', 'Reads the first message of each new chat'),
                                    ('brief', 'Home brief', 'Reads open topics, reminders and news'),
                                    ('news', 'News filter', 'Reads headlines and the topics people follow'),
                                    ('sensitive', 'Email and private content', 'Reads your email in chats and sorts new mail; Claude keeps it from GPT'),
                                  ])
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(title, style: body(16, weight: FontWeight.w600)),
                                          Text(what, style: body(13, color: C.muted)),
                                          const SizedBox(height: 8),
                                          _BrainChoice(
                                            value: app.jobs[job] ?? 'claude',
                                            options: [
                                              ('claude', 'Claude API'),
                                              if (app.gpt) ('openai', 'GPT'),
                                              // News is checked once for everyone, so it can't run on one person's subscription.
                                              if (job != 'news') ('my_claude', 'My Claude'),
                                            ],
                                            onChanged: (v) => _save(
                                              () => app.set({
                                                'jobs': {...app.jobs, job: v},
                                              }),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                              ],
                            ),
                          ],
                          const SectionTitle('Permissions', sub: 'What I do on my own, and what waits for your OK.'),
                          SectionCard(
                            children: [
                              for (final e in app.permissions.entries)
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(e.key, style: body(16, weight: FontWeight.w600)),
                                      const SizedBox(height: 8),
                                      PermissionChoice(value: e.value, onChanged: (p) => _save(() => app.setPermission(e.key, p))),
                                    ],
                                  ),
                                ),
                              RowTile(
                                title: 'Spending limit',
                                subtitle: 'Even when I\'m allowed, I\'ll ask above this.',
                                trailing: Container(
                                  decoration: BoxDecoration(color: C.bg, borderRadius: BorderRadius.circular(18)),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        visualDensity: VisualDensity.compact,
                                        tooltip: 'Lower',
                                        icon: Icon(Icons.remove_rounded, size: 18, color: C.ink),
                                        onPressed: () => _save(() => app.set({'spending_limit': (app.spendingLimit - 5).clamp(0, 1000)})),
                                      ),
                                      Text('€${app.spendingLimit}', style: body(15, weight: FontWeight.w700)),
                                      IconButton(
                                        visualDensity: VisualDensity.compact,
                                        tooltip: 'Raise',
                                        icon: Icon(Icons.add_rounded, size: 18, color: C.ink),
                                        onPressed: () => _save(() => app.set({'spending_limit': (app.spendingLimit + 5).clamp(0, 1000)})),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SectionTitle('Memory', sub: 'Things I\'ve picked up. Tap one to forget it.'),
                          SectionCard(
                            children: [
                              Padding(
                                padding: const EdgeInsets.all(14),
                                child: app.facts.isEmpty
                                    ? Text(
                                        'Nothing yet. Tell me things worth remembering, like who\'s vegan.',
                                        style: body(15, color: C.muted),
                                      )
                                    : Wrap(
                                        spacing: 8,
                                        runSpacing: 8,
                                        children: [
                                          for (final f in app.facts.take(5)) FactChip(f, onTap: () => forgetFact(context, f)),
                                          if (app.facts.length > 5)
                                            SuggestionChip('See all ${app.facts.length}', onTap: () => showFacts(context)),
                                        ],
                                      ),
                              ),
                              RowTile(
                                title: 'Add something to remember',
                                titleColor: C.cobalt,
                                onTap: () => showModalBottomSheet(
                                  context: context,
                                  isScrollControlled: true,
                                  backgroundColor: C.surface,
                                  builder: (_) => FieldsSheet(
                                    title: 'Remember for good',
                                    note: 'Not secret: I see this in every chat. Wallet addresses, sizes, IDs. Keys and passwords go in Secrets.',
                                    fields: const [('text', 'Like: my BTC wallet is bc1q…', false)],
                                    onSave: (v) async {
                                      final t = v['text'];
                                      if (t == null) throw Exception('Write something to remember.');
                                      await app.remember(t);
                                    },
                                  ),
                                ),
                              ),
                              RowTile(
                                title: 'On my mind',
                                subtitle: '${app.threads.length} recent topics, kept about a month',
                                trailing: chevron,
                                onTap: () => widget.embedded
                                    ? openDesktopMemory(context)
                                    : Navigator.push(context, MaterialPageRoute(builder: (_) => const MemoryScreen())),
                              ),
                              RowTile(
                                title: 'Learn from my messages',
                                subtitle: 'Off means I only remember what you tell me to',
                                trailing: DSwitch(value: app.learn, onChanged: (v) => _save(() => app.set({'learn': v}))),
                              ),
                            ],
                          ),
                          const SectionTitle('When I speak up'),
                          SectionCard(
                            children: [
                              RowTile(
                                title: 'Morning brief',
                                subtitle: 'What\'s still open and new on your feeds',
                                trailing: valueText(brief ?? 'Off'),
                                onTap: () async {
                                  final t = await showTimePicker(
                                    context: context,
                                    initialTime: _parse(brief, const TimeOfDay(hour: 7, minute: 30)),
                                    helpText: 'Brief me at',
                                    cancelText: brief == null ? 'Cancel' : 'Turn off',
                                  );
                                  if (!context.mounted) return;
                                  if (t == null && brief == null) return;
                                  await _save(() => app.set({'morning_brief': t == null ? null : _hm(t)}));
                                },
                              ),
                              RowTile(
                                title: 'Quiet hours',
                                subtitle: 'Only reminders and requests for your OK come through',
                                trailing: valueText(quietFrom == null || quietTo == null ? 'Off' : '$quietFrom to $quietTo'),
                                onTap: () async {
                                  final from = await showTimePicker(
                                    context: context,
                                    initialTime: _parse(quietFrom, const TimeOfDay(hour: 22, minute: 0)),
                                    helpText: 'Quiet from',
                                  );
                                  if (from == null || !context.mounted) return;
                                  final to = await showTimePicker(
                                    context: context,
                                    initialTime: _parse(quietTo, const TimeOfDay(hour: 7, minute: 0)),
                                    helpText: 'Until',
                                  );
                                  if (to == null || !context.mounted) return;
                                  await _save(() => app.set({'quiet_from': _hm(from), 'quiet_to': _hm(to)}));
                                },
                              ),
                            ],
                          ),
                          const EmailSection(),
                          const SecretsSections(),
                          const SectionTitle('Privacy and data'),
                          SectionCard(
                            children: [
                              RowTile(
                                title: 'Pause Duou',
                                subtitle: 'No notifications except reminders and requests for your OK',
                                trailing: DSwitch(value: app.paused, onChanged: (v) => _save(() => app.set({'paused': v}))),
                              ),
                              RowTile(
                                title: 'Download everything I know',
                                titleColor: C.cobalt,
                                onTap: () => _save(() async {
                                  final json = await ai.export();
                                  await SharePlus.instance.share(
                                    ShareParams(
                                      files: [XFile.fromData(utf8.encode(json), mimeType: 'application/json', name: 'duou-export.json')],
                                      fileNameOverrides: const ['duou-export.json'],
                                    ),
                                  );
                                }),
                              ),
                              RowTile(title: 'Delete my account', titleColor: C.danger, onTap: () => _confirmDelete(context)),
                            ],
                          ),
                          const SizedBox(height: 28),
                          Text(
                            'Duou 0.2',
                            textAlign: TextAlign.center,
                            style: body(13, color: C.faint),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _confirmDelete(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: C.surface,
        title: Text('Delete your account?', style: display(22)),
        content: Text(
          'I\'ll forget every fact, topic, chat and reminder, and sign you out. This can\'t be undone. '
          'The raw chat sessions stay in the Claude Console until this Duou\'s owner deletes them there.',
          style: body(15, color: C.body),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Keep it')),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text(
              'Delete',
              style: body(15, weight: FontWeight.w700, color: C.danger),
            ),
          ),
        ],
      ),
    );
    if (ok == true && context.mounted) await _save(ai.deleteAccount);
  }
}

/// My Claude is the owner's own subscription, through Claude Code on the server's machine.
class _BrainChoice extends StatelessWidget {
  const _BrainChoice({required this.value, required this.options, required this.onChanged});
  final String value;
  final List<(String, String)> options;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(3),
    decoration: BoxDecoration(color: C.bg, borderRadius: BorderRadius.circular(12)),
    child: Row(
      children: [
        for (final (v, label) in options)
          Expanded(
            child: GestureDetector(
              onTap: () => onChanged(v),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                height: 34,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: v == value ? C.cobalt : Colors.transparent, borderRadius: BorderRadius.circular(9)),
                child: Text(
                  label,
                  style: body(13, weight: FontWeight.w700, color: v == value ? Colors.white : C.muted),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

/// How much of the owner's Claude subscription is used, from Claude Code on the server. Loads each time it's shown.
class _SubscriptionUsage extends StatefulWidget {
  const _SubscriptionUsage();

  @override
  State<_SubscriptionUsage> createState() => _SubscriptionUsageState();
}

class _SubscriptionUsageState extends State<_SubscriptionUsage> {
  late final _usage = ai.usage();

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: SectionCard(
      children: [
        FutureBuilder(
          future: _usage,
          builder: (context, snap) {
            if (snap.hasError) {
              return RowTile(icon: Icons.error_outline_rounded, title: 'Couldn\'t read your Claude usage', subtitle: '${snap.error}');
            }
            final u = snap.data;
            if (u == null) return const RowTile(icon: Icons.hourglass_empty_rounded, title: 'Checking your Claude usage…');
            return Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final (key, label) in [('session', 'This 5-hour session'), ('week', 'This week')])
                    if (u[key] case {'percent': final num pct, 'resets': final resets})
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(label, style: body(15, weight: FontWeight.w600)),
                                ),
                                Text(
                                  '${pct.round()}%',
                                  style: body(15, weight: FontWeight.w700, color: pct >= 90 ? C.danger : C.ink),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: LinearProgressIndicator(
                                value: (pct / 100).clamp(0, 1).toDouble(),
                                minHeight: 8,
                                backgroundColor: C.bg,
                                color: pct >= 90 ? C.danger : C.cobalt,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text('Resets $resets', style: body(13, color: C.muted)),
                          ],
                        ),
                      ),
                  if (u['session'] == null && u['week'] == null)
                    Text('Claude Code on the server isn\'t logged in to a subscription.', style: body(14, color: C.muted)),
                ],
              ),
            );
          },
        ),
      ],
    ),
  );
}

/// Model spend by brain over the last 30 days, from the server's log of every call.
class _Spend extends StatefulWidget {
  const _Spend();

  @override
  State<_Spend> createState() => _SpendState();
}

class _SpendState extends State<_Spend> {
  late final _spend = ai.spend();

  static String _usd(Object? cents) => '\$${((cents as num? ?? 0) / 100).toStringAsFixed(2)}';

  @override
  Widget build(BuildContext context) => SectionCard(
    children: [
      FutureBuilder(
        future: _spend,
        builder: (context, snap) {
          if (snap.hasError) return RowTile(icon: Icons.error_outline_rounded, title: 'Couldn\'t load spend', subtitle: '${snap.error}');
          final s = snap.data;
          if (s == null) return const RowTile(icon: Icons.hourglass_empty_rounded, title: 'Adding it up…');
          return Column(
            children: [
              RowTile(
                icon: Icons.bolt_rounded,
                title: 'Claude API',
                subtitle: 'Paid from the server\'s API key, chats and background jobs',
                trailing: Text(_usd(s['claude_api']), style: body(16, weight: FontWeight.w700)),
              ),
              RowTile(
                icon: Icons.person_outline_rounded,
                title: 'My Claude',
                subtitle: 'Covered by your subscription; what it would have cost on the API',
                trailing: Text(
                  _usd(s['claude_subscription']),
                  style: body(16, weight: FontWeight.w700, color: C.muted),
                ),
              ),
              if (app.gpt || s['openai'] != null)
                RowTile(
                  icon: Icons.auto_awesome_outlined,
                  title: 'GPT',
                  subtitle: 'At list price; free daily tokens aren\'t subtracted',
                  trailing: Text(_usd(s['openai']), style: body(16, weight: FontWeight.w700)),
                ),
            ],
          );
        },
      ),
    ],
  );
}

/// My Claude's login on the server, from here: Duou gives Claude's sign-in link, you sign in in any browser
/// and paste back the code it shows. No terminal on the server needed.
class _ClaudeLogin extends StatefulWidget {
  const _ClaudeLogin();

  @override
  State<_ClaudeLogin> createState() => _ClaudeLoginState();
}

class _ClaudeLoginState extends State<_ClaudeLogin> {
  late Future<Map<String, dynamic>> _status = ai.claudeLogin();
  bool _busy = false;

  Future<void> _logIn() async {
    setState(() => _busy = true);
    try {
      final url = await ai.startClaudeLogin();
      await openLink(url);
      if (!mounted) return;
      final code = await showDialog<String>(context: context, builder: (_) => _CodeDialog(url));
      if (code == null || code.trim().isEmpty) return;
      final s = ai.finishClaudeLogin(code.trim());
      setState(() => _status = s);
      await s;
      if (mounted) toast(context, 'My Claude is logged in');
    } on Exception catch (e) {
      if (mounted) toast(context, e is ApiError ? e.message : '$e');
      setState(() => _status = ai.claudeLogin());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: SectionCard(
      children: [
        FutureBuilder(
          future: _status,
          builder: (context, snap) {
            final s = snap.data;
            final on = s?['logged_in'] == true;
            final until = DateTime.tryParse('${s?['expires']}')?.toLocal();
            final plan = s?['plan'] is String ? ' (${'${s!['plan']}'[0].toUpperCase()}${'${s['plan']}'.substring(1)})' : '';
            return RowTile(
              icon: on ? Icons.verified_rounded : Icons.login_rounded,
              title: 'My Claude login',
              subtitle: snap.hasError
                  ? 'Couldn\'t check it: ${snap.error}'
                  : s == null
                  ? 'Checking…'
                  : on
                  ? 'Logged in$plan${until == null ? '' : ' until ${until.day} ${_months[until.month - 1]}'}'
                  : 'Not logged in, so My Claude can\'t run',
              trailing: DButton(_busy ? 'One moment' : (on ? 'Log in again' : 'Log in'), onTap: _busy ? null : _logIn),
            );
          },
        ),
      ],
    ),
  );
}

class _CodeDialog extends StatefulWidget {
  const _CodeDialog(this.url);
  final String url;

  @override
  State<_CodeDialog> createState() => _CodeDialogState();
}

class _CodeDialogState extends State<_CodeDialog> {
  final _code = TextEditingController();

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Log in to Claude'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Sign in on the page that just opened, then paste the code Claude shows you here.', style: body(15, color: C.body)),
        const SizedBox(height: 6),
        TextButton(onPressed: () => openLink(widget.url), child: const Text('Open the page again')),
        TextField(
          controller: _code,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Code'),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
      ],
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      TextButton(onPressed: () => Navigator.pop(context, _code.text), child: const Text('Log in')),
    ],
  );
}
