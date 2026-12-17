import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'events.dart';
import 'notebook.dart';
import 'notebook_kernel.dart';
import 'tools.dart';
import 'util.dart';

class NotebookException implements Exception {
  NotebookException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Thrown when a `set_source` write carries a stale per-cell version:
/// someone else (usually the model or another screen) edited the cell first.
class NotebookConflictException extends NotebookException {
  NotebookConflictException(
    super.message, {
    required this.cellId,
    this.currentSource,
    this.currentVersion,
    this.cellDeleted = false,
    this.revision,
  });

  final String cellId;
  final String? currentSource;
  final int? currentVersion;
  final bool cellDeleted;
  final int? revision;
}

class _RuntimeCell {
  _RuntimeCell({this.status = 'idle', List<Map<String, dynamic>>? outputs, this.executionCount})
    : outputs = outputs ?? <Map<String, dynamic>>[];
  String status; // idle | queued | running | ok | error
  List<Map<String, dynamic>> outputs;
  int? executionCount;
}

class _PendingOp {
  _PendingOp(this.completer, {this.cellId});
  final Completer<Map<String, dynamic>> completer;
  final String? cellId;
  final StringBuffer log = StringBuffer();
}

class _NotebookSession {
  _NotebookSession(this.path, this.doc);
  final String path;
  NotebookDocument doc;
  int revision = 1;
  bool running = false;
  int generation = 0;
  int nextExecutionCount = 0;
  final Map<String, _RuntimeCell> runtime = {};
  final Map<String, _PendingOp> pending = {};
  /// Per-cell source versions (in-memory, used for conflict detection).
  final Map<String, int> cellVersions = {};
  String kernelState = 'stopped'; // stopped | starting | ready | error
  String? kernelError;
  String? pythonVersion;
}

/// Owns notebook documents, live cell execution state, a single active Python
/// kernel and the `.ipynb` persistence inside the app workspace.
class NotebookManager {
  NotebookManager({
    required this.tools,
    required this.bus,
    required this.dataDir,
    this.kernelFactory,
    this.onLog,
  });

  final WorkspaceTools tools;
  final EventBus bus;
  final String dataDir;
  final NotebookKernelFactory? kernelFactory;
  final void Function(String line)? onLog;

  final Map<String, _NotebookSession> _sessions = {};
  NotebookKernel? _kernel;
  String? _kernelPath;
  String? _runningPath;
  bool _disposed = false;
  Future<void> _persistTail = Future<void>.value();

  static const _maxPackages = 30;
  static final _packagePattern = RegExp(r"^[A-Za-z0-9._+\[\]<>=!~,\s-]+$");

  bool get hasKernelBackend => kernelFactory != null;

  void _log(String line) => onLog?.call(line);

  void _emit(String type, Map<String, dynamic> data) {
    if (_disposed) return;
    bus.emit(type, data);
  }

  String normalizePath(String raw) {
    var path = raw.trim().replaceAll('\\', '/');
    while (path.startsWith('./')) {
      path = path.substring(2);
    }
    if (path.isEmpty) throw NotebookException('Не указан путь к ноутбуку');
    if (path.startsWith('/')) {
      throw NotebookException('Путь к ноутбуку должен быть относительным путём в workspace');
    }
    if (!path.toLowerCase().endsWith('.ipynb')) path = '$path.ipynb';
    final segments = path.split('/');
    for (final segment in segments) {
      if (segment.isEmpty ||
          segment == '.' ||
          segment == '..' ||
          segment.startsWith('.')) {
        throw NotebookException('Недопустимый путь ноутбука: $raw');
      }
    }
    return path;
  }

  Future<_NotebookSession> _load(String rawPath) async {
    final path = normalizePath(rawPath);
    final existing = _sessions[path];
    if (existing != null) return existing;
    String raw = '';
    try {
      raw = await tools.readWorkspaceText(path);
    } catch (_) {
      raw = '';
    }
    NotebookDocument doc;
    try {
      doc = NotebookDocument.parse(raw);
    } catch (error) {
      throw NotebookException('Файл $path не является корректным .ipynb: $error');
    }
    if (raw.trim().isEmpty) doc = NotebookDocument.empty();
    final session = _NotebookSession(path, doc);
    _sessions[path] = session;
    return session;
  }

