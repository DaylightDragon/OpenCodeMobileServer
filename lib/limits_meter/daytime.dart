/// Mobile port of `opencode_limits_meter/daytime.py`.
library;

DateTime dateOnly(DateTime moment) =>
    DateTime(moment.year, moment.month, moment.day);

/// Calendar day a local timestamp belongs to when a day starts at [dayStartHour].
DateTime shiftedDate(DateTime localMoment, int dayStartHour) =>
    dateOnly(localMoment.subtract(Duration(hours: dayStartHour)));

String dayKey(DateTime day) {
  final y = day.year.toString().padLeft(4, '0');
  final m = day.month.toString().padLeft(2, '0');
  final d = day.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

DateTime parseDayKey(String key) {
  final parts = key.split('-');
  if (parts.length != 3) return DateTime.now();
  return DateTime(
    int.parse(parts[0]),
    int.parse(parts[1]),
    int.parse(parts[2]),
  );
}

String formatDayLabel(String key) {
  if (key.length != 10) return key;
  return '${key.substring(8, 10)}.${key.substring(5, 7)}';
}
