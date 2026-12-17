import '../notebook.dart';
import '../notebooks.dart';
import 'tool.dart';

/// Tools for creating, editing and executing `.ipynb` notebooks. They are part
/// of the deferred `notebook` tool group (load with `tool_load`).
List<Tool> notebookTools(NotebookManager manager) => [
  for (final name in const [
    'notebook_create',
    'notebook_read',
    'notebook_edit',
    'notebook_run',
    'notebook_interrupt',
    'notebook_restart',
    'notebook_install',
  ])
    _NotebookTool(manager, name),
];

class _NotebookTool implements Tool {
  _NotebookTool(this.manager, this.name);
  final NotebookManager manager;
  final String name;

  @override
  Map<String, dynamic> definition() {
    switch (name) {
      case 'notebook_create':
        return {
          'type': 'function',
          'function': {
            'name': 'notebook_create',
            'description':
                'Create a new Jupyter notebook (.ipynb, nbformat 4) in the workspace. Fails if the file already exists. Returns the cell ids.',
            'parameters': {
              'type': 'object',
              'properties': {
                'path': {'type': 'string', 'description': 'Workspace-relative path, e.g. "Учёба/Информатика/лаб1.ipynb". .ipynb is appended if missing.'},
                'cells': {
                  'type': 'array',
                  'description': 'Optional initial cells',
                  'items': {
                    'type': 'object',
                    'properties': {
                      'type': {'type': 'string', 'enum': ['code', 'markdown', 'raw']},
                      'source': {'type': 'string'},
                    },
                  },
                },
              },
              'required': ['path'],
            },
          },
        };
      case 'notebook_read':
        return {
          'type': 'function',
          'function': {
            'name': 'notebook_read',
            'description':
                'Read notebook structure: cell ids, types, source previews, execution status and output previews. Pass cellId to read the full source and outputs of one cell. Outputs are summarized; use this instead of reading raw .ipynb JSON.',
            'parameters': {
              'type': 'object',
              'properties': {
                'path': {'type': 'string'},
                'cellId': {'type': 'string', 'description': 'Optional cell id for full cell source and outputs'},
              },
              'required': ['path'],
            },
          },
        };
      case 'notebook_edit':
        return {
          'type': 'function',
          'function': {
            'name': 'notebook_edit',
            'description':
                'Edit notebook cells atomically. operations array; supported ops: set_source {cellId, source, expectedVersion?}, set_type {cellId, cellType}, set_tags {cellId, tags[]}, insert {index?, cellType?, source?, cellId?}, delete {cellId}, move {cellId, index}, clear_outputs {cellId}. Pass the current sourceVersion from notebook_read as expectedVersion in set_source to detect concurrent edits; on mismatch the tool returns the current server source/version as an error. Optional expectedRevision guards the whole notebook revision. Jupyter tags such as hide-input, hide-output, remove-cell, remove-input, remove-output collapse cells in the app UI.',
            'parameters': {
              'type': 'object',
              'properties': {
                'path': {'type': 'string'},
                'expectedRevision': {'type': 'integer'},
                'operations': {
                  'type': 'array',
                  'items': {
                    'type': 'object',
                    'properties': {
                      'op': {'type': 'string'},
                      'cellId': {'type': 'string'},
                      'source': {'type': 'string'},
                      'cellType': {'type': 'string'},
                      'index': {'type': 'integer'},
                    },
                    'required': ['op'],
                  },
                },
              },
              'required': ['path', 'operations'],
            },
          },
        };
      case 'notebook_run':
        return {
          'type': 'function',
          'function': {
            'name': 'notebook_run',
            'description':
                'Execute Python notebook cells in the live Pyodide kernel and wait for results. Returns status, executionCount and text outputs/tracebacks for each run cell. mode "cell" runs cellId only; "upTo" runs code cells from the top through cellId; "from" runs from cellId to the end; "all" runs every code cell. Python runs in a virtual filesystem isolated from app files (network is available for package installs).',
            'parameters': {
              'type': 'object',
              'properties': {
                'path': {'type': 'string'},
                'cellId': {'type': 'string'},
                'mode': {'type': 'string', 'enum': ['cell', 'upTo', 'from', 'all']},
                'timeoutSeconds': {'type': 'integer', 'description': '1..120, default 60'},
              },
              'required': ['path'],
            },
          },
        };
      case 'notebook_interrupt':
      case 'notebook_restart':
        return {
          'type': 'function',
          'function': {
            'name': name,
            'description':
                'Stop the notebook kernel and clear its Python state (variables and imports). Equivalent to interrupting and restarting: the next run starts a fresh kernel and restores the saved package list.',
            'parameters': {
              'type': 'object',
              'properties': {
                'path': {'type': 'string'},
              },
              'required': ['path'],
            },
          },
        };
      case 'notebook_install':
        return {
          'type': 'function',
          'function': {
            'name': 'notebook_install',
            'description':
                'Install Python packages into the notebook environment with micropip (Pyodide). Works for pure-Python wheels from PyPI and packages built for Pyodide (e.g. numpy, pandas, matplotlib, sympy, rdflib); packages with native C/Rust extensions not built for Pyodide or source-only distributions cannot be installed. Use real PyPI package names, not class names. Needs network. The package list is saved in notebook metadata and restored on later kernel starts.',
            'parameters': {
              'type': 'object',
              'properties': {
                'path': {'type': 'string'},
                'packages': {
                  'type': 'array',
                  'items': {'type': 'string'},
                  'description': 'Packages to install, e.g. ["numpy", "pandas"]',
                },
                'timeoutSeconds': {'type': 'integer', 'description': 'default 120, max 300'},
              },
              'required': ['path', 'packages'],
            },
          },
        };
    }
    throw StateError('Unknown notebook tool $name');
  }