  Future<void> _save(_NotebookSession session) {
    session.doc.ensureEnvId();
    session.doc.pythonVersion = session.pythonVersion;
    final path = session.path;
    final content = session.doc.encode();
    final next = _persistTail.then(
      (_) => tools.writeWorkspaceText(path, content),
    );
    _persistTail = next.catchError((Object _) {});
    return next;
  }

  Future<void> _writeEnvManifest(_NotebookSession session) async {
    try {
      final envId = session.doc.ensureEnvId();
      session.doc.pythonVersion = session.pythonVersion;
      final dir = Directory('$dataDir/notebook_envs');
      await dir.create(recursive: true);
      final payload = {
        'envId': envId,
        'backend': 'pyodide',
        'python': session.pythonVersion,
        'packages': session.doc.packages,
        'notebook': session.path,
        'updatedAt': nowMs(),
      };
      await atomicWriteString(
        File('${dir.path}/$envId.json'),
        const JsonEncoder.withIndent(' ').convert(payload),
      );
      await _save(session);
    } catch (error) {
      _log('env manifest write failed: $error');
    }
  }

  // ---------------------------------------------------------------------------
  // Snapshot & editing

  Future<Map<String, dynamic>> snapshot(String rawPath) async {
    final session = await _load(rawPath);
    return _snapshotOf(session);
  }

  Map<String, dynamic> _snapshotOf(_NotebookSession session) {
    final cells = <Map<String, dynamic>>[];
    for (final cell in session.doc.cells) {
      final runtime = session.runtime[cell.id];
      final outputs = runtime != null && runtime.outputs.isNotEmpty
          ? runtime.outputs
          : cell.outputs;
      cells.add({
        'id': cell.id,
        'type': cell.cellType,
        'source': cell.source,
        'metadata': cell.metadata,
        'tags': cell.tags,
        'sourceVersion': session.cellVersions[cell.id] ?? 0,
        'executionCount': runtime?.executionCount ?? cell.executionCount,
        'status': runtime?.status ?? 'idle',
        'outputs': outputs,
      });
    }
    return {
      'path': session.path,
      'revision': session.revision,
      'nbformat': session.doc.nbformat,
      'nbformatMinor': session.doc.nbformatMinor,
      'envId': session.doc.ensureEnvId(),
      'cells': cells,
      'python': session.pythonVersion,
      'packages': session.doc.packages,
      'kernel': {
        'state': session.kernelState,
        'backend': 'pyodide',
        'python': session.pythonVersion,
        'packages': session.doc.packages,
        'error': session.kernelError,
        'running': session.running,
        'available': hasKernelBackend,
      },
    };
  }

  Future<Map<String, dynamic>> create(
    String rawPath, {
    List<Map<String, dynamic>>? cells,
  }) async {
    final path = normalizePath(rawPath);
    final target = tools.fs.locate(path, primaryOnly: true);
    if (await tools.workspaceStore.exists(target.path)) {
      throw NotebookException('Ноутбук уже существует: $path');
    }
    final doc = NotebookDocument.empty(withCell: false);
    if (cells != null) {
      for (final item in cells) {
        final type = asString(item['type']) ?? asString(item['cellType']) ?? 'code';
        final cellType = const ['code', 'markdown', 'raw'].contains(type)
            ? type
            : 'code';
        doc.cells.add(
          NotebookCell(
            id: NotebookCell.newId(),
            cellType: cellType,
            source: asString(item['source']) ?? '',
          ),
        );
      }
    }
    if (doc.cells.isEmpty) {
      doc.cells.add(NotebookCell(id: NotebookCell.newId()));
    }
    doc.ensureEnvId();
    final session = _NotebookSession(path, doc);
    await _save(session);
    _sessions[path] = session;
    _emit('notebook.updated', {
      'path': path,
      'revision': session.revision,
      'reason': 'created',
    });
    return _snapshotOf(session);
  }

