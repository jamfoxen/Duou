import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'phone.dart';
import 'ai/api.dart';
import 'ai/blocks.dart';
import 'paste.dart';
import 'state.dart';
import 'theme.dart';

// ---------- Buttons and chips ----------

class DButton extends StatelessWidget {
  const DButton(this.label, {super.key, this.kind = ActionKind.primary, this.onTap, this.expand = false});
  final String label;
  final ActionKind kind;
  final VoidCallback? onTap;
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final (bg, fg) = switch (kind) {
      ActionKind.primary => (C.cobalt, Colors.white),
      ActionKind.needsYou => (C.yellow, C.navy),
      ActionKind.secondary => (C.mist, C.cobalt),
    };
    return Material(
      color: bg,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: 44,
          width: expand ? double.infinity : null,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 18),
          child: Text(label, style: body(15, weight: FontWeight.w700, color: fg)),
        ),
      ),
    );
  }
}

class Tappable extends StatelessWidget {
  const Tappable({super.key, required this.child, this.onTap, this.radius = 20, this.color = Colors.transparent});
  final Widget child;
  final VoidCallback? onTap;
  final double radius;
  final Color color;

  @override
  Widget build(BuildContext context) => Material(
        color: color,
        borderRadius: BorderRadius.circular(radius),
        clipBehavior: Clip.antiAlias,
        child: InkWell(onTap: onTap, child: child),
      );
}

class FactChip extends StatelessWidget {
  const FactChip(this.text, {super.key, this.onTap});
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Tappable(
        color: C.paleYellow,
        radius: 14,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Text(text, style: body(14, weight: FontWeight.w600)),
        ),
      );
}

class SuggestionChip extends StatelessWidget {
  const SuggestionChip(this.text, {super.key, this.onTap});
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: C.surface,
        shape: StadiumBorder(side: BorderSide(color: C.track.withValues(alpha: 0.8), width: 1.5)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            child: Text(text, style: body(14, weight: FontWeight.w600, color: C.cobalt, height: 1.25)),
          ),
        ),
      );
}

class RecallChip extends StatelessWidget {
  const RecallChip(this.text, {super.key, this.onTap});
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: C.surface,
        shape: StadiumBorder(side: BorderSide(color: C.track, width: 1.5)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 12, 6),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.history_rounded, size: 15, color: C.cobalt),
              const SizedBox(width: 6),
              Flexible(child: Text(text, style: body(13, weight: FontWeight.w600))),
            ]),
          ),
        ),
      );
}

class LearnedChip extends StatefulWidget {
  const LearnedChip(this.fact, {super.key});
  final String fact;

  @override
  State<LearnedChip> createState() => _LearnedChipState();
}

class _LearnedChipState extends State<LearnedChip> {
  bool _undone = false;

  @override
  Widget build(BuildContext context) {
    final undo = C.night ? C.yellow : C.cobalt; // cobalt is too dim on the dark yellow chip
    return AnimatedSize(
        duration: const Duration(milliseconds: 200),
        alignment: Alignment.centerLeft,
        child: Container(
          constraints: const BoxConstraints(maxWidth: 460), // a long fact wraps instead of running across the chat
          padding: const EdgeInsets.fromLTRB(10, 6, 12, 6),
          decoration: BoxDecoration(
            color: _undone ? C.mist : C.needsChip,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.auto_awesome_rounded, size: 14, color: _undone ? C.muted : C.ink),
            const SizedBox(width: 6),
            Flexible(
              child: Text(_undone ? 'Forgotten' : 'I\'ll remember: ${widget.fact}',
                  style: body(13, weight: FontWeight.w600, color: _undone ? C.muted : C.ink)),
            ),
            if (!_undone) ...[
              const SizedBox(width: 8),
              GestureDetector(
                onTap: () {
                  app.forget(widget.fact).ignore();
                  setState(() => _undone = true);
                },
                child: Text('Undo',
                    style: body(13, weight: FontWeight.w700, color: undo)
                        .copyWith(decoration: TextDecoration.underline, decorationColor: undo)),
              ),
            ],
          ]),
        ),
      );
  }
}

// ---------- Work trail ----------

