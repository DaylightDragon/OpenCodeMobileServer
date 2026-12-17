import 'dart:async';

import 'package:flutter/material.dart';

import 'markdown_view.dart';
import 'palette.dart';
import 'server/notebook.dart';
import 'server/open_code_server.dart';
import 'l10n.dart';

const _bg = Palette.bg;
const _panel = Palette.panel;
const _border = Palette.border;
const _ink = Palette.ink;
const _muted = Palette.muted;
const _accent = Palette.accent;
const _danger = Palette.danger;
const _codeBg = Palette.codeBg;
const _codeText = Palette.codeText;

/// Editable Jupyter notebook view backed by the server's NotebookManager.
///
/// All state (cells, outputs, kernel status) comes from snapshot + SSE events;
/// edits/deliveries are written through the same manager used by model tools.
class NotebookScreen extends StatefulWidget {
  const NotebookScreen({super.key, required this.server, required this.path});

  final OpenCodeServer server;
  final String path;

  @override
  State<NotebookScreen> createState() => _NotebookScreenState();
}

class _NotebookScreenState extends State<NotebookScreen> {
  Map<String, dynamic>? _snapshot;
  bool _loading = true;
  String? _error;
  StreamSubscription<Map<String, dynamic>>? _subscription;
  final Map<String, TextEditingController> _controllers = {};
  final Map<String, Timer> _saveTimers = {};
  final Set<String> _dirty = {};
  final Set<String> _markdownEditing = {};
  bool _reloadQueued = false;
  bool _disposed = false;

  String get _path => widget.path;