  Future<Map<String, dynamic>> mutate(
    String rawPath,
    List<Map<String, dynamic>> operations, {
    int? expectedRevision,
  }) async {
    final session = await _load(rawPath);
    if (expectedRevision != null && expectedRevision != session.revision) {
      throw NotebookException(
        'Конфликт ревизий: ожидалась $expectedRevision, текущая ${session.revision}',
      );
    }
    if (operations.isEmpty) return _snapshotOf(session);
    final draft = session.doc.clone();
    final versions = Map<String, int>.from(session.cellVersions);
    final clearedRuntime = <String>[];
    for (final op in operations) {
      final kind = asString(op['op']) ?? '';
      switch (kind) {
        case 'set_source':
          final cellId = asString(op['cellId']) ?? '';
          final expectedVersion = (op['expectedVersion'] as num?)?.toInt();
          final cell = draft.cellById(cellId);
          if (cell == null) {
            if (expectedVersion != null) {
              throw NotebookConflictException(
                'Ячейка $cellId уже удалена',
                cellId: cellId,
                cellDeleted: true,
                revision: session.revision,
              );
            }
            throw NotebookException('Ячейка не найдена: $cellId');
          }
          final newSource = asString(op['source']) ?? '';
          final currentVersion = versions[cellId] ?? 0;
          if (cell.source == newSource) {
            break;
          }
          if (expectedVersion != null && expectedVersion != currentVersion) {
            throw NotebookConflictException(
              'Конфликт изменений в ячейке $cellId: на сервере уже другая версия',
              cellId: cellId,
              currentSource: cell.source,
              currentVersion: currentVersion,
              revision: session.revision,
            );
          }
          cell.source = newSource;
          versions[cellId] = currentVersion + 1;
          break;
        case 'set_type':
          final cell = draft.cellById(asString(op['cellId']) ?? '');
          if (cell == null) throw NotebookException('Ячейка не найдена: ${op['cellId']}');
          final type = asString(op['cellType']) ?? 'code';
          if (!const ['code', 'markdown', 'raw'].contains(type)) {
            throw NotebookException('Неизвестный тип ячейки: $type');
          }
          cell.cellType = type;
          break;
        case 'set_tags':
          final cell = draft.cellById(asString(op['cellId']) ?? '');
          if (cell == null) throw NotebookException('Ячейка не найдена: ${op['cellId']}');
          final rawTags = op['tags'];
          final tags = <String>[];
          if (rawTags is List) {
            for (final value in rawTags) {
              if (value is! String) continue;
              final tag = value.trim();
              if (tag.isEmpty || tag.length > 80) continue;
              if (!tags.contains(tag)) tags.add(tag);
              if (tags.length >= 30) break;
            }
          }
          if (tags.isEmpty) {
            cell.metadata.remove('tags');
          } else {
            cell.metadata['tags'] = tags;
          }
          break;
        case 'insert':
          final cellType = asString(op['cellType']) ?? asString(op['type']) ?? 'code';
          if (!const ['code', 'markdown', 'raw'].contains(cellType)) {
            throw NotebookException('Неизвестный тип ячейки: $cellType');
          }
          var index = (op['index'] as num?)?.toInt() ?? draft.cells.length;
          if (index < 0) index = 0;
          if (index > draft.cells.length) index = draft.cells.length;
          var id = asString(op['cellId']);
          if (id == null || id.isEmpty) id = NotebookCell.newId();
          if (draft.cellById(id) != null) {
            throw NotebookException('Ячейка с id $id уже существует');
          }
          draft.cells.insert(
            index,
            NotebookCell(
              id: id,
              cellType: cellType,
              source: asString(op['source']) ?? '',
            ),
          );
          versions[id] = 0;
          break;
        case 'delete':
          final cellId = asString(op['cellId']) ?? '';
          final index = draft.indexOfCell(cellId);
          if (index < 0) throw NotebookException('Ячейка не найдена: $cellId');
          draft.cells.removeAt(index);
          versions.remove(cellId);
          clearedRuntime.add(cellId);
          break;
        case 'move':
          final cellId = asString(op['cellId']) ?? '';
          final index = draft.indexOfCell(cellId);
          if (index < 0) throw NotebookException('Ячейка не найдена: $cellId');
          final cell = draft.cells.removeAt(index);
          var targetIndex = (op['index'] as num?)?.toInt() ?? draft.cells.length;
          if (targetIndex < 0) targetIndex = 0;
          if (targetIndex > draft.cells.length) targetIndex = draft.cells.length;
          draft.cells.insert(targetIndex, cell);
          break;
        case 'clear_outputs':
          final cell = draft.cellById(asString(op['cellId']) ?? '');
          if (cell == null) throw NotebookException('Ячейка не найдена: ${op['cellId']}');
          cell.outputs = [];
          cell.executionCount = null;
          clearedRuntime.add(cell.id);
          break;
        default:
          throw NotebookException('Неизвестная операция: $kind');
      }
    }
    session.doc = draft;
    session.cellVersions
      ..clear()
      ..addAll(versions);
    for (final cellId in clearedRuntime) {
      final hadRuntime = session.runtime.remove(cellId) != null;
      if (hadRuntime) {
        _emit('notebook.cell.status', {
          'path': session.path,
          'cellId': cellId,
          'status': 'idle',
        });
      }
    }
    session.revision++;
    await _save(session);
    _emit('notebook.updated', {
      'path': session.path,
      'revision': session.revision,
      'reason': 'edit',
    });
    return _snapshotOf(session);
  }

