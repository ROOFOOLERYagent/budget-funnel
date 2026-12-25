import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ====================== MODEL ======================
int _nextId = 1;

enum Kind { bill, fun }

enum FunnelMode { direct, split }

const monthNames = [
  'January', 'February', 'March', 'April', 'May', 'June', 'July',
  'August', 'September', 'October', 'November', 'December'
];

DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

DateTime? _parseDate(Object? v) => v == null ? null : DateTime.parse(v as String);

/// Sunday of the week that contains [d] (Sunday = start of week).
DateTime weekStartOf(DateTime d) =>
    DateTime(d.year, d.month, d.day - (d.weekday % 7));

/// Days in one bill-split period (7 x the "every N weeks" setting).
int get periodDays => 7 * store.periodWeeks;

/// First day (a Sunday) of the N-week period that contains [d].
DateTime periodStartOf(DateTime d) {
  final n = store.periodWeeks;
  final ws = weekStartOf(d);
  if (n <= 1) return ws;
  final a = store.periodAnchor;
  final weeks = daysBetween(a, ws) ~/ 7;
  final idx = (weeks / n).floor();
  return DateTime(a.year, a.month, a.day + idx * n * 7);
}

/// Whole days between two dates (safe across daylight saving changes).
int daysBetween(DateTime a, DateTime b) =>
    DateTime.utc(b.year, b.month, b.day)
        .difference(DateTime.utc(a.year, a.month, a.day))
        .inDays;

String shortDate(DateTime d) =>
    '${monthNames[d.month - 1].substring(0, 3)} ${d.day}';

String longDate(DateTime d) =>
    '${monthNames[d.month - 1]} ${d.day}, ${d.year}';

class Item {
  int id = _nextId++;
  DateTime created;
  String name;
  double value;
  bool percent;
  Kind kind;
  DateTime? dueDate; // next / first due date
  bool repeats; // repeats every month on the same day
  double saved; // money already set aside for the active cycle
  DateTime? savedForDue; // which due date [saved] applies to
  Item(this.name, this.value,
      {this.percent = false,
      this.kind = Kind.bill,
      this.dueDate,
      this.repeats = true,
      this.saved = 0,
      DateTime? savedForDue,
      DateTime? created})
      : created = _dateOnly(created ?? store.now),
        savedForDue = savedForDue ?? (dueDate == null ? null : _dateOnly(dueDate));

  double amount(double incoming) => percent ? incoming * value / 100 : value;

  Map<String, dynamic> toJson() => {
        'id': id,
        'created': created.toIso8601String(),
        'name': name,
        'value': value,
        'percent': percent,
        'kind': kind.name,
        'dueDate': dueDate?.toIso8601String(),
        'repeats': repeats,
        'saved': saved,
        'savedForDue': savedForDue?.toIso8601String(),
      };

  static Item fromJson(Map<String, dynamic> j) {
    final it = Item(
      j['name'] as String,
      (j['value'] as num).toDouble(),
      percent: j['percent'] as bool,
      kind: Kind.values.byName(j['kind'] as String),
      dueDate: _parseDate(j['dueDate']),
      repeats: j['repeats'] as bool,
      saved: (j['saved'] as num).toDouble(),
      created: _parseDate(j['created']),
    );
    it.id = j['id'] as int;
    it.savedForDue = _parseDate(j['savedForDue']);
    return it;
  }

  /// The date this bill lands on in the given month (or null).
  DateTime? occurrenceIn(int y, int m) {
    final d = dueDate;
    if (d == null) return null;
    final dim = DateTime(y, m + 1, 0).day;
    if (repeats) {
      if (y * 12 + m < d.year * 12 + d.month) return null;
      return DateTime(y, m, d.day > dim ? dim : d.day);
    }
    if (y == d.year && m == d.month) return DateTime(y, m, d.day);
    return null;
  }
}

class Stage {
  String name;
  List<Item> items;
  Stage(this.name, this.items);
}

class Txn {
  int id = _nextId++;
  DateTime date;
  double amount;
  bool income;
  String note;
  int? itemId;
  int? dest; // money in only: null = fill in order, -1 = free money, else item id
  Txn(this.date, this.amount, this.income, this.note, this.itemId, {this.dest});

  Map<String, dynamic> toJson() => {
        'id': id,
        'date': date.toIso8601String(),
        'amount': amount,
        'income': income,
        'note': note,
        'itemId': itemId,
        'dest': dest,
      };

  static Txn fromJson(Map<String, dynamic> j) {
    final t = Txn(
      DateTime.parse(j['date'] as String),
      (j['amount'] as num).toDouble(),
      j['income'] as bool,
      j['note'] as String,
      j['itemId'] as int?,
      dest: j['dest'] as int?,
    );
    t.id = j['id'] as int;
    return t;
  }
}

class Cycle {
  final DateTime due;
  final DateTime startWeek;
  final DateTime dueWeek;
  final double fullAmount;
  final int totalPeriods; // full Sun-Sat weeks strictly before dueWeek
  final double perPeriod;
  final bool overdue;
  final bool paid;
  Cycle(this.due, this.startWeek, this.dueWeek, this.fullAmount,
      this.totalPeriods, this.perPeriod, this.overdue, this.paid);
}

class Plan {
  final Map<int, double> target = {};
  final Map<int, double> funded = {};
  final Map<int, double> spent = {};
  final Map<int, Cycle> cycles = {};
  final List<double> poolBefore = [];
  final List<double> poolAfter = [];
  final List<double> stageTarget = [];
  final List<double> stageFunded = [];
  double received = 0;
  double free = 0;
}

/// Saves locally on Web (browser storage), Android, and iOS.
class PhoneStorage {
  final SharedPreferencesAsync _prefs = SharedPreferencesAsync();
  static const String _key = 'budget_funnel_data_v1';

  Future<String?> read() async => _prefs.getString(_key);

  Future<void> write(String data) async {
    await _prefs.setString(_key, data);
  }
}

class Store extends ChangeNotifier {
  int periodWeeks = 1; // bill split: figure out bills every N weeks
  DateTime periodAnchor = DateTime(2020, 1, 5); // a Sunday that periods count from
  String get periodUnit => periodWeeks == 1 ? 'wk' : '$periodWeeks-wk period';

  void setPeriodWeeks(int n) {
    periodWeeks = n;
    periodAnchor = weekStartOf(now); // the new period starts this week
    notifyListeners();
  }

  bool ready = false;
  bool sleek = true; // look & feel: sleek (dark) or simple (original)
  FunnelMode mode = FunnelMode.direct;
  DateTime? overrideDate; // null = use real current date
  List<Stage> stages = [];
  final List<Txn> txns = [];
  final Set<String> paid = {};

  // ---------- saving to the phone ----------
  final PhoneStorage _storage = PhoneStorage();

  Map<String, dynamic> toJson() => {
        'version': 1,
        'nextId': _nextId,
        'ready': ready,
        'sleek': sleek,
        'mode': mode.name,
        'periodWeeks': periodWeeks,
        'periodAnchor': periodAnchor.toIso8601String(),
        'stages': [
          for (final st in stages)
            {
              'name': st.name,
              'items': [for (final it in st.items) it.toJson()],
            }
        ],
        'txns': [for (final t in txns) t.toJson()],
        'paid': paid.toList(),
      };

  /// Call once before runApp. Loads the saved budget (if there is one).
  Future<void> load() async {
    await _loadInner();
    _lastSnap = _snap();
  }

  Future<void> _loadInner() async {
    try {
      final raw = await _storage.read();
      if (raw == null || raw.isEmpty) return;
      final j = jsonDecode(raw) as Map<String, dynamic>;

      final newStages = <Stage>[
        for (final sj in (j['stages'] as List))
          Stage(
            (sj as Map<String, dynamic>)['name'] as String,
            [
              for (final ij in (sj['items'] as List))
                Item.fromJson(ij as Map<String, dynamic>)
            ],
          )
      ];
      final newTxns = <Txn>[
        for (final tj in (j['txns'] as List))
          Txn.fromJson(tj as Map<String, dynamic>)
      ];
      final newPaid = <String>{
        for (final k in (j['paid'] as List)) k as String
      };

      final savedNext = (j['nextId'] as int?) ?? 1;
      if (savedNext > _nextId) _nextId = savedNext;

      stages = newStages;
      txns
        ..clear()
        ..addAll(newTxns);
      paid
        ..clear()
        ..addAll(newPaid);
      sleek = (j['sleek'] as bool?) ?? true;
      periodWeeks = (j['periodWeeks'] as int?) ?? 1;
      periodAnchor = _parseDate(j['periodAnchor']) ?? DateTime(2020, 1, 5);
      mode = FunnelMode.values.byName((j['mode'] as String?) ?? 'direct');
      ready = (j['ready'] as bool?) ?? false;
    } catch (_) {
      // If the saved data can't be read, start fresh instead of crashing.
    }
  }

  Future<void> _save() async {
    try {
      await _storage.write(jsonEncode(toJson()));
    } catch (_) {}
  }

  /// Every change to the budget also saves it.
  @override
  void notifyListeners() {
    if (!_applying) {
      // Remember how things looked before this change so it can be undone.
      final cur = _snap();
      if (_lastSnap.isNotEmpty && cur != _lastSnap) {
        _undo.add(_lastSnap);
        if (_undo.length > 40) _undo.removeAt(0);
      }
      _lastSnap = cur;
    }
    super.notifyListeners();
    _save();
  }

  // ---------- undo ----------
  final List<String> _undo = [];
  String _lastSnap = '';
  bool _applying = false;

  String _snap() {
    final m = toJson();
    m.remove('sleek');
    m.remove('nextId');
    m['override'] = overrideDate?.toIso8601String();
    return jsonEncode(m);
  }

  bool get canUndo => _undo.isNotEmpty;

  void undo() {
    if (_undo.isEmpty) return;
    final prev = _undo.removeLast();
    _applying = true;
    try {
      _restore(jsonDecode(prev) as Map<String, dynamic>);
      _lastSnap = prev;
    } finally {
      _applying = false;
    }
    notifyListeners();
  }

  void _restore(Map<String, dynamic> j) {
    stages = [
      for (final sj in (j['stages'] as List))
        Stage(
          (sj as Map<String, dynamic>)['name'] as String,
          [
            for (final ij in (sj['items'] as List))
              Item.fromJson(ij as Map<String, dynamic>)
          ],
        )
    ];
    final newTxns = [
      for (final tj in (j['txns'] as List))
        Txn.fromJson(tj as Map<String, dynamic>)
    ];
    txns
      ..clear()
      ..addAll(newTxns);
    final newPaid = {for (final k in (j['paid'] as List)) k as String};
    paid
      ..clear()
      ..addAll(newPaid);
    mode = FunnelMode.values.byName((j['mode'] as String?) ?? 'direct');
    ready = (j['ready'] as bool?) ?? false;
    overrideDate = _parseDate(j['override']);
    periodWeeks = (j['periodWeeks'] as int?) ?? 1;
    periodAnchor = _parseDate(j['periodAnchor']) ?? DateTime(2020, 1, 5);
  }

  DateTime get now => overrideDate ?? DateTime.now();
  DateTime get today => _dateOnly(now);

  void setTestDate(DateTime? d) {
    overrideDate = d == null ? null : _dateOnly(d);
    notifyListeners();
  }

  void shiftTestDate(int days) {
    final base = overrideDate ?? _dateOnly(DateTime.now());
    overrideDate = DateTime(base.year, base.month, base.day + days);
    notifyListeners();
  }

  bool isSameMonthAsNow(DateTime d) {
    final n = now;
    return d.year == n.year && d.month == n.month;
  }

  String _pk(Item it, int y, int m) => '${it.id}|$y|$m';
  bool isPaid(Item it, int y, int m) => paid.contains(_pk(it, y, m));
  void setPaid(Item it, int y, int m, bool v) {
    if (v) {
      paid.add(_pk(it, y, m));
    } else {
      paid.remove(_pk(it, y, m));
    }
    notifyListeners();
  }

