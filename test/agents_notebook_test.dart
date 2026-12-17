import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:opencode_mobile_server/server/notebook_kernel.dart';
import 'package:opencode_mobile_server/server/notebooks.dart';
import 'package:opencode_mobile_server/server/open_code_server.dart';
import 'package:opencode_mobile_server/server/settings.dart';

Future<void> waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

class FakeKernel implements NotebookKernel {
  void Function(Map<String, dynamic> event)? _onEvent;
  final List<String> executed = [];
  final List<List<String>> installed = [];
  int resets = 0;
  bool disposed = false;

  void _emit(Map<String, dynamic> event) => _onEvent?.call(event);

  @override
  Future<void> start({
    required void Function(Map<String, dynamic> event) onEvent,
  }) async {
    _onEvent = onEvent;
    _emit({'type': 'ready', 'python': '3.12.0'});
  }

  @override
  Future<void> execute(String id, String code) async {
    executed.add(code);
    scheduleMicrotask(() {
      if (code.trim() == 'hang') return;
      _emit({'type': 'stream', 'id': id, 'name': 'stdout', 'text': 'hello\n'});
      if (code.contains('raise')) {
        _emit({'type': 'error', 'id': id, 'text': 'Traceback: boom'});
        _emit({'type': 'done', 'id': id, 'ok': false});
      } else if (code.contains('rich_output')) {
        _emit({
          'type': 'rich',
          'id': id,
          'output': {
            'output_type': 'display_data',
            'data': {
              'image/svg+xml': '<svg xmlns="http://www.w3.org/2000/svg"></svg>',
              'text/html': '<table><tr><th>A</th></tr><tr><td>1</td></tr></table>',
              'text/plain': '<rich>',
            },
            'metadata': <String, dynamic>{},
          },
        });
        _emit({'type': 'done', 'id': id, 'ok': true});
      } else {
        _emit({'type': 'result', 'id': id, 'text': '42'});
        _emit({'type': 'done', 'id': id, 'ok': true});
      }
    });
  }

  @override
  Future<void> install(String id, List<String> packages) async {
    installed.add(packages);
    scheduleMicrotask(() {
      _emit({'type': 'stream', 'id': id, 'name': 'stdout', 'text': 'Installing...\n'});
      _emit({'type': 'install_done', 'id': id, 'ok': true});
    });
  }

  @override
  Future<void> reset() async {
    resets++;
    _onEvent = null;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    _onEvent = null;
  }
}

