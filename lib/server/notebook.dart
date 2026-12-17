import 'dart:convert';

import 'util.dart';

/// In-memory model of a Jupyter notebook (.ipynb / nbformat 4).
///
/// The model intentionally keeps unknown metadata and output fields intact so
/// files round-trip through external Jupyter tools without losing data.
class NotebookCell {
  NotebookCell({
    required this.id,
    this.cellType = 'code',
    this.source = '',
    Map<String, dynamic>? metadata,
    List<Map<String, dynamic>>? outputs,
    this.executionCount,
  }) : metadata = metadata ?? <String, dynamic>{},
       outputs = outputs ?? <Map<String, dynamic>>[];

  String id;
  String cellType; // code | markdown | raw
  String source;
  Map<String, dynamic> metadata;
  List<Map<String, dynamic>> outputs;
  int? executionCount;

  static String newId() => 'cell-${randomId(8).toLowerCase()}';

  static String _joinSource(Object? value) {
    if (value is String) return value;
    if (value is List) return value.join();
    return '';
  }

  factory NotebookCell.fromJson(Map<String, dynamic> json, int index) {
    final type = asString(json['cell_type']) ?? 'code';
    final meta = Map<String, dynamic>.from(asMap(json['metadata']));
    final rawId = asString(meta['id']);
    final id = rawId != null && rawId.isNotEmpty
        ? rawId
        : asString(json['id']) ?? 'cell-${index.toString().padLeft(4, '0')}';
    meta.remove('id');
    final rawOutputs = json['outputs'];
    final outputs = <Map<String, dynamic>>[];
    if (rawOutputs is List) {
      for (final item in rawOutputs) {
        final map = asMap(item);
        if (map.isNotEmpty) outputs.add(Map<String, dynamic>.from(map));
      }
    }
    int? count;
    if (json['execution_count'] is num) {
      count = (json['execution_count'] as num).toInt();
    }
    return NotebookCell(
      id: id,
      cellType: type,
      source: _joinSource(json['source']),
      metadata: meta,
      outputs: outputs,
      executionCount: count,
    );
  }

  Map<String, dynamic> toJson() {
    final base = <String, dynamic>{
      'id': id,
      'cell_type': cellType,
      'metadata': {...metadata, 'id': id},
      'source': source,
    };
    if (cellType == 'code') {
      base['outputs'] = outputs;
      base['execution_count'] = executionCount;
    }
    return base;
  }

  List<String> get tags {
    final raw = metadata['tags'];
    if (raw is List) {
      return raw
          .whereType<String>()
          .map((tag) => tag.trim())
          .where((tag) => tag.isNotEmpty)
          .toList();
    }
    return const [];
  }

  NotebookCell clone() => NotebookCell.fromJson(
    jsonDecode(jsonEncode(toJson())) as Map<String, dynamic>,
    0,
  );
}

class NotebookDocument {
  NotebookDocument({
    List<NotebookCell>? cells,
    Map<String, dynamic>? metadata,
    this.nbformat = 4,
    this.nbformatMinor = 5,
  }) : cells = cells ?? <NotebookCell>[],
       metadata = metadata ?? <String, dynamic>{};

  List<NotebookCell> cells;
  Map<String, dynamic> metadata;
  int nbformat;
  int nbformatMinor;

  static NotebookDocument empty({bool withCell = true}) {
    return NotebookDocument(
      cells: withCell ? [NotebookCell(id: NotebookCell.newId())] : [],
      metadata: <String, dynamic>{},
    );
  }

