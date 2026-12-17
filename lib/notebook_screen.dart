import 'dart:async';

import 'package:flutter/material.dart';

import 'l10n.dart';
import 'markdown_view.dart';
import 'notebook_outputs.dart';
import 'palette.dart';
import 'server/notebooks.dart';
import 'server/open_code_server.dart';

const _bg = Palette.bg;
const _panel = Palette.panel;
const _border = Palette.border;
const _muted = Palette.muted;
const _accent = Palette.accent;
const _danger = Palette.danger;
const _codeBg = Palette.codeBg;
const _codeText = Palette.codeText;

/// Editable Jupyter notebook view backed by the server's NotebookManager.
///
/// State comes from snapshot + SSE events. Cell source saves carry a per-cell
/// expected version, so edits by the user and the model merge across different
/// cells and produce a chooser dialog when the same cell changed on both sides.
class NotebookScreen extends StatefulWidget {
  const NotebookScreen({super.key, required this.server, required this.path});

  final OpenCodeServer server;
  final String path;

  @override
  State<NotebookScreen> createState() => _NotebookScreenState();
}

class _NotebookScreenState extends State<NotebookScreen>
    with WidgetsBindingObserver {
  Map<String, dynamic>? _snapshot;
  bool _loading = true;
  String? _error;
  StreamSubscription<Map<String, dynamic>>? _subscription;
  final Map<String, TextEditingController> _controllers = {};
  final Map<String, Timer> _saveTimers = {};
  final Map<String, Future<void>> _cellSaveChains = {};
  final Set<String> _dirty = {};
  final Set<String> _markdownEditing = {};
  final Map<String, int> _cellVersions = {};
  final Map<String, String> _lastSavedSources = {};
  final Set<String> _revealInput = {};
  final Set<String> _revealOutput = {};
  final Set<String> _revealCell = {};
  bool _reloadQueued = false;
  bool _disposed = false;
  bool _conflictOpen = false;
  Future<void>? _activeFlush;
  AppLifecycleState _appState = AppLifecycleState.resumed;

  String get _path => widget.path;

  bool get _canShowDialog =>
      mounted &&
      !_disposed &&
      !_conflictOpen &&
      _appState == AppLifecycleState.resumed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _subscription = widget.server.bus.stream.listen((event) {
      final type = event['type'] as String? ?? '';
      if (!type.startsWith('notebook.')) return;
      final data = event['data'];
      if (data is! Map) return;
      if (data['path'] != _path) return;
      _scheduleReload();
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    for (final timer in _saveTimers.values) {
      timer.cancel();
    }
    _saveTimers.clear();
    final pending = <Map<String, dynamic>>[];
    for (final id in _dirty) {
      final controller = _controllers[id];
      if (controller != null) {
        pending.add({
          'op': 'set_source',
          'cellId': id,
          'source': controller.text,
          'expectedVersion': _cellVersions[id] ?? 0,
        });
      }
    }
    if (pending.isNotEmpty) {
      unawaited(
        widget.server
            .notebookMutate(_path, pending)
            .catchError((Object _) => <String, dynamic>{}),
      );
    }
    _subscription?.cancel();
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appState = state;
    if (state == AppLifecycleState.resumed) {
      unawaited(_onResumed());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      // Best-effort save before the OS may pause timers/isolate. Conflicts are
      // deliberately left dirty and resolved in the foreground on resume.
      unawaited(_flushDirty(allowDialog: false));
    }
  }

  Future<void> _onResumed() async {
    await _load(silent: true);
    if (_disposed || !mounted) return;
    if (_dirty.isNotEmpty && !_conflictOpen) {
      await _flushDirty(allowDialog: true);
    }
  }

  void _scheduleReload() {
    if (_reloadQueued || _disposed) return;
    _reloadQueued = true;
    Future<void>.delayed(const Duration(milliseconds: 25), () {
      _reloadQueued = false;
      if (!_disposed) unawaited(_load(silent: true));
    });
  }

  Future<void> _load({bool silent = false}) async {
    try {
      final snapshot = await widget.server.notebookSnapshot(_path);
      if (_disposed) return;
      final conflicts = _syncControllers(snapshot);
      if (!mounted) return;
      setState(() {
        _snapshot = snapshot;
        _loading = false;
        _error = null;
      });
      if (conflicts.isNotEmpty) unawaited(_handleConflicts(conflicts));
    } catch (error) {
      if (_disposed) return;
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (!silent) _error = '$error';
      });
      if (silent) {
        _snack(L10n.t('Ошибка обновления: {error}', {'error': '$error'}));
      }
    }
  }

  List<NotebookConflictException> _syncControllers(
    Map<String, dynamic> snapshot,
  ) {
    final conflicts = <NotebookConflictException>[];
    final cells = snapshot['cells'] as List? ?? const [];
    final alive = <String>{};
    for (final raw in cells) {
      final cell = raw as Map;
      final id = cell['id'] as String? ?? '';
      if (id.isEmpty) continue;
      alive.add(id);
      final source = cell['source'] as String? ?? '';
      final version = (cell['sourceVersion'] as num?)?.toInt() ?? 0;
      final controller = _controllers.putIfAbsent(
        id,
        () => TextEditingController(text: source),
      );
      if (_dirty.contains(id)) {
        if (controller.text == source) {
          // Identical text arrived (own save or same external edit).
          _dirty.remove(id);
          _cellVersions[id] = version;
        } else if (_lastSavedSources[id] == source) {
          // Own previous save landed while the user kept typing; rebase local
          // draft onto the saved server version without a conflict.
          _cellVersions[id] = version;
        } else {
          // Someone else changed this cell while the local draft is dirty.
          conflicts.add(
            NotebookConflictException(
              'Конфликт изменений в ячейке $id: на сервере уже другая версия',
              cellId: id,
              currentSource: source,
              currentVersion: version,
              revision: (snapshot['revision'] as num?)?.toInt(),
            ),
          );
        }
      } else {
        _cellVersions[id] = version;
        _lastSavedSources.remove(id);
        if (controller.text != source) {
          final selection = controller.selection;
          controller.value = TextEditingValue(
            text: source,
            selection: selection.isValid && selection.start <= source.length
                ? selection
                : TextSelection.collapsed(offset: source.length),
          );
        }
      }
    }
    final removed = _controllers.keys
        .where((id) => !alive.contains(id))
        .toList();
    for (final id in removed) {
      if (_dirty.contains(id) && _controllers.containsKey(id)) {
        // Cell deleted remotely while the user has unsaved edits: keep the
        // draft and try to save it so the deletion conflict dialog appears.
        _saveTimers.remove(id)?.cancel();
        Future<void>.microtask(() {
          if (!_disposed && _dirty.contains(id)) {
            unawaited(_saveCell(id));
          }
        });
        continue;
      }
      _saveTimers.remove(id)?.cancel();
      _dirty.remove(id);
      _cellVersions.remove(id);
      _lastSavedSources.remove(id);
      _markdownEditing.remove(id);
      _revealInput.remove(id);
      _revealOutput.remove(id);
      _revealCell.remove(id);
      _cellSaveChains.remove(id);
      _controllers.remove(id)?.dispose();
    }
    return conflicts;
  }

  Future<void> _handleConflicts(List<NotebookConflictException> conflicts) async {
    if (!_canShowDialog) return;
    for (final conflict in conflicts) {
      if (_dirty.contains(conflict.cellId) &&
          _controllers.containsKey(conflict.cellId)) {
        await _handleConflict(
          conflict,
          conflict.cellId,
          _controllers[conflict.cellId]!.text,
        );
        break;
      }
    }
  }

  void _applySnapshot(Map<String, dynamic> snapshot) {
    if (_disposed) return;
    final conflicts = _syncControllers(snapshot);
    if (!mounted) return;
    setState(() => _snapshot = snapshot);
    if (conflicts.isNotEmpty) unawaited(_handleConflicts(conflicts));
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  void _onSourceChanged(String cellId, String text) {
    _dirty.add(cellId);
    _saveTimers.remove(cellId)?.cancel();
    _saveTimers[cellId] = Timer(const Duration(milliseconds: 700), () {
      unawaited(_saveCell(cellId));
    });
  }

  Future<void> _saveCell(String cellId, {bool allowDialog = true}) {
    final previous = _cellSaveChains[cellId] ?? Future<void>.value();
    late Future<void> next;
    next = previous
        .catchError((Object _) {})
        .then((_) => _saveCellNow(cellId, allowDialog: allowDialog));
    _cellSaveChains[cellId] = next.catchError((Object _) {});
    return next;
  }

  Future<void> _saveCellNow(String cellId, {bool allowDialog = true}) async {
    if (_disposed) return;
    final controller = _controllers[cellId];
    if (controller == null || !_dirty.contains(cellId)) return;
    final text = controller.text;
    final baseVersion = _cellVersions[cellId] ?? 0;
    try {
      final snapshot = await widget.server.notebookMutate(_path, [
        {
          'op': 'set_source',
          'cellId': cellId,
          'source': text,
          'expectedVersion': baseVersion,
        },
      ]);
      _lastSavedSources[cellId] = text;
      if (_controllers[cellId]?.text == text) _dirty.remove(cellId);
      _applySnapshot(snapshot);
    } on NotebookConflictException catch (conflict) {
      if (!allowDialog || !_canShowDialog) return;
      await _handleConflict(conflict, cellId, text);
    } catch (error) {
      _snack(L10n.t('Не удалось сохранить: {error}', {'error': '$error'}));
    }
  }

  Future<void> _flushDirty({bool allowDialog = true}) {
    if (_activeFlush != null) return _activeFlush!;
    late Future<void> future;
    future = _flushDirtyNow(allowDialog: allowDialog).whenComplete(() {
      if (identical(_activeFlush, future)) _activeFlush = null;
    });
    _activeFlush = future;
    return future;
  }

  Future<void> _flushDirtyNow({bool allowDialog = true}) async {
    final ids = _dirty.toList();
    if (ids.isEmpty) return;
    for (final id in ids) {
      if (_disposed) return;
      if (!_dirty.contains(id)) continue;
      _saveTimers.remove(id)?.cancel();
      await _saveCell(id, allowDialog: allowDialog);
    }
  }

  Future<void> _handleConflict(
    NotebookConflictException conflict,
    String cellId,
    String localText,
  ) async {
    if (_conflictOpen || !_canShowDialog) return;
    _conflictOpen = true;
    try {
      final deleted = conflict.cellDeleted;
      final serverText = conflict.currentSource ?? '';
      final choice = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          backgroundColor: _panel,
          title: Text(L10n.t('Конфликт изменений ячейки')),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    deleted
                        ? L10n.t(
                            'Ячейка была удалена на сервере, пока вы её редактировали. Выберите, что оставить.',
                          )
                        : L10n.t(
                            'Эту же ячейку изменили в другом месте (например, модель). Выберите, какую версию оставить.',
                          ),
                    style: const TextStyle(fontSize: 12.5, color: _muted),
                  ),
                  const SizedBox(height: 10),
                  _versionBlock(
                    L10n.t('Ваша версия'),
                    localText,
                    _accent,
                  ),
                  const SizedBox(height: 8),
                  _versionBlock(
                    L10n.t('Версия на сервере'),
                    deleted ? L10n.t('Ячейка удалена') : serverText,
                    _muted,
                  ),
                ],
              ),
            ),
          ),
          actions: [
            OutlinedButton(
              onPressed: () => Navigator.of(context).pop('server'),
              child: Text(
                deleted
                    ? L10n.t('Принять удаление')
                    : L10n.t('Оставить серверную'),
              ),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop('mine'),
              child: Text(
                deleted ? L10n.t('Восстановить мою') : L10n.t('Оставить мою'),
              ),
            ),
          ],
        ),
      );
      if (_disposed || !mounted || choice == null) return;
      final controller = _controllers[cellId];
      if (choice == 'server') {
        _dirty.remove(cellId);
        _saveTimers.remove(cellId)?.cancel();
        if (deleted) {
          await _load(silent: true);
        } else {
          if (controller != null) {
            controller.value = TextEditingValue(
              text: serverText,
              selection: TextSelection.collapsed(offset: serverText.length),
            );
          }
          _cellVersions[cellId] = conflict.currentVersion ?? 0;
          await _load(silent: true);
        }
      } else if (choice == 'mine') {
        final currentText = _controllers[cellId]?.text ?? localText;
        try {
          Map<String, dynamic> snapshot;
          if (deleted) {
            final current = await widget.server.notebookSnapshot(_path);
            final index = (current['cells'] as List? ?? const []).length;
            snapshot = await widget.server.notebookMutate(_path, [
              {
                'op': 'insert',
                'cellId': cellId,
                'cellType': 'code',
                'source': currentText,
                'index': index,
              },
            ]);
          } else {
            snapshot = await widget.server.notebookMutate(_path, [
              {
                'op': 'set_source',
                'cellId': cellId,
                'source': currentText,
                'expectedVersion': conflict.currentVersion ?? 0,
              },
            ]);
          }
          _lastSavedSources[cellId] = currentText;
          if (_controllers[cellId]?.text == currentText) {
            _dirty.remove(cellId);
          }
          _applySnapshot(snapshot);
        } on NotebookConflictException catch (again) {
          _conflictOpen = false;
          if (_canShowDialog) {
            await _handleConflict(again, cellId, currentText);
          }
        } catch (error) {
          _snack(L10n.t('Не удалось сохранить: {error}', {'error': '$error'}));
        }
      }
    } finally {
      _conflictOpen = false;
    }
    if (_dirty.isNotEmpty && _canShowDialog) {
      unawaited(Future<void>.microtask(() => _flushDirty()));
    }
  }

  Widget _versionBlock(String title, String text, Color color) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: color,
          ),
        ),
        const SizedBox(height: 3),
        Container(
          constraints: const BoxConstraints(maxHeight: 170),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: _codeBg,
            border: Border.all(color: _border),
            borderRadius: BorderRadius.circular(3),
          ),
          child: SingleChildScrollView(
            child: SelectableText(
              text.isEmpty ? L10n.t('(пусто)') : text,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 11.5,
                height: 1.35,
                color: _codeText,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _mutate(List<Map<String, dynamic>> ops) async {
    await _flushDirty();
    if (_dirty.isNotEmpty) return;
    try {
      final snapshot = await widget.server.notebookMutate(_path, ops);
      _applySnapshot(snapshot);
    } catch (error) {
      _snack(L10n.t('Ошибка: {error}', {'error': '$error'}));
    }
  }

  Future<void> _run({String? cellId, String? mode}) async {
    await _flushDirty();
    if (_dirty.isNotEmpty) return;
    try {
      await widget.server.notebookRun(_path, cellId: cellId, mode: mode);
    } catch (error) {
      _snack(L10n.t('Ошибка: {error}', {'error': '$error'}));
    }
  }

  Future<void> _restart() async {
    await _flushDirty();
    if (_dirty.isNotEmpty) return;
    try {
      await widget.server.notebookRestart(_path);
    } catch (error) {
      _snack(L10n.t('Ошибка: {error}', {'error': '$error'}));
    }
  }

  bool get _isRunning {
    final kernel = _snapshot?['kernel'];
    if (kernel is Map && kernel['running'] == true) return true;
    final cells = _snapshot?['cells'] as List? ?? const [];
    for (final raw in cells) {
      final status = (raw as Map)['status'];
      if (status == 'running' || status == 'queued') return true;
    }
    return false;
  }

  String? get _kernelError {
    final kernel = _snapshot?['kernel'];
    if (kernel is Map) return kernel['error'] as String?;
    return null;
  }

  List<String> _cellTags(Map cell) {
    final raw = cell['tags'];
    final tags = <String>[];
    if (raw is List) {
      for (final value in raw) {
        if (value is String && value.trim().isNotEmpty) {
          tags.add(value.trim().toLowerCase());
        }
      }
    }
    return tags;
  }

  bool _jupyterFlag(Map cell, String flag) {
    final meta = cell['metadata'];
    if (meta is! Map) return false;
    final jupyter = meta['jupyter'];
    if (jupyter is! Map) return false;
    return jupyter[flag] == true;
  }

  bool _isHiddenInput(Map cell) {
    final tags = _cellTags(cell);
    return tags.any(
          (t) =>
              t == 'hide-input' ||
              t == 'remove-input' ||
              t == 'hide-code' ||
              t == 'hide-input-cell',
        ) ||
        _jupyterFlag(cell, 'source_hidden');
  }

  bool _isHiddenOutput(Map cell) {
    final tags = _cellTags(cell);
    return tags.any((t) => t == 'hide-output' || t == 'remove-output') ||
        _jupyterFlag(cell, 'outputs_hidden');
  }

  bool _isHiddenCell(Map cell) {
    final tags = _cellTags(cell);
    return tags.any((t) => t == 'remove-cell' || t == 'hide-cell');
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    final cells = snapshot?['cells'] as List? ?? const [];
    final kernel = snapshot?['kernel'] as Map? ?? const {};
    final packages = snapshot?['packages'] as List? ?? const [];
    final python = snapshot?['python'] as String?;
    final name = _path.split('/').last;
    final kernelState = kernel['state'] as String? ?? 'stopped';
    final stateLabel = switch (kernelState) {
      'starting' => L10n.t('запуск Python…'),
      'ready' => 'Python${python == null ? '' : ' $python'}',
      'error' => L10n.t('ошибка Python'),
      _ => L10n.t('ядро остановлено'),
    };
    return PopScope(
      canPop: _dirty.isEmpty && !_conflictOpen,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        final navigator = Navigator.of(context);
        await _flushDirty();
        if (!mounted) return;
        if (_dirty.isEmpty && !_conflictOpen) {
          navigator.pop();
        }
      },
      child: Scaffold(
        backgroundColor: _bg,
        appBar: AppBar(
          backgroundColor: _bg,
          surfaceTintColor: Colors.transparent,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                '${_path.contains('/') ? '${_path.substring(0, _path.lastIndexOf('/'))}/' : ''} · $stateLabel'
                '${packages.isEmpty ? '' : L10n.t(' · {count} пак.', {'count': '${packages.length}'})}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, color: _muted),
              ),
            ],
          ),
          actions: [
            IconButton(
              tooltip: L10n.t('Выполнить все ячейки'),
              onPressed: _isRunning || cells.isEmpty
                  ? null
                  : () => _run(mode: 'all'),
              icon: const Icon(Icons.play_circle_outline_rounded),
            ),
            IconButton(
              tooltip: L10n.t('Остановить и перезапустить ядро'),
              onPressed: _restart,
              icon: const Icon(Icons.restart_alt_rounded),
            ),
          ],
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Text(
                    L10n.t('Ошибка: {error}', {'error': '$_error'}),
                    style: const TextStyle(color: _muted),
                  ),
                ),
              )
            : ListView.builder(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 28),
                itemCount: cells.length + 1,
                itemBuilder: (context, index) {
                  if (index == cells.length) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_kernelError != null)
                          Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: Palette.warnBg,
                              border: Border.all(color: Palette.warnBorder),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              _kernelError!,
                              style: const TextStyle(
                                fontSize: 12,
                                color: Palette.warnInk,
                              ),
                            ),
                          ),
                        Wrap(
                          spacing: 8,
                          children: [
                            OutlinedButton.icon(
                              onPressed: () => _mutate([
                                {
                                  'op': 'insert',
                                  'cellType': 'code',
                                  'index': cells.length,
                                },
                              ]),
                              icon: const Icon(Icons.add_rounded, size: 18),
                              label: Text(L10n.t('Код')),
                            ),
                            OutlinedButton.icon(
                              onPressed: () => _mutate([
                                {
                                  'op': 'insert',
                                  'cellType': 'markdown',
                                  'index': cells.length,
                                },
                              ]),
                              icon: const Icon(Icons.notes_rounded, size: 18),
                              label: Text(L10n.t('Текст')),
                            ),
                          ],
                        ),
                      ],
                    );
                  }
                  return _buildCell(index, cells[index] as Map);
                },
              ),
      ),
    );
  }

  Widget _buildCompactBar({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          children: [
            Icon(icon, size: 16, color: _muted),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                label,
                style: const TextStyle(
                  fontSize: 12,
                  color: _muted,
                ),
              ),
            ),
            const Icon(Icons.expand_more_rounded, size: 18, color: _muted),
          ],
        ),
      ),
    );
  }

  Widget _buildCell(int index, Map cell) {
    final id = cell['id'] as String? ?? '';
    final type = cell['type'] as String? ?? 'code';
    final status = cell['status'] as String? ?? 'idle';
    final executionCount = cell['executionCount'];
    final outputs = (cell['outputs'] as List? ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    final running = status == 'running';
    final tags = _cellTags(cell);
    final hiddenCell = _isHiddenCell(cell);
    final hiddenInput = _isHiddenInput(cell);
    final hiddenOutput = _isHiddenOutput(cell);
    final cellExpanded = !hiddenCell || _revealCell.contains(id);
    if (!cellExpanded) {
      return Container(
        margin: const EdgeInsets.only(bottom: 10),
        decoration: BoxDecoration(
          color: _panel,
          border: Border.all(color: _border),
          borderRadius: BorderRadius.circular(4),
        ),
        child: _buildCompactBar(
          icon: Icons.visibility_off_outlined,
          label:
              '${L10n.t('Скрытая ячейка')}${tags.isEmpty ? '' : ' · ${tags.join(', ')}'}',
          onTap: () => setState(() => _revealCell.add(id)),
        ),
      );
    }
    final inputExpanded = !hiddenInput || _revealInput.contains(id);
    final outputExpanded = !hiddenOutput || _revealOutput.contains(id);
    final statusColor = switch (status) {
      'running' || 'queued' => _accent,
      'error' => _danger,
      'ok' => Palette.pine,
      _ => _muted,
    };
    final controller = _controllers[id];
    final markdownEditing = _markdownEditing.contains(id);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: _panel,
        border: Border.all(color: running ? _accent : _border),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(8, 2, 2, 2),
            decoration: const BoxDecoration(
              border: Border(bottom: BorderSide(color: _border)),
            ),
            child: Row(
              children: [
                Text(
                  type == 'code'
                      ? (running || status == 'queued'
                            ? '[*]'
                            : '[${executionCount ?? ' '}]')
                      : '[${type == 'markdown' ? 'md' : type}]',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: statusColor,
                  ),
                ),
                const SizedBox(width: 8),
                if (running)
                  const SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(strokeWidth: 1.6),
                  ),
                if (tags.isNotEmpty)
                  Expanded(
                    child: Text(
                      tags.join(' '),
                      textAlign: TextAlign.right,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10,
                        color: _muted,
                      ),
                    ),
                  )
                else
                  const Spacer(),
                if (hiddenCell && _revealCell.contains(id))
                  IconButton(
                    tooltip: L10n.t('Свернуть ячейку'),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => setState(() => _revealCell.remove(id)),
                    icon: const Icon(Icons.expand_less_rounded, size: 19),
                  ),
                if (hiddenInput && inputExpanded)
                  IconButton(
                    tooltip: L10n.t('Скрыть код'),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => setState(() => _revealInput.remove(id)),
                    icon: const Icon(Icons.expand_less_rounded, size: 19),
                  ),
                if (hiddenOutput && outputExpanded && outputs.isNotEmpty)
                  IconButton(
                    tooltip: L10n.t('Скрыть вывод'),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => setState(() => _revealOutput.remove(id)),
                    icon: const Icon(Icons.expand_less_rounded, size: 19),
                  ),
                if (type == 'code')
                  IconButton(
                    tooltip: L10n.t('Выполнить ячейку'),
                    visualDensity: VisualDensity.compact,
                    onPressed: _isRunning
                        ? null
                        : () => _run(cellId: id, mode: 'cell'),
                    icon: const Icon(Icons.play_arrow_rounded, size: 20),
                  ),
                PopupMenuButton<String>(
                  tooltip: L10n.t('Действия с ячейкой'),
                  padding: EdgeInsets.zero,
                  iconSize: 19,
                  onSelected: (action) => _cellAction(action, id, index),
                  itemBuilder: (context) => [
                    if (type == 'code') ...[
                      PopupMenuItem(
                        value: 'run',
                        child: Text(L10n.t('Выполнить')),
                      ),
                      PopupMenuItem(
                        value: 'runUpTo',
                        child: Text(L10n.t('Выполнить всё до неё')),
                      ),
                      PopupMenuItem(
                        value: 'runFrom',
                        child: Text(L10n.t('Выполнить начиная с неё')),
                      ),
                      PopupMenuItem(
                        value: 'clear',
                        child: Text(L10n.t('Очистить выводы')),
                      ),
                    ],
                    if (type != 'code')
                      PopupMenuItem(
                        value: 'edit',
                        child: Text(
                          markdownEditing
                              ? L10n.t('Просмотр')
                              : L10n.t('Редактировать'),
                        ),
                      ),
                    PopupMenuItem(
                      value: 'insertCode',
                      child: Text(L10n.t('Вставить код ниже')),
                    ),
                    PopupMenuItem(
                      value: 'insertMarkdown',
                      child: Text(L10n.t('Вставить текст ниже')),
                    ),
                    PopupMenuItem(
                      value: 'up',
                      child: Text(L10n.t('Переместить выше')),
                    ),
                    PopupMenuItem(
                      value: 'down',
                      child: Text(L10n.t('Переместить ниже')),
                    ),
                    PopupMenuItem(
                      value: 'delete',
                      child: Text(L10n.t('Удалить')),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (!inputExpanded)
            _buildCompactBar(
              icon: Icons.code_rounded,
              label: L10n.t('Код скрыт — показать'),
              onTap: () => setState(() => _revealInput.add(id)),
            )
          else if (controller != null)
            if (type == 'markdown' &&
                !markdownEditing &&
                controller.text.trim().isNotEmpty)
              InkWell(
                onTap: () => setState(() => _markdownEditing.add(id)),
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: MarkdownView(controller.text),
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                child: TextField(
                  controller: controller,
                  onChanged: (text) => _onSourceChanged(id, text),
                  maxLines: null,
                  minLines: 1,
                  keyboardType: TextInputType.multiline,
                  autocorrect: false,
                  enableSuggestions: false,
                  smartDashesType: SmartDashesType.disabled,
                  smartQuotesType: SmartQuotesType.disabled,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 13,
                    height: 1.35,
                    color: _codeText,
                  ),
                  decoration: InputDecoration(
                    filled: true,
                    fillColor: _codeBg,
                    isDense: true,
                    contentPadding: const EdgeInsets.all(9),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(3),
                      borderSide: const BorderSide(color: _border),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(3),
                      borderSide: const BorderSide(color: _border),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(3),
                      borderSide: const BorderSide(color: _accent),
                    ),
                    hintText: type == 'code'
                        ? L10n.t('Python-код…')
                        : L10n.t('Текст ячейки…'),
                    hintStyle: const TextStyle(color: _muted),
                  ),
                ),
              ),
          if (outputs.isNotEmpty)
            if (!outputExpanded)
              _buildCompactBar(
                icon: Icons.visibility_off_outlined,
                label: L10n.t('Вывод скрыт — показать'),
                onTap: () => setState(() => _revealOutput.add(id)),
              )
            else
              for (final output in outputs) _buildOutput(output),
          if (type == 'code' && outputs.isEmpty && status == 'ok')
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 2, 10, 8),
              child: Text(
                L10n.t('(нет вывода)'),
                style: const TextStyle(fontSize: 11, color: _muted),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildOutput(Map<String, dynamic> output) {
    return buildNotebookOutput(context, output);
  }

  Future<void> _cellAction(String action, String id, int index) async {
    final cells = _snapshot?['cells'] as List? ?? const [];
    switch (action) {
      case 'run':
        await _run(cellId: id, mode: 'cell');
        break;
      case 'runUpTo':
        await _run(cellId: id, mode: 'upTo');
        break;
      case 'runFrom':
        await _run(cellId: id, mode: 'from');
        break;
      case 'clear':
        await _mutate([
          {'op': 'clear_outputs', 'cellId': id},
        ]);
        break;
      case 'edit':
        setState(() {
          if (!_markdownEditing.remove(id)) _markdownEditing.add(id);
        });
        break;
      case 'insertCode':
        await _mutate([
          {'op': 'insert', 'cellType': 'code', 'index': index + 1},
        ]);
        break;
      case 'insertMarkdown':
        await _mutate([
          {'op': 'insert', 'cellType': 'markdown', 'index': index + 1},
        ]);
        break;
      case 'up':
        if (index > 0) {
          await _mutate([
            {'op': 'move', 'cellId': id, 'index': index - 1},
          ]);
        }
        break;
      case 'down':
        if (index < cells.length - 1) {
          await _mutate([
            {'op': 'move', 'cellId': id, 'index': index + 1},
          ]);
        }
        break;
      case 'delete':
        await _mutate([
          {'op': 'delete', 'cellId': id},
        ]);
        break;
    }
  }
}
