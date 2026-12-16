/// Mobile port of `opencode_limits_meter/config.py` (see UPSTREAM.md).
///
/// Deviation: `deviceName` defaults to an empty string. Sync is opt-in and must not
/// send anything until the user explicitly enters a device name in the app.
library;

class LimitsConfig {
  LimitsConfig({
    this.deviceId = '',
    this.deviceName = '',
    this.syncUrl = '',
    this.syncToken = '',
    this.plan = 'go',
    this.dailyBudgetPercent = 100.0 / 30.0,
    this.dayStartHour = 5,
    this.historyDays = 14,
    this.syncIntervalSec = 600,
    this.apiBase = 'https://opencode.ai',
    this.refreshIntervalSec = 300,
  });

  static const plans = ['go', 'go-plus', 'go-teams'];
  static const planLabels = {
    'go': 'Go',
    'go-plus': 'Go Plus',
    'go-teams': 'Go Teams',
  };

  String deviceId;
  String deviceName;
  String syncUrl;
  String syncToken;
  String plan;
  double dailyBudgetPercent;
  int dayStartHour;
  int historyDays;
  int syncIntervalSec;
  String apiBase;
  int refreshIntervalSec;

  bool get syncConfigured =>
      deviceName.trim().isNotEmpty &&
      syncUrl.trim().isNotEmpty &&
      syncToken.trim().isNotEmpty &&
      deviceId.isNotEmpty;

  LimitsConfig copy() => LimitsConfig.fromJson(toJson(), syncToken: syncToken);

  void normalize() {
    if (!plans.contains(plan)) plan = 'go';
    if (!dailyBudgetPercent.isFinite || dailyBudgetPercent <= 0) {
      dailyBudgetPercent = 100.0 / 30.0;
    }
    dayStartHour = dayStartHour.clamp(0, 23);
    historyDays = historyDays.clamp(3, 60);
    syncIntervalSec = syncIntervalSec < 600 ? 600 : syncIntervalSec;
    refreshIntervalSec = refreshIntervalSec.clamp(60, 3600);
    deviceId = deviceId.trim();
    deviceName = deviceName.trim();
    if (deviceName.length > 80) deviceName = deviceName.substring(0, 80);
    syncUrl = syncUrl.trim();
    syncToken = syncToken.trim();
    apiBase = apiBase.trim().isEmpty ? 'https://opencode.ai' : apiBase.trim();
    while (apiBase.endsWith('/')) {
      apiBase = apiBase.substring(0, apiBase.length - 1);
    }
  }

  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'deviceName': deviceName,
    'syncUrl': syncUrl,
    // syncToken is persisted encrypted by ServerSettings, never as plain text.
    'plan': plan,
    'dailyBudgetPercent': dailyBudgetPercent,
    'dayStartHour': dayStartHour,
    'historyDays': historyDays,
    'syncIntervalSec': syncIntervalSec,
    'apiBase': apiBase,
    'refreshIntervalSec': refreshIntervalSec,
  };

  factory LimitsConfig.fromJson(
    Map<String, dynamic> json, {
    String syncToken = '',
  }) {
    final rawBudget = json['dailyBudgetPercent'];
    final cfg = LimitsConfig(
      deviceId: json['deviceId'] is String ? json['deviceId'] as String : '',
      deviceName: json['deviceName'] is String
          ? json['deviceName'] as String
          : '',
      syncUrl: json['syncUrl'] is String ? json['syncUrl'] as String : '',
      syncToken: syncToken,
      plan: json['plan'] is String ? json['plan'] as String : 'go',
      dailyBudgetPercent: rawBudget is num
          ? rawBudget.toDouble()
          : 100.0 / 30.0,
      dayStartHour: (json['dayStartHour'] as num?)?.toInt() ?? 5,
      historyDays: (json['historyDays'] as num?)?.toInt() ?? 14,
      syncIntervalSec: (json['syncIntervalSec'] as num?)?.toInt() ?? 600,
      apiBase: json['apiBase'] is String
          ? json['apiBase'] as String
          : 'https://opencode.ai',
      refreshIntervalSec: (json['refreshIntervalSec'] as num?)?.toInt() ?? 300,
    );
    cfg.normalize();
    return cfg;
  }
}
