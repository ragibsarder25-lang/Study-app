import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:sqflite/sqflite.dart';
import 'core.dart';
import 'jobs_page.dart';
import 'nest.dart';
import 'plan_ui.dart';
import 'planner.dart';
import 'timer_page.dart';

export 'progress_page.dart';

// ───────────────────────── Today ─────────────────────────
class Dashboard extends StatefulWidget {
  final VoidCallback onChanged;
  const Dashboard({super.key, required this.onChanged});
  @override
  State<Dashboard> createState() => _DashboardState();
}

class _DashboardState extends State<Dashboard> {
  List<Map<String, dynamic>> revisions = [], newTopics = [], upcoming = [], friday = [], jobDates = [], practice = [];
  Map<int, int> studyR = {};
  Map<int, TopicInsight> insights = {};
  Map<int, Merged> merged = {};
  int pendingRate = 0, backlog = 0, dueTotal = 0, capLeft = 0;
  bool overCap = false, showAll = false;
  List<ActiveTimer> active = [];
  Stats stats = Stats();
  Timer? tick;
  bool loading = false;
  String _loadedDay = '';

  @override
  void initState() {
    super.initState();
    load();
    tick = Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
  }

  @override
  void dispose() {
    tick?.cancel();
    super.dispose();
  }

  Future<void> _onTick() async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    final now = DateTime.now();
    final finished = active.any((a) => a.running && a.leftMs() <= 0);
    // A revision is due for the whole calendar day, so reload when the day changes (midnight).
    final newDay = _loadedDay.isNotEmpty && _loadedDay != dayKey(now);
    if (finished) {
      await TimerStore.sweep();
      await load();
    } else if (newDay) {
      await load();
    } else {
      setState(() {});
    }
  }

  Future<void> load() async {
    if (loading) return;
    loading = true;
    try {
      final now = DateTime.now();
      _loadedDay = dayKey(now);
      // Due for the whole day: a revision set for 9 PM tomorrow shows from 12:00 AM tomorrow.
      final nowS = DateTime(now.year, now.month, now.day + 1).toIso8601String();
      const base = "SELECT t.*, s.name subject, (SELECT p.title FROM topics p WHERE p.id=t.parentId) parentTitle "
          "FROM topics t JOIN subjects s ON s.id=t.subjectId";
      revisions = await AppDb.db.rawQuery(
          "$base WHERE t.nextRevision IS NOT NULL AND t.nextRevision < ? AND COALESCE(t.daily,0)=0 AND COALESCE(t.finished,0)=0 ORDER BY t.nextRevision",
          [nowS]);
      practice = await AppDb.db.rawQuery(
          "$base WHERE t.nextRevision IS NOT NULL AND t.nextRevision < ? AND COALESCE(t.daily,0)=1 AND COALESCE(t.finished,0)=0 ORDER BY s.name, t.title",
          [nowS]);
      pendingRate = (await Plan.pending()).length;
      newTopics = await AppDb.db.rawQuery("$base WHERE t.completedAt IS NULL AND NOT ${Nest.emptyHolder} ORDER BY COALESCE(t.priority,2), t.createdAt");
      upcoming = await AppDb.db.rawQuery("$base WHERE t.nextRevision IS NOT NULL AND t.nextRevision >= ? ORDER BY t.nextRevision LIMIT 3", [nowS]);
      final rated = await Plan.latestRatings();
      studyR = await Plan.studyRatings();
      insights = await Plan.insights();
      merged = Nest.summarize(await AppDb.db.query('topics'), rated);
      int level(Map<String, dynamic> t) => merged[t['id'] as int]?.priority ?? 2;
      double prio(Map<String, dynamic> t) => insights[t['id'] as int]?.priority ?? 0;
      // Friday = review of the previous 6 days (everything studied or revised since last Saturday), hardest first.
      friday = (now.weekday == DateTime.friday && Prefs.fridayReview)
          ? await AppDb.db.rawQuery(
              "$base WHERE t.completedAt IS NOT NULL AND COALESCE(t.finished,0)=0 AND COALESCE(t.folded,0)=0 "
              "AND NOT (COALESCE(t.daily,0)=1 AND COALESCE(t.noreview,0)=1) "
              "AND t.id IN (SELECT topicId FROM sessions WHERE completed=1 AND kind IN ('new','revision') "
              "AND substr(startedAt,1,10)>=? AND substr(startedAt,1,10)<?) "
              "AND t.id NOT IN (SELECT topicId FROM sessions WHERE kind='friday' AND completed=1 AND substr(startedAt,1,10)=?) "
              "ORDER BY s.name, t.title",
              [dayKey(DateTime(now.year, now.month, now.day - 6)), dayKey(now), dayKey(now)])
          : [];
      friday = [
        for (final t in friday) <String, dynamic>{...t, 'rating': rated[t['id'] as int]}
      ]..sort((a, b) {
          final c = ((a['rating'] as int?) ?? 3).compareTo((b['rating'] as int?) ?? 3);
          return c != 0 ? c : '${a['subject']}${a['title']}'.compareTo('${b['subject']}${b['title']}');
        });
      try {
        await JobDb.ensure();
        jobDates = await AppDb.db.rawQuery(
            "SELECT * FROM job_applications WHERE deadline IS NOT NULL AND deadline >= ? AND status NOT IN ('Selected','Rejected') ORDER BY deadline LIMIT 5",
            [dayKey(now)]);
      } catch (_) {
        jobDates = [];
      }
      final a = await Future.wait([TimerStore.get('long'), TimerStore.get('short')]);
      active = a.whereType<ActiveTimer>().toList();
      // A topic with a running/paused timer lives only in "In progress"; cancelling returns it to its list.
      bool busy(Map<String, dynamic> t, String kind) => active.any((x) => x.topicId == t['id'] && x.kind == kind);
      revisions = revisions.where((t) => !busy(t, 'revision')).toList();
      practice = practice.where((t) => !busy(t, 'revision')).toList();
      newTopics = newTopics.where((t) => !busy(t, 'new')).toList();
      friday = friday.where((t) => !busy(t, 'friday')).toList();
      // Your priority first (High, Medium, Low), then longest overdue and repeatedly hard (see Plan.priority).
      revisions.sort((a, b) {
        final l = level(a).compareTo(level(b));
        if (l != 0) return l;
        final c = prio(b).compareTo(prio(a));
        return c != 0 ? c : '${a['nextRevision']}'.compareTo('${b['nextRevision']}');
      });
      // Number-based daily capacity: today's list holds at most Plan.dailyCap revisions, counting those already done.
      final doneToday = Sqflite.firstIntValue(await AppDb.db.rawQuery(
              "SELECT COUNT(*) FROM sessions WHERE completed=1 AND kind='revision' AND substr(startedAt,1,10)=?",
              [dayKey(now)])) ??
          0;
      capLeft = math.max(0, Plan.dailyCap - doneToday);
      dueTotal = revisions.length + practice.length;
      overCap = revisions.length > capLeft;
      final allDue = revisions;
      revisions = showAll ? allDue : allDue.take(capLeft).toList();
      backlog = allDue.length - revisions.length;
      stats = await Stats.load();
    } finally {
      loading = false;
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final isFriday = DateTime.now().weekday == DateTime.friday && Prefs.fridayReview;
    return RefreshIndicator(
      onRefresh: load,
      child: ListView(physics: const AlwaysScrollableScrollPhysics(), padding: const EdgeInsets.all(20), children: [
        _hero(),
        const SizedBox(height: 22),
        if (pendingRate > 0) ...[_rateBanner(), const SizedBox(height: 14)],
        if (active.isNotEmpty) ...[_activeSection(), const SizedBox(height: 14)],
        if (upcoming.isNotEmpty) ...[_upcomingSection(), const SizedBox(height: 14)],
        if (jobDates.isNotEmpty) ...[_jobDatesSection(), const SizedBox(height: 14)],
        if (isFriday)
          _section('Friday review · last 6 days', friday, 'friday', 'Nothing studied in the last 6 days, or all reviewed. Great work!')
        else ...[
          _section('Revision', revisions, 'revision',
              backlog > 0 ? 'Daily limit of ${Plan.dailyCap} reached.' : 'No revisions due.'),
          if (overCap) _backlogTile(),
          const SizedBox(height: 14),
          if (practice.isNotEmpty) ...[
            _section('Everyday practice', practice, 'revision', ''),
            const SizedBox(height: 14),
          ],
          _section('New study', newTopics, 'new', 'No new topics. Add one from Subjects.'),
        ],
        const SizedBox(height: 20),
      ]),
    );
  }

  Widget _hero() {
    final h = DateTime.now().hour;
    final greet = h < 12 ? 'Good morning' : (h < 18 ? 'Good afternoon' : 'Good evening');
    return Container(
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(28),
        gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [C.violet, C.blue, C.cyan]),
        boxShadow: [BoxShadow(color: C.violet.withOpacity(0.35), blurRadius: 30, offset: const Offset(0, 12))],
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(greet, style: const TextStyle(fontSize: 26, fontWeight: FontWeight.bold, color: Colors.white)),
        const SizedBox(height: 4),
        Text(DateFormat('EEEE, MMM d').format(DateTime.now()), style: const TextStyle(color: Colors.white70)),
        const SizedBox(height: 22),
        Row(children: [
          _pill(Icons.local_fire_department, '${stats.streak}', 'day streak'),
          const SizedBox(width: 10),
          _pill(Icons.timer_outlined, fmtMin(stats.todayMin), 'today'),
          const SizedBox(width: 10),
          _pill(Icons.event_repeat, '${(DateTime.now().weekday == DateTime.friday && Prefs.fridayReview) ? friday.length : dueTotal}', 'due'),
        ]),
      ]),
    );
  }  Widget _pill(IconData icon, String value, String label) => Expanded(
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 10),
          decoration: BoxDecoration(color: Colors.black.withOpacity(0.22), borderRadius: BorderRadius.circular(16)),
          child: Column(children: [
            Icon(icon, color: Colors.white, size: 20),
            const SizedBox(height: 6),
            Text(value, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: Colors.white)),
            Text(label, style: const TextStyle(fontSize: 11, color: Colors.white70)),
          ]),
        ),
      );

  Widget _heading(String title, int count) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Row(children: [
          Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
            decoration: BoxDecoration(color: Colors.white.withOpacity(0.08), borderRadius: BorderRadius.circular(10)),
            child: Text('$count', style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
        ]),
      );

  Widget _rateBanner() => Panel(
        onTap: () async {
          final p = await Plan.pending();
          if (p.isEmpty || !mounted) return;
          await rateSession(context, p.first['id'] as int, '${p.first['title']}', '${p.first['kind']}');
          await load();
          widget.onChanged();
        },
        child: Row(children: [
          const IconBadge(Icons.star_outline_rounded, C.orange),
          const SizedBox(width: 14),
          Expanded(
            child: Text('$pendingRate session${pendingRate == 1 ? '' : 's'} to rate',
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          ),
          const Text('Rate', style: TextStyle(color: C.orange, fontWeight: FontWeight.w700)),
        ]),
      );

  // Row under the Revision list that reveals revisions beyond the daily limit.
  Widget _backlogTile() => Panel(
        onTap: () {
          setState(() => showAll = !showAll);
          load();
        },
        child: Row(children: [
          const IconBadge(Icons.layers_outlined, C.cyan),
          const SizedBox(width: 14),
          Expanded(
            child: Text(
                showAll
                    ? 'Showing all due revisions (limit ${Plan.dailyCap}/day)'
                    : '$backlog more due beyond today\'s limit of ${Plan.dailyCap}',
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
          ),
          Text(showAll ? 'Hide' : 'Show all', style: const TextStyle(color: C.cyan, fontWeight: FontWeight.w700)),
        ]),
      );

  Widget _activeSection() {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _heading('In progress', active.length),
      ...active.map((a) {
        final left = Duration(milliseconds: a.leftMs());
        return Panel(
          onTap: () => _openTimer(a.title, a.minutes, a.topicId, a.kind, a.subject),
          child: Row(children: [
            IconBadge(a.running ? Icons.timer : Icons.pause_circle_outline, C.green),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(a.title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                const SizedBox(height: 3),
                Text('${a.subject}  ·  ${kindLabel(a.kind)}  ·  ${a.minutes} min', style: const TextStyle(color: Colors.grey, fontSize: 13)),
              ]),
            ),
            Text(a.running ? fmtCountdown(left) : 'Paused ${fmtCountdown(left)}',
                style: const TextStyle(fontWeight: FontWeight.w700, color: C.green, fontSize: 13)),
            IconButton(
              icon: const Icon(Icons.close, size: 20),
              onPressed: () async {
                final ok = await confirmDialog(context, 'Cancel session?', 'The timer and its alarm will be removed.', 'Cancel session');
                if (ok) {
                  await TimerStore.cancel(a.slot);
                  await load();
                }
              },
            ),
          ]),
        );
      }),
    ]);
  }

  Widget _upcomingSection() {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _heading('Next revisions', upcoming.length),
      ...upcoming.map((t) {
        final d = daysFromToday(DateTime.parse(t['nextRevision'] as String));
        final when = d <= 0 ? 'Today' : (d == 1 ? 'Tomorrow' : 'In ${d}d');

        return Panel(
          child: Row(children: [
            const IconBadge(Icons.hourglass_bottom_rounded, C.cyan),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(t['title'] as String, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                const SizedBox(height: 3),
                Text('${t['subject']}', style: const TextStyle(color: Colors.grey, fontSize: 13)),
                if (((t['notes'] as String?) ?? '').trim().isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(((t['notes'] as String?) ?? '').trim(),
                      maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white54, fontSize: 12)),
                ],
              ]),
            ),
            Text(when, style: const TextStyle(fontWeight: FontWeight.w700, color: C.cyan, fontSize: 13)),
          ]),
        );
      }),
    ]);
  }

  Widget _jobDatesSection() {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _heading('Upcoming job dates', jobDates.length),
      ...jobDates.map((j) {
        final dl = DateTime.parse(j['deadline'] as String);
        final d = daysFromToday(dl);
        final when = d <= 0 ? 'Today' : (d == 1 ? 'Tomorrow' : 'in ${d}d');
        final color = d <= 1 ? C.orange : C.cyan;
        final org = ((j['org'] as String?) ?? '').trim();
        return Panel(
          child: Row(children: [
            IconBadge(Icons.work_outline, color),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(j['title'] as String, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                const SizedBox(height: 3),
                Text('${org.isEmpty ? '' : '$org  ·  '}${j['status']}  ·  ${DateFormat('d MMM').format(dl)}',
                    style: const TextStyle(color: Colors.grey, fontSize: 13)),
              ]),
            ),
            Text(when, style: TextStyle(fontWeight: FontWeight.w700, color: color, fontSize: 13)),
          ]),
        );
      }),
    ]);
  }

  final Set<String> collapsed = {};

  Widget _section(String title, List<Map<String, dynamic>> items, String kind, String emptyText) {
    // Group by subject, keeping the order in which each subject first appears.
    final groups = <String, List<Map<String, dynamic>>>{};
    for (final t in items) {
      groups.putIfAbsent('${t['subject']}', () => []).add(t);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _heading(title, items.length),
      if (items.isEmpty) EmptyState(kind == 'new' ? Icons.library_add_outlined : Icons.check_circle_outline, emptyText),
      ...groups.entries.map((e) => _group(kind, e.key, e.value)),
    ]);
  }

  Widget _group(String kind, String subject, List<Map<String, dynamic>> list) {
    final key = '$kind|$subject';
    final open = !collapsed.contains(key);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => setState(() => open ? collapsed.add(key) : collapsed.remove(key)),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
          child: Row(children: [
            Icon(open ? Icons.expand_more : Icons.chevron_right, size: 20, color: Colors.white54),
            const SizedBox(width: 6),
            Text(subject, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: Colors.white70)),
            const SizedBox(width: 8),
            Text('${list.length}', style: const TextStyle(fontSize: 13, color: Colors.white38)),
          ]),
        ),
      ),
      if (open) ...list.map((t) => _tile(t, kind)),
      const SizedBox(height: 4),
    ]);
  }

  Widget _tile(Map<String, dynamic> t, String kind) {
    final m = merged[t['id'] as int];
    final parentTitle = t['parentTitle'] as String?;
    final extra = '${parentTitle == null ? '' : '$parentTitle  ·  '}'
        '${priorityNames[m?.priority ?? 2]} priority'
        '${(m?.count ?? 0) > 0 ? '  ·  ${m!.count} merged${m.stars == null ? '' : '  ·  ★${m.stars!.toStringAsFixed(1)}'}' : ''}';
    String sub;
    Color color;
    IconData icon;
    if (kind == 'revision') {
      final days = daysFromToday(DateTime.parse(t['nextRevision'] as String));
      final sr = studyR[t['id'] as int];
      final ti = insights[t['id'] as int];
      sub = '${days < 0 ? 'Overdue ${-days}d' : 'Due now'}  ·  Study ${sr == null ? 'not rated' : '★$sr'}'
          '${ti?.confidence == null ? '' : '  ·  Confidence ${ti!.confidence}%'}'
          '${(ti?.hard ?? 0) >= 2 ? '  ·  Hard ×${ti!.hard}' : ''}';
      color = days < 0 ? Colors.redAccent : C.orange;
      icon = Icons.refresh_rounded;
    } else if (kind == 'friday') {
      sub = '${Prefs.revisionMin} min${starsText(t['rating'])}';
      color = C.green;
      icon = Icons.event_available;
    } else {
      sub = '${Prefs.studyMin} min';
      color = C.accent;
      icon = Icons.auto_stories;
    }
    return Panel(
      onTap: () => _start(t, kind),
      child: Row(children: [
        IconBadge(icon, color),
        const SizedBox(width: 14),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(t['title'] as String, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            const SizedBox(height: 3),
            Text('${kindLabel(kind)}  ·  $sub${((t['daily'] as num?)?.toInt() ?? 0) == 1 ? '  ·  Daily' : ''}', style: const TextStyle(color: Colors.grey, fontSize: 13)),
            const SizedBox(height: 3),
            Text(extra, style: const TextStyle(color: Colors.white54, fontSize: 12)),
            if (((t['notes'] as String?) ?? '').trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(((t['notes'] as String?) ?? '').trim(),
                  maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white54, fontSize: 12)),
            ],
          ]),
        ),
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(color: color.withOpacity(0.18), shape: BoxShape.circle),
          child: Icon(Icons.play_arrow_rounded, color: color),
        ),
      ]),
    );
  }

  Future<void> _start(Map<String, dynamic> t, String kind) async {
    final slot = TimerStore.slotOf(kind);
    final cur = await TimerStore.get(slot);
    if (cur != null && !(cur.topicId == t['id'] && cur.kind == kind)) {
      if (!mounted) return;
      final ok = await confirmDialog(context, 'Replace running session?',
          'A ${cur.minutes}-minute session for "${cur.title}" is in progress. Discard it?', 'Discard');
      if (!ok) return;
      await TimerStore.cancel(slot);
    }
    final minutes = cur != null && cur.topicId == t['id'] && cur.kind == kind
        ? cur.minutes
        : (kind == 'new' ? Prefs.studyMin : Prefs.revisionMin);
    await _openTimer(t['title'] as String, minutes, t['id'] as int, kind, '${t['subject']}');
  }

  Future<void> _openTimer(String title, int minutes, int topicId, String kind, String subject) async {
    await Navigator.push<bool>(
        context,
        MaterialPageRoute(
            builder: (_) => TimerPage(title: title, minutes: minutes, topicId: topicId, kind: kind, subject: subject)));
    await load();
    widget.onChanged();
  }
}// ───────────────────────── Subjects ─────────────────────────
Future<bool> topicDialog(BuildContext context,
    {required int subjectId, int? parentId, Map<String, dynamic>? topic}) async {
  var priority = topic == null ? 2 : priorityOf(topic);
  final title = TextEditingController(text: (topic?['title'] ?? '') as String);
  final notes = TextEditingController(text: (topic?['notes'] ?? '') as String);
  var changed = false;
  var daily = ((topic?['daily'] as num?)?.toInt() ?? 0) == 1;
  final wasDaily = daily;
  var noRev = topic != null && flagOf(topic, 'noreview');
  final wasNoRev = noRev;
  var finishedFlag = topic != null && flagOf(topic, 'finished');
  final wasFinished = finishedFlag;
  await showDialog(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: Text(topic == null ? 'Add topic' : 'Edit topic'),
      content: StatefulBuilder(builder: (ctx, setD) => Column(mainAxisSize: MainAxisSize.min, children: [
        TextField(
            controller: title,
            autofocus: topic == null,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(labelText: 'Topic / chapter')),
        const SizedBox(height: 8),
        TextField(
            controller: notes,
            minLines: 1,
            maxLines: 4,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(labelText: 'Notes (optional)')),
        const SizedBox(height: 8),
        DropdownButtonFormField<int>(
          value: priority,
          decoration: const InputDecoration(labelText: 'Priority'),
          items: [for (final e in priorityNames.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
          onChanged: (v) => setD(() => priority = v ?? 2),
        ),
        const SizedBox(height: 4),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: daily,
          onChanged: (v) => setD(() => daily = v ?? false),
          title: const Text('Repeat every day'),
          subtitle: const Text('e.g. vocabulary — comes back daily, ignoring the revision intervals'),
        ),
        if (daily)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: noRev,
            onChanged: (v) => setD(() => noRev = v ?? false),
            title: const Text("Doesn't need review"),
            subtitle: const Text('Once completed, it stops coming back every day'),
          ),
        if (topic != null && topic['completedAt'] != null)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: finishedFlag,
            onChanged: (v) => setD(() => finishedFlag = v ?? false),
            title: const Text('Fully finished'),
            subtitle: const Text('Stops revisions for this topic; listed in Review → Finished'),
          ),
      ])),
      actions: [
        if (topic != null)
          TextButton(
            onPressed: () async {
              final ok = await confirmDialog(ctx, 'Delete topic?', 'This also removes its sessions.', 'Delete');
              if (!ok) return;
              await AppDb.deleteTopic(topic['id'] as int);
              changed = true;
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: const Text('Delete', style: TextStyle(color: Colors.redAccent)),
          ),
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(
          onPressed: () async {
            final t = title.text.trim();
            if (t.isNotEmpty) {
              if (topic == null) {
                await AppDb.db.insert('topics', {
                  'subjectId': subjectId,
                  'parentId': parentId,
                  'priority': priority,
                  'title': t,
                  'notes': notes.text.trim(),
                  'createdAt': DateTime.now().toIso8601String(),
                  'revisionCount': 0,
                  'daily': daily ? 1 : 0,
                  'noreview': (daily && noRev) ? 1 : 0
                });
                // A parent with a new, unlearned sub-topic is no longer fully mastered.
                if (parentId != null) await Nest.bringBack(parentId);
              } else {
                if (daily) await Nest.bringBack(topic['id'] as int);
                final upd = <String, Object?>{
                  'priority': priority,
                  'title': t,
                  'notes': notes.text.trim(),
                  'daily': daily ? 1 : 0,
                  'noreview': (daily && noRev) ? 1 : 0
                };
                final wasEff = wasDaily && wasNoRev, nowEff = daily && noRev;
                if (topic['completedAt'] != null) {
                  // Already studied: "no review" removes it from the daily list; clearing it brings it back from tomorrow.
                  if (nowEff && !wasEff) {
                    upd['nextRevision'] = null;
                  } else if (!nowEff && wasEff) {
                    final n = DateTime.now();
                    upd['nextRevision'] = DateTime(n.year, n.month, n.day + 1).toIso8601String();
                  }
                }
                if (daily && !noRev && !wasDaily && topic['completedAt'] != null) {
                  // Already studied: make it due from tomorrow at the latest.
                  final n = DateTime.now();
                  final cap = DateTime(n.year, n.month, n.day + 1);
                  final cur = DateTime.tryParse((topic['nextRevision'] as String?) ?? '');
                  if (cur == null || cur.isAfter(cap)) upd['nextRevision'] = cap.toIso8601String();
                }
                await AppDb.db.update('topics', upd, where: 'id=?', whereArgs: [topic['id']]);
                if (daily != wasDaily || (daily && noRev != wasNoRev)) await Notifier.rescheduleAll(); // add/remove its alarm
                if (finishedFlag != wasFinished) {
                  if (finishedFlag) {
                    await AppDb.markFinished(topic['id'] as int);
                  } else {
                    await AppDb.reopen(topic['id'] as int);
                  }
                }
              }
              changed = true;
            }
            if (ctx.mounted) Navigator.pop(ctx);
          },
          child: const Text('Save'),
        ),
      ],
    ),
  );
  return changed;
}