void main() {
  test('agents: rules, explain prompt, tool_load enables deferred groups', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_agents_');
    final mock = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final captured = <Map<String, dynamic>>[];
    Future<void> Function(Map<String, dynamic> body, void Function(Map<String, dynamic>) chunk)
        responder = (body, chunk) async {
      chunk({
        'choices': [
          {
            'index': 0,
            'delta': {'role': 'assistant', 'content': 'ok'},
          },
        ],
      });
      chunk({
        'choices': [
          {
            'index': 0,
            'delta': <String, dynamic>{},
            'finish_reason': 'stop',
          },
        ],
        'usage': {'prompt_tokens': 5, 'completion_tokens': 2},
      });
    };

    unawaited(
      mock.forEach((request) async {
        if (request.method == 'POST' &&
            request.uri.path == '/v1/chat/completions') {
          final raw = await utf8.decoder.bind(request).join();
          final body = jsonDecode(raw) as Map<String, dynamic>;
          captured.add(body);
          request.response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          void chunk(Map<String, dynamic> value) {
            request.response.write('data: ${jsonEncode(value)}\n\n');
          }
          await responder(body, chunk);
          request.response.write('data: [DONE]\n\n');
          await request.response.close();
        } else {
          request.response.statusCode = 404;
          await request.response.close();
        }
      }),
    );

    final server = OpenCodeServer(
      dataDir: temp.path,
      llm: LlmConfig(
        baseUrl: 'http://127.0.0.1:${mock.port}/v1',
        apiKey: 'test-key',
        model: 'test-model',
        providerId: 'testprov',
      ),
    );
    await server.init();
    await server.start(preferredPort: 0, address: InternetAddress.loopbackIPv4);
    await server.writeWorkspaceText('a.md', 'original content\n');
    final base = 'http://127.0.0.1:${server.port}';
    final auth = 'Basic ${base64Encode(utf8.encode('opencode:${server.token}'))}';
    final client = http.Client();

    Future<http.Response> call(String method, String path, {Object? body}) {
      final request = http.Request(method, Uri.parse('$base$path'));
      request.headers['authorization'] = auth;
      if (body != null) {
        request.headers['content-type'] = 'application/json';
        request.body = jsonEncode(body);
      }
      return client.send(request).then(http.Response.fromStream);
    }

    List<String> toolNames(Map<String, dynamic> body) => ((body['tools'] as List?) ?? const [])
        .map((t) => (((t as Map)['function'] as Map)['name']).toString())
        .toList();

    String systemPrompt(Map<String, dynamic> body) =>
        ((body['messages'] as List).first as Map)['content'] as String;

    try {
      // Create a session and switch agents through the public API.
      expect((await call('POST', '/api/session', body: {'id': 'ses_a'})).statusCode, 200);
      expect(
        (await call('POST', '/api/session/ses_a/agent', body: {'agent': 'explain'}))
            .statusCode,
        204,
      );
      responder = (body, chunk) async {
        chunk({
          'choices': [
            {
              'index': 0,
              'delta': {'role': 'assistant', 'content': 'Объясняю.'},
            },
          ],
        });
        chunk({
          'choices': [
            {
              'index': 0,
              'delta': <String, dynamic>{},
              'finish_reason': 'stop',
            },
          ],
        });
      };
      await call('POST', '/api/session/ses_a/prompt', body: {'text': 'что тут?'});
      await call('POST', '/api/experimental/session/ses_a/wait');
      expect(captured, hasLength(1));
      final explainPrompt = systemPrompt(captured[0]);
      expect(explainPrompt, contains('explanation mode'));
      expect(explainPrompt, contains('notebook_run'));
      final explainTools = toolNames(captured[0]);
      expect(explainTools, containsAll(['read', 'list', 'tool_load']));
      expect(explainTools, isNot(contains('write')));
      expect(explainTools, isNot(contains('edit')));
      expect(explainTools, isNot(contains('notebook_run')));

      // Plan cannot write even if the model asks for it.
      await call('POST', '/api/session/ses_a/agent', body: {'agent': 'plan'});
      captured.clear();
      var planCalls = 0;
      responder = (body, chunk) async {
        planCalls++;
        if (planCalls == 1) {
          chunk({
            'choices': [
              {
                'index': 0,
                'delta': {
                  'role': 'assistant',
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'call_w',
                      'type': 'function',
                      'function': {
                        'name': 'write',
                        'arguments': '{"path":"a.md","content":"hacked"}',
                      },
                    },
                  ],
                },
              },
            ],
          });
          chunk({
            'choices': [
              {
                'index': 0,
                'delta': <String, dynamic>{},
                'finish_reason': 'tool_calls',
              },
            ],
          });
        } else {
          chunk({
            'choices': [
              {
                'index': 0,
                'delta': {'role': 'assistant', 'content': 'Составил план.'},
              },
            ],
          });
          chunk({
            'choices': [
              {
                'index': 0,
                'delta': <String, dynamic>{},
                'finish_reason': 'stop',
              },
            ],
          });
        }
      };
      await call('POST', '/api/session/ses_a/prompt', body: {'text': 'измени файл'});
      await call('POST', '/api/experimental/session/ses_a/wait');
      expect(await server.readWorkspaceText('a.md'), 'original content\n');
      expect(captured, hasLength(2));
      final planPrompt = systemPrompt(captured[0]);
      expect(planPrompt, contains('plan mode'));
      expect(toolNames(captured[0]), isNot(contains('write')));
      final toolMessages = (captured[1]['messages'] as List)
          .where((m) => (m as Map)['role'] == 'tool')
          .toList();
      expect(toolMessages, hasLength(1));
      expect((toolMessages.first as Map)['content'], contains('Permission denied'));

      // Build loads deferred tool group on demand.
      await call('POST', '/api/session/ses_a/agent', body: {'agent': 'build'});
      captured.clear();
      var buildCalls = 0;
      responder = (body, chunk) async {
        buildCalls++;
        if (buildCalls == 1) {
          chunk({
            'choices': [
              {
                'index': 0,
                'delta': {
                  'role': 'assistant',
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'call_load',
                      'type': 'function',
                      'function': {
                        'name': 'tool_load',
                        'arguments': '{"groups":["notebook"]}',
                      },
                    },
                  ],
                },
              },
            ],
          });
          chunk({
            'choices': [
              {
                'index': 0,
                'delta': <String, dynamic>{},
                'finish_reason': 'tool_calls',
              },
            ],
          });
        } else {
          chunk({
            'choices': [
              {
                'index': 0,
                'delta': {'role': 'assistant', 'content': 'Готово.'},
              },
            ],
          });
          chunk({
            'choices': [
              {
                'index': 0,
                'delta': <String, dynamic>{},
                'finish_reason': 'stop',
              },
            ],
          });
        }
      };
      await call('POST', '/api/session/ses_a/prompt', body: {'text': 'сделай ноутбук'});
      await call('POST', '/api/experimental/session/ses_a/wait');
      expect(captured, hasLength(2));
      expect(toolNames(captured[0]), isNot(contains('notebook_run')));
      expect(toolNames(captured[0]), contains('tool_load'));
      expect(systemPrompt(captured[0]), contains('tool_load'));
      expect(
        toolNames(captured[1]),
        containsAll(['notebook_create', 'notebook_read', 'notebook_edit', 'notebook_run', 'notebook_install']),
      );
      expect(systemPrompt(captured[1]), contains('Loaded groups: notebook'));
    } finally {
      client.close();
      await server.dispose();
      await mock.close(force: true);
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('notebooks: ipynb persistence, cell tools, execution modes, packages', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_notebook_');
    final kernels = <FakeKernel>[];
    final server = OpenCodeServer(
      dataDir: temp.path,
      llm: LlmConfig(
        baseUrl: 'http://127.0.0.1:1/v1',
        apiKey: 'test-key',
        model: 'test-model',
        providerId: 'testprov',
      ),
      kernelFactory: () {
        final kernel = FakeKernel();
        kernels.add(kernel);
        return kernel;
      },
    );
    await server.init();
    try {
      var result = await server.tools.execute('notebook_create', {
        'path': 'Учёба/лаб1',
        'cells': [
          {'type': 'code', 'source': 'a = 1'},
          {'type': 'code', 'source': 'b = 2'},
          {'type': 'code', 'source': 'c = 3'},
        ],
      });
      expect(result.isError, isFalse, reason: result.output);
      expect(result.output, contains('Учёба/лаб1.ipynb'));

      final raw = await server.readWorkspaceText('Учёба/лаб1.ipynb');
      final parsed = jsonDecode(raw) as Map<String, dynamic>;
      expect(parsed['nbformat'], 4);
      expect((parsed['cells'] as List), hasLength(3));

      var snapshot = await server.notebookSnapshot('Учёба/лаб1.ipynb');
      final cells = (snapshot['cells'] as List).cast<Map>();
      final idA = cells[0]['id'] as String;
      final idB = cells[1]['id'] as String;

      // Edit operations + optimistic revision guard.
      result = await server.tools.execute('notebook_edit', {
        'path': 'Учёба/лаб1.ipynb',
        'expectedRevision': 999,
        'operations': [
          {'op': 'set_source', 'cellId': idA, 'source': 'a = 10'},
        ],
      });
      expect(result.isError, isTrue);
      expect(result.output, contains('Конфликт ревизий'));

      result = await server.tools.execute('notebook_edit', {
        'path': 'Учёба/лаб1.ipynb',
        'operations': [
          {'op': 'set_source', 'cellId': idA, 'source': 'a = 10'},
          {'op': 'set_type', 'cellId': idA, 'cellType': 'markdown'},
          {'op': 'set_type', 'cellId': idA, 'cellType': 'code'},
          {
            'op': 'insert',
            'index': 1,
            'cellType': 'markdown',
            'source': '# Заголовок',
          },
        ],
      });
      expect(result.isError, isFalse, reason: result.output);
      snapshot = await server.notebookSnapshot('Учёба/лаб1.ipynb');
      expect((snapshot['cells'] as List), hasLength(4));
      expect((snapshot['cells'] as List)[1]['type'], 'markdown');
      final mdId = (snapshot['cells'] as List)[1]['id'] as String;

      result = await server.tools.execute('notebook_edit', {
        'path': 'Учёба/лаб1.ipynb',
        'operations': [
          {'op': 'delete', 'cellId': mdId},
        ],
      });
      expect(result.isError, isFalse, reason: result.output);

      // run upTo B executes A and B.
      result = await server.tools.execute('notebook_run', {
        'path': 'Учёба/лаб1.ipynb',
        'cellId': idB,
        'mode': 'upTo',
      });
      expect(result.isError, isFalse, reason: result.output);
      expect(result.output, contains('hello'));
      expect(result.output, contains('42'));
      expect(kernels, hasLength(1));
      expect(kernels.first.executed, ['a = 10', 'b = 2']);

      // run from B executes B and C.
      result = await server.tools.execute('notebook_run', {
        'path': 'Учёба/лаб1.ipynb',
        'cellId': idB,
        'mode': 'from',
      });
      expect(result.isError, isFalse, reason: result.output);
      expect(kernels.first.executed, ['a = 10', 'b = 2', 'b = 2', 'c = 3']);

      // Persisted outputs and execution counts live in .ipynb.
      final persisted = jsonDecode(await server.readWorkspaceText('Учёба/лаб1.ipynb'))
          as Map<String, dynamic>;
      final persistedCells = (persisted['cells'] as List).cast<Map>();
      expect(persistedCells[0]['execution_count'], 1);
      expect((persistedCells[0]['outputs'] as List).isNotEmpty, isTrue);
      expect(
        ((persistedCells[0]['outputs'] as List).first as Map)['text'],
        contains('hello'),
      );
      snapshot = await server.notebookSnapshot('Учёба/лаб1.ipynb');
      expect(snapshot['python'], '3.12.0');

      // Read cell full content.
      result = await server.tools.execute('notebook_read', {
        'path': 'Учёба/лаб1.ipynb',
        'cellId': idA,
      });
      expect(result.output, contains('a = 10'));
      expect(result.output, contains('hello'));

      // Package installation persists metadata + env manifest.
      result = await server.tools.execute('notebook_install', {
        'path': 'Учёба/лаб1.ipynb',
        'packages': ['numpy', 'pandas>=2'],
      });
      expect(result.isError, isFalse, reason: result.output);
      expect(kernels.first.installed.single, ['numpy', 'pandas>=2']);
      snapshot = await server.notebookSnapshot('Учёба/лаб1.ipynb');
      expect(snapshot['packages'], ['numpy', 'pandas>=2']);
      final envId = snapshot['envId'] as String;
      final manifest = File('${temp.path}/notebook_envs/$envId.json');
      expect(await manifest.exists(), isTrue);
      final manifestJson = jsonDecode(await manifest.readAsString()) as Map<String, dynamic>;
      expect(manifestJson['backend'], 'pyodide');
      expect(manifestJson['python'], '3.12.0');
      expect(manifestJson['packages'], ['numpy', 'pandas>=2']);

      // Rich outputs (display_data with SVG/HTML/text) persist in nbformat.
      await server.tools.execute('notebook_edit', {
        'path': 'Учёба/лаб1.ipynb',
        'operations': [
          {'op': 'set_source', 'cellId': idA, 'source': 'rich_output'},
        ],
      });
      result = await server.tools.execute('notebook_run', {
        'path': 'Учёба/лаб1.ipynb',
        'cellId': idA,
        'mode': 'cell',
      });
      expect(result.isError, isFalse, reason: result.output);
      final richFile = jsonDecode(await server.readWorkspaceText('Учёба/лаб1.ipynb'))
          as Map<String, dynamic>;
      final richCell = (richFile['cells'] as List).cast<Map>().firstWhere(
            (c) => c['id'] == idA,
          );
      final richOutput = (richCell['outputs'] as List).cast<Map>().firstWhere(
            (o) => o['output_type'] == 'display_data',
          );
      final richData = richOutput['data'] as Map;
      expect(richData['image/svg+xml'], contains('<svg'));
      expect(richData['text/html'], contains('<table>'));
      expect(richData['text/plain'], '<rich>');

      // Invalid package names and escaping paths are rejected.
      result = await server.tools.execute('notebook_install', {
        'path': 'Учёба/лаб1.ipynb',
        'packages': ['numpy; rm -rf /'],
      });
      expect(result.isError, isTrue);
      result = await server.tools.execute('notebook_create', {'path': '../evil.ipynb'});
      expect(result.isError, isTrue);

      // Error output, empty output and timeout handling.
      await server.tools.execute('notebook_edit', {
        'path': 'Учёба/лаб1.ipynb',
        'operations': [
          {'op': 'set_source', 'cellId': idA, 'source': 'raise ValueError()'},
        ],
      });
      result = await server.tools.execute('notebook_run', {
        'path': 'Учёба/лаб1.ipynb',
        'cellId': idA,
        'mode': 'cell',
      });
      expect(result.isError, isFalse);
      expect(result.output, contains('error'));
      expect(result.output, contains('Traceback: boom'));

      await server.tools.execute('notebook_edit', {
        'path': 'Учёба/лаб1.ipynb',
        'operations': [
          {'op': 'set_source', 'cellId': idA, 'source': 'hang'},
        ],
      });
      final timeoutResult = await server.notebooks.run(
        'Учёба/лаб1.ipynb',
        cellId: idA,
        timeout: const Duration(milliseconds: 80),
      );
      expect(timeoutResult['timedOut'], isTrue);
      snapshot = await server.notebookSnapshot('Учёба/лаб1.ipynb');
      final timedCell = (snapshot['cells'] as List).cast<Map>().firstWhere(
            (c) => c['id'] == idA,
          );
      expect(timedCell['status'], 'error');
      expect(timedCell['outputs'].toString(), contains('таймаут'));

      // Kernel switches cleanly to a second notebook (fresh kernel).
      result = await server.tools.execute('notebook_create', {
        'path': 'second.ipynb',
        'cells': [
          {'type': 'code', 'source': 'z = 1'},
        ],
      });
      expect(result.isError, isFalse, reason: result.output);
      result = await server.tools.execute('notebook_run', {
        'path': 'second.ipynb',
        'mode': 'all',
      });
      expect(result.isError, isFalse, reason: result.output);
      expect(kernels.length, greaterThanOrEqualTo(2));
      expect(kernels.last.executed, ['z = 1']);
      expect(kernels.first.disposed, isTrue);

      // Restart/interrupt clears runtime but keeps persisted outputs.
      await server.tools.execute('notebook_interrupt', {'path': 'second.ipynb'});
      final stopped = await server.notebookSnapshot('second.ipynb');
      expect((stopped['kernel'] as Map)['state'], 'stopped');
    } finally {
      await server.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('notebook deferred group and kernel absence are reported cleanly', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_nokernel_');
    final server = OpenCodeServer(
      dataDir: temp.path,
      llm: LlmConfig(
        baseUrl: 'http://127.0.0.1:1/v1',
        apiKey: 'test-key',
        model: 'test-model',
        providerId: 'testprov',
      ),
    );
    await server.init();
    try {
      await server.tools.execute('notebook_create', {
        'path': 'lab.ipynb',
        'cells': [
          {'type': 'code', 'source': '1 + 1'},
        ],
      });
      final result = await server.tools.execute('notebook_run', {
        'path': 'lab.ipynb',
        'mode': 'all',
      });
      expect(result.isError, isTrue);
      expect(result.output, contains('недоступно'));
      final snapshot = await server.notebookSnapshot('lab.ipynb');
      expect((snapshot['kernel'] as Map)['available'], isFalse);
    } finally {
      await server.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });
  test('workspace bytes import validates path and emits workspace.updated', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_import_');
    final server = OpenCodeServer(
      dataDir: temp.path,
      llm: LlmConfig(
        baseUrl: 'http://127.0.0.1:1/v1',
        apiKey: 'test-key',
        model: 'test-model',
        providerId: 'testprov',
      ),
    );
    await server.init();
    try {
      final events = <String>[];
      final sub = server.bus.stream.listen((e) => events.add(e['type'] as String));
      await server.writeWorkspaceBytes('Учёба/лаб.bin', [0, 1, 2, 255]);
      final target = server.tools.fs.locate('Учёба/лаб.bin', primaryOnly: true);
      expect(await server.workspaceStore.readBytes(target.path), [0, 1, 2, 255]);
      expect(await server.workspaceFiles(), contains('Учёба/лаб.bin'));
      expect(events, contains('workspace.updated'));
      await expectLater(
        server.writeWorkspaceBytes('../escape.bin', [1]),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        server.writeWorkspaceBytes('.hidden/file.bin', [1]),
        throwsA(isA<ArgumentError>()),
      );
      await sub.cancel();
    } finally {
      await server.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('notebook cell versions, same-cell conflicts, tags and concurrent edits', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_conflict_');
    final server = OpenCodeServer(
      dataDir: temp.path,
      llm: LlmConfig(
        baseUrl: 'http://127.0.0.1:1/v1',
        apiKey: 'test-key',
        model: 'test-model',
        providerId: 'testprov',
      ),
    );
    await server.init();
    try {
      await server.tools.execute('notebook_create', {
        'path': 'c.ipynb',
        'cells': [
          {'type': 'code', 'source': 'a = 1'},
          {'type': 'code', 'source': 'b = 2'},
        ],
      });
      var snapshot = await server.notebookSnapshot('c.ipynb');
      final cells = (snapshot['cells'] as List).cast<Map>();
      final idA = cells[0]['id'] as String;
      final idB = cells[1]['id'] as String;
      expect(cells[0]['sourceVersion'], 0);
      expect(cells[0]['tags'], isEmpty);

      // Concurrent edits to different cells merge (both persist).
      await Future.wait([
        server.notebookMutate('c.ipynb', [
          {'op': 'set_source', 'cellId': idA, 'source': 'a = 10', 'expectedVersion': 0},
        ]),
        server.notebookMutate('c.ipynb', [
          {'op': 'set_source', 'cellId': idB, 'source': 'b = 20', 'expectedVersion': 0},
        ]),
      ]);
      snapshot = await server.notebookSnapshot('c.ipynb');
      var now = (snapshot['cells'] as List).cast<Map>();
      expect(now[0]['source'], 'a = 10');
      expect(now[1]['source'], 'b = 20');
      expect(now[0]['sourceVersion'], 1);
      expect(now[1]['sourceVersion'], 1);

      // Same cell with a stale version is rejected and returns server state.
      Object? conflict;
      try {
        await server.notebookMutate('c.ipynb', [
          {'op': 'set_source', 'cellId': idA, 'source': 'a = 99', 'expectedVersion': 0},
        ]);
      } catch (error) {
        conflict = error;
      }
      expect(conflict, isA<NotebookConflictException>());
      final typed = conflict as NotebookConflictException;
      expect(typed.cellId, idA);
      expect(typed.currentSource, 'a = 10');
      expect(typed.currentVersion, 1);
      expect(typed.cellDeleted, isFalse);
      snapshot = await server.notebookSnapshot('c.ipynb');
      expect(((snapshot['cells'] as List).cast<Map>())[0]['source'], 'a = 10');

      // Model tool surfaces the conflict with current source, then succeeds.
      var result = await server.tools.execute('notebook_edit', {
        'path': 'c.ipynb',
        'operations': [
          {'op': 'set_source', 'cellId': idA, 'source': 'a = 77', 'expectedVersion': 0},
        ],
      });
      expect(result.isError, isTrue);
      expect(result.output, contains('a = 10'));
      expect(result.output, contains('sourceVersion 1'));
      result = await server.tools.execute('notebook_edit', {
        'path': 'c.ipynb',
        'operations': [
          {'op': 'set_source', 'cellId': idA, 'source': 'a = 77', 'expectedVersion': 1},
        ],
      });
      expect(result.isError, isFalse, reason: result.output);

      // Tags are persisted in metadata and shown by notebook_read.
      result = await server.tools.execute('notebook_edit', {
        'path': 'c.ipynb',
        'operations': [
          {'op': 'set_tags', 'cellId': idA, 'tags': ['hide-input', 'hide-cell']},
        ],
      });
      expect(result.isError, isFalse, reason: result.output);
      snapshot = await server.notebookSnapshot('c.ipynb');
      now = (snapshot['cells'] as List).cast<Map>();
      expect(now[0]['tags'], ['hide-input', 'hide-cell']);
      expect(now[0]['sourceVersion'], 2);
      result = await server.tools.execute('notebook_read', {'path': 'c.ipynb'});
      expect(result.output, contains('tags=hide-input,hide-cell'));
      final raw = jsonDecode(await server.readWorkspaceText('c.ipynb')) as Map<String, dynamic>;
      final rawCells = (raw['cells'] as List).cast<Map>();
      expect((rawCells[0]['metadata'] as Map)['tags'], ['hide-input', 'hide-cell']);

      // Deleting a cell turns a stale save into a deletion conflict.
      await server.notebookMutate('c.ipynb', [
        {'op': 'delete', 'cellId': idB},
      ]);
      Object? deletedConflict;
      try {
        await server.notebookMutate('c.ipynb', [
          {'op': 'set_source', 'cellId': idB, 'source': 'b = 30', 'expectedVersion': 1},
        ]);
      } catch (error) {
        deletedConflict = error;
      }
      expect(deletedConflict, isA<NotebookConflictException>());
      expect((deletedConflict as NotebookConflictException).cellDeleted, isTrue);
    } finally {
      await server.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

}