  @override
  void initState() {
    super.initState();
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
      _syncControllers(snapshot);
      if (!mounted) return;
      setState(() {
        _snapshot = snapshot;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      if (_disposed) return;
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (!silent) _error = '$error';
      });
      if (silent) _snack(L10n.t('Ошибка обновления: {error}', {'error': '$error'}));
    }
  }

  void _syncControllers(Map<String, dynamic> snapshot) {
    final cells = snapshot['cells'] as List? ?? const [];
    final alive = <String>{};
    for (final raw in cells) {
      final cell = raw as Map;
      final id = cell['id'] as String? ?? '';
      if (id.isEmpty) continue;
      alive.add(id);
      final source = cell['source'] as String? ?? '';
      final controller = _controllers.putIfAbsent(
        id,
        () => TextEditingController(text: source),
      );
      if (!_dirty.contains(id) && controller.text != source) {
        final selection = controller.selection;
        controller.value = TextEditingValue(
          text: source,
          selection: selection.isValid && selection.start <= source.length
              ? selection
              : TextSelection.collapsed(offset: source.length),
        );
      }
    }
    final removed = _controllers.keys.where((id) => !alive.contains(id)).toList();
    for (final id in removed) {
      _saveTimers.remove(id)?.cancel();
      _dirty.remove(id);
      _markdownEditing.remove(id);
      _controllers.remove(id)?.dispose();
    }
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

  Future<void> _saveCell(String cellId) async {
    final controller = _controllers[cellId];
    if (controller == null || !_dirty.contains(cellId)) return;
    final text = controller.text;
    try {
      final snapshot = await widget.server.notebookMutate(_path, [
        {'op': 'set_source', 'cellId': cellId, 'source': text},
      ]);
      if (_controllers[cellId]?.text == text) _dirty.remove(cellId);
      if (!_disposed && mounted) {
        _syncControllers(snapshot);
        setState(() => _snapshot = snapshot);
      }
    } catch (error) {
      _snack(L10n.t('Не удалось сохранить: {error}', {'error': '$error'}));
    }
  }

  Future<void> _flushDirty() async {
    final ids = _dirty.toList();
    if (ids.isEmpty) return;
    final ops = <Map<String, dynamic>>[];
    for (final id in ids) {
      final controller = _controllers[id];
      if (controller == null) continue;
      _saveTimers.remove(id)?.cancel();
      ops.add({'op': 'set_source', 'cellId': id, 'source': controller.text});
    }
    if (ops.isEmpty) return;
    try {
      final snapshot = await widget.server.notebookMutate(_path, ops);
      for (final id in ids) {
        final controller = _controllers[id];
        if (controller != null) {
          // Only clear dirty when the saved operation included that cell.
          final saved = ops.any((op) => op['cellId'] == id);
          if (saved) _dirty.remove(id);
        }
      }
      if (!_disposed && mounted) {
        _syncControllers(snapshot);
        setState(() => _snapshot = snapshot);
      }
    } catch (error) {
      _snack(L10n.t('Не удалось сохранить: {error}', {'error': '$error'}));
    }
  }

  Future<void> _mutate(List<Map<String, dynamic>> ops) async {
    await _flushDirty();
    try {
      final snapshot = await widget.server.notebookMutate(_path, ops);
      if (_disposed) return;
      _syncControllers(snapshot);
      if (mounted) setState(() => _snapshot = snapshot);
    } catch (error) {
      _snack(L10n.t('Ошибка: {error}', {'error': '$error'}));
    }
  }

  Future<void> _run({String? cellId, String? mode}) async {
    await _flushDirty();
    try {
      await widget.server.notebookRun(_path, cellId: cellId, mode: mode);
    } catch (error) {
      _snack('$error');
    }
  }

  Future<void> _restart() async {
    await _flushDirty();
    try {
      await widget.server.notebookRestart(_path);
    } catch (error) {
      _snack('$error');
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
    return Scaffold(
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
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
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
                child: Text(L10n.t('Ошибка: {error}', {'error': '$_error'}), style: const TextStyle(color: _muted)),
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
                            style: const TextStyle(fontSize: 12, color: Palette.warnInk),
                          ),
                        ),
                      Wrap(
                        spacing: 8,
                        children: [
                          OutlinedButton.icon(
                            onPressed: () => _mutate([
                              {'op': 'insert', 'cellType': 'code', 'index': cells.length},
                            ]),
                            icon: const Icon(Icons.add_rounded, size: 18),
                            label: Text(L10n.t('Код')),
                          ),
                          OutlinedButton.icon(
                            onPressed: () => _mutate([
                              {'op': 'insert', 'cellType': 'markdown', 'index': cells.length},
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
                const Spacer(),
                if (type == 'code')
                  IconButton(
                    tooltip: L10n.t('Выполнить ячейку'),
                    visualDensity: VisualDensity.compact,
                    onPressed: _isRunning ? null : () => _run(cellId: id, mode: 'cell'),
                    icon: const Icon(Icons.play_arrow_rounded, size: 20),
                  ),
                PopupMenuButton<String>(
                  tooltip: L10n.t('Действия с ячейкой'),
                  padding: EdgeInsets.zero,
                  iconSize: 19,
                  onSelected: (action) => _cellAction(action, id, index),
                  itemBuilder: (context) => [
                    if (type == 'code') ...[
                      PopupMenuItem(value: 'run', child: Text(L10n.t('Выполнить'))),
                      PopupMenuItem(value: 'runUpTo', child: Text(L10n.t('Выполнить всё до неё'))),
                      PopupMenuItem(value: 'runFrom', child: Text(L10n.t('Выполнить начиная с неё'))),
                      PopupMenuItem(value: 'clear', child: Text(L10n.t('Очистить выводы'))),
                    ],
                    if (type != 'code')
                      PopupMenuItem(
                        value: 'edit',
                        child: Text(markdownEditing ? L10n.t('Просмотр') : L10n.t('Редактировать')),
                      ),
                    PopupMenuItem(value: 'insertCode', child: Text(L10n.t('Вставить код ниже'))),
                    PopupMenuItem(value: 'insertMarkdown', child: Text(L10n.t('Вставить текст ниже'))),
                    PopupMenuItem(value: 'up', child: Text(L10n.t('Переместить выше'))),
                    PopupMenuItem(value: 'down', child: Text(L10n.t('Переместить ниже'))),
                    PopupMenuItem(value: 'delete', child: Text(L10n.t('Удалить'))),
                  ],
                ),
              ],
            ),
          ),
          if (controller != null)
            if (type == 'markdown' && !markdownEditing && controller.text.trim().isNotEmpty)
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
                    hintText: type == 'code' ? L10n.t('Python-код…') : L10n.t('Текст ячейки…'),
                    hintStyle: const TextStyle(color: _muted),
                  ),
                ),
              ),
          if (outputs.isNotEmpty)
            for (final output in outputs) _buildOutput(output),
          if (type == 'code' && outputs.isEmpty && status == 'ok')
            Padding(
              padding: EdgeInsets.fromLTRB(10, 2, 10, 8),
              child: Text(L10n.t('(нет вывода)'), style: TextStyle(fontSize: 11, color: _muted)),
            ),
        ],
      ),
    );
  }

  Widget _buildOutput(Map<String, dynamic> output) {
    final kind = notebookOutputKind(output);
    final text = notebookOutputText(output).trimRight();
    if (text.isEmpty) return const SizedBox.shrink();
    final color = switch (kind) {
      'error' => _danger,
      'stderr' => Palette.warnInk,
      'result' => _ink,
      _ => _codeText,
    };
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(8, 0, 8, 6),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
      decoration: BoxDecoration(
        color: kind == 'error' ? const Color(0xFF1E1414) : _codeBg,
        borderRadius: BorderRadius.circular(3),
        border: Border(
          left: BorderSide(
            width: 2,
            color: kind == 'error'
                ? _danger
                : kind == 'result'
                ? _accent
                : _border,
          ),
        ),
      ),
      child: SelectableText(
        text,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 12,
          height: 1.35,
          color: color,
        ),
      ),
    );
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