class SubjectsPage extends StatefulWidget {
  final VoidCallback onChanged;
  const SubjectsPage({super.key, required this.onChanged});
  @override
  State<SubjectsPage> createState() => _SubjectsPageState();
}

class _SubjectsPageState extends State<SubjectsPage> {
  List<Map<String, dynamic>> subjects = [];
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    subjects = await AppDb.db.rawQuery(
        "SELECT s.id, s.name, COUNT(t.id) total, SUM(CASE WHEN t.completedAt IS NOT NULL THEN 1 ELSE 0 END) done FROM subjects s LEFT JOIN topics t ON t.subjectId=s.id GROUP BY s.id ORDER BY s.name");
    if (mounted) setState(() {});
  }

  Future<void> addSubject() async {
    final c = TextEditingController();
    await showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
                title: const Text('Add subject'),
                content: TextField(
                    controller: c,
                    autofocus: true,
                    textCapitalization: TextCapitalization.words,
                    decoration: const InputDecoration(hintText: 'e.g. English')),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                  FilledButton(
                      onPressed: () async {
                        if (c.text.trim().isNotEmpty) {
                          await AppDb.db.insert('subjects', {'name': c.text.trim()});
                        }
                        if (ctx.mounted) Navigator.pop(ctx);
                        load();
                      },
                      child: const Text('Add'))
                ]));
  }

  Future<void> renameSubject(Map<String, dynamic> s) async {
    final c = TextEditingController(text: s['name'] as String);
    await showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
                title: const Text('Rename subject'),
                content: TextField(controller: c, autofocus: true, textCapitalization: TextCapitalization.words),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                  FilledButton(
                      onPressed: () async {
                        if (c.text.trim().isNotEmpty) {
                          await AppDb.db.update('subjects', {'name': c.text.trim()}, where: 'id=?', whereArgs: [s['id']]);
                        }
                        if (ctx.mounted) Navigator.pop(ctx);
                        load();
                      },
                      child: const Text('Save'))
                ]));
  }

  Future<void> subjectMenu(Map<String, dynamic> s) async {
    final choice = await showModalBottomSheet<String>(
        context: context,
        builder: (ctx) => SafeArea(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
              ListTile(leading: const Icon(Icons.edit_outlined), title: const Text('Rename'), onTap: () => Navigator.pop(ctx, 'rename')),
              ListTile(
                  leading: const Icon(Icons.delete_outline, color: Colors.redAccent),
                  title: const Text('Delete subject', style: TextStyle(color: Colors.redAccent)),
                  onTap: () => Navigator.pop(ctx, 'delete')),
            ])));
    if (choice == 'rename') {
      await renameSubject(s);
    } else if (choice == 'delete') {
      if (!mounted) return;
      final ok = await confirmDialog(context, 'Delete "${s['name']}"?', 'All its topics and sessions will be removed.', 'Delete');
      if (ok) {
        await AppDb.deleteSubject(s['id'] as int);
        await load();
      }
    }
  }

  Future<void> addTopic(int subjectId) async {
    final changed = await topicDialog(context, subjectId: subjectId);
    if (changed) await load();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        floatingActionButton: FloatingActionButton(onPressed: addSubject, child: const Icon(Icons.add)),
        body: ListView(padding: const EdgeInsets.fromLTRB(20, 20, 20, 90), children: [
          pageTitle(context, 'Subjects', 'Tap to open · long-press for options'),
          if (subjects.isEmpty) const EmptyState(Icons.menu_book_outlined, 'No subjects yet. Tap + to add one.'),
          ...subjects.map((s) {
            final total = (s['total'] as num?)?.toInt() ?? 0;
            final done = (s['done'] as num?)?.toInt() ?? 0;
            return Panel(
              onTap: () async {
                await Navigator.push(context, MaterialPageRoute(builder: (_) => TopicList(subject: s)));
                load();
              },
              onLongPress: () => subjectMenu(s),
              child: Row(children: [
                const IconBadge(Icons.menu_book_outlined, C.accent),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(s['name'] as String, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 3),
                    Text('$total topics  ·  $done studied', style: const TextStyle(color: Colors.grey, fontSize: 13)),
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: LinearProgressIndicator(value: total == 0 ? 0 : done / total, minHeight: 5),
                    ),
                  ]),
                ),
                IconButton(icon: const Icon(Icons.add_circle_outline), onPressed: () => addTopic(s['id'] as int)),
              ]),
            );
          }),
        ]),
      );
}