  static NotebookDocument parse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return NotebookDocument.empty();
    final decoded = jsonDecode(trimmed);
    if (decoded is! Map) {
      throw const FormatException('Notebook must be a JSON object');
    }
    final json = decoded.cast<String, dynamic>();
    final rawCells = json['cells'];
    final cells = <NotebookCell>[];
    final seen = <String>{};
    if (rawCells is List) {
      for (var i = 0; i < rawCells.length; i++) {
        final cell = NotebookCell.fromJson(asMap(rawCells[i]), i);
        if (!seen.add(cell.id)) {
          var suffix = 1;
          while (!seen.add('${cell.id}-$suffix')) {
            suffix++;
          }
          cell.id = '${cell.id}-$suffix';
        }
        cells.add(cell);
      }
    }
    final metadata = Map<String, dynamic>.from(asMap(json['metadata']));
    final nbformat = (json['nbformat'] as num?)?.toInt() ?? 4;
    final nbformatMinor = (json['nbformat_minor'] as num?)?.toInt() ?? 5;
    return NotebookDocument(
      cells: cells,
      metadata: metadata,
      nbformat: nbformat,
      nbformatMinor: nbformatMinor,
    );
  }

  factory NotebookDocument.fromJson(Map<String, dynamic> json) =>
      NotebookDocument.parse(jsonEncode(json));

  Map<String, dynamic> toJson() => {
    'cells': [for (final cell in cells) cell.toJson()],
    'metadata': metadata,
    'nbformat': nbformat,
    'nbformat_minor': nbformatMinor,
  };

  String encode() => const JsonEncoder.withIndent(' ').convert(toJson());

  NotebookDocument clone() =>
      NotebookDocument.parse(jsonEncode(toJson()));

  NotebookCell? cellById(String id) {
    for (final cell in cells) {
      if (cell.id == id) return cell;
    }
    return null;
  }

  int indexOfCell(String id) => cells.indexWhere((c) => c.id == id);

  Map<String, dynamic> opencodeMeta() {
    final raw = metadata['opencode'];
    if (raw is Map) return Map<String, dynamic>.from(raw);
    return <String, dynamic>{};
  }

  String ensureEnvId() {
    final meta = opencodeMeta();
    var envId = asString(meta['envId']);
    if (envId == null || envId.isEmpty) {
      envId = 'pyodide-${randomId(6).toLowerCase()}';
    }
    meta['envId'] = envId;
    meta['backend'] = asString(meta['backend']) ?? 'pyodide';
    meta.putIfAbsent('packages', () => <String>[]);
    metadata['opencode'] = meta;
    return envId;
  }

  List<String> get packages {
    final raw = opencodeMeta()['packages'];
    if (raw is List) {
      return raw.whereType<String>().where((p) => p.trim().isNotEmpty).toList();
    }
    return <String>[];
  }

  set packages(List<String> value) {
    final meta = opencodeMeta();
    meta['packages'] = value;
    metadata['opencode'] = meta;
  }

  set pythonVersion(String? value) {
    final meta = opencodeMeta();
    meta['python'] = value;
    metadata['opencode'] = meta;
  }
}

/// Compact textual rendering of one nbformat output map.
String notebookOutputText(Map<String, dynamic> output) {
  final type = asString(output['output_type']) ?? '';
  if (type == 'stream') {
    return output['text'] is List
        ? (output['text'] as List).join()
        : (output['text'] ?? '').toString();
  }
  if (type == 'error') {
    final traceback = output['traceback'];
    if (traceback is List && traceback.isNotEmpty) {
      return traceback.join('\n');
    }
    return '${output['ename'] ?? 'Error'}: ${output['evalue'] ?? ''}';
  }
  final data = asMap(output['data']);
  final text = data['text/plain'];
  if (text is List) return text.join();
  if (text != null) return text.toString();
  for (final key in const [
    'text/markdown',
    'text/html',
    'image/svg+xml',
  ]) {
    final value = data[key];
    if (value is String && value.isNotEmpty) {
      return key == 'image/svg+xml' ? '[image/svg+xml output]' : value;
    }
  }
  if (data['image/png'] != null) return '[image/png output]';
  if (data['image/jpeg'] != null) return '[image/jpeg output]';
  return '';
}

String notebookOutputKind(Map<String, dynamic> output) {
  final type = asString(output['output_type']) ?? 'stream';
  if (type == 'stream') {
    return asString(output['name']) == 'stderr' ? 'stderr' : 'stdout';
  }
  if (type == 'error') return 'error';
  if (type == 'execute_result') return 'result';
  return 'display';
}