class WorkTrail extends StatefulWidget {
  const WorkTrail({super.key, required this.live, required this.label, this.steps = const [], this.code});
  final bool live;
  final String label;
  final List<StepData> steps;
  final String? code;

  @override
  State<WorkTrail> createState() => _WorkTrailState();
}

class _WorkTrailState extends State<WorkTrail> with SingleTickerProviderStateMixin {
  // Spins only while live: a finished trail's controller would otherwise ask for a frame forever, one per past turn.
  late final _spin = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));
  final _started = DateTime.now();
  Timer? _tick;
  bool _open = false;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(WorkTrail old) {
    super.didUpdateWidget(old);
    _sync();
  }

  void _sync() {
    if (widget.live) {
      if (!_spin.isAnimating) _spin.repeat();
      _tick ??= Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
    } else {
      _spin.stop();
      _tick?.cancel();
      _tick = null;
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final secs = DateTime.now().difference(_started).inSeconds;
    final canOpen = !widget.live && (widget.steps.isNotEmpty || widget.code != null);
    final pill = AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      padding: const EdgeInsets.fromLTRB(10, 6, 12, 6),
      decoration: BoxDecoration(color: widget.live ? C.cobalt : C.mist, borderRadius: BorderRadius.circular(14)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        widget.live
            ? RotationTransition(
                turns: _spin, child: const Icon(Icons.auto_awesome_rounded, size: 14, color: Colors.white))
            : Icon(Icons.auto_awesome_rounded, size: 14, color: C.cobalt),
        const SizedBox(width: 6),
        Flexible(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            child: Text(
              widget.live ? '${widget.label}, ${secs ~/ 60}:${(secs % 60).toString().padLeft(2, '0')}' : widget.label,
              key: ValueKey(widget.label + widget.live.toString()),
              style: body(13, weight: FontWeight.w600, color: widget.live ? Colors.white : C.muted),
            ),
          ),
        ),
        if (canOpen) ...[
          const SizedBox(width: 2),
          AnimatedRotation(
            turns: _open ? 0.5 : 0,
            duration: const Duration(milliseconds: 200),
            child: Icon(Icons.expand_more_rounded, size: 18, color: C.muted),
          ),
        ],
      ]),
    );
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      GestureDetector(onTap: canOpen ? () => setState(() => _open = !_open) : null, child: pill),
      AnimatedSize(
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topLeft,
        child: !_open
            ? SizedBox(width: double.infinity)
            : Padding(
                padding: EdgeInsets.only(top: 10),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  if (widget.steps.isNotEmpty) CardBox(child: StepList(widget.steps)),
                  if (widget.code != null) ...[
                    SizedBox(height: 8),
                    CodeBox('What I ran', widget.code!),
                  ],
                ]),
              ),
      ),
    ]);
  }
}

// ---------- Containers ----------

class CardBox extends StatelessWidget {
  const CardBox({super.key, required this.child, this.color, this.padding = const EdgeInsets.all(16)});
  final Widget child;
  final Color? color;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => Container(
        padding: padding,
        decoration: BoxDecoration(color: color ?? C.bg, borderRadius: BorderRadius.circular(20)),
        child: child,
      );
}

/// White grouped list like the settings sections, with hairline dividers.
class SectionCard extends StatelessWidget {
  const SectionCard({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Material(
        // Its own Material, so hover and tap highlights stay inside the rounded corners.
        color: C.surface,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: Column(children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) Divider(height: 1, thickness: 1, indent: 16, endIndent: 16, color: C.bg),
            children[i],
          ],
        ]),
      );
}

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.title, {super.key, this.sub});
  final String title;
  final String? sub;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 28, 4, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: display(24)),
          if (sub != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text(sub!, style: body(14, color: C.muted))),
        ]),
      );
}

// ---------- Steps ----------

class StepList extends StatelessWidget {
  const StepList(this.steps, {super.key});
  final List<StepData> steps;

  @override
  Widget build(BuildContext context) => Column(children: [
        for (var i = 0; i < steps.length; i++) _StepRow(steps[i], last: i == steps.length - 1),
      ]);
}