class TopicList extends StatefulWidget {
  final Map<String, dynamic> subject;
  final Map<String, dynamic>? parent; // null = top level of the subject
  const TopicList({super.key, required this.subject, this.parent});
  @override
  State<TopicList> createState() => _TopicListState();
}

class _TopicListState extends State<TopicList> {
  List<Map<String, dynamic>> all = [], topics = [];
  Map<int, Merged> merged = {};

  int get subjectId => widget.subject['id'] as int;
  int? get parentId => widget.parent?['id'] as int?;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    all = await AppDb.db.query('topics', where: 'subjectId=?', whereArgs: [subjectId], orderBy: 'createdAt DESC');
    merged = Nest.summarize(all, await Plan.latestRatings());
    topics = all.where((t) => t['parentId'] == parentId).toList()
      ..sort((a, b) => priorityOf(a).compareTo(priorityOf(b)));
    if (mounted) setState(() {});
  }

  List<Map<String, dynamic>> childrenOf(int id) => all.where((t) => t['parentId'] == id).toList();

  String status(Map<String, dynamic> t) {
    if (flagOf(t, 'finished')) return 'Fully finished';
    if (flagOf(t, 'folded')) return 'Merged into ${widget.parent?['title'] ?? 'parent'}';
    final next = t['nextRevision'] as String?;
    if (next == null) {
      if (t['completedAt'] == null) {
        return childrenOf(t['id'] as int).isEmpty ? 'Not studied yet' : 'Nothing merged yet';
      }
      return Plan.noReviewDaily(t) ? 'Studied · no daily review' : 'Studied';
    }
    final d = daysFromToday(DateTime.parse(next));
    if (d < 0) return 'Revision overdue ${-d}d';
    if (d == 0) return 'Revision due today';
    return 'Next revision: ${DateFormat('MMM d').format(DateTime.parse(next))}';
  }

  Future<void> add(int? under) async {
    if (await topicDialog(context, subjectId: subjectId, parentId: under)) await load();
  }

  Future<void> edit(Map<String, dynamic> t) async {
    if (await topicDialog(context, subjectId: subjectId, topic: t)) await load();
  }

  Future<void> openTopic(Map<String, dynamic> t) async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => TopicList(subject: widget.subject, parent: t)));
    await load();
  }

  Future<void> move(Map<String, dynamic> t) async {
    final id = t['id'] as int;
    final parents = {for (final r in all) r['id'] as int: r['parentId'] as int?};
    String path(int x) {
      final names = <String>[];
      int? cur = x;
      final seen = <int>{};
      while (cur != null && seen.add(cur)) {
        final c = cur;
        names.insert(0, '${all.firstWhere((r) => r['id'] == c)['title']}');
        cur = parents[c];
      }
      return names.join(' › ');
    }

    // -1 = top level of the subject; null = dialog dismissed
    final choice = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text('Move "${t['title']}" under'),
        children: [
          if (t['parentId'] != null)
            SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, -1), child: Text('${widget.subject['name']} (top level)')),
          for (final r in all)
            if (!Nest.isInside(parents, r['id'] as int, id) && r['id'] != t['parentId'])
              SimpleDialogOption(
                  onPressed: () => Navigator.pop(ctx, r['id'] as int), child: Text(path(r['id'] as int))),
        ],
      ),
    );
    if (choice == null) return;
    await Nest.move(id, choice == -1 ? null : choice);
    await load();
  }

  Future<void> menu(Map<String, dynamic> t) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(leading: const Icon(Icons.add), title: const Text('Add sub-topic'), onTap: () => Navigator.pop(ctx, 'add')),
          ListTile(leading: const Icon(Icons.folder_open), title: const Text('Open sub-topics'), onTap: () => Navigator.pop(ctx, 'open')),
          ListTile(leading: const Icon(Icons.drive_file_move_outlined), title: const Text('Move'), onTap: () => Navigator.pop(ctx, 'move')),
          ListTile(leading: const Icon(Icons.edit_outlined), title: const Text('Edit'), onTap: () => Navigator.pop(ctx, 'edit')),
          if (flagOf(t, 'folded'))
            ListTile(leading: const Icon(Icons.undo), title: const Text('Bring back to revision'), onTap: () => Navigator.pop(ctx, 'back')),
        ]),
      ),
    );
    if (!mounted) return;
    if (choice == 'add') {
      await add(t['id'] as int);
    } else if (choice == 'open') {
      await openTopic(t);
    } else if (choice == 'move') {
      await move(t);
    } else if (choice == 'edit') {
      await edit(t);
    } else if (choice == 'back') {
      await Nest.bringBack(t['id'] as int);
      await load();
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text('${widget.parent?['title'] ?? widget.subject['name']}')),
        floatingActionButton: FloatingActionButton(onPressed: () => add(parentId), child: const Icon(Icons.add)),
        body: ListView.builder(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 90),
          itemCount: topics.isEmpty ? 1 : topics.length,
          itemBuilder: (_, i) {
            if (topics.isEmpty) return const EmptyState(Icons.library_add_outlined, 'No topics yet. Tap + to add one.');
            final t = topics[i];
            final id = t['id'] as int;
            final next = t['nextRevision'] as String?;
            final overdue = next != null && daysFromToday(DateTime.parse(next)) <= 0;
            final notes = (t['notes'] as String?) ?? '';
            final fin = flagOf(t, 'finished');
            final done = fin || flagOf(t, 'folded');
            final kids = childrenOf(id);
            final m = merged[id];
            return Panel(
              onTap: () => kids.isEmpty ? edit(t) : openTopic(t),
              onLongPress: () => menu(t),
              child: Row(children: [
                IconBadge(
                    done
                        ? Icons.verified_outlined
                        : (overdue
                            ? Icons.refresh_rounded
                            : (kids.isNotEmpty
                                ? Icons.folder_outlined
                                : (t['completedAt'] == null ? Icons.fiber_new_outlined : Icons.check_circle_outline))),
                    done ? C.green : (overdue ? C.orange : (t['completedAt'] == null ? C.accent : C.green))),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(t['title'] as String, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 3),
                    Text(status(t), style: const TextStyle(color: Colors.grey, fontSize: 13)),
                    const SizedBox(height: 3),
                    Text(
                        '${priorityNames[m?.priority ?? 2]} priority'
                        '${kids.isEmpty ? '' : '  ·  ${m?.count ?? 0}/${kids.length} merged'}'
                        '${m?.stars == null ? '' : '  ·  ★${m!.stars!.toStringAsFixed(1)}'}',
                        style: const TextStyle(color: Colors.white54, fontSize: 12)),
                    if (notes.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(notes, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white54, fontSize: 12)),
                    ],
                  ]),
                ),
                IconButton(icon: const Icon(Icons.more_vert), onPressed: () => menu(t)),
              ]),
            );
          },
        ),
      );
}