  // ---------------------------------------------------------------------------
  // Kernel lifecycle

  Future<void> _ensureKernel(_NotebookSession session) async {
    if (_kernel != null &&
        _kernelPath == session.path &&
        session.kernelState == 'ready') {
      return;
    }
    if (_kernel != null) {
      await _stopCurrentKernel();
    }
    final factory = kernelFactory;
    if (factory == null) {
      throw NotebookException(
        'Python-ядро недоступно в этом окружении (используется только в Android-приложении).',
      );
    }
    final kernel = factory();
    _kernel = kernel;
    _kernelPath = session.path;
    session.kernelState = 'starting';
    session.kernelError = null;
    _emit('notebook.kernel', {
      'path': session.path,
      'state': 'starting',
      'packages': session.doc.packages,
    });
    try {
      await kernel.start(
        onEvent: (event) {
          if (!identical(_kernel, kernel)) return;
          _onKernelEvent(session, event);
        },
      );
    } catch (error) {
      if (identical(_kernel, kernel)) {
        _kernel = null;
        _kernelPath = null;
      }
      session.kernelState = 'error';
      session.kernelError = '$error';
      _emit('notebook.kernel', {
        'path': session.path,
        'state': 'error',
        'error': session.kernelError,
      });
      try {
        await kernel.dispose();
      } catch (_) {}
      throw NotebookException('Не удалось запустить Python-ядро: $error');
    }
    if (!identical(_kernel, kernel)) {
      throw NotebookException('Ядро было остановлено во время запуска');
    }
    session.kernelState = 'ready';
    _emit('notebook.kernel', {
      'path': session.path,
      'state': 'ready',
      'python': session.pythonVersion,
      'packages': session.doc.packages,
    });
    final packages = session.doc.packages;
    if (packages.isNotEmpty) {
      try {
        final result = await _installOutcome(
          session,
          packages,
          timeout: const Duration(seconds: 120),
        );
        if (result['ok'] != true) {
          session.kernelError =
              'Не удалось восстановить пакеты окружения: ${result['error'] ?? result['output'] ?? ''}';
          _emit('notebook.kernel', {
            'path': session.path,
            'state': 'ready',
            'python': session.pythonVersion,
            'packages': packages,
            'error': session.kernelError,
          });
        }
      } catch (error) {
        session.kernelError = 'Не удалось восстановить пакеты окружения: $error';
      }
    }
  }