class _StepRow extends StatelessWidget {
  const _StepRow(this.s, {required this.last});
  final StepData s;
  final bool last;

  Widget _marker() => switch (s.kind) {
        StepKind.start => _dot(14, C.yellow, border: C.ink),
        StepKind.stop => _dot(13, C.surface, border: C.cobalt),
        StepKind.end => _dot(12, C.ink),
        StepKind.waiting => _dot(13, C.surface, border: C.track),
        StepKind.done => Icon(Icons.check_circle_rounded, size: 18, color: C.cobalt),
        StepKind.current => SizedBox(
            width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2.4, color: C.cobalt)),
        StepKind.transit => Container(
            width: 20,
            height: 20,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: C.cobalt, borderRadius: BorderRadius.circular(6)),
            child: Text(s.line ?? '', style: body(12, weight: FontWeight.w700, color: Colors.white, height: 1)),
          ),
      };

  static Widget _dot(double size, Color fill, {Color? border}) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: fill,
          shape: BoxShape.circle,
          border: border == null ? null : Border.all(color: border, width: 2.4),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final faded = s.kind == StepKind.waiting;
    return IntrinsicHeight(
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SizedBox(
          width: 46,
          child: Text(s.time, style: body(14, weight: FontWeight.w700, color: faded ? C.chevron : C.ink)),
        ),
        SizedBox(
          width: 26,
          child: Column(children: [
            SizedBox(height: 20, child: Center(child: _marker())),
            if (!last)
              Expanded(
                child: Container(width: 2.5, margin: const EdgeInsets.symmetric(vertical: 2), color: C.track),
              ),
          ]),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Padding(
            padding: EdgeInsets.only(bottom: last ? 0 : 14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(s.title,
                  style: body(15,
                      weight: FontWeight.w700,
                      color: faded ? C.chevron : (s.kind == StepKind.current ? C.cobalt : C.ink))),
              if (s.detail != null) Text(s.detail!, style: body(13, color: faded ? C.chevron : C.muted)),
            ]),
          ),
        ),
      ]),
    );
  }
}

// ---------- Rows ----------

IconData rowIcon(RowIcon i) => switch (i) {
      RowIcon.place => Icons.place_outlined,
      RowIcon.calendar => Icons.calendar_today_outlined,
      RowIcon.clock => Icons.schedule_rounded,
      RowIcon.mail => Icons.mail_outline_rounded,
      RowIcon.file => Icons.description_outlined,
      RowIcon.pc => Icons.desktop_windows_outlined,
      RowIcon.bus => Icons.directions_bus_outlined,
      RowIcon.star => Icons.auto_awesome_rounded,
    };

class RowTile extends StatelessWidget {
  const RowTile({super.key, this.icon, required this.title, this.subtitle, this.trailing, this.onTap, this.titleColor});
  final IconData? icon;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final Color? titleColor;

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(children: [
            if (icon != null) ...[
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(color: C.mist, borderRadius: BorderRadius.circular(13)),
                child: Icon(icon, size: 20, color: C.cobalt),
              ),
              SizedBox(width: 14),
            ],
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title, style: body(16, weight: FontWeight.w600, color: titleColor ?? C.ink)),
                if (subtitle != null) Text(subtitle!, style: body(14, color: C.muted)),
              ]),
            ),
            if (trailing != null) ...[SizedBox(width: 10), trailing!],
          ]),
        ),
      );
}

Icon get chevron => Icon(Icons.chevron_right_rounded, color: C.chevron);

Text valueText(String v) => Text(v, style: body(16, weight: FontWeight.w700, color: C.cobalt));

// ---------- Data blocks ----------

class DateTile extends StatelessWidget {
  const DateTile(this.month, this.day, {super.key});
  final String month, day;

  @override
  Widget build(BuildContext context) => Container(
        width: 64,
        height: 72,
        decoration: BoxDecoration(color: C.cobalt, borderRadius: BorderRadius.circular(16)),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Text(month, style: body(13, weight: FontWeight.w700, color: C.rail, height: 1.1)),
          Text(day, style: display(30, color: Colors.white, height: 1.05)),
        ]),
      );
}