  /// Marks a bill paid for [y]/[m] and either closes it out ("paid off")
  /// or advances it to [nextDueDate] with [nextSaved] starting from [today].
  void completeBillCycle(
    Item it,
    int y,
    int m, {
    required bool paidOff,
    DateTime? nextDueDate,
    double nextSaved = 0,
  }) {
    paid.add(_pk(it, y, m));
    if (paidOff || nextDueDate == null) {
      it.repeats = false;
      it.saved = 0;
      it.savedForDue = null;
      // If dueDate was in a future month, pull it back to this paid month so it doesn't stay active.
      if (it.dueDate != null &&
          (it.dueDate!.year * 12 + it.dueDate!.month) > (y * 12 + m)) {
        it.dueDate = DateTime(y, m, it.dueDate!.day);
      }
    } else {
      final cleanNext = _dateOnly(nextDueDate);
      it.dueDate = cleanNext;
      it.created = today;
      it.saved = nextSaved;
      it.savedForDue = cleanNext;
      // Make sure the newly chosen due month isn't pre-marked paid.
      paid.remove(_pk(it, cleanNext.year, cleanNext.month));
    }
    notifyListeners();
  }

  Item? findItem(int id) {
    for (final s in stages) {
      for (final i in s.items) {
        if (i.id == id) return i;
      }
    }
    return null;
  }

  Stage? stageOf(Item it) {
    for (final s in stages) {
      if (s.items.contains(it)) return s;
    }
    return null;
  }

  void changed() => notifyListeners();

  void reset() {
    ready = false;
    mode = FunnelMode.direct;
    overrideDate = null;
    stages = [];
    txns.clear();
    paid.clear();
    notifyListeners();
  }

  DateTime get weekStartNow => periodStartOf(now);

  DateTime get weekEndNow {
    final s = weekStartNow;
    return DateTime(s.year, s.month, s.day + periodDays - 1);
  }

  /// Next due date for a bill (an unpaid overdue one this month counts).
  DateTime? nextDue(Item it, DateTime currentDay) {
    if (it.dueDate == null) return null;
    final cur = it.occurrenceIn(currentDay.year, currentDay.month);
    if (cur != null &&
        cur.isBefore(currentDay) &&
        !isPaid(it, cur.year, cur.month)) {
      return cur;
    }
    for (var k = 0; k < 36; k++) {
      final base = DateTime(currentDay.year, currentDay.month + k, 1);
      final occ = it.occurrenceIn(base.year, base.month);
      if (occ != null &&
          !occ.isBefore(currentDay) &&
          !isPaid(it, occ.year, occ.month)) {
        return occ;
      }
    }
    return null;
  }

  /// Money already set aside for a bill's active cycle.
  double savedFor(Item it, DateTime currentDay) {
    if (it.kind != Kind.bill ||
        it.percent ||
        it.saved <= 0 ||
        it.dueDate == null) {
      return 0;
    }
    final due = nextDue(it, currentDay);
    if (due == null) return 0;
    if (isPaid(it, due.year, due.month)) return 0;
    if (it.savedForDue != null) {
      return (it.savedForDue!.year == due.year &&
              it.savedForDue!.month == due.month)
          ? it.saved
          : 0;
    }
    final pm = DateTime(due.year, due.month - 1, 1);
    final prev = it.occurrenceIn(pm.year, pm.month);
    final start = prev ?? it.created;
    return start.isAfter(it.created) ? 0 : it.saved;
  }

  /// Weekly slice info using ONLY full Sunday-Saturday weeks strictly before
  /// the due date's week so the full bill is ready the Saturday before due date.
  Cycle? cycleFor(Item it, DateTime currentDay, double fullAmt,
      {bool ignorePaid = false}) {
    if (it.kind != Kind.bill || it.dueDate == null) return null;
    final due = nextDue(it, currentDay);
    if (due == null) return null;
    final overdue = due.isBefore(currentDay);
    final isP = !ignorePaid && isPaid(it, due.year, due.month);

    final pm = DateTime(due.year, due.month - 1, 1);
    final prev = it.occurrenceIn(pm.year, pm.month);
    var start = prev ?? it.created;
    if (start.isBefore(it.created)) start = it.created;

    final startWeek = periodStartOf(start);
    final dueWeek = periodStartOf(due);
    // Number of full Sun-Sat weeks from startWeek up to the Saturday before dueWeek.
    final fullWeeks = (daysBetween(startWeek, dueWeek) ~/ periodDays).clamp(0, 52);
    final totalWeeks = fullWeeks < 1 ? 1 : fullWeeks;
    final saved = savedFor(it, currentDay);
    final need = fullAmt - saved > 0 ? fullAmt - saved : 0.0;

    final double slice;
    if (isP) {
      slice = 0.0;
    } else if (overdue || fullWeeks < 1) {
      slice = need;
    } else {
      slice = need / fullWeeks;
    }

    return Cycle(
        due, startWeek, dueWeek, fullAmt, totalWeeks, slice, overdue, isP);
  }

  /// Target amount that should be accumulated in [it] by the end of [weekStart].
  double _targetByWeek(
      Item it, DateTime weekStart, DateTime currentDay, double fullAmt,
      {required bool isCurrent}) {
    final sv = savedFor(it, currentDay);
    final cyc = cycleFor(
      it,
      isCurrent ? currentDay : weekStart,
      fullAmt,
      ignorePaid: !isCurrent && isPaid(it, currentDay.year, currentDay.month),
    );
    if (cyc == null) return fullAmt;
    if (cyc.paid) return 0.0;
    if (cyc.overdue || !weekStart.isBefore(cyc.dueWeek)) {
      return fullAmt;
    }
    if (weekStart.isBefore(cyc.startWeek)) {
      return sv.clamp(0.0, fullAmt).toDouble();
    }
    final elapsedWeeks = (daysBetween(cyc.startWeek, weekStart) ~/ periodDays) + 1;
    final clampedWeeks = elapsedWeeks.clamp(1, cyc.totalPeriods);
    return (sv + cyc.perPeriod * clampedWeeks).clamp(0.0, fullAmt).toDouble();
  }

  /// Pours a single week's [weekIncome] and [weekItemSpent] / [weekFreeSpent]
  /// down the funnel:
  /// - Bills accumulate week-by-week across full weeks before due date and skip
  ///   any bill that already has enough money for that week's target.
  /// - Lower funnel parts (Part 2 %, fun money, etc.) keep their accumulated
  ///   money across weeks instead of resetting to zero on Sunday.
  void _pourWeek({
    required Plan p,
    required DateTime currentDay,
    required bool split,
    required DateTime weekStart,
    required bool isCurrent,
    required double weekIncome,
    required Map<int, double> weekItemSpent,
    required double weekFreeSpent,
  }) {
    if (isCurrent || !split) p.received += weekIncome;

    bool isWeeklyBill(Item? it) =>
        split &&
        it != null &&
        it.kind == Kind.bill &&
        !it.percent &&
        it.dueDate != null;

    final countedSpent = <int, double>{};
    weekItemSpent.forEach((id, sp) {
      final it = findItem(id);
      if (isWeeklyBill(it) && !isCurrent) return;
      countedSpent[id] = sp;
      p.spent[id] = (p.spent[id] ?? 0) + sp;
    });

    double pool = weekIncome;
    for (var s = 0; s < stages.length; s++) {
      final st = stages[s];
      p.poolBefore[s] = p.poolBefore[s] + pool;
      final inflow = pool;
      double tt = 0, ff = 0;

      final ordered = [
        ...st.items.where((i) => !i.percent),
        ...st.items.where((i) => i.percent),
      ];

      for (final it in ordered) {
        final fullAmt = it.amount(inflow);
        final existed = !weekStart.isBefore(periodStartOf(it.created));
        final sv = savedFor(it, currentDay);
        final alreadyFunded = p.funded[it.id] ?? 0.0;

        double targetNow = 0.0;
        double neededNow = 0.0;

        if (!existed) {
          targetNow = 0.0;
          neededNow = 0.0;
        } else if (isWeeklyBill(it)) {
          final cyc = cycleFor(
            it,
            isCurrent ? currentDay : weekStart,
            fullAmt,
            ignorePaid:
                !isCurrent && isPaid(it, currentDay.year, currentDay.month),
          );
          if (cyc != null && isCurrent) {
            p.cycles[it.id] = cyc;
          }
          targetNow = _targetByWeek(it, weekStart, currentDay, fullAmt,
              isCurrent: isCurrent);
          neededNow = (targetNow - alreadyFunded)
              .clamp(0.0, double.infinity)
              .toDouble();
        } else {
          final netFull = fullAmt - sv > 0 ? fullAmt - sv : 0.0;
          targetNow = netFull;
          neededNow =
              (netFull - alreadyFunded).clamp(0.0, double.infinity).toDouble();
        }

        // Skip bills already filled for this week's target; for non-bill
        // percent items, pour their share of this week's inflow on top of
        // whatever money stayed from earlier weeks.
        final double f;
        if (isWeeklyBill(it)) {
          f = neededNow <= 0.005 || pool <= 0.0
              ? 0.0
              : (pool < neededNow ? pool : neededNow);
        } else {
          f = targetNow <= 0.005 || pool <= 0.0
              ? 0.0
              : (pool < targetNow ? pool : targetNow);
        }

        pool -= f;
        if (isWeeklyBill(it)) {
          p.target[it.id] = targetNow;
          p.funded[it.id] = alreadyFunded + f;
        } else {
          p.target[it.id] = (p.target[it.id] ?? 0.0) + targetNow;
          p.funded[it.id] = alreadyFunded + f;
        }
        tt += targetNow;
        ff += f;
      }

      if (split) {
        double stageT = 0, stageF = 0;
        for (final it in st.items) {
          stageT += p.target[it.id] ?? 0.0;
          stageF += p.funded[it.id] ?? 0.0;
        }
        p.stageTarget[s] = stageT;
        p.stageFunded[s] = stageF;
      } else {
        p.stageTarget[s] = p.stageTarget[s] + tt;
        p.stageFunded[s] = p.stageFunded[s] + ff;
      }
      p.poolAfter[s] = p.poolAfter[s] + pool;
    }

    double over = 0;
    countedSpent.forEach((id, s) {
      final f = p.funded[id] ?? 0.0;
      if (s > f) over += s - f;
    });
    p.free += pool - weekFreeSpent - over;
  }

  Plan plan() {
    final p = Plan();
    final currentDay = today;
    final split = mode == FunnelMode.split;

    for (var s = 0; s < stages.length; s++) {
      p.poolBefore.add(0);
      p.poolAfter.add(0);
      p.stageTarget.add(0);
      p.stageFunded.add(0);
    }

    // Seed any money already set aside ("saved") for bills so it counts toward
    // the bill right away and isn't lost across week changes.
    for (var si = 0; si < stages.length; si++) {
      for (final it in stages[si].items) {
        final sv = savedFor(it, currentDay);
        if (sv > 0) {
          p.funded[it.id] = sv;
        }
        // Fun money can start with a balance the person already had.
        if (it.kind == Kind.fun && it.saved > 0) {
          p.funded[it.id] = it.saved;
          p.target[it.id] = it.saved;
          p.stageFunded[si] += it.saved;
          p.stageTarget[si] += it.saved;
        }
      }
    }

    final monthTxns = txns.where((t) => isSameMonthAsNow(t.date)).toList();
    if (!split) {
      double freeSpent = 0;
      final itemSpent = <int, double>{};
      double received = 0;
      for (final t in monthTxns) {
        if (t.income) {
          if (t.dest == null) received += t.amount;
        } else if (t.itemId != null && findItem(t.itemId!) != null) {
          itemSpent[t.itemId!] = (itemSpent[t.itemId!] ?? 0) + t.amount;
        } else {
          freeSpent += t.amount;
        }
      }
      _pourWeek(
        p: p,
        currentDay: currentDay,
        split: false,
        weekStart: periodStartOf(currentDay),
        isCurrent: true,
        weekIncome: received,
        weekItemSpent: itemSpent,
        weekFreeSpent: freeSpent,
      );
      _applyDirect(p, monthTxns, (t) => true);
      return p;
    }

    final currentWeek = periodStartOf(currentDay);
    final weekEnd = DateTime(
        currentWeek.year, currentWeek.month, currentWeek.day + periodDays);
    final weeksMap = <DateTime, List<Txn>>{};
    for (final t in txns) {
      final d = _dateOnly(t.date);
      if (!d.isBefore(weekEnd)) continue;
      weeksMap.putIfAbsent(periodStartOf(d), () => []).add(t);
    }

    var firstWeek = currentWeek;
    for (final ws in weeksMap.keys) {
      if (ws.isBefore(firstWeek)) firstWeek = ws;
    }
    for (final st in stages) {
      for (final it in st.items) {
        final cw = periodStartOf(it.created);
        if (cw.isBefore(firstWeek)) firstWeek = cw;
      }
    }

    for (var ws = firstWeek;
        !ws.isAfter(currentWeek);
        ws = DateTime(ws.year, ws.month, ws.day + periodDays)) {
      final wTxns = weeksMap[ws] ?? const <Txn>[];
      double wInc = 0;
      double wFreeSpent = 0;
      final wItemSpent = <int, double>{};
      for (final t in wTxns) {
        if (t.income) {
          if (t.dest == null) wInc += t.amount;
        } else if (t.itemId != null && findItem(t.itemId!) != null) {
          wItemSpent[t.itemId!] = (wItemSpent[t.itemId!] ?? 0) + t.amount;
        } else {
          wFreeSpent += t.amount;
        }
      }
      _pourWeek(
        p: p,
        currentDay: currentDay,
        split: true,
        weekStart: ws,
        isCurrent: ws == currentWeek,
        weekIncome: wInc,
        weekItemSpent: wItemSpent,
        weekFreeSpent: wFreeSpent,
      );
    }

    _applyDirect(p, weeksMap.values.expand((x) => x),
        (t) => periodStartOf(_dateOnly(t.date)) == currentWeek);
    return p;
  }