  Future<void> _stopCurrentKernel() async {
    final kernel = _kernel;
    final oldPath = _kernelPath;
    _kernel = null;
    _kernelPath = null;
    if (kernel != null) {
      try {
        await kernel.dispose();
      } catch (_) {}
    }
    if (oldPath != null) {
      final oldSession = _sessions[oldPath];
      if (oldSession != null) {
        _failPending(oldSession, 'Ядро остановлено');
        oldSession.kernelState = 'stopped';
        oldSession.kernelError = null;
        oldSession.runtime.clear();
        _emit('notebook.kernel', {
          'path': oldSession.path,
          'state': 'stopped',
          'packages': oldSession.doc.packages,
        });
      }
    }
  }

  Future<void> _resetKernel(
    _NotebookSession session, {
    bool clearRuntime = true,
    bool bumpGeneration = true,
    bool emitStopped = true,
  }) async {
    if (bumpGeneration) session.generation++;
    _failPending(session, 'Ядро перезапущено');
    if (_kernelPath == session.path) {
      final kernel = _kernel;
      _kernel = null;
      _kernelPath = null;
      if (kernel != null) {
        try {
          await kernel.dispose();
        } catch (_) {}
      }
    }
    session.kernelState = 'stopped';
    session.kernelError = null;
    session.pythonVersion = null;
    session.nextExecutionCount = 0;
    if (clearRuntime) session.runtime.clear();
    if (emitStopped) {
      _emit('notebook.kernel', {
        'path': session.path,
        'state': 'stopped',
        'packages': session.doc.packages,
      });
    }
  }

  Future<void> interrupt(String rawPath) async {
    final session = await _load(rawPath);
    session.running = false;
    await _resetKernel(session, clearRuntime: true, bumpGeneration: true);
  }

  Future<void> restart(String rawPath) => interrupt(rawPath);