class GradeTable extends StatelessWidget {
  const GradeTable(this.title, this.rows, {super.key});
  final String title;
  final List<GradeRow> rows;

  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: Container(
          color: C.bg,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
              child: Text(title, style: body(13, weight: FontWeight.w700, color: C.muted)),
            ),
            for (final r in rows)
              Container(
                color: r.isNew ? C.paleYellow : null,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                // Label and values share the width and wrap, so long text never squeezes a column to one letter.
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Expanded(flex: 2, child: Text(r.subject, style: body(15, weight: FontWeight.w700))),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 3,
                    child: Text(r.marks, style: body(14, weight: FontWeight.w500, color: r.isNew ? C.ink : C.muted)),
                  ),
                  if (r.isNew) Text('  new', style: body(12, weight: FontWeight.w700, color: C.amberText)),
                  if (r.average.isNotEmpty)
                    Container(
                      constraints: const BoxConstraints(maxWidth: 120),
                      padding: const EdgeInsets.only(left: 10),
                      child: Text(r.average, style: body(15, weight: FontWeight.w700, color: C.cobalt)),
                    ),
                ]),
              ),
            const SizedBox(height: 6),
          ]),
        ),
      );
}

class CodeBox extends StatelessWidget {
  const CodeBox(this.title, this.code, {super.key});
  final String title, code;

  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
        decoration: BoxDecoration(color: C.navy, borderRadius: BorderRadius.circular(14)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: body(12, weight: FontWeight.w700, color: C.faint)),
          const SizedBox(height: 5),
          SingleChildScrollView(scrollDirection: Axis.horizontal, child: Text(code, style: mono)),
        ]),
      );
}

class StatCard extends StatelessWidget {
  const StatCard(this.label, this.value, this.note, {super.key});
  final String label, value, note;

  @override
  Widget build(BuildContext context) => CardBox(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: body(14, weight: FontWeight.w600, color: C.muted)),
          Text(value, style: display(44, height: 1.15)),
          Text(note, style: body(14, weight: FontWeight.w700, color: C.cobalt)),
        ]),
      );
}

class ApprovalCard extends StatefulWidget {
  const ApprovalCard(this.data, {super.key, this.onDecide, this.noText = 'Left it as it was'});
  final ApprovalBlock data;

  /// Called with the choice, e.g. to tell the server. Local-only when null.
  final ValueChanged<bool>? onDecide;
  final String noText;

  @override
  State<ApprovalCard> createState() => _ApprovalCardState();
}

class _ApprovalCardState extends State<ApprovalCard> {
  String? _result;

  void _decide(bool yes) {
    widget.onDecide?.call(yes);
    setState(() => _result = yes ? widget.data.doneText : widget.noText);
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.data;
    return AnimatedSize(
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: _result != null
          ? CardBox(
              color: C.mist,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(children: [
                Icon(Icons.check_circle_rounded, color: C.cobalt, size: 20),
                const SizedBox(width: 10),
                Expanded(child: Text(_result!, style: body(15, weight: FontWeight.w700))),
              ]),
            )
          : Container(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
              decoration: BoxDecoration(
                color: C.surface,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: C.yellow, width: 2),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Container(width: 8, height: 8, decoration: const BoxDecoration(color: C.amberDot, shape: BoxShape.circle)),
                  const SizedBox(width: 6),
                  Text('Needs your OK', style: body(12, weight: FontWeight.w700, color: C.amberText)),
                ]),
                const SizedBox(height: 10),
                Text(d.title, style: body(16, weight: FontWeight.w700)),
                const SizedBox(height: 10),
                CardBox(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: SizedBox(width: double.infinity, child: Text(d.detail, style: body(14))),
                ),
                const SizedBox(height: 12),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  DButton(d.yes, kind: ActionKind.needsYou, onTap: () => _decide(true)),
                  DButton(d.no, kind: ActionKind.secondary, onTap: () => _decide(false)),
                ]),
              ]),
            ),
    );
  }
}