  /// Money the person put straight into one spot (skips the funnel order).
  void _applyDirect(Plan p, Iterable<Txn> list, bool Function(Txn) counts) {
    for (final t in list) {
      if (!t.income || t.dest == null) continue;
      final it = t.dest == -1 ? null : findItem(t.dest!);
      if (it == null) {
        p.free += t.amount; // free money (or the item no longer exists)
      } else {
        p.funded[it.id] = (p.funded[it.id] ?? 0) + t.amount;
        for (var i = 0; i < stages.length; i++) {
          if (stages[i].items.contains(it)) p.stageFunded[i] += t.amount;
        }
      }
      if (counts(t)) p.received += t.amount;
    }
  }
}

final store = Store();

String money(double v) => '${v < 0 ? '-' : ''}\$${v.abs().toStringAsFixed(2)}';

double billAmount(Item it, Plan p) {
  final cyc = p.cycles[it.id];
  if (cyc != null) return cyc.fullAmount;
  return it.percent ? (p.target[it.id] ?? 0) : it.value;
}

// ====================== DESIGN SYSTEM ======================
class _SleekPalette {
  static const bg = Color(0xFF060911);
  static const surface = Color(0xFF0D1322);
  static const surfaceElevated = Color(0xFF131C31);
  static const border = Color(0xFF1E293B);
  static const borderBright = Color(0xFF2E3D56);
  static const accent = Color(0xFF2DD4BF);
  static const accentCyan = Color(0xFF38BDF8);
  static const emerald = Color(0xFF34D399);
  static const amber = Color(0xFFFBBF24);
  static const rose = Color(0xFFFB7185);
  static const textMuted = Color(0xFF94A3B8);
}

const TextStyle tabularStyle =
    TextStyle(fontFeatures: [FontFeature.tabularFigures()]);

bool isDark(BuildContext c) => Theme.of(c).brightness == Brightness.dark;
Color goodBg(BuildContext c) =>
    isDark(c) ? const Color(0x1F34D399) : Colors.green.shade100;
Color warnBg(BuildContext c) =>
    isDark(c) ? const Color(0x1FFBBF24) : Colors.orange.shade100;
Color badBg(BuildContext c) =>
    isDark(c) ? const Color(0x1FFB7185) : Colors.red.shade100;
Color goodText(BuildContext c) =>
    isDark(c) ? _SleekPalette.emerald : Colors.green.shade700;
Color warnText(BuildContext c) =>
    isDark(c) ? _SleekPalette.amber : Colors.orange.shade800;
Color badText(BuildContext c) =>
    isDark(c) ? _SleekPalette.rose : Colors.red.shade700;
Color mutedText(BuildContext c) =>
    isDark(c) ? _SleekPalette.textMuted : Theme.of(c).colorScheme.onSurfaceVariant;

Widget statusPill(BuildContext context, String text, Color fg, Color bg,
    {IconData? icon}) {
  if (!store.sleek) {
    return Text(text, style: TextStyle(fontSize: 12, color: fg));
  }
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(999),
      border: Border.all(color: fg.withValues(alpha: 0.3)),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Icon(icon, size: 11, color: fg),
          const SizedBox(width: 4),
        ],
        Text(text,
            style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: fg,
                letterSpacing: 0.2)),
      ],
    ),
  );
}

/// Progress bar:
/// - Emerald/green: full & untouched (reaches target)
/// - Amber/yellow: partially funded or partially spent down
/// - Rose/red: overspent
/// - Grey: empty
Widget fundBar(BuildContext context, double current, double target,
    {bool spentSome = false, bool overspent = false}) {
  final dark = isDark(context);
  final full =
      !spentSome && !overspent && target > 0 && current >= target - 0.005;
  final v = target <= 0 ? 0.0 : (current / target).clamp(0.0, 1.0).toDouble();

  if (!store.sleek) {
    final color = overspent
        ? Colors.red
        : (full
            ? Colors.green
            : (current > 0 ? Colors.amber : Colors.grey));
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: LinearProgressIndicator(
        value: v,
        minHeight: 8,
        color: color,
        backgroundColor: Colors.grey.shade300,
      ),
    );
  }

  final List<Color> gradColors = overspent
      ? const [Color(0xFFE11D48), Color(0xFFFB7185)]
      : (full
          ? const [Color(0xFF10B981), Color(0xFF34D399)]
          : (current > 0
              ? const [Color(0xFFF59E0B), Color(0xFFFBBF24)]
              : const [Color(0xFF334155), Color(0xFF475569)]));

  return Container(
    height: 7,
    width: double.infinity,
    decoration: BoxDecoration(
      color: dark ? Colors.white.withValues(alpha: 0.07) : Colors.grey.shade300,
      borderRadius: BorderRadius.circular(999),
    ),
    child: FractionallySizedBox(
      alignment: Alignment.centerLeft,
      widthFactor: overspent ? 1.0 : v,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutCubic,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(999),
          gradient: LinearGradient(colors: gradColors),
          boxShadow: (current > 0 || overspent)
              ? [
                  BoxShadow(
                    color: gradColors.last.withValues(alpha: 0.35),
                    blurRadius: 8,
                    offset: const Offset(0, 1),
                  )
                ]
              : null,
        ),
      ),
    ),
  );
}

/// Big top card (sleek obsidian-teal glass card in sleek mode).
Widget heroCard(BuildContext context, Widget child) {
  if (!store.sleek) {
    return Card(
      color: Theme.of(context).colorScheme.primaryContainer,
      child: Padding(padding: const EdgeInsets.all(12), child: child),
    );
  }
  return Container(
    margin: const EdgeInsets.only(bottom: 6),
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(26),
      gradient: const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          Color(0xFF0F292E),
          Color(0xFF0C1A2B),
          Color(0xFF09111E),
        ],
      ),
      border: Border.all(
          color: _SleekPalette.accent.withValues(alpha: 0.35), width: 1.2),
      boxShadow: [
        BoxShadow(
          color: const Color(0xFF0D9488).withValues(alpha: 0.18),
          blurRadius: 32,
          offset: const Offset(0, 14),
        ),
      ],
    ),
    child: Stack(
      children: [
        Positioned(
          right: -30,
          top: -30,
          child: Container(
            width: 140,
            height: 140,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  _SleekPalette.accent.withValues(alpha: 0.18),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        ),
        Padding(padding: const EdgeInsets.all(22), child: child),
      ],
    ),
  );
}

/// The connector between funnel parts.
Widget flowConnector(BuildContext context, String label) {
  final cs = Theme.of(context).colorScheme;
  if (!store.sleek) {
    return Column(children: [
      Icon(Icons.arrow_downward, color: cs.outline),
      Text(label, style: TextStyle(color: cs.outline, fontSize: 12)),
    ]);
  }
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Column(
      children: [
        Container(
          width: 1.5,
          height: 10,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                _SleekPalette.accent.withValues(alpha: 0.1),
                _SleekPalette.accent.withValues(alpha: 0.6),
              ],
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: _SleekPalette.borderBright),
            color: _SleekPalette.surfaceElevated,
            boxShadow: const [
              BoxShadow(
                  color: Color(0x33000000), blurRadius: 8, offset: Offset(0, 3)),
            ],
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.south_rounded,
                size: 13, color: _SleekPalette.accent),
            const SizedBox(width: 6),
            Text(label,
                style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: Color(0xFFCBD5E1),
                    letterSpacing: 0.1)),
          ]),
        ),
        Container(
          width: 1.5,
          height: 10,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                _SleekPalette.accent.withValues(alpha: 0.6),
                _SleekPalette.accent.withValues(alpha: 0.1),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}

/// Theme for both looks.
ThemeData buildTheme(bool sleek) {
  if (!sleek) {
    return ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true);
  }
  const accent = _SleekPalette.accent;
  const bg = _SleekPalette.bg;
  const card = _SleekPalette.surface;
  const line = _SleekPalette.border;

  final scheme =
      ColorScheme.fromSeed(seedColor: accent, brightness: Brightness.dark)
          .copyWith(
    surface: bg,
    surfaceContainer: card,
    surfaceContainerHigh: _SleekPalette.surfaceElevated,
    primary: accent,
    onPrimary: const Color(0xFF042F2E),
    primaryContainer: const Color(0xFF113836),
    onPrimaryContainer: const Color(0xFFCCFBF1),
    secondary: _SleekPalette.accentCyan,
    outline: const Color(0xFF64748B),
    outlineVariant: line,
    onSurfaceVariant: _SleekPalette.textMuted,
  );
  RoundedRectangleBorder round(double r) =>
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(r));
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: bg,
    appBarTheme: const AppBarTheme(
      backgroundColor: bg,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      centerTitle: false,
    ),
    cardTheme: CardThemeData(
      color: card,
      elevation: 0,
      margin: const EdgeInsets.symmetric(vertical: 6),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: const BorderSide(color: line),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: _SleekPalette.surfaceElevated,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: line),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: line),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: accent, width: 1.5),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: const Color(0xFF0A0F1D),
      indicatorColor: const Color(0xFF133B3A),
      height: 70,
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return TextStyle(
          fontSize: 11.5,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          color: selected ? accent : _SleekPalette.textMuted,
        );
      }),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: accent,
      foregroundColor: const Color(0xFF042F2E),
      elevation: 4,
      shape: round(18),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: card,
      showDragHandle: true,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: _SleekPalette.surfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: const BorderSide(color: _SleekPalette.borderBright),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: _SleekPalette.surfaceElevated,
      shape: const StadiumBorder(),
      side: const BorderSide(color: line),
      selectedColor: const Color(0xFF134E4A),
      labelStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: round(14),
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        shape: round(14),
        side: const BorderSide(color: _SleekPalette.borderBright),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      ),
    ),
    dividerTheme: const DividerThemeData(color: line, thickness: 1),
  );
}

// ====================== APP ======================
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await store.load();
  runApp(const BudgetApp());
}

class BudgetApp extends StatelessWidget {
  const BudgetApp({super.key});
  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: store,
      builder: (_, _) => MaterialApp(
        title: 'Budget Funnel',
        debugShowCheckedModeBanner: false,
        theme: buildTheme(store.sleek),
        home: AnimatedBuilder(
          animation: store,
          builder: (_, _) =>
              store.ready ? const HomePage() : const OnboardPage(),
        ),
      ),
    );
  }
}

// ====================== ONBOARDING ======================
class OnboardPage extends StatefulWidget {
  const OnboardPage({super.key});
  @override
  State<OnboardPage> createState() => _OnboardPageState();
}