  @override
  Future<ToolResult> execute(Map<String, dynamic> args) async {
    try {
      switch (name) {
        case 'notebook_create':
          final cells = args['cells'];
          final snapshot = await manager.create(
            asStringArg(args['path']),
            cells: cells is List
                ? [for (final item in cells) Map<String, dynamic>.from(item as Map)]
                : null,
          );
          return ToolResult(_summary(snapshot));
        case 'notebook_read':
          return ToolResult(
            await _read(
              manager,
              asStringArg(args['path']),
              asStringArg(args['cellId'], allowEmpty: true),
            ),
          );
        case 'notebook_edit':
          final rawOps = args['operations'];
          final ops = <Map<String, dynamic>>[];
          if (rawOps is List) {
            for (final item in rawOps) {
              if (item is Map) ops.add(Map<String, dynamic>.from(item));
            }
          }
          final snapshot = await manager.mutate(
            asStringArg(args['path']),
            ops,
            expectedRevision: (args['expectedRevision'] as num?)?.toInt(),
          );
          return ToolResult(_summary(snapshot));
        case 'notebook_run':
          final timeoutSec =
              ((args['timeoutSeconds'] as num?)?.toInt() ?? 60).clamp(1, 120);
          final result = await manager.run(
            asStringArg(args['path']),
            cellId: asStringArg(args['cellId'], allowEmpty: true),
            mode: asStringArg(args['mode'], allowEmpty: true),
            timeout: Duration(seconds: timeoutSec.toInt()),
          );
          return ToolResult(_formatRun(result));
        case 'notebook_interrupt':
        case 'notebook_restart':
          await manager.interrupt(asStringArg(args['path']));
          return ToolResult('Python-ядро остановлено, состояние сброшено.');
        case 'notebook_install':
          final raw = args['packages'];
          final packages = raw is List
              ? raw.whereType<String>().toList()
              : <String>[];
          final timeoutSec =
              ((args['timeoutSeconds'] as num?)?.toInt() ?? 120).clamp(1, 300);
          final result = await manager.install(
            asStringArg(args['path']),
            packages,
            timeout: Duration(seconds: timeoutSec.toInt()),
          );
          if (result['ok'] != true) {
            final out = asStringArg(result['output'], allowEmpty: true);
            final error = asStringArg(result['error'], allowEmpty: true);
            return ToolResult(
              'Не удалось установить пакеты: ${error.isEmpty ? 'ошибка' : error}${out.isEmpty ? '' : '\n$out'}',
              isError: true,
            );
          }
          final output = asStringArg(result['output'], allowEmpty: true);
          final installed = (result['packages'] as List? ?? const []).join(', ');
          return ToolResult(
            'Установлено; пакеты окружения: $installed${output.isEmpty ? '' : '\n$output'}',
          );
      }
      return ToolResult('Unknown notebook tool $name', isError: true);
    } on NotebookConflictException catch (error) {
      final buf = StringBuffer(error.message);
      if (error.cellDeleted) {
        buf.write('\nЯчейка была удалена на сервере.');
      } else if (error.currentSource != null) {
        buf.write(
          '\nТекущая серверная версия (sourceVersion ${error.currentVersion ?? 0}):\n${_clip(error.currentSource!, 4000)}',
        );
      }
      return ToolResult(buf.toString(), isError: true);
    } on NotebookException catch (error) {
      return ToolResult(error.message, isError: true);
    } catch (error) {
      return ToolResult('$error', isError: true);
    }
  }
}