class AttachmentTile extends StatelessWidget {
  const AttachmentTile(this.name, this.meta, {super.key, this.photo = false, this.onRemove});
  final String name, meta;
  final bool photo;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.fromLTRB(7, 7, 12, 7),
        decoration: BoxDecoration(color: C.bg, borderRadius: BorderRadius.circular(14)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              color: photo ? null : C.cobalt,
              gradient: photo ? const LinearGradient(colors: [Color(0xFFFFB38A), Color(0xFFE8618C)]) : null,
            ),
            child: photo ? null : const Icon(Icons.description_outlined, color: Colors.white, size: 20),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(name, style: body(14, weight: FontWeight.w700), overflow: TextOverflow.ellipsis),
              Text(meta, style: body(12, color: C.muted)),
            ]),
          ),
          if (onRemove != null) ...[
            const SizedBox(width: 6),
            GestureDetector(onTap: onRemove, child: Icon(Icons.close_rounded, size: 18, color: C.muted)),
          ],
        ]),
      );
}

class SourcePill extends StatelessWidget {
  const SourcePill(this.letter, this.name, this.meta, {super.key});
  final String letter, name, meta;

  @override
  Widget build(BuildContext context) {
    final url = sourceUrl(name, meta);
    final pill = Container(
        padding: const EdgeInsets.fromLTRB(5, 5, 10, 5),
        decoration: BoxDecoration(color: C.bg, borderRadius: BorderRadius.circular(12)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          CircleAvatar(
            radius: 10,
            backgroundColor: C.navy,
            child: Text(letter, style: body(11, weight: FontWeight.w700, color: Colors.white, height: 1)),
          ),
          const SizedBox(width: 7),
          // Long source names or links shrink to one line instead of overflowing the answer.
          Flexible(child: Text(name, style: body(12, weight: FontWeight.w700), maxLines: 1, overflow: TextOverflow.ellipsis)),
          const SizedBox(width: 6),
          Flexible(child: Text(meta, style: body(12, color: C.muted), maxLines: 1, overflow: TextOverflow.ellipsis)),
        ]),
      );
    if (url == null) return pill;
    return Tooltip(
      message: url,
      child: MouseRegion(cursor: SystemMouseCursors.click, child: GestureDetector(onTap: () => openLink(url), child: pill)),
    );
  }
}

class DSwitch extends StatelessWidget {
  const DSwitch({super.key, required this.value, required this.onChanged});
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: () => onChanged(!value),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          width: 50,
          height: 30,
          padding: const EdgeInsets.all(3),
          alignment: value ? Alignment.centerRight : Alignment.centerLeft,
          decoration: BoxDecoration(color: value ? C.cobalt : C.track, borderRadius: BorderRadius.circular(15)),
          child: Container(width: 24, height: 24, decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle)),
        ),
      );
}

class PermissionChoice extends StatelessWidget {
  const PermissionChoice({super.key, required this.value, required this.onChanged});
  final Permission value;
  final ValueChanged<Permission> onChanged;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(color: C.bg, borderRadius: BorderRadius.circular(12)),
        child: Row(children: [
          for (final (p, label, bg, fg) in [
            (Permission.justDoIt, 'Just do it', C.cobalt, Colors.white),
            (Permission.askFirst, 'Ask first', C.yellow, C.navy),
            (Permission.never, 'Never', C.navy, Colors.white),
          ])
            Expanded(
              child: GestureDetector(
                onTap: () => onChanged(p),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  height: 34,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: p == value ? bg : Colors.transparent, borderRadius: BorderRadius.circular(9)),
                  child: Text(label, style: body(13, weight: FontWeight.w700, color: p == value ? fg : C.muted)),
                ),
              ),
            ),
        ]),
      );
}

class ThreadCard extends StatelessWidget {
  const ThreadCard(this.t, {super.key, this.onKeep, this.onDone, this.onTap, this.onLongPress});
  final MemoryThread t;
  final VoidCallback? onKeep, onDone, onTap, onLongPress;