class _OnboardPageState extends State<OnboardPage> {
  final Stage first = Stage('Bills & Needs', []);
  FunnelMode mode = FunnelMode.direct;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        scrolledUnderElevation: 0,
        title: Row(
          children: [
            if (store.sleek) ...[
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: const Color(0xFF113836),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                      color: _SleekPalette.accent.withValues(alpha: 0.4)),
                ),
                child: const Icon(Icons.filter_alt_rounded,
                    size: 18, color: _SleekPalette.accent),
              ),
              const SizedBox(width: 10),
            ],
            const Text('Welcome',
                style: TextStyle(fontWeight: FontWeight.w700)),
          ],
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('How should your funnel work?',
              style: Theme.of(context)
                  .textTheme
                  .titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          ModeCards(mode: mode, onChanged: (m) => setState(() => mode = m)),
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('You can change this any time in Settings.',
                style: TextStyle(fontSize: 12, color: mutedText(context))),
          ),
          const SizedBox(height: 24),
          Text('What do you need to budget for?',
              style: Theme.of(context)
                  .textTheme
                  .titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700)),
          Text(
              'Add your bills and needs. They become Part 1 of your funnel. If you already have money set aside for one, enter it when you add it.',
              style: TextStyle(color: mutedText(context))),
          const SizedBox(height: 10),
          for (final it in first.items)
            Card(
              child: ListTile(
                leading: CircleAvatar(
                  backgroundColor: store.sleek
                      ? _SleekPalette.surfaceElevated
                      : Theme.of(context).colorScheme.primaryContainer,
                  child: Icon(
                    it.kind == Kind.bill
                        ? Icons.receipt_long_rounded
                        : Icons.celebration_rounded,
                    size: 19,
                    color: store.sleek ? _SleekPalette.accent : null,
                  ),
                ),
                title: Text(it.name,
                    style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text(it.dueDate == null
                    ? (it.percent ? '${it.value}%' : 'No due date')
                    : 'Due ${longDate(it.dueDate!)}'),
                trailing: Text(
                  it.percent ? '${it.value}%' : money(it.value),
                  style: tabularStyle.copyWith(
                      fontWeight: FontWeight.w700, fontSize: 14),
                ),
                onTap: () async {
                  await showItemSheet(context, first, it);
                  setState(() {});
                },
              ),
            ),
          const SizedBox(height: 6),
          OutlinedButton.icon(
            icon: const Icon(Icons.add_rounded),
            label: const Text('Add something'),
            onPressed: () async {
              await showItemSheet(context, first, null);
              setState(() {});
            },
          ),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: first.items.isNotEmpty
                ? () {
                    store.mode = mode;
                    store.stages = [first];
                    store.ready = true;
                    store.changed();
                  }
                : null,
            child: const Text('Build my funnel'),
          ),
        ],
      ),
    );
  }
}

class ModeCards extends StatelessWidget {
  final FunnelMode mode;
  final ValueChanged<FunnelMode> onChanged;
  const ModeCards({super.key, required this.mode, required this.onChanged});

  Widget _card(BuildContext context, FunnelMode m, String title, String desc) {
    final cs = Theme.of(context).colorScheme;
    final selected = mode == m;
    return Card(
      color: selected ? cs.primaryContainer : null,
      shape: store.sleek
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: BorderSide(
                color: selected
                    ? _SleekPalette.accent.withValues(alpha: 0.7)
                    : _SleekPalette.border,
                width: selected ? 1.5 : 1,
              ),
            )
          : null,
      child: ListTile(
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        leading: Icon(
          selected
              ? Icons.radio_button_checked_rounded
              : Icons.radio_button_off_rounded,
          color: selected ? cs.primary : mutedText(context),
        ),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(desc, style: const TextStyle(height: 1.35)),
        ),
        onTap: () => onChanged(m),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      _card(
          context,
          FunnelMode.direct,
          'Direct funnel',
          'Monthly budget where money fills each bill in full, bills first, and leftover flows down into fun parts.'),
      _card(
          context,
          FunnelMode.split,
          'Weekly concrete layers',
          'Splits remaining bill amounts across full Sun–Sat weeks before the due date, skips already-filled bills, and keeps lower funnel money across weeks.'),
    ]);
  }
}

class LookCards extends StatelessWidget {
  const LookCards({super.key});

  Widget _card(BuildContext context, bool value, String title, String desc,
      IconData icon) {
    final cs = Theme.of(context).colorScheme;
    final on = store.sleek == value;
    return Card(
      color: on ? cs.primaryContainer : null,
      shape: store.sleek
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: BorderSide(
                color: on
                    ? _SleekPalette.accent.withValues(alpha: 0.7)
                    : _SleekPalette.border,
                width: on ? 1.5 : 1,
              ),
            )
          : null,
      child: ListTile(
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        leading: Icon(icon, color: on ? cs.primary : mutedText(context)),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
        subtitle: Text(desc),
        trailing: Icon(
            on ? Icons.check_circle_rounded : Icons.circle_outlined,
            color: on ? cs.primary : mutedText(context)),
        onTap: () {
          store.sleek = value;
          store.changed();
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      _card(context, true, 'Sleek',
          'Refined dark interface with layered cards, pills, and gradients.',
          Icons.auto_awesome_rounded),
      _card(context, false, 'Simple',
          'The original light, straightforward layout.', Icons.light_mode_rounded),
    ]);
  }
}

class TestDateCard extends StatelessWidget {
  const TestDateCard({super.key});

  Future<void> _pick(BuildContext context) async {
    final initial = store.today;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2020),
      lastDate: DateTime(2040),
      helpText: 'Pick simulated "current" date',
    );
    if (picked != null) {
      store.setTestDate(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final custom = store.overrideDate != null;
    final activeDate = store.today;

    return Card(
      child: Padding(
        padding: EdgeInsets.all(store.sleek ? 16 : 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Icon(Icons.science_rounded,
                        size: 18,
                        color: store.sleek ? _SleekPalette.accentCyan : null),
                    const SizedBox(width: 8),
                    Text('Simulated current date',
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700)),
                  ],
                ),
                statusPill(
                  context,
                  custom ? 'Testing' : 'Real today',
                  custom ? warnText(context) : goodText(context),
                  custom ? warnBg(context) : goodBg(context),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Active date: ${longDate(activeDate)}',
              style: tabularStyle.copyWith(
                  fontWeight: FontWeight.w700, fontSize: 15),
            ),
            const SizedBox(height: 2),
            Text(
              'Weeks run Sunday–Saturday. Use the day and week buttons (forward or back) to test weekly bill steps and due dates.',
              style: TextStyle(fontSize: 12, color: mutedText(context)),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.calendar_today_rounded, size: 17),
                  label: const Text('Pick date'),
                  onPressed: () => _pick(context),
                ),
                OutlinedButton(
                  onPressed: () => store.shiftTestDate(-7),
                  child: const Text('-7 days'),
                ),
                OutlinedButton(
                  onPressed: () => store.shiftTestDate(-1),
                  child: const Text('-1 day'),
                ),
                OutlinedButton(
                  onPressed: () => store.shiftTestDate(1),
                  child: const Text('+1 day'),
                ),
                OutlinedButton(
                  onPressed: () => store.shiftTestDate(7),
                  child: const Text('+7 days'),
                ),
                if (custom)
                  TextButton.icon(
                    icon: const Icon(Icons.today_rounded, size: 17),
                    label: const Text('Reset to today'),
                    onPressed: () => store.setTestDate(null),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(scrolledUnderElevation: 0, title: const Text('Settings')),
      body: AnimatedBuilder(
        animation: store,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text('Funnel type',
                style: Theme.of(context)
                    .textTheme
                    .titleLarge
                    ?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            ModeCards(
              mode: store.mode,
              onChanged: (m) {
                store.mode = m;
                store.changed();
              },
            ),
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                  'Switch whenever you like. Your bills, parts, and transactions are kept.',
                  style: TextStyle(fontSize: 12, color: mutedText(context))),
            ),
            const SizedBox(height: 16),
            Text('Bill split: figure out bills every…',
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final n in [1, 2, 3, 4, 6, 8])
                ChoiceChip(
                  label: Text(n == 1 ? 'Every week' : 'Every $n weeks'),
                  selected: store.periodWeeks == n,
                  onSelected: (_) => store.setPeriodWeeks(n),
                ),
            ]),
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                  'Each bill is divided over the full periods before its due date, and the amount you need resets at the start of each period. Changing it starts a new period this week. Only used in Bill split.',
                  style: TextStyle(fontSize: 12, color: mutedText(context))),
            ),
            const Divider(height: 32),
            Text('Look & feel',
                style: Theme.of(context)
                    .textTheme
                    .titleLarge
                    ?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            const LookCards(),
            const Divider(height: 32),
            Text('Testing',
                style: Theme.of(context)
                    .textTheme
                    .titleLarge
                    ?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            const TestDateCard(),
            const Divider(height: 32),
            OutlinedButton.icon(
              icon: const Icon(Icons.restart_alt_rounded),
              label: const Text('Start over (erases everything)'),
              onPressed: () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('Start over?'),
                    content: const Text(
                        'This erases your parts, bills, and transactions.'),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: const Text('Cancel')),
                      FilledButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: const Text('Erase')),
                    ],
                  ),
                );
                if (ok == true && context.mounted) {
                  Navigator.pop(context);
                  store.reset();
                }
              },
            ),
          ],
        ),
      ),
    );
  }
}

// ====================== HOME ======================
class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int tab = 0;

  @override
  Widget build(BuildContext context) {
    const titles = ['My Funnel', 'Bill Calendar', 'Activity'];
    return Scaffold(
      appBar: AppBar(
        scrolledUnderElevation: 0,
        title: Row(
          children: [
            if (store.sleek) ...[
              Container(
                width: 8,
                height: 8,
                margin: const EdgeInsets.only(right: 10),
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  color: _SleekPalette.accent,
                  boxShadow: [
                    BoxShadow(color: _SleekPalette.accent, blurRadius: 8),
                  ],
                ),
              ),
            ],
            Text(titles[tab],
                style: const TextStyle(
                    fontWeight: FontWeight.w800, letterSpacing: -0.4)),
          ],
        ),
        actions: [
          AnimatedBuilder(
            animation: store,
            builder: (context, _) => IconButton(
              icon: const Icon(Icons.undo_rounded),
              tooltip: 'Undo last change',
              onPressed: store.canUndo
                  ? () {
                      store.undo();
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                        content: Text('Undid the last change'),
                        duration: Duration(seconds: 2),
                      ));
                    }
                  : null,
            ),
          ),
          if (store.overrideDate != null)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: InkWell(
                borderRadius: BorderRadius.circular(999),
                onTap: () => Navigator.push(context,
                    MaterialPageRoute(builder: (_) => const SettingsPage())),
                child: statusPill(
                  context,
                  shortDate(store.today),
                  warnText(context),
                  warnBg(context),
                  icon: Icons.science_rounded,
                ),
              ),
            ),
          if (store.sleek)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: statusPill(
                context,
                store.mode == FunnelMode.split ? 'Weekly Layers' : 'Direct',
                _SleekPalette.accent,
                const Color(0xFF113836),
              ),
            ),
          IconButton(
            icon: const Icon(Icons.tune_rounded),
            tooltip: 'Settings',
            onPressed: () => Navigator.push(context,
                MaterialPageRoute(builder: (_) => const SettingsPage())),
          )
        ],
      ),
      body: [
        const FunnelView(),
        const CalendarView(),
        const TransactionsView()
      ][tab],
      floatingActionButton: FloatingActionButton.extended(
        icon: const Icon(Icons.add_rounded),
        label: const Text('Transaction',
            style: TextStyle(fontWeight: FontWeight.w700)),
        onPressed: () => showTxnSheet(context, income: true),
      ),
      bottomNavigationBar: Container(
        decoration: store.sleek
            ? const BoxDecoration(
                border: Border(top: BorderSide(color: _SleekPalette.border)))
            : null,
        child: NavigationBar(
          selectedIndex: tab,
          onDestinationSelected: (i) => setState(() => tab = i),
          destinations: const [
            NavigationDestination(
                icon: Icon(Icons.filter_alt_outlined),
                selectedIcon: Icon(Icons.filter_alt_rounded),
                label: 'Funnel'),
            NavigationDestination(
                icon: Icon(Icons.calendar_month_outlined),
                selectedIcon: Icon(Icons.calendar_month_rounded),
                label: 'Calendar'),
            NavigationDestination(
                icon: Icon(Icons.swap_vert_rounded),
                selectedIcon: Icon(Icons.swap_vert_circle_rounded),
                label: 'Activity'),
          ],
        ),
      ),
    );
  }
}

