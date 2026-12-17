import 'package:flutter/material.dart';

import 'limits_controller.dart';
import 'limits_meter/config.dart';
import 'limits_meter/daytime.dart';
import 'limits_meter/sync.dart';
import 'limits_meter/tracker.dart';
import 'palette.dart';
import 'server/open_code_server.dart';
import 'l10n.dart';

/// “Лимиты Go” page: today's spend vs daily budget, API windows, history and sync settings.
class LimitsPage extends StatefulWidget {
  const LimitsPage({super.key, required this.server, required this.controller});

  final OpenCodeServer server;
  final LimitsController controller;

  @override
  State<LimitsPage> createState() => _LimitsPageState();
}

class _LimitsPageState extends State<LimitsPage> {
  late final TextEditingController _deviceCtrl;
  late final TextEditingController _urlCtrl;
  late final TextEditingController _tokenCtrl;
  late final TextEditingController _budgetCtrl;
  late final TextEditingController _hourCtrl;
  String _plan = 'go';
  bool _showToken = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final cfg = widget.server.settings.limits;
    _deviceCtrl = TextEditingController(text: cfg.deviceName);
    _urlCtrl = TextEditingController(text: cfg.syncUrl);
    _tokenCtrl = TextEditingController(text: cfg.syncToken);
    _budgetCtrl = TextEditingController(
      text: cfg.dailyBudgetPercent.toStringAsFixed(2),
    );
    _hourCtrl = TextEditingController(text: '${cfg.dayStartHour}');
    _plan = cfg.plan;
  }

  @override
  void dispose() {
    _deviceCtrl.dispose();
    _urlCtrl.dispose();
    _tokenCtrl.dispose();
    _budgetCtrl.dispose();
    _hourCtrl.dispose();
    super.dispose();
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _save() async {
    if (_saving) return;
    final current = widget.server.settings.limits;
    final name = _deviceCtrl.text.trim();
    final url = _urlCtrl.text.trim();
    if (url.isNotEmpty) {
      try {
        validateSyncUrl(url);
      } on SyncError catch (error) {
        _snack(error.message);
        return;
      }
    }
    final budget =
        double.tryParse(_budgetCtrl.text.replaceAll(',', '.')) ??
        current.dailyBudgetPercent;
    final hour = int.tryParse(_hourCtrl.text.trim()) ?? current.dayStartHour;
    final next = current.copy()
      ..deviceName = name
      ..syncUrl = url
      ..syncToken = _tokenCtrl.text.trim()
      ..plan = _plan
      ..dailyBudgetPercent = budget
      ..dayStartHour = hour;
    next.normalize();
    setState(() => _saving = true);
    try {
      await widget.controller.updateConfig(next);
      if (!mounted) return;
      final saved = widget.server.settings.limits;
      _deviceCtrl.text = saved.deviceName;
      _urlCtrl.text = saved.syncUrl;
      _tokenCtrl.text = saved.syncToken;
      _budgetCtrl.text = saved.dailyBudgetPercent.toStringAsFixed(2);
      _hourCtrl.text = '${saved.dayStartHour}';
      _plan = saved.plan;
      _snack(
        saved.deviceName.isEmpty
            ? L10n.t('Сохранено. Синхронизация выключена: имя устройства не указано.')
            : L10n.t('Сохранено. Устройство: {name}', {'name': saved.deviceName}),
      );
    } catch (error) {
      _snack(L10n.t('Ошибка сохранения: {error}', {'error': '$error'}));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String _formatTime(DateTime? time) {
    if (time == null) return '';
    final local = time.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(local.day)}.${two(local.month)} ${two(local.hour)}:${two(local.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final snap = widget.controller.snapshot;
        final busy = widget.controller.refreshing;
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 36),
          children: [
            _buildSummary(snap, busy),
            _hr(),
            _buildMeters(snap),
            _hr(),
            _buildHistory(snap),
            _hr(),
            _buildDevices(snap),
            _hr(),
            _buildSettings(),
          ],
        );
      },
    );
  }

  Widget _label(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(
      text,
      style: const TextStyle(
        fontSize: 10.5,
        letterSpacing: 1.0,
        color: Palette.muted,
        fontFamily: 'monospace',
        fontWeight: FontWeight.w600,
      ),
    ),
  );

  Widget _hr() =>
      const Divider(height: 28, thickness: 1, color: Palette.border);

  Widget _muted(String text) => Text(
    text,
    style: const TextStyle(color: Palette.muted, fontSize: 12.5, height: 1.42),
  );

  Widget _buildSummary(LimitsSnapshot? snap, bool busy) {
    final pct = snap?.todayPercent;
    final budget = snap?.dailyBudgetPercent ?? 100.0 / 30.0;
    final fraction = snap?.budgetFraction;
    final over = pct != null && pct > budget;
    final remaining = pct == null ? null : budget - pct;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: _label(
                L10n.t('СЕГОДНЯ · ДНЕВНОЙ БЮДЖЕТ {budget}%', {'budget': budget.toStringAsFixed(2)}),
              ),
            ),
            IconButton(
              tooltip: L10n.t('Обновить'),
              visualDensity: VisualDensity.compact,
              onPressed: busy
                  ? null
                  : () => widget.controller.refresh(forceApi: true),
              icon: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Palette.accent,
                      ),
                    )
                  : const Icon(
                      Icons.refresh_rounded,
                      size: 19,
                      color: Palette.muted,
                    ),
            ),
          ],
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              pct == null ? '—' : '${pct.toStringAsFixed(2)}%',
              style: TextStyle(
                fontFamily: 'serif',
                fontSize: 34,
                fontWeight: FontWeight.w700,
                height: 1.05,
                color: over ? Palette.danger : Palette.ink,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  pct == null
                      ? L10n.t('нет данных')
                      : (over
                            ? L10n.t('бюджет превышен на {value}%', {'value': (pct - budget).toStringAsFixed(2)})
                            : L10n.t('осталось {value}% до бюджета', {'value': remaining!.toStringAsFixed(2)})),
                  style: TextStyle(
                    fontSize: 12.5,
                    color: over ? Palette.danger : Palette.muted,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        LinearProgressIndicator(
          value: fraction == null ? 0 : fraction.clamp(0.0, 1.0).toDouble(),
          minHeight: 4,
          backgroundColor: Palette.border,
          valueColor: AlwaysStoppedAnimation<Color>(
            over ? Palette.danger : Palette.accent,
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _muted(
                snap == null
                    ? L10n.t('Загрузка…')
                    : (snap.todaySource == 'sync'
                          ? L10n.t('Все устройства (синхронизация включена)')
                          : (snap.todaySource == 'local'
                                ? L10n.t('Это устройство{extra}', {'extra': snap.ownTodayPercent != null ? ' · ${snap.ownTodayPercent!.toStringAsFixed(2)}%' : ''})
                                : L10n.t('Локальный расход недоступен: {reason}', {'reason': snap.modelsError ?? L10n.t('каталог моделей не загружен')}))),
              ),
            ),
            if (snap?.apiUpdated != null)
              Text(
                'API ${_formatTime(snap!.apiUpdated)}',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 10.5,
                  color: Palette.muted,
                ),
              ),
          ],
        ),
        if (snap?.apiError != null) ...[
          const SizedBox(height: 6),
          Text(
            snap!.apiError!,
            style: const TextStyle(color: Palette.danger, fontSize: 12),
          ),
        ],
        if (widget.controller.lastError != null) ...[
          const SizedBox(height: 6),
          Text(
            widget.controller.lastError!,
            style: const TextStyle(color: Palette.danger, fontSize: 12),
          ),
        ],
      ],
    );
  }

  Widget _buildMeters(LimitsSnapshot? snap) {
    final meters = snap?.meters ?? const <MeterInfo>[];
    if (!(snap?.hasApiKey ?? false)) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _label(L10n.t('ОКНА ЛИМИТОВ')),
          _muted(
            L10n.t('Укажите API-ключ OpenCode в разделе «OpenCode API» — тогда здесь появятся 5-часовое, недельное и месячное окна.'),
          ),
        ],
      );
    }
    if (meters.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _label(L10n.t('ОКНА ЛИМИТОВ')),
          _muted(snap?.apiError ?? L10n.t('Метры API ещё не загружены.')),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(L10n.t('ОКНА ЛИМИТОВ · OPENCODE GO')),
        for (final m in meters) ...[
          Row(
            children: [
              SizedBox(
                width: 78,
                child: Text(
                  m.label,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Expanded(
                child: Text(
                  L10n.t('{percent}% из {share}%', {'percent': m.percent.toStringAsFixed(2), 'share': (m.shareOfMonth * 100).toStringAsFixed(0)}),
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                ),
              ),
              if (m.resetsAt != null)
                Text(
                  L10n.t('сброс {time}', {'time': _formatTime(m.resetsAt)}),
                  style: const TextStyle(fontSize: 10.5, color: Palette.muted),
                ),
            ],
          ),
          const SizedBox(height: 4),
          LinearProgressIndicator(
            value: m.shareOfMonth > 0
                ? (m.percent / (m.shareOfMonth * 100))
                      .clamp(0.0, 1.0)
                      .toDouble()
                : 0,
            minHeight: 3,
            backgroundColor: Palette.border,
            valueColor: const AlwaysStoppedAnimation<Color>(Palette.pine),
          ),
          const SizedBox(height: 12),
        ],
      ],
    );
  }

  Widget _buildHistory(LimitsSnapshot? snap) {
    final history = snap?.history ?? const <HistoryDay>[];
    final budget = snap?.dailyBudgetPercent ?? 100.0 / 30.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(L10n.t('ИСТОРИЯ ПО ДНЯМ · % МЕСЯЧНОГО ЛИМИТА')),
        if (history.isEmpty) _muted(L10n.t('Пока нет данных.')),
        if (history.isNotEmpty)
          for (final day in history.reversed.take(10)) ...[
            Row(
              children: [
                SizedBox(
                  width: 48,
                  child: Text(
                    formatDayLabel(day.day),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      color: Palette.muted,
                    ),
                  ),
                ),
                Expanded(
                  child: LinearProgressIndicator(
                    value: (day.percent / 100).clamp(0.0, 1.0).toDouble(),
                    minHeight: 4,
                    backgroundColor: Palette.border,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      day.percent > budget ? Palette.danger : Palette.accent,
                    ),
                  ),
                ),
                SizedBox(
                  width: 62,
                  child: Text(
                    '${day.percent.toStringAsFixed(2)}%',
                    textAlign: TextAlign.right,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 7),
          ],
      ],
    );
  }

  Widget _buildDevices(LimitsSnapshot? snap) {
    final cfg = widget.server.settings.limits;
    final name = cfg.deviceName.trim();
    final devices = snap?.syncDevices ?? const <SyncDeviceInfo>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(L10n.t('СИНХРОНИЗАЦИЯ УСТРОЙСТВ')),
        if (name.isEmpty) ...[
          _muted(
            L10n.t('Выключена. Данные никуда не отправляются, пока вы не укажете имя устройства ниже.'),
          ),
        ] else if (cfg.syncUrl.trim().isEmpty ||
            cfg.syncToken.trim().isEmpty) ...[
          _muted(
            L10n.t('Имя устройства «{name}» указано, но не заданы URL синка и токен — отправка не выполняется.', {'name': name}),
          ),
        ] else ...[
          _muted(
            L10n.t('Устройство «{name}»{extra}', {'name': name, 'extra': snap?.syncError == null ? '' : L10n.t(' · ошибка: {error}', {'error': '${snap!.syncError}'})}),
          ),
          if (snap?.syncUpdated != null) ...[
            const SizedBox(height: 4),
            _muted(L10n.t('Последний обмен: {time}', {'time': _formatTime(snap!.syncUpdated)})),
          ],
          const SizedBox(height: 8),
          for (final d in devices)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Icon(
                    d.isSelf
                        ? Icons.smartphone_rounded
                        : Icons.computer_rounded,
                    size: 17,
                    color: d.isSelf ? Palette.accent : Palette.muted,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      L10n.t('{name}{suffix}', {'name': d.name, 'suffix': d.isSelf ? L10n.t(' (это устройство)') : ''}),
                      style: const TextStyle(fontSize: 13),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    '${d.todayPercent.toStringAsFixed(2)}%',
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          if (snap?.syncError != null) ...[
            const SizedBox(height: 6),
            Text(
              snap!.syncError!,
              style: const TextStyle(color: Palette.danger, fontSize: 12),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildSettings() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(L10n.t('НАСТРОЙКИ ЛИМИТОВ')),
        _muted(
          L10n.t('API-ключ берётся из раздела «OpenCode API». Ключ, токен синка и пароль сервера шифруются Android Keystore в приватном хранилище приложения.'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _deviceCtrl,
          decoration: InputDecoration(
            labelText: L10n.t('Имя устройства'),
            hintText: L10n.t('например, Pixel — пусто = не отправлять'),
          ),
          autocorrect: false,
        ),
        const SizedBox(height: 6),
        _muted(
          L10n.t('Пока поле пустое, синхронизация выключена. С указания имени начинается первая отправка (если заданы URL и токен синка).'),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _urlCtrl,
          decoration: InputDecoration(
            labelText: L10n.t('URL синхронизации'),
            hintText: 'https://…/api/sync',
          ),
          keyboardType: TextInputType.url,
          autocorrect: false,
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _tokenCtrl,
          obscureText: !_showToken,
          decoration: InputDecoration(
            labelText: L10n.t('Токен синхронизации'),
            hintText: 'SYNC_TOKEN',
            suffixIcon: IconButton(
              icon: Icon(
                _showToken
                    ? Icons.visibility_off_rounded
                    : Icons.visibility_rounded,
                size: 19,
                color: Palette.muted,
              ),
              onPressed: () => setState(() => _showToken = !_showToken),
            ),
          ),
          autocorrect: false,
          enableSuggestions: false,
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<String>(
                initialValue: _plan,
                dropdownColor: Palette.field,
                decoration: InputDecoration(labelText: L10n.t('Тариф Go')),
                items: [
                  for (final p in LimitsConfig.plans)
                    DropdownMenuItem(
                      value: p,
                      child: Text(LimitsConfig.planLabels[p] ?? p),
                    ),
                ],
                onChanged: (value) => setState(() => _plan = value ?? 'go'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: TextField(
                controller: _hourCtrl,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: L10n.t('Начало дня (час)'),
                  hintText: '5',
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _budgetCtrl,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(
            labelText: L10n.t('Дневной бюджет, %'),
            hintText: '3.33',
          ),
        ),
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            onPressed: _saving ? null : _save,
            icon: _saving
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.save_outlined, size: 18),
            label: Text(L10n.t('Сохранить настройки лимитов')),
          ),
        ),
      ],
    );
  }
}
