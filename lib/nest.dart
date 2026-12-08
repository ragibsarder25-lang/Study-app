// Sub-topics: moving, priority, and merging mastered sub-topics into their parent.
import 'core.dart';

const priorityNames = {1: 'High', 2: 'Medium', 3: 'Low'};

int priorityOf(Map<String, Object?> t) => ((t['priority'] as num?)?.toInt() ?? 2).clamp(1, 3).toInt();

/// What a topic shows once sub-topics are merged into it.
class Merged {
  int count = 0; // direct sub-topics merged in
  int priority = 2; // highest of the topic and everything merged into it
  double? stars; // average latest rating of the topic and its merged sub-topics
}

class Nest {
  /// A revision rated this many stars merges the sub-topic into its parent.
  static const masteredStars = 5;

  /// SQL: true for a topic that only holds sub-topics and has nothing to study yet.
  static const emptyHolder =
      "(t.completedAt IS NULL AND EXISTS (SELECT 1 FROM topics c WHERE c.parentId=t.id))";

  static Future<Map<String, Object?>?> _topic(int? id) async {
    if (id == null) return null;
    final r = await AppDb.db.query('topics', where: 'id=?', whereArgs: [id]);
    return r.isEmpty ? null : r.first;
  }

  static String _tomorrow() {
    final n = DateTime.now();
    return DateTime(n.year, n.month, n.day + 1).toIso8601String();
  }

  /// True if [id] is [ancestor] or sits anywhere below it.
  static bool isInside(Map<int, int?> parents, int id, int ancestor) {
    int? cur = id;
    final seen = <int>{};
    while (cur != null && seen.add(cur)) {
      if (cur == ancestor) return true;
      cur = parents[cur];
    }
    return false;
  }

  /// Call after a session is rated: merges the sub-topic, or brings it back.
  static Future<void> onRated(int sessionId) async {
    final ss = await AppDb.db.query('sessions', where: 'id=?', whereArgs: [sessionId]);
    if (ss.isEmpty) return;
    final id = (ss.first['topicId'] as num?)?.toInt();
    final t = await _topic(id);
    if (id == null || t == null || t['parentId'] == null || flagOf(t, 'finished') || flagOf(t, 'daily')) return;
    final recall = await AppDb.db.rawQuery(
        "SELECT rating FROM sessions WHERE topicId=? AND completed=1 AND rating IS NOT NULL "
        "AND kind IN ('revision','friday') ORDER BY startedAt DESC, id DESC LIMIT 1",
        [id]);
    final stars = recall.isEmpty ? 0 : (recall.first['rating'] as num).toInt();
    final open = await AppDb.db.rawQuery(
        "SELECT id FROM topics WHERE parentId=? AND COALESCE(folded,0)=0 AND COALESCE(finished,0)=0", [id]);
    if (stars >= masteredStars && open.isEmpty) {
      await _merge(t);
    } else if (flagOf(t, 'folded')) {
      await bringBack(id);
    }
  }

  static Future<void> _merge(Map<String, Object?> t) async {
    final id = (t['id'] as num).toInt();
    final parent = await _topic((t['parentId'] as num?)?.toInt());
    if (parent == null || flagOf(parent, 'finished')) return;
    final already = flagOf(t, 'folded');
    final next = (t['nextRevision'] as String?) ?? _tomorrow();
    await AppDb.db.update('topics', {'folded': 1, 'nextRevision': null}, where: 'id=?', whereArgs: [id]);
    await Notifier.cancelRevision(id);
    if (already || flagOf(parent, 'daily')) return;

    // The parent takes over the revision from here.
    final pid = (parent['id'] as num).toInt();
    final current = parent['nextRevision'] as String?;
    final upd = <String, Object?>{};
    if (current == null) {
      upd['completedAt'] = parent['completedAt'] ?? DateTime.now().toIso8601String();
      upd['revisionCount'] = (t['revisionCount'] as num?)?.toInt() ?? 0;
      upd['nextRevision'] = next;
    } else if (next.compareTo(current) < 0) {
      upd['nextRevision'] = next;
    }
    if (upd.isNotEmpty) {
      await AppDb.db.update('topics', upd, where: 'id=?', whereArgs: [pid]);
      await Notifier.refreshTopic(pid);
    }
  }

