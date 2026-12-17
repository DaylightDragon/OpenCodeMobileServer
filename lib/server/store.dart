import 'dart:convert';
import 'dart:io';

import 'util.dart';

class SessionRecord {
  SessionRecord({
    required this.id,
    required this.projectID,
    required this.directory,
    required this.created,
    required this.updated,
    this.title,
    this.parentID,
    this.agent = 'build',
    Map<String, dynamic>? model,
    this.cost = 0,
    Map<String, dynamic>? tokens,
    this.idleMs,
    this.viewedMs,
    this.archivedMs,
    List<Map<String, dynamic>>? messages,
    List<Map<String, dynamic>>? pending,
    List<String>? toolGroups,
  }) : model = model ?? <String, dynamic>{},
       tokens = tokens ?? emptyTokens(),
       messages = messages ?? [],
       pending = pending ?? [],
       toolGroups = toolGroups ?? [];

  String id;
  String? parentID;
  String projectID;
  String? title;
  String directory;
  String agent;
  Map<String, dynamic> model;
  double cost;
  Map<String, dynamic> tokens;
  int created;
  int updated;
  int? idleMs;
  int? viewedMs;
  int? archivedMs;
  List<Map<String, dynamic>> messages;
  List<Map<String, dynamic>> pending;
  List<String> toolGroups;

  static Map<String, dynamic> emptyTokens() => {
    'input': 0,
    'output': 0,
    'reasoning': 0,
    'cache': {'read': 0, 'write': 0},
  };

  Map<String, dynamic> infoJson() {
    return withoutNulls({
      'id': id,
      'projectID': projectID,
      'parentID': parentID,
      'agent': agent,
      'model': model.isEmpty ? null : model,
      'cost': cost,
      'tokens': tokens,
      'title': title,
      'location': {'directory': directory},
      'time': {
        'created': created,
        'updated': updated,
        'idle': idleMs,
        'viewed': viewedMs,
        'archived': archivedMs,
      },
    }) as Map<String, dynamic>;
  }

  Map<String, dynamic> toStorage() => {
    'id': id,
    'parentID': parentID,
    'projectID': projectID,
    'title': title,
    'directory': directory,
    'agent': agent,
    'model': model,
    'cost': cost,
    'tokens': tokens,
    'created': created,
    'updated': updated,
    'idleMs': idleMs,
    'viewedMs': viewedMs,
    'archivedMs': archivedMs,
    'messages': messages,
    'pending': pending,
    'toolGroups': toolGroups,
  };

  factory SessionRecord.fromStorage(Map<String, dynamic> json) => SessionRecord(
    id: asString(json['id']) ?? newSessionId(),
    parentID: asString(json['parentID']),
    projectID: asString(json['projectID']) ?? 'prj_mobile',
    title: asString(json['title']),
    directory: asString(json['directory']) ?? '',
    agent: asString(json['agent']) ?? 'build',
    model: asMap(json['model']),
    cost: (json['cost'] as num?)?.toDouble() ?? 0,
    tokens: json['tokens'] is Map ? asMap(json['tokens']) : emptyTokens(),
    created: (json['created'] as num?)?.toInt() ?? nowMs(),
    updated: (json['updated'] as num?)?.toInt() ?? nowMs(),
    idleMs: (json['idleMs'] as num?)?.toInt(),
    viewedMs: (json['viewedMs'] as num?)?.toInt(),
    archivedMs: (json['archivedMs'] as num?)?.toInt(),
    messages: asMapList(json['messages']),
    pending: asMapList(json['pending']),
    toolGroups: json['toolGroups'] is List
        ? (json['toolGroups'] as List).whereType<String>().toList()
        : null,
  );
}

class SessionStore {
  SessionStore(this.dataDir) : file = File('$dataDir/sessions.json');

  final String dataDir;
  final File file;
  final Map<String, SessionRecord> sessions = {};

  Future<void> load() async {
    sessions.clear();
    if (!await file.exists()) return;
    try {
      final raw = asMap(jsonDecode(await file.readAsString()));
      for (final item in asMapList(raw['sessions'])) {
        final record = SessionRecord.fromStorage(item);
        if (record.id.isNotEmpty) sessions[record.id] = record;
      }
    } catch (_) {
      // Corrupt state file: start with no sessions rather than refusing to boot.
      sessions.clear();
    }
  }

  Future<void> save() async {
    final payload = {
      'version': 1,
      'sessions': sessions.values.map((s) => s.toStorage()).toList(),
    };
    await atomicWriteString(file, jsonEncode(payload));
  }
}