  @override
  Widget build(BuildContext context) {
    final fading = t.status == ThreadStatus.fading;
    return Material(
      color: fading ? C.surface.withValues(alpha: 0.6) : C.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: fading ? BorderSide(color: C.track, width: 1.5) : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(t.title, style: display(19, color: fading ? C.faint : C.ink))),
              Text(t.when, style: body(13, weight: FontWeight.w500, color: fading ? C.chevron : C.faint)),
            ]),
            const SizedBox(height: 6),
            Text(t.summary, style: body(14, color: fading ? C.faint : C.body)),
            const SizedBox(height: 8),
            switch (t.status) {
              ThreadStatus.open => Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Flexible(child: Container(
                  padding: const EdgeInsets.fromLTRB(8, 5, 10, 5),
                  decoration: BoxDecoration(color: C.paleYellow, borderRadius: BorderRadius.circular(10)),
                  child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Container(
                        width: 7,
                        height: 7,
                        margin: const EdgeInsets.only(top: 5),
                        decoration: const BoxDecoration(color: C.amberDot, shape: BoxShape.circle)),
                    const SizedBox(width: 6),
                    Flexible(child: Text(t.note, style: body(12, weight: FontWeight.w700, color: C.amberText))),
                  ]),
                )),
                if (onDone != null) ...[
                  const SizedBox(width: 10),
                  Tooltip(
                    message: 'Mark it done',
                    child: GestureDetector(
                      onTap: onDone,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text('Done',
                            style: body(13, weight: FontWeight.w700, color: C.cobalt)
                                .copyWith(decoration: TextDecoration.underline, decorationColor: C.cobalt)),
                      ),
                    ),
                  ),
                ],
              ]),
              ThreadStatus.wrapped => Row(children: [
                  Icon(Icons.check_rounded, size: 15, color: C.cobalt),
                  const SizedBox(width: 5),
                  Text(t.note, style: body(12, weight: FontWeight.w700, color: C.cobalt)),
                ]),
              ThreadStatus.fading => Row(children: [
                  Expanded(child: Text(t.note, style: body(12, weight: FontWeight.w700, color: C.chevron))),
                  GestureDetector(
                    onTap: onKeep,
                    child: Text('Keep',
                        style: body(13, weight: FontWeight.w700, color: C.cobalt)
                            .copyWith(decoration: TextDecoration.underline, decorationColor: C.cobalt)),
                  ),
                ]),
            },
          ]),
        ),
      ),
    );
  }
}

class Composer extends StatelessWidget {
  const Composer({super.key, required this.controller, required this.onSend, this.onAttach, this.onFiles, this.busy = false, this.focus});
  final TextEditingController controller;
  final VoidCallback onSend;
  final VoidCallback? onAttach;

  /// Photos and files pasted in, or put in by the phone's keyboard.
  final void Function(List<Picked>)? onFiles;
  final bool busy;
  final FocusNode? focus;

