/// Mobile port of `opencode_limits_meter/pricing.py`.
/// Keeps the upstream function names and semantics to make future porting simple.
library;

import 'dart:math' as math;

const _dayNames = ['mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun'];

double _finite(Object? value, [double fallback = 0.0]) {
  if (value is num) {
    final number = value.toDouble();
    return number.isFinite ? number : fallback;
  }
  if (value is String) {
    final number = double.tryParse(value);
    if (number != null && number.isFinite) return number;
  }
  return fallback;
}

int? _minutes(Object? hhmm) {
  if (hhmm is! String || !hhmm.contains(':')) return null;
  final parts = hhmm.split(':');
  if (parts.length < 2) return null;
  final h = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  if (h == null || m == null) return null;
  return h * 60 + m;
}

bool _matchCondition(Object? rawCond, DateTime dtUtc) {
  if (rawCond is! Map) return false;
  for (final entry in rawCond.entries) {
    final key = entry.key.toString();
    final value = entry.value;
    if (key == 'any') {
      if (value is! List || !value.any((c) => _matchCondition(c, dtUtc))) {
        return false;
      }
    } else if (key == 'all') {
      if (value is! List || !value.every((c) => _matchCondition(c, dtUtc))) {
        return false;
      }
    } else if (key == 'utc_days') {
      if (value is! Map) return false;
      final day = _dayNames[dtUtc.weekday - 1];
      final inDays = value['in'];
      final notIn = value['not_in'];
      if (inDays is List && !inDays.contains(day)) return false;
      if (notIn is List && notIn.contains(day)) return false;
    } else if (key == 'utc_hours') {
      if (value is! Map) return false;
      final nowMin =
          dtUtc.hour * 60.0 +
          dtUtc.minute +
          dtUtc.second / 60.0 +
          dtUtc.millisecond / 60000.0;
      for (final bound in value.entries) {
        final op = bound.key.toString();
        final boundMin = _minutes(bound.value);
        if (boundMin == null) return false;
        if (op == 'gte' && !(nowMin >= boundMin)) return false;
        if (op == 'gt' && !(nowMin > boundMin)) return false;
        if (op == 'lte' && !(nowMin <= boundMin)) return false;
        if (op == 'lt' && !(nowMin < boundMin)) return false;
        if (!const ['gte', 'gt', 'lte', 'lt'].contains(op)) return false;
      }
    } else {
      return false;
    }
  }
  return true;
}

/// Price multiplier active at a POSIX timestamp (e.g. 2.0 at peak hours).
double multiplierFactor(Map<String, dynamic> model, double ts) {
  final cost = model['cost'];
  if (cost is! Map) return 1.0;
  final multipliers = cost['multipliers'];
  if (multipliers is! List || multipliers.isEmpty) return 1.0;
  final dtUtc = DateTime.fromMillisecondsSinceEpoch(
    (ts * 1000).round(),
    isUtc: true,
  );
  var factor = 1.0;
  for (final raw in multipliers) {
    if (raw is! Map) continue;
    if (_matchCondition(raw['when'], dtUtc)) {
      final rawFactor = _finite(raw['factor'], 1.0);
      if (rawFactor > 0) {
        factor *= math.min(100.0, math.max(0.01, rawFactor));
      }
    }
  }
  if (!factor.isFinite) return 1.0;
  return math.min(100.0, math.max(0.01, factor));
}

double _cacheWritePrice(Object? raw, double fallbackInput) {
  if (raw is num) return math.max(0.0, _finite(raw, fallbackInput));
  if (raw is Map && raw.isNotEmpty) {
    final values = <double>[];
    for (final value in raw.values) {
      if (value is num) {
        final v = _finite(value, -1);
        if (v >= 0) values.add(v);
      }
    }
    if (values.isNotEmpty) {
      return values.reduce(math.min);
    }
  }
  return math.max(0.0, fallbackInput);
}

double _contextThreshold(Object? when) {
  if (when is! Map) return -1;
  final ctx = when['context'];
  if (ctx is! Map) return -1;
  var best = -1.0;
  for (final bound in ctx.values) {
    final v = _finite(bound, double.nan);
    if (!v.isNaN) best = math.max(best, v);
  }
  return best;
}

