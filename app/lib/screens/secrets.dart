import 'package:material_ui/material_ui.dart';

import '../ai/api.dart';
import '../ai/blocks.dart';
import '../components.dart';
import '../theme.dart';

/// What each kind of secret asks for: (field name the server keeps, label, hidden while typing).
const _forms = {
  'billing': [
    ('name', 'Name on card', false),
    ('number', 'Card number', true),
    ('expiry', 'Expiry, MM/YY', false),
    ('cvc', 'Security code', true),
    ('address', 'Billing address', false),
  ],
  'passwords': [('site', 'Website', false), ('username', 'Username or email', false), ('password', 'Password', true)],
  'addresses': [
    ('name', 'Name on the door', false),
    ('street', 'Street and number', false),
    ('apartment', 'Flat, floor, door code', false),
    ('city', 'City', false),
    ('postcode', 'Postcode', false),
    ('country', 'Country', false),
    ('phone', 'Phone for the courier', false),
    ('notes', 'Notes for the courier', false),
  ],
  'keys': [('value', 'Key or token', true), ('notes', 'What it\'s for', false)],
};

/// Settings → Billing, Passwords, Addresses and API keys. The server keeps them encrypted, and models only ever see
/// placeholders like &passwords.tamo.password&, filled in when a tool runs.
class SecretsSections extends StatefulWidget {
  const SecretsSections({super.key});

  @override
  State<SecretsSections> createState() => _SecretsSectionsState();
}

class _SecretsSectionsState extends State<SecretsSections> {
  late Future<List<Map<String, dynamic>>> _list = ai.secrets();

  void _reload() => setState(() => _list = ai.secrets());

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _list,
    builder: (context, snap) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionTitle('Billing', sub: 'Cards for things you ask me to buy. I never see the numbers.'),
        _card(snap, 'billing', 'Add a card', Icons.credit_card_rounded),
        const SectionTitle('Passwords', sub: 'Logins I can use for you. I never see the passwords themselves.'),
        _card(snap, 'passwords', 'Add a login', Icons.key_rounded),
        const SectionTitle('Addresses', sub: 'Places like home or work, for deliveries and bookings. Kept from me like the rest.'),
        _card(snap, 'addresses', 'Add an address', Icons.home_rounded),
        const SectionTitle('API keys', sub: 'Keys and tokens I can use in commands, like a GitHub token. I never see them.'),
        _card(snap, 'keys', 'Add a key', Icons.vpn_key_rounded),
      ],
    ),
  );

  Widget _card(AsyncSnapshot<List<Map<String, dynamic>>> snap, String kind, String add, IconData icon) => SectionCard(
    children: [
      if (snap.hasError)
        RowTile(icon: Icons.error_outline_rounded, title: 'Couldn\'t load these', subtitle: '${snap.error}')
      else if (snap.data == null)
        const RowTile(icon: Icons.hourglass_empty_rounded, title: 'Loading…')
      else
        for (final s in snap.data!.where((s) => s['kind'] == kind))
          RowTile(
            onTap: () => _edit(kind, '${s['label']}'),
            icon: icon,
            title: '${s['label']}',
            subtitle: '${s['hint'] ?? ''}',
            trailing: IconButton(
              icon: Icon(Icons.delete_outline_rounded, color: C.muted),
              onPressed: () => _delete(kind, '${s['label']}'),
            ),
          ),
      RowTile(title: add, titleColor: C.cobalt, onTap: () => _add(kind, add)),
    ],
  );

  Future<void> _add(String kind, String title) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: C.surface,
      builder: (_) => FieldsSheet(
        title: title,
        fields: [
          (
            'label',
            switch (kind) {
              'billing' => 'Name it, like Visa',
              'addresses' => 'Name it, like Home',
              'keys' => 'Name it, like GitHub',
              _ => 'Name it, like Tamo',
            },
            false,
          ),
          ..._forms[kind]!,
        ],
        onSave: (v) async {
          final label = v.remove('label');
          if (label == null || v.isEmpty) throw Exception('Give it a name and fill in at least one field.');
          await ai.saveSecret(kind, label, v);
        },
      ),
    );
    if (saved == true) _reload();
  }

  /// The app never has the saved values, so every field starts empty and only what's typed changes.
  Future<void> _edit(String kind, String label) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: C.surface,
      builder: (_) => FieldsSheet(
        title: 'Change $label',
        note: 'Fill in only what changed. Anything left empty stays as it is.',
        fields: _forms[kind]!,
        onSave: (v) async {
          if (v.isEmpty) throw Exception('Nothing to change: fill in a field, or close this.');
          await ai.saveSecret(kind, label, v, merge: true);
        },
      ),
    );
    if (saved == true) _reload();
  }

  Future<void> _delete(String kind, String label) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: C.surface,
        title: Text('Delete $label?', style: display(22)),
        content: Text('I won\'t be able to use it any more.', style: body(15, color: C.body)),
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
    if (ok != true) return;
    try {
      await ai.deleteSecret(kind, label);
      _reload();
    } on Exception catch (e) {
      if (mounted) toast(context, '$e');
    }
  }
}

/// A bottom sheet of text fields: (key, hint, hidden while typing). onSave gets the filled-in ones;
/// throwing shows the message in the sheet.
class FieldsSheet extends StatefulWidget {
  const FieldsSheet({super.key, required this.title, required this.fields, required this.onSave, this.note});
  final String title;
  final String? note;
  final List<(String, String, bool)> fields;
  final Future<void> Function(Map<String, String> values) onSave;

  @override
  State<FieldsSheet> createState() => _FieldsSheetState();
}

class _FieldsSheetState extends State<FieldsSheet> {
  late final _c = {for (final (k, _, _) in widget.fields) k: TextEditingController()};
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    for (final c in _c.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    try {
      await widget.onSave({
        for (final e in _c.entries)
          if (e.value.text.trim().isNotEmpty) e.key: e.value.text.trim(),
      });
      if (mounted) Navigator.pop(context, true);
    } on Exception catch (e) {
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  InputDecoration _deco(String hint) => InputDecoration(
    hintText: hint,
    hintStyle: body(15, color: C.muted),
    filled: true,
    fillColor: C.bg,
    contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
  );

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
    child: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.title, style: display(22)),
          if (widget.note case final n?) ...[const SizedBox(height: 6), Text(n, style: body(14, color: C.muted))],
          for (final (i, (k, hint, hidden)) in widget.fields.indexed) ...[
            SizedBox(height: i == 0 ? 14 : 10),
            TextField(
              controller: _c[k],
              autofocus: i == 0,
              obscureText: hidden,
              enableSuggestions: !hidden,
              autocorrect: false,
              style: body(16, weight: FontWeight.w500),
              decoration: _deco(hint),
            ),
          ],
          if (_error case final e?) ...[
            const SizedBox(height: 12),
            Text(
              e,
              style: body(15, weight: FontWeight.w600, color: C.danger),
            ),
          ],
          const SizedBox(height: 18),
          DButton(_busy ? 'One moment' : 'Save', kind: ActionKind.needsYou, expand: true, onTap: _busy ? null : _save),
        ],
      ),
    ),
  );
}