String asStringArg(Object? value, {bool allowEmpty = false}) {
  final text = value is String ? value.trim() : '';
  if (!allowEmpty && text.isEmpty) {
    throw NotebookException('Не передан обязательный параметр');
  }
  return text;
}

String _clip(String text, [int max = ToolLimits.maxToolOutputChars]) =>
    text.length <= max ? text : '${text.substring(0, max)}\n… (обрезано)';

String _sourcePreview(String source) {
  final oneLine = source.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (oneLine.isEmpty) return '(пусто)';
  return oneLine.length <= 100 ? oneLine : '${oneLine.substring(0, 100)}…';
}

String _outputPreview(List<Map<String, dynamic>> outputs) {
  if (outputs.isEmpty) return '';
  final parts = <String>[];
  for (final output in outputs) {
    final text = notebookOutputText(output).trim();
    if (text.isEmpty) continue;
    final lines = text.split('\n');
    parts.add(lines.length > 3 ? lines.take(3).join(' / ') : text);
  }
  if (parts.isEmpty) return '';
  final joined = parts.join(' | ');
  return joined.length <= 160 ? joined : '${joined.substring(0, 160)}…';
}

String _summary(Map<String, dynamic> snapshot) {
  final cells = snapshot['cells'] as List? ?? const [];
  final kernel = snapshot['kernel'] as Map? ?? const {};
  final packages = snapshot['packages'] as List? ?? const [];
  final buf = StringBuffer();
  buf.writeln(
    '${snapshot['path']} · ревизия ${snapshot['revision']} · ядро ${kernel['state']}${snapshot['python'] == null ? '' : ' (Python ${snapshot['python']})'}',
  );
  if (packages.isNotEmpty) buf.writeln('Пакеты: ${packages.join(', ')}');
  for (var i = 0; i < cells.length; i++) {
    final cell = cells[i] as Map;
    final status = cell['status'] as String? ?? 'idle';
    final count = cell['executionCount'];
    final tags = (cell['tags'] as List? ?? const []).join(',');
    final head = '#$i ${cell['id']} v${cell['sourceVersion'] ?? 0} [${cell['type']}]${cell['type'] == 'code' ? ' ${count == null ? '[ ]' : "[$count]"} $status' : ''}${tags.isEmpty ? '' : ' tags=$tags'}';
    buf.writeln(head);
    buf.writeln('  ${_sourcePreview(cell['source'] as String? ?? '')}');
    final preview = _outputPreview(
      (cell['outputs'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList(),
    );
    if (preview.isNotEmpty) buf.writeln('  → $preview');
  }
  return _clip(buf.toString().trimRight());
}

Future<String> _read(
  NotebookManager manager,
  String path,
  String cellId,
) async {
  final snapshot = await manager.snapshot(path);
  final cells = snapshot['cells'] as List? ?? const [];
  if (cellId.isNotEmpty) {
    for (final raw in cells) {
      final cell = raw as Map;
      if (cell['id'] != cellId) continue;
      final buf = StringBuffer()
        ..writeln(
          '${snapshot['path']} · ${cell['id']} v${cell['sourceVersion'] ?? 0} [${cell['type']}]${cell['type'] == 'code' ? ' execution=${cell['executionCount'] ?? 'null'} status=${cell['status']}' : ''}${(cell['tags'] as List? ?? const []).isEmpty ? '' : ' tags=${(cell['tags'] as List).join(',')}'}',
        )
        ..writeln('--- source ---')
        ..writeln(cell['source'] as String? ?? '');
      final outputs = (cell['outputs'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      if (outputs.isNotEmpty) {
        buf.writeln('--- outputs ---');
        for (final output in outputs) {
          final text = notebookOutputText(output).trimRight();
          if (text.isNotEmpty) buf.writeln(text);
        }
      }
      return _clip(buf.toString().trimRight());
    }
    return 'Ячейка не найдена: $cellId';
  }
  return _summary(snapshot);
}

String _formatRun(Map<String, dynamic> result) {
  final buf = StringBuffer();
  buf.writeln('Запуск ${result['path']}:');
  final cells = result['cells'] as List? ?? const [];
  if (cells.isEmpty) buf.writeln('  (ни одна ячейка не выполнилась)');
  for (final raw in cells) {
    final cell = raw as Map;
    buf.writeln(
      '${cell['cellId']} — ${cell['status']} [${cell['executionCount'] ?? '-'}]',
    );
    final outputs = (cell['outputs'] as List? ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    for (final output in outputs) {
      final text = notebookOutputText(output).trimRight();
      if (text.isNotEmpty) buf.writeln(text);
    }
  }
  if (result['timedOut'] == true) buf.writeln('Выполнение остановлено по таймауту.');
  return _clip(buf.toString().trimRight());
}