// ====================== FUNNEL ======================
class _Weekly {
  final Item item;
  final double perWeek;
  final int weeks;
  final DateTime due;
  _Weekly(this.item, this.perWeek, this.weeks, this.due);
}

class FunnelView extends StatelessWidget {
  const FunnelView({super.key});

  Future<void> renameStage(BuildContext context, Stage st) async {
    final c = TextEditingController(text: st.name);
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Rename part'),
        content: TextField(controller: c, autofocus: true),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Save')),
        ],
      ),
    );
    if (ok == true && c.text.trim().isNotEmpty) {
      st.name = c.text.trim();
      store.changed();
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
        animation: store, builder: (context, _) => _body(context));
  }

  Widget _body(BuildContext context) {
    final p = store.plan();
    final today = store.today;
    final split = store.mode == FunnelMode.split;
    final children = <Widget>[];

    // ---- top card ----
    children.add(heroCard(
      context,
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(split ? 'ADDED THIS WEEK' : 'MONEY ADDED THIS MONTH',
                  style: TextStyle(
                      fontSize: 11,
                      letterSpacing: 1.4,
                      fontWeight: FontWeight.w700,
                      color: store.sleek ? _SleekPalette.accent : null)),
              if (store.sleek)
                statusPill(
                  context,
                  'Free: ${money(p.free)}',
                  p.free < 0 ? _SleekPalette.rose : _SleekPalette.emerald,
                  p.free < 0 ? badBg(context) : goodBg(context),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(money(p.received),
              style: Theme.of(context).textTheme.displaySmall?.copyWith(
                  fontWeight: FontWeight.w800,
                  letterSpacing: -1.2,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: store.sleek ? Colors.white : null)),
          if (split)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                  '${store.periodWeeks == 1 ? 'This week' : 'This ${store.periodWeeks}-week period'} (${shortDate(store.weekStartNow)} – ${shortDate(store.weekEndNow)}): bills split across the full ${store.periodWeeks == 1 ? 'weeks' : '${store.periodWeeks}-week periods'} before the due date; already-filled bills skip and lower funnel money stays across periods.',
                  style: TextStyle(
                      fontSize: 12.5,
                      height: 1.35,
                      color: store.sleek ? const Color(0xFF94A3B8) : null)),
            ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  style: store.sleek
                      ? FilledButton.styleFrom(
                          backgroundColor: _SleekPalette.accent,
                          foregroundColor: const Color(0xFF042F2E))
                      : null,
                  icon: const Icon(Icons.add_rounded, size: 19),
                  label: const Text('Add money (fills Part 1 first)'),
                  onPressed: () => showTxnSheet(context, income: true),
                ),
              ),
            ],
          ),
        ],
      ),
    ));

    // ---- weekly set-aside breakdown (direct mode) ----
    if (!split) {
      final weekly = <_Weekly>[];
      for (final st in store.stages) {
        for (final it in st.items) {
          if (it.kind != Kind.bill || it.dueDate == null) continue;
          final due = store.nextDue(it, today);
          if (due == null) continue;
          if (store.isPaid(it, due.year, due.month)) continue;
          final remaining = (p.target[it.id] ?? 0) - (p.funded[it.id] ?? 0);
          if (remaining <= 0.005) continue;
          final fullWeeks =
              daysBetween(weekStartOf(today), weekStartOf(due)) ~/ 7;
          final weeks = fullWeeks < 1 ? 1 : fullWeeks;
          weekly.add(_Weekly(it, remaining / weeks, weeks, due));
        }
      }
      weekly.sort((a, b) => a.due.compareTo(b.due));
      if (weekly.isNotEmpty) {
        final total = weekly.fold(0.0, (a, b) => a + b.perWeek);
        children.add(Card(
          child: Padding(
            padding: EdgeInsets.all(store.sleek ? 16 : 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        if (store.sleek) ...[
                          const Icon(Icons.timelapse_rounded,
                              size: 18, color: _SleekPalette.amber),
                          const SizedBox(width: 8),
                        ],
                        Text('Set aside this week',
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700)),
                      ],
                    ),
                    statusPill(
                      context,
                      '${money(total)}/wk',
                      warnText(context),
                      warnBg(context),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                    'Each unpaid bill is split evenly over the full weeks before its due date.',
                    style: TextStyle(fontSize: 12, color: mutedText(context))),
                const SizedBox(height: 10),
                for (final w in weekly)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${w.item.name}  •  ${daysBetween(today, w.due) <= 0 ? 'due now' : '${w.weeks} full wk${w.weeks == 1 ? '' : 's'}, due ${shortDate(w.due)}'}',
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                        Text('${money(w.perWeek)}/wk',
                            style: tabularStyle.copyWith(
                                fontWeight: FontWeight.w600, fontSize: 13)),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ));
      }
    }

    // ---- funnel parts ----
    for (var s = 0; s < store.stages.length; s++) {
      final st = store.stages[s];
      final tt = p.stageTarget[s];
      final ff = p.stageFunded[s];
      final factor = (1.0 - 0.035 * s).clamp(0.86, 1.0).toDouble();
      final stageComplete = tt > 0 && ff >= tt - 0.005;

      children.add(flowConnector(
          context,
          s == 0
              ? 'Money pours here first'
              : '${money(p.poolBefore[s])} flows down'));

      children.add(Align(
        alignment: Alignment.center,
        child: FractionallySizedBox(
          widthFactor: factor,
          child: Card(
            elevation: store.sleek ? 0 : 2,
            child: Padding(
              padding: EdgeInsets.all(store.sleek ? 18 : 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (store.sleek)
                    Container(
                      height: 3,
                      margin: const EdgeInsets.only(bottom: 12),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(3),
                        gradient: LinearGradient(
                          colors: stageComplete
                              ? const [Color(0xFF10B981), Color(0xFF34D399)]
                              : const [
                                  _SleekPalette.accent,
                                  _SleekPalette.accentCyan
                                ],
                        ),
                      ),
                    ),
                  Row(children: [
                    if (store.sleek) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: _SleekPalette.surfaceElevated,
                          borderRadius: BorderRadius.circular(8),
                          border:
                              Border.all(color: _SleekPalette.borderBright),
                        ),
                        child: Text('PART ${s + 1}',
                            style: const TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 0.8,
                                color: _SleekPalette.accent)),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: Text(
                          store.sleek ? st.name : 'Part ${s + 1}: ${st.name}',
                          style: Theme.of(context)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700)),
                    ),
                    PopupMenuButton<String>(
                      icon: Icon(Icons.more_horiz_rounded,
                          color: mutedText(context)),
                      onSelected: (v) {
                        if (v == 'rename') renameStage(context, st);
                        if (v == 'delete') {
                          store.stages.remove(st);
                          store.changed();
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'rename', child: Text('Rename')),
                        PopupMenuItem(
                            value: 'delete', child: Text('Remove this part')),
                      ],
                    ),
                  ]),
                  const SizedBox(height: 2),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('${money(ff)} of ${money(tt)} set',
                          style: tabularStyle.copyWith(
                              fontSize: 12.5, color: mutedText(context))),
                      if (tt > 0)
                        Text('${((ff / tt).clamp(0.0, 1.0) * 100).round()}%',
                            style: tabularStyle.copyWith(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: stageComplete
                                    ? goodText(context)
                                    : mutedText(context))),
                    ],
                  ),
                  const SizedBox(height: 6),
                  fundBar(context, ff, tt),
                  const SizedBox(height: 10),
                  for (final it in st.items) _itemTile(context, st, it, p),
                  const SizedBox(height: 4),
                  Center(
                    child: TextButton.icon(
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: const Text('Add item'),
                      onPressed: () => showItemSheet(context, st, null),
                    ),
                  ),
                  const Divider(),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('Passes down',
                          style: TextStyle(
                              fontSize: 12.5, color: mutedText(context))),
                      Text(money(p.poolAfter[s]),
                          style: tabularStyle.copyWith(
                              fontWeight: FontWeight.w700, fontSize: 14)),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ));
    }

    children.add(Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Center(
        child: OutlinedButton.icon(
          icon: const Icon(Icons.add_rounded),
          label: const Text('Add another part to the funnel'),
          onPressed: () {
            store.stages.add(Stage('New part', []));
            store.changed();
          },
        ),
      ),
    ));

    // ---- bottom: free money ----
    final left = p.free;
    children.add(flowConnector(context, 'What\'s left'));
    children.add(Card(
      color: store.sleek
          ? (left < 0 ? const Color(0xFF1F1118) : const Color(0xFF0B1F1D))
          : (left < 0 ? badBg(context) : goodBg(context)),
      shape: store.sleek
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(22),
              side: BorderSide(
                color: (left < 0 ? _SleekPalette.rose : _SleekPalette.emerald)
                    .withValues(alpha: 0.45),
              ),
            )
          : null,
      child: ListTile(
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
        leading: CircleAvatar(
          backgroundColor: left < 0 ? badBg(context) : goodBg(context),
          child: Icon(
              left < 0 ? Icons.warning_rounded : Icons.savings_rounded,
              color: left < 0 ? badText(context) : goodText(context)),
        ),
        title: Text(left < 0 ? 'Over budget' : 'Free money',
            style: const TextStyle(fontWeight: FontWeight.w700)),
        subtitle: Text('Spend it however you like',
            style: TextStyle(color: mutedText(context))),
        trailing: Text(money(left),
            style: Theme.of(context).textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: store.sleek
                      ? (left < 0 ? _SleekPalette.rose : _SleekPalette.emerald)
                      : null,
                )),
      ),
    ));

    children.add(const SizedBox(height: 84));
    return ListView(padding: const EdgeInsets.all(14), children: children);
  }

  Widget _itemTile(BuildContext context, Stage st, Item it, Plan p) {
    final today = store.today;
    final isBill = it.kind == Kind.bill;
    final t = p.target[it.id] ?? 0;
    final f = p.funded[it.id] ?? 0;
    final sp = p.spent[it.id] ?? 0;
    final left = f - sp;
    final overspent = sp > f + 0.005;
    final hasSpent = sp > 0.005;
    final cyc = p.cycles[it.id];
    final due = isBill ? store.nextDue(it, today) : null;
    final paid = isBill &&
        (due != null
            ? store.isPaid(it, due.year, due.month)
            : (it.dueDate != null &&
                store.isPaid(it, it.dueDate!.year, it.dueDate!.month)));
    final shortThisWeek = !paid && !hasSpent && t > f + 0.005;

    final savedNow = isBill ? store.savedFor(it, today) : 0.0;
    final sub = <String>[
      if (it.percent) '${it.value}%',
      if (paid && due == null) 'paid off',
      if (due != null) 'due ${shortDate(due)}',
      if (!isBill) 'fun money',
      if (cyc != null && !cyc.paid && !cyc.overdue && cyc.perPeriod > 0.005)
        '${money(cyc.perPeriod)}/${store.periodUnit} (${cyc.totalPeriods} full ${store.periodUnit}${cyc.totalPeriods == 1 ? '' : 's'}) of ${money(cyc.fullAmount)}',
      if (savedNow > 0.005) '${money(savedNow)} already saved',
      if (shortThisWeek) 'needs ${money(t - f)} more ${store.periodWeeks == 1 ? 'this week' : 'this period'}',
      if (cyc != null && cyc.overdue) 'overdue!',
      if (hasSpent) 'spent ${money(sp)} of ${money(f)} set',
      if (overspent) 'overspent by ${money(sp - f)}!',
    ].join(' • ');

    final rightLabel =
        hasSpent ? '${money(left)} left' : '${money(f)} / ${money(t)}';
    final barCurrent = hasSpent ? left : f;
    final barTarget = hasSpent ? (f > 0 ? f : t) : t;

    final content = Row(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Icon(
            isBill
                ? (paid
                    ? Icons.check_circle_rounded
                    : Icons.receipt_long_rounded)
                : Icons.celebration_rounded,
            size: 20,
            color: isBill
                ? (paid
                    ? goodText(context)
                    : (store.sleek ? _SleekPalette.accent : null))
                : (store.sleek ? _SleekPalette.accentCyan : null),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Expanded(
                  child: Text(it.name,
                      style: TextStyle(
                          fontWeight: FontWeight.w600,
                          decoration:
                              paid ? TextDecoration.lineThrough : null,
                          color: paid ? mutedText(context) : null)),
                ),
                Text(rightLabel,
                    style: tabularStyle.copyWith(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: overspent
                            ? badText(context)
                            : (hasSpent || shortThisWeek
                                ? warnText(context)
                                : null))),
              ]),
              if (sub.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(sub,
                      style: TextStyle(
                          fontSize: 11.5,
                          color: (overspent || (cyc?.overdue ?? false))
                              ? badText(context)
                              : (shortThisWeek
                                  ? warnText(context)
                                  : mutedText(context)))),
                ),
              const SizedBox(height: 6),
              fundBar(
                context,
                barCurrent,
                barTarget,
                spentSome: hasSpent,
                overspent: overspent,
              ),
            ],
          ),
        ),
        if (store.sleek) ...[
          const SizedBox(width: 6),
          Icon(Icons.chevron_right_rounded,
              size: 18, color: mutedText(context)),
        ],
      ],
    );

    if (!store.sleek) {
      return InkWell(
        onTap: () => showItemSheet(context, st, it),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: content,
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Material(
        color: _SleekPalette.surfaceElevated.withValues(alpha: 0.7),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: _SleekPalette.border),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () => showItemSheet(context, st, it),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, 8, 10, 10),
            child: content,
          ),
        ),
      ),
    );
  }
}