bool _contextMatches(Object? when, double contextTokens) {
  if (when is! Map) return false;
  final ctx = when['context'];
  if (ctx is! Map || ctx.isEmpty) return false;
  if (when.keys.any((k) => k != 'context')) return false;
  for (final entry in ctx.entries) {
    final op = entry.key.toString();
    final value = double.tryParse(entry.value.toString());
    if (value == null) return false;
    if (op == 'gt' && !(contextTokens > value)) return false;
    if (op == 'gte' && !(contextTokens >= value)) return false;
    if (op == 'lt' && !(contextTokens < value)) return false;
    if (op == 'lte' && !(contextTokens <= value)) return false;
    if (!const ['gt', 'gte', 'lt', 'lte'].contains(op)) return false;
  }
  return true;
}

Map? _findOverride(Map obj, double contextTokens) {
  final overrides = obj['overrides'];
  if (overrides is! List) return null;
  Map? best;
  var bestThreshold = -1.0;
  for (final raw in overrides) {
    if (raw is! Map) continue;
    if (_contextMatches(raw['when'], contextTokens)) {
      final threshold = _contextThreshold(raw['when']);
      if (threshold >= bestThreshold) {
        best = raw;
        bestThreshold = threshold;
      }
    }
  }
  return best;
}

double? monthlyLimitUsd(Map<String, dynamic> model, String plan) {
  final go = model['go'];
  if (go is! Map) return null;
  final limits = go['monthly_usage'];
  if (limits is! Map) return null;
  final value = limits[plan];
  if (value is num) {
    final number = _finite(value);
    if (number > 0) return math.min(number, 1e9);
  }
  return null;
}

class UsageCost {
  UsageCost(this.usd, this.percent);
  final double usd;
  final double percent;
}

/// Returns (cost_usd, percent_of_monthly_allowance) for one assistant message.
UsageCost computeUsage(
  Map<String, dynamic> model,
  Map<String, dynamic> tokens,
  double ts, {
  String plan = 'go',
}) {
  final limit = monthlyLimitUsd(model, plan);
  final costCfg = model['cost'];
  if (limit == null || costCfg is! Map) return UsageCost(0, 0);
  final textPrice = costCfg['text'];
  if (textPrice is! Map) return UsageCost(0, 0);

  final nInput = math.max(0.0, _finite(tokens['input']));
  final nOutput =
      math.max(0.0, _finite(tokens['output'])) +
      math.max(0.0, _finite(tokens['reasoning']));
  final cache = tokens['cache'] is Map ? tokens['cache'] as Map : const {};
  final nCacheRead = math.max(0.0, _finite(cache['read']));
  final nCacheWrite = math.max(0.0, _finite(cache['write']));
  final contextTokens = nInput + nCacheRead + nCacheWrite;

  try {
    final inputObj = textPrice['input'] ?? {};
    final outputObj = textPrice['output'] ?? {};
    if (inputObj is! Map || outputObj is! Map) return UsageCost(0, 0);
    final inputOverride = _findOverride(inputObj, contextTokens);
    final outputOverride = _findOverride(outputObj, contextTokens);
    final inputPrice = math.max(
      0.0,
      _finite(
        inputOverride != null && inputOverride.containsKey('price')
            ? inputOverride['price']
            : inputObj['price'],
      ),
    );
    final outputPrice = math.max(
      0.0,
      _finite(
        outputOverride != null && outputOverride.containsKey('price')
            ? outputOverride['price']
            : outputObj['price'],
      ),
    );
    Object? cacheCfg = inputObj['cache'] ?? const <String, dynamic>{};
    if (inputOverride != null && inputOverride['cache'] is Map) {
      cacheCfg = inputOverride['cache'];
    }
    double cacheReadPrice;
    double cacheWritePrice;
    if (cacheCfg is Map) {
      cacheReadPrice = math.max(0.0, _finite(cacheCfg['read']));
      cacheWritePrice = _cacheWritePrice(cacheCfg['write'], inputPrice);
    } else {
      cacheReadPrice = 0.0;
      cacheWritePrice = inputPrice;
    }
    var usd =
        (nInput * inputPrice +
            nOutput * outputPrice +
            nCacheRead * cacheReadPrice +
            nCacheWrite * cacheWritePrice) /
        1000000.0;
    usd *= multiplierFactor(model, ts);
    if (!usd.isFinite || usd < 0) return UsageCost(0, 0);
    final percent = usd / limit * 100.0;
    if (!percent.isFinite) return UsageCost(0, 0);
    return UsageCost(usd, math.max(0.0, math.min(100.0, percent)));
  } catch (_) {
    return UsageCost(0, 0);
  }
}