  /// Puts [command] in place of the "/word" being typed, ready for the message after it.
  void _pick(String command) {
    final t = controller.text, at = t.lastIndexOf('/');
    final text = '${t.substring(0, at)}$command ';
    controller.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    focus?.requestFocus();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: controller,
        builder: (context, value, bar) {
          final hints = commandHints(value.text);
          return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (hints.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Material(
                  color: C.mist,
                  borderRadius: BorderRadius.circular(20),
                  clipBehavior: Clip.antiAlias,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    for (final c in hints)
                      InkWell(
                        onTap: () => _pick(c),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                          child: Row(children: [
                            Text(c, style: body(15, weight: FontWeight.w700, color: C.cobalt)),
                            const SizedBox(width: 12),
                            Expanded(child: Text(commands[c]!, style: body(14, color: C.faint), overflow: TextOverflow.ellipsis)),
                          ]),
                        ),
                      ),
                  ]),
                ),
              ),
            bar!,
          ]);
        },
        child: _bar(),
      );

  Widget _bar() => Row(children: [
        if (onAttach != null) ...[
          Material(
            color: C.mist,
            shape: const CircleBorder(),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: onAttach,
              child: SizedBox(width: 48, height: 48, child: Icon(Icons.add_rounded, color: C.cobalt, size: 26)),
            ),
          ),
          const SizedBox(width: 10),
        ],
        Expanded(
          child: Container(
            constraints: const BoxConstraints(minHeight: 54),
            padding: const EdgeInsets.fromLTRB(18, 5, 5, 5),
            decoration: BoxDecoration(color: C.mist, borderRadius: BorderRadius.circular(27)),
            child: Row(children: [
              Expanded(
                child: _pasting(TextField(
                  controller: controller,
                  focusNode: focus,
                  contentInsertionConfiguration: onFiles == null
                      ? null
                      : ContentInsertionConfiguration(
                          allowedMimeTypes: const ['image/png', 'image/jpeg', 'image/webp', 'image/gif'],
                          onContentInserted: (c) {
                            if (insertedFile(c) case final p?) onFiles!([p]);
                          },
                        ),
                  minLines: 1,
                  maxLines: 4,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => onSend(),
                  style: body(16, weight: FontWeight.w500),
                  decoration: InputDecoration(
                    isCollapsed: true,
                    border: InputBorder.none,
                    hintText: 'Reply to Duou',
                    hintStyle: body(16, weight: FontWeight.w500, color: C.placeholder),
                  ),
                )),
              ),
              const SizedBox(width: 8),
              Material(
                color: busy ? C.rail : C.cobalt,
                shape: const CircleBorder(),
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: busy
                      ? null
                      : () {
                          FocusManager.instance.primaryFocus?.unfocus(); // the keyboard goes away, like a sent message
                          onSend();
                        },
                  child: const SizedBox(
                      width: 44, height: 44, child: Icon(Icons.auto_awesome_rounded, color: Colors.white, size: 20)),
                ),
              ),
            ]),
          ),
        ),
      ]);

  /// On the PC, Ctrl+V with a photo or files copied attaches them; text pastes as usual.
  Widget _pasting(Widget field) => onFiles == null || !Platform.isLinux
      ? field
      : Actions(actions: {PasteTextIntent: _PasteFiles(onFiles!)}, child: field);
}

class _PasteFiles extends ContextAction<PasteTextIntent> {
  _PasteFiles(this.onFiles);
  final void Function(List<Picked>) onFiles;

  @override
  Future<void> invoke(PasteTextIntent intent, [BuildContext? context]) async {
    final text = callingAction; // the field's own paste, for text; only set during this call
    try {
      final files = await clipboardFiles();
      if (files.isEmpty) {
        text?.invoke(intent);
      } else {
        onFiles(files);
      }
    } on IOException catch (e) {
      if (context != null && context.mounted) toast(context, e is FileSystemException ? e.message : 'Couldn\'t paste that: $e');
    }
  }
}

/// Chat commands, read at the start of a message (the server reads them the same way).
const commands = {
  '/temp': 'Temporary chat: nothing is kept once you close it',
  '/computer': 'Do it on your PC, with Duou using the screen',
};
final _command = RegExp(r'\s*/\w+(?=\s|$)');

/// A message with its leading commands ("/temp /computer ..."), if it has any, picked out in [color] and bolder.
TextSpan? commandSpan(String text, TextStyle style, Color color) {
  final spans = <TextSpan>[];
  var at = 0;
  for (Match? m; (m = _command.matchAsPrefix(text, at)) != null && commands.containsKey(m![0]!.trim().toLowerCase()); at = m.end) {
    spans.add(TextSpan(text: m[0], style: TextStyle(color: color, fontWeight: FontWeight.w700)));
  }
  if (spans.isEmpty) return null;
  return TextSpan(style: style, children: [...spans, TextSpan(text: text.substring(at))]);
}

/// The commands that fit what's being typed: a "/word" at the start, or after other commands, with nothing after it yet.
List<String> commandHints(String text) {
  final m = RegExp(r'^((?:\s*/\w+\s+)*)\s*(/\w*)$').firstMatch(text);
  if (m == null) return const [];
  final before = m[1]!.trim().toLowerCase().split(RegExp(r'\s+')).where((c) => c.isNotEmpty).toSet();
  if (!before.every(commands.containsKey)) return const [];
  final typed = m[2]!.toLowerCase();
  return [for (final c in commands.keys) if (c.startsWith(typed) && !before.contains(c)) c];
}

/// The composer's text: a command shows as one while it's typed.
class CommandController extends TextEditingController {
  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) =>
      commandSpan(text, style ?? const TextStyle(), C.cobalt) ?? super.buildTextSpan(context: context, style: style, withComposing: withComposing);
}