// ====================== ITEM SHEET ======================
Future<void> showItemSheet(BuildContext context, Stage st, Item? item) {
  return showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (_) => ItemSheet(stage: st, item: item),
  );
}

class ItemSheet extends StatefulWidget {
  final Stage stage;
  final Item? item;
  const ItemSheet({super.key, required this.stage, this.item});
  @override
  State<ItemSheet> createState() => _ItemSheetState();
}

class _ItemSheetState extends State<ItemSheet> {
  late TextEditingController nameC;
  late TextEditingController valC;
  late TextEditingController savedC;
  late bool percent;
  late Kind kind;
  late bool repeats;
  DateTime? dueDate;

  @override
  void initState() {
    super.initState();
    final it = widget.item;
    nameC = TextEditingController(text: it?.name ?? '');
    valC = TextEditingController(text: it == null ? '' : it.value.toString());
    savedC = TextEditingController(
        text: (it != null && it.saved > 0) ? it.saved.toString() : '');
    final later = it == null && store.stages.indexOf(widget.stage) > 0;
    percent = it?.percent ?? later;
    kind = it?.kind ?? (later ? Kind.fun : Kind.bill);
    dueDate = it?.dueDate;
    repeats = it?.repeats ?? true;
  }

  Future<void> pickDate() async {
    final d = await showDatePicker(
      context: context,
      initialDate: dueDate ?? store.today,
      firstDate: DateTime(2020),
      lastDate: DateTime(2040),
      helpText: 'When is it due?',
    );
    if (d != null) setState(() => dueDate = d);
  }

  void save() {
    final name = nameC.text.trim();
    final v = double.tryParse(valC.text);
    if (name.isEmpty || v == null) return;
    final it = widget.item;
    final bill = kind == Kind.bill;
    final sv = ((bill && !percent) || kind == Kind.fun)
        ? (double.tryParse(savedC.text) ?? 0.0)
        : 0.0;
    if (it == null) {
      widget.stage.items.add(Item(name, v,
          percent: percent,
          kind: kind,
          dueDate: bill ? dueDate : null,
          repeats: repeats,
          saved: sv));
    } else {
      it.name = name;
      it.value = v;
      it.percent = percent;
      it.kind = kind;
      it.dueDate = bill ? dueDate : null;
      it.repeats = repeats;
      it.saved = sv;
      it.savedForDue = (bill && dueDate != null && sv > 0) ? dueDate : null;
    }
    store.changed();
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
          18, 8, 18, 18 + MediaQuery.of(context).viewInsets.bottom),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.item == null ? 'Add item' : 'Edit item',
                style: Theme.of(context)
                    .textTheme
                    .titleLarge
                    ?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 14),
            TextField(
              controller: nameC,
              decoration: const InputDecoration(
                  labelText: 'Name (e.g. QTC)',
                  border: OutlineInputBorder()),
            ),
            const SizedBox(height: 12),
            Row(children: [
              Expanded(
                child: TextField(
                  controller: valC,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(
                      labelText: percent
                          ? 'Percent of money flowing in'
                          : 'Amount',
                      border: const OutlineInputBorder()),
                ),
              ),
              const SizedBox(width: 10),
              ChoiceChip(
                  label: const Text('\$'),
                  selected: !percent,
                  onSelected: (_) => setState(() => percent = false)),
              const SizedBox(width: 6),
              ChoiceChip(
                  label: const Text('%'),
                  selected: percent,
                  onSelected: (_) => setState(() => percent = true)),
            ]),
            const SizedBox(height: 12),
            Wrap(spacing: 8, children: [
              ChoiceChip(
                  label: const Text('Bill (must be paid)'),
                  selected: kind == Kind.bill,
                  onSelected: (_) => setState(() => kind = Kind.bill)),
              ChoiceChip(
                  label: const Text('Fun money'),
                  selected: kind == Kind.fun,
                  onSelected: (_) => setState(() => kind = Kind.fun)),
            ]),
            if (kind == Kind.fun) ...[
              const SizedBox(height: 12),
              TextField(
                controller: savedC,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  prefixText: '\$ ',
                  labelText: 'Money already in this (optional)',
                  helperText:
                      'A starting balance, if you already have money set aside here.',
                  helperMaxLines: 2,
                  border: OutlineInputBorder(),
                ),
              ),
            ],
            if (kind == Kind.bill) ...[
              if (!percent) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: savedC,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(
                    prefixText: '\$ ',
                    labelText: 'Already set aside for this (optional)',
                    helperText:
                        'Subtracted before splitting across the full weeks before due date.',
                    helperMaxLines: 2,
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.calendar_today_rounded, size: 18),
                    label: Text(dueDate == null
                        ? 'Pick the due date'
                        : 'Due ${longDate(dueDate!)}'),
                    onPressed: pickDate,
                  ),
                ),
                if (dueDate != null)
                  IconButton(
                    icon: const Icon(Icons.close_rounded),
                    tooltip: 'Clear date',
                    onPressed: () => setState(() => dueDate = null),
                  ),
              ]),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Repeats every month'),
                subtitle:
                    const Text('Same day each month, starting from that date'),
                value: repeats,
                onChanged: (v) => setState(() => repeats = v),
              ),
            ],
            const SizedBox(height: 14),
            Row(children: [
              if (widget.item != null)
                TextButton.icon(
                  icon: const Icon(Icons.delete_outline_rounded,
                      color: Colors.redAccent, size: 19),
                  onPressed: () {
                    widget.stage.items.remove(widget.item);
                    store.changed();
                    Navigator.pop(context);
                  },
                  label: const Text('Delete',
                      style: TextStyle(color: Colors.redAccent)),
                ),
              const Spacer(),
              FilledButton(onPressed: save, child: const Text('Save')),
            ]),
          ],
        ),
      ),
    );
  }
}

// ====================== BILL PAID ROLLOVER PROMPT ======================
Future<void> showBillPaidPrompt(
    BuildContext context, Item it, int y, int m) async {
  final alreadyPaid = store.isPaid(it, y, m);
  final curOcc = it.occurrenceIn(y, m) ?? DateTime(y, m, 1);
  final nextMonthBase = DateTime(y, m + 1, 1);
  final nextMonthDim = DateTime(nextMonthBase.year, nextMonthBase.month + 1, 0).day;
  final defaultNext = DateTime(
    nextMonthBase.year,
    nextMonthBase.month,
    curOcc.day > nextMonthDim ? nextMonthDim : curOcc.day,
  );

  bool paidOff = !it.repeats;
  DateTime nextDueDate = defaultNext;
  final savedC = TextEditingController();

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDState) {
        final fullWeeks =
            (daysBetween(periodStartOf(store.today), periodStartOf(nextDueDate)) ~/ periodDays)
                .clamp(0, 52);
        final weeks = fullWeeks < 1 ? 1 : fullWeeks;
        final savedVal = double.tryParse(savedC.text) ?? 0.0;
        final need = (it.value - savedVal).clamp(0.0, double.infinity);
        final perWk = need / weeks;

        return AlertDialog(
          title: Text(
            alreadyPaid ? '${it.name} (Paid)' : 'Mark ${it.name} paid',
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Bill for ${longDate(curOcc)} (${money(it.value)}). What happens next?',
                  style: TextStyle(fontSize: 13, color: mutedText(ctx)),
                ),
                const SizedBox(height: 12),
                RadioListTile<bool>(
                  contentPadding: EdgeInsets.zero,
                  value: true,
                  groupValue: paidOff,
                  title: const Text('Finally paid off'),
                  subtitle: const Text('No next due date needed'),
                  onChanged: (v) => setDState(() => paidOff = v ?? true),
                ),
                RadioListTile<bool>(
                  contentPadding: EdgeInsets.zero,
                  value: false,
                  groupValue: paidOff,
                  title: const Text('Set next due date'),
                  subtitle: const Text('Roll into the next cycle'),
                  onChanged: (v) => setDState(() => paidOff = v ?? false),
                ),
                if (!paidOff) ...[
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.calendar_today_rounded, size: 17),
                    label: Text('Next due: ${longDate(nextDueDate)}'),
                    onPressed: () async {
                      final picked = await showDatePicker(
                        context: ctx,
                        initialDate: nextDueDate,
                        firstDate: DateTime(2020),
                        lastDate: DateTime(2040),
                        helpText: 'When is the next due date?',
                      );
                      if (picked != null) {
                        setDState(() => nextDueDate = picked);
                      }
                    },
                  ),
                  if (!it.percent) ...[
                    const SizedBox(height: 10),
                    TextField(
                      controller: savedC,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true),
                      onChanged: (_) => setDState(() {}),
                      decoration: const InputDecoration(
                        prefixText: '\$ ',
                        labelText: 'Money already set aside (optional)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      fullWeeks < 1
                          ? 'Due this ${store.periodWeeks == 1 ? 'week' : 'period'} — needs ${money(need)} right away.'
                          : 'Needs ${money(perWk)}/${store.periodUnit} across $weeks full ${store.periodUnit}${weeks == 1 ? '' : 's'} until ${shortDate(nextDueDate)}.',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: goodText(ctx),
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
          actions: [
            if (alreadyPaid)
              TextButton(
                onPressed: () {
                  store.setPaid(it, y, m, false);
                  Navigator.pop(ctx);
                },
                child: const Text('Unmark paid'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                final sv =
                    (!paidOff && !it.percent) ? (double.tryParse(savedC.text) ?? 0.0) : 0.0;
                store.completeBillCycle(
                  it,
                  y,
                  m,
                  paidOff: paidOff,
                  nextDueDate: paidOff ? null : nextDueDate,
                  nextSaved: sv,
                );
                Navigator.pop(ctx);
              },
              child: const Text('Confirm'),
            ),
          ],
        );
      },
    ),
  );
}

// ====================== TRANSACTIONS / ACTIVITY ======================
class SplitLine {
  final String label;
  final String sub;
  final double amount;
  final bool isFree;
  SplitLine(this.label, this.sub, this.amount, {this.isFree = false});
}

/// Works out how a new money-in would be spread, without saving it.
List<SplitLine> previewMoneySplit(Txn t) {
  final before = store.plan();
  store.txns.add(t);
  final after = store.plan();
  store.txns.remove(t);

  final lines = <SplitLine>[];
  double shown = 0;
  for (final st in store.stages) {
    for (final it in st.items) {
      final d = (after.funded[it.id] ?? 0) - (before.funded[it.id] ?? 0);
      if (d > 0.004) {
        lines.add(SplitLine(it.name, st.name, d));
        shown += d;
      }
    }
  }
  final freeD = after.free - before.free;
  if (freeD > 0.004) {
    lines.add(SplitLine('Free money', 'Left over at the bottom', freeD,
        isFree: true));
    shown += freeD;
  }
  final rest = t.amount - shown;
  if (rest > 0.005) {
    lines.add(SplitLine('Bills from earlier weeks', 'Already settled', rest));
  }
  return lines;
}