  /// Puts a merged sub-topic back in the revision list on its own.
  static Future<void> bringBack(int id) async {
    final t = await _topic(id);
    if (t == null || !flagOf(t, 'folded')) return;
    await AppDb.db.update('topics', {'folded': 0, 'nextRevision': t['nextRevision'] ?? _tomorrow()},
        where: 'id=?', whereArgs: [id]);
    await Notifier.refreshTopic(id);
    await tidy((t['parentId'] as num?)?.toInt());
  }

  /// A parent that was only being revised because of merged sub-topics stops when none are left.
  static Future<void> tidy(int? id) async {
    if (id == null) return;
    final merged = await AppDb.db.rawQuery("SELECT id FROM topics WHERE parentId=? AND folded=1", [id]);
    if (merged.isNotEmpty) return;
    final own = await AppDb.db.query('sessions', where: 'topicId=?', whereArgs: [id]);
    if (own.isNotEmpty) return;
    final t = await _topic(id);
    if (t == null || flagOf(t, 'finished')) return;
    await AppDb.db.update('topics', {'completedAt': null, 'nextRevision': null, 'revisionCount': 0, 'folded': 0},
        where: 'id=?', whereArgs: [id]);
    await Notifier.cancelRevision(id);
  }

  /// Moves a topic (with its sub-topics) under another one in the same subject. null = top level.
  static Future<bool> move(int id, int? newParentId) async {
    final t = await _topic(id);
    if (t == null) return false;
    if (newParentId != null) {
      final rows = await AppDb.db
          .query('topics', columns: ['id', 'parentId'], where: 'subjectId=?', whereArgs: [t['subjectId']]);
      final parents = {for (final r in rows) (r['id'] as num).toInt(): (r['parentId'] as num?)?.toInt()};
      if (!parents.containsKey(newParentId) || isInside(parents, newParentId, id)) return false;
    }
    final old = (t['parentId'] as num?)?.toInt();
    await bringBack(id);
    await AppDb.db.update('topics', {'parentId': newParentId}, where: 'id=?', whereArgs: [id]);
    await tidy(old);
    if (newParentId != null) await bringBack(newParentId);
    return true;
  }

  /// Before deleting a topic: its sub-topics move up one level instead of being lost.
  static Future<void> release(int id) async {
    final t = await _topic(id);
    if (t == null) return;
    final kids = await AppDb.db.query('topics', columns: ['id'], where: 'parentId=?', whereArgs: [id]);
    for (final k in kids) {
      final kid = (k['id'] as num).toInt();
      await bringBack(kid);
      await AppDb.db.update('topics', {'parentId': t['parentId']}, where: 'id=?', whereArgs: [kid]);
    }
  }

  /// [topics] = all topic rows, [latest] = latest star rating per topic id.
  static Map<int, Merged> summarize(List<Map<String, Object?>> topics, Map<int, int> latest) {
    final kids = <int, List<Map<String, Object?>>>{};
    for (final t in topics) {
      final p = (t['parentId'] as num?)?.toInt();
      if (p != null && flagOf(t, 'folded')) kids.putIfAbsent(p, () => []).add(t);
    }
    final out = <int, Merged>{};
    for (final t in topics) {
      final id = (t['id'] as num).toInt();
      final m = Merged()..priority = priorityOf(t);
      m.count = kids[id]?.length ?? 0;
      var sum = 0, n = 0;
      final seen = <int>{};
      final queue = [t];
      while (queue.isNotEmpty) {
        final x = queue.removeLast();
        final xid = (x['id'] as num).toInt();
        if (!seen.add(xid)) continue;
        if (priorityOf(x) < m.priority) m.priority = priorityOf(x);
        final r = latest[xid];
        if (r != null) {
          sum += r;
          n++;
        }
        queue.addAll(kids[xid] ?? const []);
      }
      m.stars = n == 0 ? null : sum / n;
      out[id] = m;
    }
    return out;
  }
}