  void _failPending(_NotebookSession session, String message) {
    if (session.pending.isEmpty) return;
    final pending = session.pending.values.toList();
    session.pending.clear();
    for (final op in pending) {
      if (!op.completer.isCompleted) {
        op.completer.complete({
          'ok': false,
          'aborted': true,
          'error': message,
        });
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Kernel events

  void _onKernelEvent(_NotebookSession session, Map<String, dynamic> event) {
    final type = asString(event['type']) ?? '';
    final id = asString(event['id']);
    _PendingOp? op;
    if (id != null) op = session.pending[id];
    switch (type) {
      case 'ready':
        session.pythonVersion = asString(event['python']) ?? session.pythonVersion;
        session.doc.pythonVersion = session.pythonVersion;
        break;
      case 'stream':
        final text = asString(event['text']) ?? '';
        if (text.isEmpty) break;
        final name = asString(event['name']) == 'stderr' ? 'stderr' : 'stdout';
        final cellId = op?.cellId;
        if (cellId != null) {
          final runtime = session.runtime[cellId];
          if (runtime != null) {
            _appendStreamOutput(runtime.outputs, name, text);
            _emit('notebook.cell.stream', {
              'path': session.path,
              'cellId': cellId,
              'name': name,
              'text': text,
            });
          }
        } else {
          op?.log.write(text);
        }
        break;
      case 'result':
        final text = asString(event['text']) ?? '';
        if (text.isEmpty) break;
        final cellId = op?.cellId;
        if (cellId != null) {
          final runtime = session.runtime[cellId];
          if (runtime != null) {
            final output = <String, dynamic>{
              'output_type': 'execute_result',
              'execution_count': runtime.executionCount,
              'data': {'text/plain': text},
              'metadata': <String, dynamic>{},
            };
            runtime.outputs.add(output);
            _emit('notebook.cell.output', {
              'path': session.path,
              'cellId': cellId,
              'output': output,
            });
          }
        }
        break;
      case 'error':
        final text = asString(event['text']) ?? 'Error';
        final cellId = op?.cellId;
        if (cellId != null) {
          final runtime = session.runtime[cellId];
          if (runtime != null) {
            final output = <String, dynamic>{
              'output_type': 'error',
              'ename': 'Error',
              'evalue': '',
              'traceback': text.split('\n'),
            };
            runtime.outputs.add(output);
            _emit('notebook.cell.output', {
              'path': session.path,
              'cellId': cellId,
              'output': output,
            });
          }
        } else {
          op?.log.write(text);
        }
        break;
      case 'rich':
        final cellId = op?.cellId;
        if (cellId == null) break;
        final runtime = session.runtime[cellId];
        if (runtime == null) break;
        final rawOutput = asMap(event['output']);
        final outputType = asString(rawOutput['output_type']) ?? 'display_data';
        final output = <String, dynamic>{
          'output_type': outputType,
          'data': Map<String, dynamic>.from(asMap(rawOutput['data'])),
          'metadata': Map<String, dynamic>.from(asMap(rawOutput['metadata'])),
        };
        if (outputType == 'execute_result') {
          output['execution_count'] = runtime.executionCount;
        }
        runtime.outputs.add(output);
        _emit('notebook.cell.output', {
          'path': session.path,
          'cellId': cellId,
          'output': output,
        });
        break;
      case 'done':
        if (id != null) session.pending.remove(id);
        if (op != null && !op.completer.isCompleted) {
          op.completer.complete({...event, 'log': op.log.toString()});
        }
        break;
      case 'install_done':
        if (id != null) session.pending.remove(id);
        if (op != null && !op.completer.isCompleted) {
          op.completer.complete({...event, 'log': op.log.toString()});
        }
        break;
      case 'fatal':
        final error = asString(event['error']) ?? 'Kernel failed';
        session.kernelError = error;
        session.kernelState = 'error';
        _emit('notebook.kernel', {
          'path': session.path,
          'state': 'error',
          'error': error,
        });
        final ids = session.pending.keys.toList();
        for (final pendingId in ids) {
          final pending = session.pending.remove(pendingId);
          if (pending != null && !pending.completer.isCompleted) {
            pending.completer.complete({
              'ok': false,
              'error': error,
              'log': pending.log.toString(),
            });
          }
        }
        break;
    }
  }

  void _appendStreamOutput(
    List<Map<String, dynamic>> outputs,
    String name,
    String text,
  ) {
    if (outputs.isNotEmpty) {
      final last = outputs.last;
      if (last['output_type'] == 'stream' && last['name'] == name) {
        last['text'] = '${last['text'] ?? ''}$text';
        return;
      }
    }
    outputs.add({
      'output_type': 'stream',
      'name': name,
      'text': text,
    });
  }

  // ---------------------------------------------------------------------------
  // Execution

  List<NotebookCell> _resolveTargets(
    _NotebookSession session, {
    String? cellId,
    String? mode,
  }) {
    final effectiveMode = (mode == null || mode.trim().isEmpty)
        ? (cellId == null || cellId.isEmpty ? 'all' : 'cell')
        : mode.trim();
    final codeCells = session.doc.cells
        .where((c) => c.cellType == 'code')
        .toList();
    if (effectiveMode == 'all') return codeCells;
    if (cellId == null || cellId.isEmpty) {
      throw NotebookException('Для режима "$effectiveMode" нужно указать cellId');
    }
    final index = session.doc.indexOfCell(cellId);
    if (index < 0) throw NotebookException('Ячейка не найдена: $cellId');
    final cell = session.doc.cells[index];
    if (cell.cellType != 'code') {
      throw NotebookException('Ячейка $cellId не является кодовой');
    }
    switch (effectiveMode) {
      case 'cell':
        return [cell];
      case 'upTo':
      case 'upto':
        final targets = <NotebookCell>[];
        for (final c in session.doc.cells) {
          if (c.cellType != 'code') continue;
          targets.add(c);
          if (c.id == cellId) break;
        }
        return targets;
      case 'from':
        final targets = <NotebookCell>[];
        var started = false;
        for (final c in session.doc.cells) {
          if (c.id == cellId) started = true;
          if (started && c.cellType == 'code') targets.add(c);
        }
        return targets;
      default:
        throw NotebookException(
          'Неизвестный режим запуска: $effectiveMode (ожидается cell, upTo, from или all)',
        );
    }
  }

  Future<Map<String, dynamic>> run(
    String rawPath, {
    String? cellId,
    String? mode,
    Duration? timeout,
  }) async {
    final session = await _load(rawPath);
    if (session.running) {
      throw NotebookException('Ноутбук уже выполняется');
    }
    if (_runningPath != null && _runningPath != session.path) {
      throw NotebookException('Сейчас выполняется другой ноутбук; дождитесь окончания или остановите его');
    }
    final targets = _resolveTargets(session, cellId: cellId, mode: mode)
        .map((c) => c.id)
        .toList();
    if (targets.isEmpty) throw NotebookException('Нет кодовых ячеек для запуска');
    if (kernelFactory == null) {
      throw NotebookException(
        'Python-ядро недоступно в этом окружении (используется только в Android-приложении).',
      );
    }
    session.running = true;
    _runningPath = session.path;
    final runId = ++session.generation;
    final results = <Map<String, dynamic>>[];
    var timedOut = false;
    try {
      await _ensureKernel(session);
      if (runId != session.generation) {
        throw NotebookException('Выполнение было остановлено');
      }
      for (final targetId in targets) {
        if (runId != session.generation) break;
        final cell = session.doc.cellById(targetId);
        if (cell == null || cell.cellType != 'code') continue;
        session.nextExecutionCount++;
        final runtime = _RuntimeCell(
          status: 'running',
          executionCount: session.nextExecutionCount,
        );
        session.runtime[cell.id] = runtime;
        _emit('notebook.cell.started', {
          'path': session.path,
          'cellId': cell.id,
          'status': 'running',
          'executionCount': runtime.executionCount,
        });
        final requestId = 'exec_${randomId(10)}';
        final op = _PendingOp(
          Completer<Map<String, dynamic>>(),
          cellId: cell.id,
        );
        session.pending[requestId] = op;
        Map<String, dynamic> outcome;
        try {
          await _kernel!.execute(requestId, cell.source);
        } catch (error) {
          session.pending.remove(requestId);
          if (!op.completer.isCompleted) {
            op.completer.complete({'ok': false, 'error': '$error'});
          }
        }
        try {
          outcome = timeout == null
              ? await op.completer.future
              : await op.completer.future.timeout(timeout);
        } on TimeoutException {
          timedOut = true;
          session.pending.remove(requestId);
          if (runId == session.generation) {
            final message =
                'Выполнение остановлено по таймауту (${timeout?.inSeconds ?? 0} с); ядро перезапущено.';
            runtime.outputs.add({
              'output_type': 'error',
              'ename': 'TimeoutError',
              'evalue': message,
              'traceback': [message],
            });
            _appendStreamOutput(runtime.outputs, 'stderr', '$message\n');
            runtime.status = 'error';
            await _finishCell(session, cell, runtime, 'error');
            _emit('notebook.kernel', {
              'path': session.path,
              'state': 'stopped',
              'error': message,
              'packages': session.doc.packages,
            });
            await _resetKernel(
              session,
              clearRuntime: false,
              bumpGeneration: true,
              emitStopped: false,
            );
            results.add({
              'cellId': cell.id,
              'status': 'error',
              'executionCount': runtime.executionCount,
              'outputs': runtime.outputs,
            });
          }
          break;
        }
        if (runId != session.generation) break;
        final ok = outcome['ok'] == true && !outcome.containsKey('fatal');
        if (!ok && asString(outcome['error']) != null && runtime.outputs.isEmpty) {
          final message = asString(outcome['error'])!;
          runtime.outputs.add({
            'output_type': 'error',
            'ename': 'Error',
            'evalue': message,
            'traceback': [message],
          });
        }
        final status = ok ? 'ok' : 'error';
        runtime.status = status;
        await _finishCell(session, cell, runtime, status);
        results.add({
          'cellId': cell.id,
          'status': status,
          'executionCount': runtime.executionCount,
          'outputs': runtime.outputs,
        });
        if (!ok && timedOut) break;
      }
    } finally {
      if (runId == session.generation || session.running) {
        session.running = false;
      }
      if (_runningPath == session.path) _runningPath = null;
      _emit('notebook.updated', {
        'path': session.path,
        'revision': session.revision,
        'reason': 'run_finished',
        'running': session.running,
      });
    }
    return {
      'path': session.path,
      'cells': results,
      'timedOut': timedOut,
      'revision': session.revision,
      'kernel': {
        'state': session.kernelState,
        'python': session.pythonVersion,
        'packages': session.doc.packages,
      },
    };
  }

  Future<void> _finishCell(
    _NotebookSession session,
    NotebookCell cell,
    _RuntimeCell runtime,
    String status,
  ) async {
    final current = session.doc.cellById(cell.id);
    if (current != null) {
      current.outputs = [
        for (final output in runtime.outputs)
          Map<String, dynamic>.from(output),
      ];
      current.executionCount = runtime.executionCount;
      await _save(session);
      _emit('notebook.cell.finished', {
        'path': session.path,
        'cellId': cell.id,
        'status': status,
        'executionCount': runtime.executionCount,
        'outputs': current.outputs,
      });
    }
  }

  // ---------------------------------------------------------------------------
  // Packages / environment

  List<String> _validatePackages(List<String> raw) {
    final packages = raw
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    if (packages.isEmpty) {
      throw NotebookException('Список пакетов пуст');
    }
    if (packages.length > _maxPackages) {
      throw NotebookException('Слишком много пакетов (максимум $_maxPackages)');
    }
    for (final pkg in packages) {
      if (pkg.length > 200 || !_packagePattern.hasMatch(pkg)) {
        throw NotebookException('Некорректная спецификация пакета: $pkg');
      }
    }
    return packages;
  }

  Future<Map<String, dynamic>> _installOutcome(
    _NotebookSession session,
    List<String> packages, {
    required Duration timeout,
  }) async {
    final requestId = 'pip_${randomId(10)}';
    final op = _PendingOp(Completer<Map<String, dynamic>>());
    session.pending[requestId] = op;
    try {
      await _kernel!.install(requestId, packages);
    } catch (error) {
      session.pending.remove(requestId);
      return {'ok': false, 'error': '$error'};
    }
    try {
      final outcome = await op.completer.future.timeout(timeout);
      return {
        ...outcome,
        'output': outcome['log'] ?? op.log.toString(),
      };
    } on TimeoutException {
      session.pending.remove(requestId);
      return {
        'ok': false,
        'error': 'Установка пакетов превысила таймаут (${timeout.inSeconds} с)',
        'output': op.log.toString(),
      };
    }
  }

  Future<Map<String, dynamic>> install(
    String rawPath,
    List<String> rawPackages, {
    Duration timeout = const Duration(seconds: 120),
  }) async {
    final session = await _load(rawPath);
    final packages = _validatePackages(rawPackages);
    if (session.running) {
      throw NotebookException('Нельзя устанавливать пакеты во время выполнения ноутбука');
    }
    await _ensureKernel(session);
    final result = await _installOutcome(session, packages, timeout: timeout);
    if (result['ok'] != true) {
      return {
        'ok': false,
        'path': session.path,
        'error': result['error'] ?? 'Установка не удалась',
        'output': result['output'] ?? '',
      };
    }
    final merged = <String>[...session.doc.packages];
    for (final pkg in packages) {
      if (!merged.contains(pkg)) merged.add(pkg);
    }
    session.doc.packages = merged;
    session.doc.ensureEnvId();
    await _writeEnvManifest(session);
    _emit('notebook.updated', {
      'path': session.path,
      'revision': session.revision,
      'reason': 'install',
    });
    _emit('notebook.kernel', {
      'path': session.path,
      'state': session.kernelState,
      'python': session.pythonVersion,
      'packages': merged,
    });
    return {
      'ok': true,
      'path': session.path,
      'packages': merged,
      'output': result['output'] ?? '',
    };
  }

  Future<void> dispose() async {
    _disposed = true;
    for (final session in _sessions.values) {
      _failPending(session, 'Server stopped');
      session.running = false;
    }
    final kernel = _kernel;
    _kernel = null;
    _kernelPath = null;
    if (kernel != null) {
      try {
        await kernel.dispose();
      } catch (_) {}
    }
    _sessions.clear();
  }
}