Future<bool?> showMoneyConfirm(
    BuildContext context, double total, List<SplitLine> lines) {
  return showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Just to clarify',
                style: Theme.of(ctx).textTheme.titleLarge),
            const SizedBox(height: 4),
            Text('Your ${money(total)} will be split like this:',
                style: TextStyle(color: mutedText(ctx))),
            const SizedBox(height: 12),
            if (lines.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text('It goes straight to your free money.'),
              ),
            for (final l in lines)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(children: [
                  Icon(l.isFree ? Icons.savings : Icons.south_east,
                      size: 18,
                      color: l.isFree
                          ? goodText(ctx)
                          : Theme.of(ctx).colorScheme.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(l.label,
                            style:
                                const TextStyle(fontWeight: FontWeight.w600)),
                        Text(l.sub,
                            style: TextStyle(
                                fontSize: 12, color: mutedText(ctx))),
                      ],
                    ),
                  ),
                  Text(money(l.amount),
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                ]),
              ),
            const Divider(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text('Total',
                    style: TextStyle(fontWeight: FontWeight.w700)),
                Text(money(total),
                    style: const TextStyle(fontWeight: FontWeight.w800)),
              ],
            ),
            const SizedBox(height: 20),
            SwipeToConfirm(onConfirm: () => Navigator.pop(ctx, true)),
            Center(
              child: TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Go back'),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// Slide the knob all the way to the right to confirm.
class SwipeToConfirm extends StatefulWidget {
  final VoidCallback onConfirm;
  const SwipeToConfirm({super.key, required this.onConfirm});
  @override
  State<SwipeToConfirm> createState() => _SwipeToConfirmState();
}

class _SwipeToConfirmState extends State<SwipeToConfirm> {
  static const double knob = 56;
  double dx = 0;
  bool dragging = false;
  bool done = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return LayoutBuilder(builder: (context, box) {
      final maxDx = box.maxWidth - knob - 8;
      final progress = maxDx <= 0 ? 0.0 : (dx / maxDx).clamp(0.0, 1.0);
      return Container(
        height: knob + 8,
        decoration: BoxDecoration(
          color: cs.primary.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(40),
          border: Border.all(color: cs.primary.withValues(alpha: 0.4)),
        ),
        child: Stack(
          alignment: Alignment.centerLeft,
          children: [
            Center(
              child: Opacity(
                opacity: 1 - progress,
                child: Text(done ? 'Confirmed' : 'Swipe right to confirm  ›››',
                    style: TextStyle(
                        color: cs.primary, fontWeight: FontWeight.w600)),
              ),
            ),
            AnimatedPositioned(
              duration:
                  dragging ? Duration.zero : const Duration(milliseconds: 200),
              left: 4 + dx,
              child: GestureDetector(
                onHorizontalDragStart: (_) => setState(() => dragging = true),
                onHorizontalDragUpdate: (d) {
                  if (done) return;
                  setState(() => dx = (dx + d.delta.dx).clamp(0.0, maxDx));
                },
                onHorizontalDragEnd: (_) {
                  if (done) return;
                  if (maxDx > 0 && dx >= maxDx * 0.85) {
                    setState(() {
                      dx = maxDx;
                      dragging = false;
                      done = true;
                    });
                    widget.onConfirm();
                  } else {
                    setState(() {
                      dx = 0;
                      dragging = false;
                    });
                  }
                },
                child: Container(
                  width: knob,
                  height: knob,
                  decoration: BoxDecoration(
                    color: cs.primary,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(done ? Icons.check : Icons.arrow_forward,
                      color: cs.onPrimary),
                ),
              ),
            ),
          ],
        ),
      );
    });
  }
}

Future<void> showTxnSheet(BuildContext context,
    {bool income = true, Txn? existing}) {
  return showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (_) => TxnSheet(income: income, existing: existing),
  );
}

class TxnSheet extends StatefulWidget {
  final bool income;
  final Txn? existing;
  const TxnSheet({super.key, this.income = true, this.existing});
  @override
  State<TxnSheet> createState() => _TxnSheetState();
}

class _TxnSheetState extends State<TxnSheet> {
  late final TextEditingController amountC;
  late final TextEditingController noteC;
  late bool income;
  int? itemId;
  int? dest;
  late DateTime date;

  @override
  void initState() {
    super.initState();
    final t = widget.existing;
    amountC = TextEditingController(text: t == null ? '' : t.amount.toString());
    noteC = TextEditingController(text: t?.note ?? '');
    income = t?.income ?? widget.income;
    final id = t?.itemId;
    itemId = (id != null && store.findItem(id) != null) ? id : null;
    final d = t?.dest;
    dest = (d == -1 || (d != null && store.findItem(d) != null)) ? d : null;
    date = t?.date ?? store.today;
  }

  Future<void> pickDate() async {
    final d = await showDatePicker(
      context: context,
      initialDate: date,
      firstDate: DateTime(2020),
      lastDate: DateTime(2040),
    );
    if (d != null) setState(() => date = d);
  }

  Future<void> save() async {
    final a = double.tryParse(amountC.text);
    if (a == null || a <= 0) return;
    final t = widget.existing;
    final note = noteC.text.trim();
    if (t == null) {
      final newTxn = Txn(date, a, income, note, income ? null : itemId,
          dest: income ? dest : null);
      if (income) {
        // Show where the money will go and wait for a swipe to confirm.
        final lines = previewMoneySplit(newTxn);
        final ok = await showMoneyConfirm(context, a, lines);
        if (ok != true || !mounted) return;
      }
      store.txns.add(newTxn);
    } else {
      t.date = date;
      t.amount = a;
      t.income = income;
      t.note = note;
      t.itemId = income ? null : itemId;
      t.dest = income ? dest : null;
    }
    store.changed();
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.existing != null;
    final validItemId =
        (itemId != null && store.findItem(itemId!) != null) ? itemId : null;

    return Padding(
      padding: EdgeInsets.fromLTRB(
          18, 8, 18, 18 + MediaQuery.of(context).viewInsets.bottom),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(editing ? 'Edit transaction' : 'Add transaction',
                style: Theme.of(context)
                    .textTheme
                    .titleLarge
                    ?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 12),
            Wrap(spacing: 8, children: [
              ChoiceChip(
                  label: const Text('Money in'),
                  selected: income,
                  onSelected: (_) => setState(() => income = true)),
              ChoiceChip(
                  label: const Text('Spent'),
                  selected: !income,
                  onSelected: (_) => setState(() => income = false)),
            ]),
            const SizedBox(height: 12),
            TextField(
              controller: amountC,
              autofocus: !editing,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(
                  prefixText: '\$ ',
                  labelText: 'Amount',
                  border: OutlineInputBorder()),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: noteC,
              decoration: InputDecoration(
                  labelText:
                      income ? 'Note (e.g. Paycheck)' : 'Note (e.g. Dinner)',
                  border: const OutlineInputBorder()),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              icon: const Icon(Icons.calendar_today_rounded, size: 18),
              label: Text('Date: ${longDate(date)}'),
              onPressed: pickDate,
            ),
            if (!income) ...[
              const SizedBox(height: 12),
              Text('Spent from:',
                  style: TextStyle(fontSize: 12.5, color: mutedText(context))),
              const SizedBox(height: 6),
              DropdownButtonFormField<int?>(
                isExpanded: true,
                initialValue: validItemId,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  contentPadding:
                      EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                ),
                items: [
                  const DropdownMenuItem<int?>(
                      value: null, child: Text('Free money (no category)')),
                  for (final st in store.stages)
                    for (final it in st.items)
                      DropdownMenuItem<int?>(
                          value: it.id,
                          child: Text('${st.name} › ${it.name}',
                              overflow: TextOverflow.ellipsis)),
                ],
                onChanged: (v) => setState(() => itemId = v),
              ),
              if (validItemId != null)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    icon: const Icon(Icons.tune_rounded, size: 16),
                    label: const Text('Edit this funnel item'),
                    onPressed: () {
                      final it = store.findItem(validItemId);
                      final st = it == null ? null : store.stageOf(it);
                      if (it != null && st != null) {
                        Navigator.pop(context);
                        showItemSheet(context, st, it);
                      }
                    },
                  ),
                ),
            ] else ...[
              const SizedBox(height: 12),
              Text('Where should it go?',
                  style: TextStyle(fontSize: 12.5, color: mutedText(context))),
              const SizedBox(height: 6),
              DropdownButtonFormField<int?>(
                isExpanded: true,
                initialValue: dest,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  contentPadding:
                      EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                ),
                items: [
                  const DropdownMenuItem<int?>(
                      value: null, child: Text('Fill in order (automatic)')),
                  const DropdownMenuItem<int?>(
                      value: -1, child: Text('Straight to free money')),
                  for (final st in store.stages)
                    for (final it in st.items)
                      DropdownMenuItem<int?>(
                          value: it.id,
                          child: Text('${st.name} › ${it.name}',
                              overflow: TextOverflow.ellipsis)),
                ],
                onChanged: (v) => setState(() => dest = v),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                    dest == null
                        ? 'This money drops into Part 1, skips bills already filled for this week, and spills down to the next part.'
                        : 'This exact amount goes straight into the spot you picked and skips the funnel order.',
                    style: TextStyle(fontSize: 12, color: mutedText(context))),
              ),
            ],
            const SizedBox(height: 14),
            Row(children: [
              if (editing)
                TextButton.icon(
                  icon: const Icon(Icons.delete_outline_rounded,
                      color: Colors.redAccent, size: 19),
                  onPressed: () {
                    store.txns.remove(widget.existing);
                    store.changed();
                    Navigator.pop(context);
                  },
                  label: const Text('Delete',
                      style: TextStyle(color: Colors.redAccent)),
                ),
              const Spacer(),
              FilledButton(onPressed: save, child: const Text('Save')),
            ]),
          ],
        ),
      ),
    );
  }
}

enum _ActivityFilter { all, income, spent }

class TransactionsView extends StatefulWidget {
  const TransactionsView({super.key});
  @override
  State<TransactionsView> createState() => _TransactionsViewState();
}

class _TransactionsViewState extends State<TransactionsView> {
  _ActivityFilter filter = _ActivityFilter.all;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
        animation: store, builder: (context, _) => _body(context));
  }

  Widget _body(BuildContext context) {
    final sorted = store.txns.toList()
      ..sort((a, b) => b.date.compareTo(a.date));
    final list = sorted.where((t) {
      if (filter == _ActivityFilter.income) return t.income;
      if (filter == _ActivityFilter.spent) return !t.income;
      return true;
    }).toList();

    double inn = 0, out = 0;
    for (final t in store.txns) {
      if (!store.isSameMonthAsNow(t.date)) continue;
      if (t.income) {
        inn += t.amount;
      } else {
        out += t.amount;
      }
    }

    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        Card(
          child: Padding(
            padding: EdgeInsets.all(store.sleek ? 18 : 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: store.sleek
                        ? CrossAxisAlignment.start
                        : CrossAxisAlignment.center,
                    children: [
                      Text('EARNED THIS MONTH',
                          style: TextStyle(
                              fontSize: 10.5,
                              letterSpacing: 1.1,
                              fontWeight: FontWeight.w700,
                              color: mutedText(context))),
                      const SizedBox(height: 4),
                      Text(money(inn),
                          style: tabularStyle.copyWith(
                              fontSize: store.sleek ? 20 : 16,
                              color: goodText(context),
                              fontWeight: FontWeight.w800)),
                    ],
                  ),
                ),
                Container(
                  width: 1,
                  height: 36,
                  color: Theme.of(context).dividerColor,
                ),
                Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(left: store.sleek ? 16 : 0),
                    child: Column(
                      crossAxisAlignment: store.sleek
                          ? CrossAxisAlignment.start
                          : CrossAxisAlignment.center,
                      children: [
                        Text('SPENT THIS MONTH',
                            style: TextStyle(
                                fontSize: 10.5,
                                letterSpacing: 1.1,
                                fontWeight: FontWeight.w700,
                                color: mutedText(context))),
                        const SizedBox(height: 4),
                        Text(money(out),
                            style: tabularStyle.copyWith(
                                fontSize: store.sleek ? 20 : 16,
                                color: badText(context),
                                fontWeight: FontWeight.w800)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (store.txns.isNotEmpty) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            children: [
              ChoiceChip(
                label: Text('All (${store.txns.length})'),
                selected: filter == _ActivityFilter.all,
                onSelected: (_) =>
                    setState(() => filter = _ActivityFilter.all),
              ),
              ChoiceChip(
                label: const Text('Money in'),
                selected: filter == _ActivityFilter.income,
                onSelected: (_) =>
                    setState(() => filter = _ActivityFilter.income),
              ),
              ChoiceChip(
                label: const Text('Spent'),
                selected: filter == _ActivityFilter.spent,
                onSelected: (_) =>
                    setState(() => filter = _ActivityFilter.spent),
              ),
            ],
          ),
          const SizedBox(height: 6),
        ],
        if (list.isEmpty)
          Padding(
            padding: const EdgeInsets.all(28),
            child: Center(
              child: Text(
                store.txns.isEmpty
                    ? 'No transactions yet. Tap + to add one.'
                    : 'No matching transactions in this filter.',
                style: TextStyle(color: mutedText(context)),
              ),
            ),
          ),
        for (final t in list) _txnTile(context, t),
        const SizedBox(height: 84),
      ],
    );
  }

  Widget _txnTile(BuildContext context, Txn t) {
    final title =
        t.note.isEmpty ? (t.income ? 'Money in' : 'Spent') : t.note;
    final sub =
        '${shortDate(t.date)} • ${t.income ? (t.dest == null ? 'Added to funnel' : 'Put into ${_destName(t)}') : _catName(t)}';
    final amtColor = t.income ? goodText(context) : badText(context);

    if (!store.sleek) {
      return ListTile(
        onTap: () => showTxnSheet(context, existing: t),
        leading: Icon(
            t.income ? Icons.arrow_circle_down : Icons.arrow_circle_up,
            color: amtColor),
        title: Text(title),
        subtitle: Text('$sub • tap to edit'),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('${t.income ? '+' : '-'}${money(t.amount)}'),
            IconButton(
              icon: const Icon(Icons.edit_outlined, size: 20),
              tooltip: 'Edit',
              onPressed: () => showTxnSheet(context, existing: t),
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline, size: 20),
              tooltip: 'Delete',
              onPressed: () {
                store.txns.remove(t);
                store.changed();
              },
            ),
          ],
        ),
      );
    }

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 5),
      child: InkWell(
        borderRadius: BorderRadius.circular(22),
        onTap: () => showTxnSheet(context, existing: t),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: t.income ? goodBg(context) : badBg(context),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  t.income
                      ? Icons.south_west_rounded
                      : Icons.north_east_rounded,
                  size: 19,
                  color: amtColor,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: const TextStyle(
                            fontWeight: FontWeight.w600, fontSize: 14.5)),
                    const SizedBox(height: 2),
                    Text(sub,
                        style: TextStyle(
                            fontSize: 12, color: mutedText(context))),
                  ],
                ),
              ),
              Text(
                '${t.income ? '+' : '-'}${money(t.amount)}',
                style: tabularStyle.copyWith(
                    fontWeight: FontWeight.w700,
                    fontSize: 14.5,
                    color: amtColor),
              ),
              IconButton(
                icon: Icon(Icons.edit_rounded,
                    size: 18, color: mutedText(context)),
                tooltip: 'Edit transaction',
                onPressed: () => showTxnSheet(context, existing: t),
              ),
              IconButton(
                icon: Icon(Icons.delete_outline_rounded,
                    size: 19, color: mutedText(context)),
                tooltip: 'Delete transaction',
                onPressed: () {
                  store.txns.remove(t);
                  store.changed();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _destName(Txn t) {
    if (t.dest == null || t.dest == -1) return 'Free money';
    final it = store.findItem(t.dest!);
    return it == null ? 'Free money' : it.name;
  }

  String _catName(Txn t) {
    if (t.itemId == null) return 'Free money';
    final it = store.findItem(t.itemId!);
    return it == null ? 'Free money' : it.name;
  }
}

// ====================== CALENDAR (swipe through months and years) ======================
class _Bill {
  final Item item;
  final double amount;
  final int day;
  _Bill(this.item, this.amount, this.day);
}

class CalendarView extends StatefulWidget {
  const CalendarView({super.key});
  @override
  State<CalendarView> createState() => _CalendarViewState();
}

class _CalendarViewState extends State<CalendarView> {
  static const int totalMonths = 60; // 5 years starting this January
  late DateTime anchor = store.today;
  late PageController pc;
  late int index;
  int? sel;

  @override
  void initState() {
    super.initState();
    anchor = store.today;
    index = anchor.month - 1;
    pc = PageController(initialPage: index);
  }

  int get year => anchor.year + index ~/ 12;
  int get month => index % 12 + 1;

  @override
  void dispose() {
    pc.dispose();
    super.dispose();
  }

  void go(int delta) {
    pc.animateToPage(index + delta,
        duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
        animation: store, builder: (context, _) => _content(context));
  }

  Widget _content(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Row(
            children: [
              IconButton.filledTonal(
                style: store.sleek
                    ? IconButton.styleFrom(
                        backgroundColor: _SleekPalette.surfaceElevated)
                    : null,
                icon: const Icon(Icons.chevron_left_rounded),
                onPressed: index > 0 ? () => go(-1) : null,
              ),
              Expanded(
                child: Center(
                  child: Text('${monthNames[month - 1]} $year',
                      style: Theme.of(context)
                          .textTheme
                          .titleLarge
                          ?.copyWith(fontWeight: FontWeight.w700)),
                ),
              ),
              IconButton.filledTonal(
                style: store.sleek
                    ? IconButton.styleFrom(
                        backgroundColor: _SleekPalette.surfaceElevated)
                    : null,
                icon: const Icon(Icons.chevron_right_rounded),
                onPressed: index < totalMonths - 1 ? () => go(1) : null,
              ),
            ],
          ),
        ),
        Expanded(
          child: PageView.builder(
            controller: pc,
            itemCount: totalMonths,
            onPageChanged: (i) => setState(() {
              index = i;
              sel = null;
            }),
            itemBuilder: (_, i) =>
                _monthPage(context, anchor.year + i ~/ 12, i % 12 + 1),
          ),
        ),
      ],
    );
  }

  Widget _monthPage(BuildContext context, int y, int m) {
    final cs = Theme.of(context).colorScheme;
    final p = store.plan();
    final dim = DateTime(y, m + 1, 0).day;
    final offset = DateTime(y, m, 1).weekday % 7;

    final bills = <_Bill>[];
    final undated = <_Bill>[];
    for (final st in store.stages) {
      for (final it in st.items) {
        if (it.kind != Kind.bill) continue;
        final amt = billAmount(it, p);
        if (it.dueDate == null) {
          undated.add(_Bill(it, amt, 0));
          continue;
        }
        final occ = it.occurrenceIn(y, m);
        if (occ == null) continue;
        bills.add(_Bill(it, amt, occ.day));
      }
    }
    bills.sort((a, b) => a.day.compareTo(b.day));

    final totalDue = bills.fold(0.0, (a, b) => a + b.amount);
    final totalPaid = bills
        .where((b) => store.isPaid(b.item, y, m))
        .fold(0.0, (a, b) => a + b.amount);

    final shown =
        sel == null ? bills : bills.where((b) => b.day == sel).toList();

    final grid = Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(children: [
            for (final d in ['S', 'M', 'T', 'W', 'T', 'F', 'S'])
              Expanded(
                child: Center(
                  child: Text(d,
                      style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: mutedText(context))),
                ),
              ),
          ]),
        ),
        GridView.count(
          crossAxisCount: 7,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          childAspectRatio: 0.85,
          children: [
            for (var i = 0; i < offset + dim; i++)
              if (i < offset)
                const SizedBox()
              else
                _cell(i - offset + 1, y, m, bills, cs),
          ],
        ),
      ],
    );

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 90),
      children: [
        if (store.sleek)
          Card(
            child: Padding(padding: const EdgeInsets.all(10), child: grid),
          )
        else
          grid,
        const SizedBox(height: 6),
        Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                Column(
                  children: [
                    Text('TOTAL BILLS',
                        style: TextStyle(
                            fontSize: 10.5,
                            letterSpacing: 1,
                            fontWeight: FontWeight.w700,
                            color: mutedText(context))),
                    const SizedBox(height: 2),
                    Text(money(totalDue),
                        style: tabularStyle.copyWith(
                            fontWeight: FontWeight.w800, fontSize: 16)),
                  ],
                ),
                Container(
                    width: 1, height: 28, color: Theme.of(context).dividerColor),
                Column(
                  children: [
                    Text('PAID',
                        style: TextStyle(
                            fontSize: 10.5,
                            letterSpacing: 1,
                            fontWeight: FontWeight.w700,
                            color: mutedText(context))),
                    const SizedBox(height: 2),
                    Text(money(totalPaid),
                        style: tabularStyle.copyWith(
                            color: goodText(context),
                            fontWeight: FontWeight.w800,
                            fontSize: 16)),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(sel == null ? 'All bills this month' : 'Bills on the $sel',
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700)),
            if (sel != null)
              TextButton(
                onPressed: () => setState(() => sel = null),
                child: const Text('Show all'),
              ),
          ],
        ),
        if (shown.isEmpty)
          Padding(
              padding: const EdgeInsets.all(12),
              child: Text('Nothing due here.',
                  style: TextStyle(color: mutedText(context)))),
        for (final b in shown)
          _billTile(b, y, m, '${monthNames[m - 1]} ${b.day}, $y'),
        if (sel == null && undated.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('No date set',
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(fontWeight: FontWeight.w700)),
          for (final b in undated)
            _billTile(b, y, m, 'Tap to pick a due date'),
        ],
      ],
    );
  }

  Widget _cell(int day, int y, int m, List<_Bill> bills, ColorScheme cs) {
    final todays = bills.where((b) => b.day == day).toList();
    final total = todays.fold(0.0, (a, b) => a + b.amount);
    final allPaid =
        todays.isNotEmpty && todays.every((b) => store.isPaid(b.item, y, m));
    final cur = store.today;
    final isToday = y == cur.year && m == cur.month && day == cur.day;
    final selected = sel == day;

    return GestureDetector(
      onTap: () => setState(() => sel = selected ? null : day),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        margin: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          color: selected
              ? cs.primaryContainer
              : todays.isEmpty
                  ? (store.sleek ? _SleekPalette.surfaceElevated : null)
                  : (allPaid ? goodBg(context) : warnBg(context)),
          border: Border.all(
              color: selected
                  ? cs.primary
                  : (isToday
                      ? cs.primary
                      : (todays.isNotEmpty
                          ? (allPaid ? goodText(context) : warnText(context))
                              .withValues(alpha: 0.4)
                          : cs.outlineVariant)),
              width: (isToday || selected) ? 1.8 : 1),
          borderRadius: BorderRadius.circular(store.sleek ? 10 : 6),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text('$day',
                style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: (isToday || selected || todays.isNotEmpty)
                        ? FontWeight.w700
                        : FontWeight.w500)),
            if (todays.isNotEmpty)
              FittedBox(
                  child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Text('\$${total.toStringAsFixed(0)}',
                    style: tabularStyle.copyWith(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: allPaid ? goodText(context) : warnText(context))),
              )),
          ],
        ),
      ),
    );
  }

  Widget _billTile(_Bill b, int y, int m, String sub) {
    final paid = store.isPaid(b.item, y, m);
    final tile = ListTile(
      contentPadding: store.sleek
          ? const EdgeInsets.symmetric(horizontal: 10, vertical: 2)
          : EdgeInsets.zero,
      leading: Checkbox(
          value: paid,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
          onChanged: (_) => showBillPaidPrompt(context, b.item, y, m)),
      title: Text(b.item.name,
          style: TextStyle(
              fontWeight: FontWeight.w600,
              decoration: paid ? TextDecoration.lineThrough : null,
              color: paid ? mutedText(context) : null)),
      subtitle: Text(sub, style: TextStyle(color: mutedText(context))),
      trailing: Text(money(b.amount),
          style: tabularStyle.copyWith(
              fontWeight: FontWeight.w700, fontSize: 14)),
      onTap: () {
        final st = store.stageOf(b.item);
        if (st != null) showItemSheet(context, st, b.item);
      },
    );

    if (!store.sleek) return tile;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: tile,
    );
  }
}