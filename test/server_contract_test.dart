import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:opencode_mobile_server/server/open_code_server.dart';
import 'package:opencode_mobile_server/server/settings.dart';
import 'package:opencode_mobile_server/server/tools.dart';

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

void main() {
  test('OpenCode V2 contract end-to-end with a mock OpenAI provider', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_test_');
    final mock = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final providerRequests = <Map<String, dynamic>>[];
    final providerHeaders = <String, String?>{};
    var providerCall = 0;

    unawaited(
      mock.forEach((request) async {
        if (request.method == 'POST' &&
            request.uri.path == '/v1/chat/completions') {
          final raw = await utf8.decoder.bind(request).join();
          final body = jsonDecode(raw) as Map<String, dynamic>;
          providerRequests.add(body);
          providerHeaders['authorization'] = request.headers.value(
            'authorization',
          );
          providerCall++;
          request.response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          void chunk(Map<String, dynamic> value) {
            request.response.write('data: ${jsonEncode(value)}\n\n');
          }

          if (providerCall == 1) {
            chunk({
              'choices': [
                {
                  'index': 0,
                  'delta': {
                    'role': 'assistant',
                    'tool_calls': [
                      {
                        'index': 0,
                        'id': 'call_1',
                        'type': 'function',
                        'function': {
                          'name': 'read',
                          'arguments': '{"path":"README.md"}',
                        },
                      },
                    ],
                  },
                  'finish_reason': null,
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
              'usage': {'prompt_tokens': 10, 'completion_tokens': 5},
            });
          } else {
            chunk({
              'choices': [
                {
                  'index': 0,
                  'delta': {'role': 'assistant', 'content': 'Привет, '},
                },
              ],
            });
            chunk({
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': 'README прочитан.'},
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
              'usage': {'prompt_tokens': 20, 'completion_tokens': 7},
            });
          }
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
    // Fresh workspaces are intentionally empty; this test creates its own fixture files.
    await server.writeWorkspaceText(
      'README.md',
      '# Mobile workspace\n\nTest fixture readme.\n',
    );
    await server.createWorkspaceFolder('notes');
    await server.writeWorkspaceText('notes/todo.txt', '- test item\n');
    final base = 'http://127.0.0.1:${server.port}';
    final auth =
        'Basic ${base64Encode(utf8.encode('opencode:${server.token}'))}';
    final client = http.Client();

    Future<http.Response> call(
      String method,
      String path, {
      Object? body,
      bool withAuth = true,
      Map<String, String>? headers,
    }) {
      final request = http.Request(method, Uri.parse('$base$path'));
      if (withAuth) request.headers['authorization'] = auth;
      if (headers != null) request.headers.addAll(headers);
      if (body != null) {
        request.headers['content-type'] = 'application/json';
        request.body = jsonEncode(body);
      }
      return client.send(request).then(http.Response.fromStream);
    }

    Map<String, dynamic> decode(http.Response response) =>
        jsonDecode(response.body) as Map<String, dynamic>;

    try {
      // Auth & /api/info
      expect((await call('GET', '/api/info', withAuth: false)).statusCode, 401);
      expect(
        (await call(
          'GET',
          '/api/info',
          headers: {
            'authorization':
                'Basic ${base64Encode(utf8.encode('opencode:wrong'))}',
          },
        )).statusCode,
        401,
      );
      final infoResp = await call('GET', '/api/info');
      expect(infoResp.statusCode, 200);
      final info = decode(infoResp);
      expect(info['version'], isA<String>());
      expect(info['pid'], isA<int>());
      expect((info['urls'] as List).cast<String>(), contains(base));
      expect((info['paths'] as Map)['tmp'], server.tmpDir);
      expect(Directory(server.tmpDir).existsSync(), isTrue);

      // Pairing
      final pairResp = await call('POST', '/api/pair', body: {});
      expect(pairResp.statusCode, 200);
      final pair = decode(pairResp);
      final code = pair['code'] as String;
      expect(pair['expires_in'], 300);
      final redeemResp = await call(
        'GET',
        '/auth/connect/$code',
        withAuth: false,
      );
      expect(redeemResp.statusCode, 200);
      final redeem = decode(redeemResp);
      expect(redeem['token'], server.token);
      expect((redeem['device'] as Map)['name'], 'OpenCode Mobile');
      expect(
        (await call('GET', '/auth/connect/$code', withAuth: false)).statusCode,
        401,
      );

      final pairing = server.createPairingCode();
      final link = server.pairingDeepLink(
        pairing,
        origins: ['http://192.168.1.50:${server.port}'],
      );
      expect(link, startsWith('opencode://pair?code=${pairing.code}&url='));
      expect(
        Uri.decodeComponent(link),
        contains('http://192.168.1.50:${server.port}'),
      );

      // Home snapshot reads
      final projectsResp = await call('GET', '/api/project');
      expect(projectsResp.statusCode, 200);
      final projects = jsonDecode(projectsResp.body) as List;
      expect(projects, hasLength(1));
      expect(projects.first['id'], 'prj_mobile');
      expect(projects.first['canonical'], server.workspaceDir);
      final location = decode(await call('GET', '/api/location'));
      expect(location['directory'], server.workspaceDir);
      expect((location['project'] as Map)['id'], 'prj_mobile');

      final models = decode(
        await call(
          'GET',
          '/api/model?location%5Bdirectory%5D=${Uri.encodeQueryComponent(server.workspaceDir)}',
        ),
      );
      final model = (models['data'] as List).first as Map;
      expect(model['id'], 'test-model');
      expect(model['modelID'], 'test-model');
      expect(model['providerID'], 'testprov');
      expect(model['enabled'], true);
      expect(model['status'], 'active');
      final defaultModel = decode(await call('GET', '/api/model/default'));
      expect((defaultModel['data'] as Map)['id'], 'test-model');
      final providers = decode(await call('GET', '/api/provider'));
      expect(((providers['data'] as List).first as Map)['id'], 'testprov');
      final agents = decode(await call('GET', '/api/agent'));
      final agentList = agents['data'] as List;
      expect(agentList, hasLength(3));
      expect((agentList.first as Map)['id'], 'build');
      expect((agentList.first as Map)['mode'], 'primary');
      expect(
        agentList.map((a) => (a as Map)['id']).toList(),
        containsAll(['build', 'plan', 'explain']),
      );

      final listing = decode(await call('GET', '/api/fs/list'));
      expect((listing['location'] as Map)['directory'], server.workspaceDir);
      final listingNames = (listing['data'] as List)
          .map((e) => (e as Map)['path'])
          .toList();
      expect(listingNames, containsAll(['README.md', 'notes']));
      final found = decode(
        await call(
          'GET',
          '/api/fs/find?location%5Bdirectory%5D=${Uri.encodeQueryComponent(server.workspaceDir)}&query=README&type=file&limit=10',
        ),
      );
      expect(
        (found['data'] as List).map((e) => (e as Map)['path']),
        contains('README.md'),
      );

      // SSE subscription
      final sseClient = http.Client();
      final sseRequest = http.Request('GET', Uri.parse('$base/api/event'))
        ..headers['authorization'] = auth;
      final sseResponse = await sseClient.send(sseRequest);
      expect(sseResponse.statusCode, 200);
      expect(
        sseResponse.headers['content-type'],
        contains('text/event-stream'),
      );
      final events = <Map<String, dynamic>>[];
      final sseSubscription = sseResponse.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('data:')) {
              events.add(jsonDecode(line.substring(5)) as Map<String, dynamic>);
            }
          });
      await waitUntil(
        () => events.any((e) => e['type'] == 'server.connected'),
        reason: 'server.connected',
      );

      // Create session idempotently
      final createBody = {
        'id': 'ses_test',
        'location': {'directory': server.workspaceDir},
      };
      final createdResp = await call('POST', '/api/session', body: createBody);
      expect(createdResp.statusCode, 200);
      final created = (decode(createdResp)['data'] as Map);
      expect(created['id'], 'ses_test');
      expect(created['projectID'], 'prj_mobile');
      expect((created['location'] as Map)['directory'], server.workspaceDir);
      final createdAgain =
          (decode(await call('POST', '/api/session', body: createBody))['data']
              as Map);
      expect(createdAgain['id'], 'ses_test');
      final homeSessions = decode(
        await call(
          'GET',
          '/api/session?parentID=null&archived=false&order=desc&limit=50',
        ),
      );
      expect(
        (homeSessions['data'] as List).map((e) => (e as Map)['id']),
        contains('ses_test'),
      );
      expect(decode(await call('GET', '/api/session/active'))['data'], isEmpty);
      expect(events.any((e) => e['type'] == 'session.created'), isTrue);

      // Prompt -> tool call -> final answer
      final promptBody = {
        'id': 'msg_user1',
        'text': 'Прочитай README.md и поздоровайся',
        'metadata': {'displayText': 'Прочитай README.md и поздоровайся'},
      };
      final promptResp = await call(
        'POST',
        '/api/session/ses_test/prompt',
        body: promptBody,
      );
      expect(promptResp.statusCode, 200);
      final admitted = decode(promptResp)['data'] as Map;
      expect(admitted['id'], 'msg_user1');
      expect(admitted['type'], 'user');
      expect(admitted['sessionID'], 'ses_test');
      expect(admitted['delivery'], 'steer');

      await waitUntil(
        () => events.any(
          (e) =>
              e['type'] == 'session.execution.succeeded' &&
              (e['data'] as Map)['sessionID'] == 'ses_test',
        ),
        reason: 'session.execution.succeeded',
      );
      final types = events.map((e) => e['type']).toList();
      for (final expected in [
        'session.inbox.enqueued',
        'session.inbox.delivered',
        'session.execution.started',
        'session.step.started',
        'session.tool.input.started',
        'session.tool.called',
        'session.tool.success',
        'session.text.started',
        'session.text.delta',
        'session.text.ended',
        'session.step.ended',
        'session.execution.succeeded',
        'session.renamed',
      ]) {
        expect(
          types,
          contains(expected),
          reason: 'missing SSE event $expected',
        );
      }
      final toolCalled = events.firstWhere(
        (e) => e['type'] == 'session.tool.called',
      );
      final toolData = toolCalled['data'] as Map;
      expect(toolData['id'], 'call_1');
      expect(toolData['name'], isNull); // name is on session.tool.input.started
      expect((toolData['input'] as Map)['path'], 'README.md');
      final toolStarted = events.firstWhere(
        (e) => e['type'] == 'session.tool.input.started',
      );
      expect((toolStarted['data'] as Map)['name'], 'read');
      final deltaEvent = events.firstWhere(
        (e) => e['type'] == 'session.text.delta',
      );
      final deltaData = deltaEvent['data'] as Map;
      expect(deltaData['sessionID'], 'ses_test');
      expect(deltaData['ordinal'], 0);
      expect((deltaData['assistantMessageID'] as String), startsWith('msg_'));
      expect(deltaData['delta'], isA<String>());

      // Provider request shape
      expect(providerRequests, hasLength(2));
      expect(providerHeaders['authorization'], 'Bearer test-key');
      expect(providerRequests[0]['model'], 'test-model');
      expect(providerRequests[0]['stream'], true);
      final toolNames = (providerRequests[0]['tools'] as List)
          .map((t) => ((t as Map)['function'] as Map)['name'])
          .toList();
      expect(
        toolNames,
        containsAll([
          'read',
          'write',
          'edit',
          'list',
          'find',
          'tool_load',
        ]),
      );
      // Deferred groups are hidden until tool_load enables them.
      expect(toolNames, isNot(contains('webfetch')));
      expect(toolNames, isNot(contains('archive')));
      expect(toolNames, isNot(contains('notebook_run')));
      final secondMessages = (providerRequests[1]['messages'] as List)
          .cast<Map>();
      expect(
        secondMessages.any(
          (m) =>
              m['role'] == 'tool' &&
              m['tool_call_id'] == 'call_1' &&
              (m['content'] as String).contains('Mobile workspace'),
        ),
        isTrue,
      );
      expect(
        secondMessages.any(
          (m) =>
              m['role'] == 'assistant' &&
              m['tool_calls'] is List &&
              ((m['tool_calls'] as List).first as Map)['id'] == 'call_1',
        ),
        isTrue,
      );

      // Persisted transcript
      final messagesResp = decode(
        await call('GET', '/api/session/ses_test/message?order=desc&limit=50'),
      );
      final messages = (messagesResp['data'] as List).cast<Map>();
      expect(messages, hasLength(3));
      expect(messages[2]['id'], 'msg_user1');
      expect(messages[2]['type'], 'user');
      expect(messages[2]['text'], 'Прочитай README.md и поздоровайся');
      final toolMessage = messages[1];
      expect(toolMessage['type'], 'assistant');
      expect(toolMessage['finish'], 'tool-calls');
      final toolPart = (toolMessage['content'] as List).firstWhere(
        (p) => (p as Map)['type'] == 'tool',
      ) as Map;
      expect(toolPart['id'], 'call_1');
      expect(toolPart['name'], 'read');
      expect((toolPart['state'] as Map)['status'], 'completed');
      final finalMessage = messages[0];
      expect(finalMessage['type'], 'assistant');
      expect(finalMessage['finish'], 'stop');
      expect(
        (finalMessage['content'] as List).map((p) => (p as Map)['text']).join(),
        'Привет, README прочитан.',
      );
      expect((finalMessage['tokens'] as Map)['input'], 20);
      final single = decode(
        await call(
          'GET',
          '/api/session/ses_test/message/${finalMessage['id']}',
        ),
      );
      expect((single['data'] as Map)['id'], finalMessage['id']);

      final sessionAfter =
          decode(await call('GET', '/api/session/ses_test'))['data'] as Map;
      expect(sessionAfter['title'], 'Прочитай README.md и поздоровайся');
      expect((sessionAfter['time'] as Map)['updated'], isA<num>());
      expect(decode(await call('GET', '/api/session/active'))['data'], isEmpty);
      expect(
        (await call(
          'POST',
          '/api/experimental/session/ses_test/wait',
        )).statusCode,
        200,
      );
      expect(
        (decode(await call('GET', '/api/session/ses_test/inbox'))['data']
            as List),
        isEmpty,
      );

      // Idempotent prompt retry does not run again
      final retryResp = await call(
        'POST',
        '/api/session/ses_test/prompt',
        body: promptBody,
      );
      expect(retryResp.statusCode, 200);
      expect((decode(retryResp)['data'] as Map)['id'], 'msg_user1');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(providerRequests, hasLength(2));
      expect(
        ((decode(
              await call(
                'GET',
                '/api/session/ses_test/message?order=desc&limit=50',
              ),
            )['data']
            as List)),
        hasLength(3),
      );

      // Rename, archive, switch model/agent
      expect(
        (await call(
          'PATCH',
          '/api/session/ses_test',
          body: {'title': 'Renamed'},
        )).statusCode,
        200,
      );
      expect(
        (decode(await call('GET', '/api/session/ses_test'))['data']
            as Map)['title'],
        'Renamed',
      );
      expect(
        events.any(
          (e) =>
              e['type'] == 'session.renamed' &&
              (e['data'] as Map)['title'] == 'Renamed',
        ),
        isTrue,
      );
      expect(
        (await call(
          'PATCH',
          '/api/session/ses_test',
          body: {'archived': true},
        )).statusCode,
        200,
      );
      final archived =
          decode(await call('GET', '/api/session/ses_test'))['data'] as Map;
      expect((archived['time'] as Map)['archived'], isA<num>());
      final listedArchived = decode(
        await call(
          'GET',
          '/api/session?parentID=null&archived=true&order=desc&limit=50',
        ),
      );
      expect(
        (listedArchived['data'] as List).map((e) => (e as Map)['id']),
        contains('ses_test'),
      );
      final listedActive = decode(
        await call(
          'GET',
          '/api/session?parentID=null&archived=false&order=desc&limit=50',
        ),
      );
      expect(
        (listedActive['data'] as List).map((e) => (e as Map)['id']),
        isNot(contains('ses_test')),
      );
      expect(
        (await call(
          'PATCH',
          '/api/session/ses_test',
          body: {'archived': false},
        )).statusCode,
        200,
      );
      expect(
        (await call(
          'POST',
          '/api/session/ses_test/agent',
          body: {'agent': 'build'},
        )).statusCode,
        204,
      );
      expect(
        (await call(
          'POST',
          '/api/session/ses_test/model',
          body: {
            'model': {'id': 'test-model', 'providerID': 'testprov'},
          },
        )).statusCode,
        204,
      );
      expect(events.any((e) => e['type'] == 'session.archived'), isTrue);
      expect(events.any((e) => e['type'] == 'session.unarchived'), isTrue);

      // Upload + read + path escape refusal
      final rawUpload = await http.post(
        Uri.parse(
          '$base/api/experimental/fs/write?location%5Bdirectory%5D=${Uri.encodeQueryComponent(server.workspaceDir)}&path=${Uri.encodeQueryComponent('${server.tmpDir}/uploads/u1/hello.txt')}',
        ),
        headers: {
          'authorization': auth,
          'content-type': 'application/octet-stream',
        },
        body: [104, 101, 108, 108, 111],
      );
      expect(rawUpload.statusCode, 200);
      expect(
        (decode(rawUpload)['data'] as Map)['path'],
        '${server.tmpDir}/uploads/u1/hello.txt',
      );
      final uploadFile = File('${server.tmpDir}/uploads/u1/hello.txt');
      expect(uploadFile.readAsStringSync(), 'hello');
      final readBack = await http.get(
        Uri.parse(
          '$base/api/fs/read/${Uri.encodeComponent('${server.tmpDir}/uploads/u1/hello.txt')}',
        ),
        headers: {'authorization': auth},
      );
      expect(readBack.statusCode, 200);
      expect(readBack.body, 'hello');
      final escape = await http.post(
        Uri.parse(
          '$base/api/experimental/fs/write?path=${Uri.encodeQueryComponent('/tmp/ocms-escape.txt')}',
        ),
        headers: {
          'authorization': auth,
          'content-type': 'application/octet-stream',
        },
        body: [1, 2, 3],
      );
      expect(escape.statusCode, 403);

      // Fork & delete
      final forkResp = await call(
        'POST',
        '/api/session/ses_test/fork',
        body: {},
      );
      expect(forkResp.statusCode, 200);
      final fork = decode(forkResp)['data'] as Map;
      expect(fork['id'], isNot('ses_test'));
      expect(fork['parentID'], isNull);
      final forkMessages = decode(
        await call(
          'GET',
          '/api/session/${fork['id']}/message?order=desc&limit=50',
        ),
      );
      expect((forkMessages['data'] as List), hasLength(3));
      expect((await call('DELETE', '/api/session/ses_test')).statusCode, 204);
      expect((await call('GET', '/api/session/ses_test')).statusCode, 404);
      expect(events.any((e) => e['type'] == 'session.deleted'), isTrue);

      // Unsupported push endpoint makes the client skip push registration
      expect((await call('GET', '/api/experimental/push')).statusCode, 404);

      await sseSubscription.cancel();
      sseClient.close();
    } finally {
      client.close();
      await server.dispose();
      await mock.close(force: true);
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('notes workspace tools stay inside the app directory', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_notes_');
    final tools = WorkspaceTools(
      workspaceDir: '${temp.path}/workspace',
      tmpDir: '${temp.path}/tmp',
    );
    try {
      await Directory('${temp.path}/workspace').create(recursive: true);
      await Directory('${temp.path}/tmp').create(recursive: true);
      final names = tools
          .definitions()
          .map((t) => ((t as Map)['function'] as Map)['name'])
          .toList();
      expect(
        names,
        containsAll([
          'read',
          'write',
          'edit',
          'mkdir',
          'list',
          'find',
          'grep',
          'move',
          'delete',
          'webfetch',
        ]),
      );
      expect(names, isNot(contains('shell')));
      expect(names, isNot(contains('bash')));

      var result = await tools.execute('write', {
        'path': 'math/limits.md',
        'content': '# Limits\nLimit of x^2 at 2 is 4.\n',
      });
      expect(result.isError, isFalse);
      expect(await tools.workspaceFiles(), contains('math/limits.md'));
      expect(await tools.workspaceTopics(), contains('math'));

      result = await tools.execute('mkdir', {'path': 'history'});
      expect(result.isError, isFalse);
      expect(await tools.workspaceTopics(), containsAll(['history', 'math']));

      result = await tools.execute('edit', {
        'path': 'math/limits.md',
        'oldString': 'at 2',
        'newString': 'at x=2',
      });
      expect(result.isError, isFalse);
      expect(
        await tools.readWorkspaceText('math/limits.md'),
        contains('at x=2'),
      );

      result = await tools.execute('grep', {'query': 'limits'});
      expect(result.isError, isFalse);
      expect(result.output, contains('math/limits.md'));
      result = await tools.execute('find', {'query': 'limits'});
      expect(result.output, contains('math/limits.md'));

      result = await tools.execute('move', {
        'from': 'math/limits.md',
        'to': 'history/limits.md',
      });
      expect(result.isError, isFalse);
      expect(
        await tools.readWorkspaceText('history/limits.md'),
        contains('Limits'),
      );
      expect(await tools.workspaceFiles(), isNot(contains('math/limits.md')));

      result = await tools.execute('delete', {'path': 'history/limits.md'});
      expect(result.isError, isFalse);
      expect(result.output, contains('.trash/'));
      expect(
        await tools.workspaceFiles(),
        isNot(contains('history/limits.md')),
      );
      expect(
        (await tools.execute('list', {})).output,
        isNot(contains('.trash')),
      );

      result = await tools.execute('write', {
        'path': '../../escape.txt',
        'content': 'no',
      });
      expect(result.isError, isTrue);
      result = await tools.execute('write', {
        'path': '/tmp/ocms-outside.txt',
        'content': 'no',
      });
      expect(result.isError, isTrue);
      result = await tools.execute('read', {'path': '/etc/passwd'});
      expect(result.isError, isTrue);

      await tools.createWorkspaceTopic('physics');
      expect(await tools.workspaceTopics(), contains('physics'));
      await expectLater(
        tools.createWorkspaceTopic('../bad'),
        throwsArgumentError,
      );

      // Ranged reading, grep context and Markdown outline.
      await tools.execute('write', {
        'path': 'math/outline.md',
        'content': '# Limits\nintro line\n## Rules\nrule body\n## Examples\nexample body\n',
      });
      final outline = await tools.execute('outline', {
        'path': 'math/outline.md',
      });
      expect(outline.isError, isFalse);
      expect(outline.output, contains('1: # Limits'));
      expect(outline.output, contains('3: ## Rules'));
      final slice = await tools.execute('read', {
        'path': 'math/outline.md',
        'offset': 2,
        'limit': 1,
      });
      expect(slice.output, contains('2: intro line'));
      expect(slice.output, isNot(contains('rule body')));
      final ranged = await tools.execute('read', {
        'path': 'math/outline.md',
        'startLine': 4,
        'endLine': 4,
      });
      expect(ranged.output, contains('4: rule body'));
      final withContext = await tools.execute('grep', {
        'query': 'rule body',
        'before': 1,
        'after': 0,
      });
      expect(withContext.output, contains('math/outline.md:3- ## Rules'));
      expect(withContext.output, contains('math/outline.md:4: rule body'));
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test('attachments: images reach the model, files are read in slices, vision toggle works', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_att_');
    final mock = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final captured = <Map<String, dynamic>>[];
    late String tmpFile;

    unawaited(
      mock.forEach((request) async {
        if (request.method != 'POST' ||
            request.uri.path != '/v1/chat/completions') {
          request.response.statusCode = 404;
          await request.response.close();
          return;
        }
        final body = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        captured.add(body);
        final msgs = (body['messages'] as List).cast<Map>();
        final last = msgs.last;
        final lastRole = last['role'];
        final allUserText = msgs
            .where((m) => m['role'] == 'user')
            .map((m) {
              final content = m['content'];
              if (content is String) return content;
              if (content is List) {
                return content
                    .whereType<Map>()
                    .where((p) => p['type'] == 'text')
                    .map((p) => (p['text'] ?? '').toString())
                    .join('\n');
              }
              return '';
            })
            .join('\n');
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        void chunk(Map<String, dynamic> value) {
          request.response.write('data: ${jsonEncode(value)}\n\n');
        }

        final useTool = allUserText.contains('UseTool');
        final attachedPath =
            RegExp(
              r'Attached files are stored on the server:\s*\n-\s+[^:]+:\s+([^\n]+)',
            ).firstMatch(allUserText)?.group(1)?.trim() ??
            tmpFile;
        if (lastRole == 'tool') {
          chunk({
            'choices': [
              {
                'index': 0,
                'delta': {'content': 'tool result received'},
                'finish_reason': null,
              },
            ],
          });
        } else if (useTool) {
          chunk({
            'choices': [
              {
                'index': 0,
                'delta': {
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'call_att',
                      'type': 'function',
                      'function': {
                        'name': 'read',
                        'arguments': jsonEncode({
                          'path': attachedPath,
                          'offset': 2,
                          'limit': 2,
                        }),
                      },
                    },
                  ],
                },
                'finish_reason': null,
              },
            ],
          });
        } else {
          chunk({
            'choices': [
              {
                'index': 0,
                'delta': {'content': 'plain reply'},
                'finish_reason': null,
              },
            ],
          });
        }
        final finish = lastRole == 'tool'
            ? 'stop'
            : (useTool && lastRole != 'tool' ? 'tool_calls' : 'stop');
        chunk({
          'choices': [
            {'index': 0, 'delta': {}, 'finish_reason': finish},
          ],
        });
        request.response.write('data: [DONE]\n\n');
        await request.response.close();
      }),
    );

    final server = OpenCodeServer(
      dataDir: temp.path,
      llm: LlmConfig(
        baseUrl: 'http://127.0.0.1:${mock.port}/v1',
        apiKey: 'test-key',
        model: 'vision-model',
        providerId: 'mock',
      ),
    );
    await server.init();
    await server.start(preferredPort: 0, address: InternetAddress.loopbackIPv4);
    final base = 'http://127.0.0.1:${server.port}';
    final auth =
        'Basic ${base64Encode(utf8.encode('opencode:${server.token}'))}';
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

    try {
      tmpFile = '${server.tmpDir}/uploads/u1/notes.txt';
      final upload = File(tmpFile);
      await upload.parent.create(recursive: true);
      await upload.writeAsString('line one\nline two\nline three\nline four\n');
      const pngBase64 =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

      final modelInfo =
          jsonDecode((await call('GET', '/api/model')).body) as Map;
      expect(
        ((modelInfo['data'] as List).first as Map)['capabilities']['input'],
        contains('image'),
      );

      await call(
        'POST',
        '/api/session',
        body: {
          'id': 'ses_att1',
          'location': {'directory': server.workspaceDir},
        },
      );
      final promptResp = await call(
        'POST',
        '/api/session/ses_att1/prompt',
        body: {
          'id': 'msg_att1',
          'text':
              'Please inspect the attached file. UseTool for attachment_user',
          'files': [
            {'uri': 'data:image/png;base64,$pngBase64', 'name': 'dot.png'},
          ],
          'metadata': {
            'displayText': 'Please inspect the attached file and image',
            'attachments': [
              {'name': 'notes.txt', 'mime': 'text/plain', 'path': tmpFile},
            ],
          },
        },
      );
      expect(promptResp.statusCode, 200);
      await waitUntil(
        () => captured.length >= 2,
        reason: 'two provider calls with attached file',
      );
      await call('POST', '/api/experimental/session/ses_att1/wait');
      await Future<void>.delayed(const Duration(milliseconds: 150));

      final firstMsgs = (captured[0]['messages'] as List).cast<Map>();
      final firstUser = firstMsgs.lastWhere((m) => m['role'] == 'user');
      expect(firstUser['content'], isA<List>());
      final userParts = (firstUser['content'] as List).cast<Map>();
      final textPart =
          userParts.firstWhere((p) => p['type'] == 'text')['text'] as String;
      expect(textPart, contains('Attached files are stored on the server'));
      final sessionUploads = '${server.tmpDir}/sessions/ses_att1/uploads';
      expect(textPart, contains('$sessionUploads/notes.txt'));
      expect(textPart, isNot(contains(tmpFile)));
      final imagePart = userParts.firstWhere((p) => p['type'] == 'image_url');
      expect(
        (imagePart['image_url'] as Map)['url'],
        'data:image/png;base64,$pngBase64',
      );
      final toolList = (captured[0]['tools'] as List)
          .map((t) => ((t as Map)['function'] as Map)['name'])
          .toList();
      expect(toolList, containsAll(['read', 'grep', 'outline']));

      final secondMsgs = (captured[1]['messages'] as List).cast<Map>();
      final toolMsg = secondMsgs.lastWhere((m) => m['role'] == 'tool');
      final toolContent = toolMsg['content'] as String;
      expect(toolContent, contains('2: line two'));
      expect(toolContent, contains('3: line three'));
      expect(toolContent, isNot(contains('line one')));
      expect(toolContent, isNot(contains('line four')));

      final messagesResp = jsonDecode(
        (await call(
          'GET',
          '/api/session/ses_att1/message?order=desc&limit=10',
        )).body,
      ) as Map;
      final userMessage = (messagesResp['data'] as List).cast<Map>().lastWhere(
        (m) => m['type'] == 'user',
      );
      final storedFile = ((userMessage['files'] as List).first as Map);
      expect(storedFile['mime'], 'image/png');
      expect(storedFile['data'], pngBase64);
      final savedImagePath = storedFile['savedPath'] as String;
      expect(File(savedImagePath).existsSync(), isTrue);
      expect(savedImagePath, startsWith('$sessionUploads/'));
      // Staged uploads were moved out of the shared staging area into this chat's folder.
      expect(File(tmpFile).existsSync(), isFalse);
      expect(File('$sessionUploads/notes.txt').existsSync(), isTrue);
      // The agent can extract an attachment into the workspace as a regular file.
      final copied = await server.tools.execute('copy', {
        'from': savedImagePath,
        'to': 'pulled/dot.png',
      });
      expect(copied.isError, isFalse);
      expect(
        File('${server.workspaceDir}/pulled/dot.png').readAsBytesSync(),
        base64.decode(pngBase64),
      );
      // Deleting the session removes its personal uploads directory.
      expect((await call('DELETE', '/api/session/ses_att1')).statusCode, 204);
      expect(
        Directory('${server.tmpDir}/sessions/ses_att1').existsSync(),
        isFalse,
      );
      // Extracted copy is a normal workspace file and stays.
      expect(
        File('${server.workspaceDir}/pulled/dot.png').existsSync(),
        isTrue,
      );

      final offConfig = server.llm.copy()..vision = false;
      await server.updateLlm(offConfig);
      final modelInfoOff =
          jsonDecode((await call('GET', '/api/model')).body) as Map;
      expect(
        ((modelInfoOff['data'] as List).first as Map)['capabilities']['input'],
        isNot(contains('image')),
      );
      await call(
        'POST',
        '/api/session',
        body: {
          'id': 'ses_att2',
          'location': {'directory': server.workspaceDir},
        },
      );
      await call(
        'POST',
        '/api/session/ses_att2/prompt',
        body: {
          'id': 'msg_att2',
          'text': 'NoTool describe this picture',
          'files': [
            {'uri': 'data:image/png;base64,$pngBase64', 'name': 'dot.png'},
          ],
        },
      );
      await waitUntil(
        () => captured.length >= 3,
        reason: 'vision-off provider call',
      );
      final offMsgs = (captured[2]['messages'] as List).cast<Map>();
      final offUser = offMsgs.lastWhere((m) => m['role'] == 'user');
      expect(offUser['content'], isA<String>());
      expect(offUser['content'] as String, contains('vision) is disabled'));
      expect(offUser['content'] as String, isNot(contains('image_url')));
    } finally {
      client.close();
      await server.dispose();
      await mock.close(force: true);
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  });

  test(
    'OpenCode catalog exposes only Chat Completions models with variants',
    () {
      final models = parseOpenCodeCatalogModels(
        {
          'data': [
            {
              'id': 'deepseek-v4.1-flash',
              'name': 'DeepSeek V4.1 Flash 1214',
              'family': 'deepseek-flash',
              'release_date': '2026-12-14',
              'modalities': {
                'input': ['text', 'image/png', 'image/jpeg'],
                'output': ['text'],
              },
              'capabilities': {
                'reasoning': {
                  'supported': true,
                  'effort': ['low', 'high', 'max'],
                },
              },
              'limit': {'context': 1000000, 'output': 384000},
              'api': {
                'chat-completions': {
                  'base_url': 'https://opencode.ai/inference/go/openai/v1',
                },
              },
            },
            {
              'id': 'claude-haiku-5-5',
              'name': 'Claude Haiku 5.5',
              'api': {
                'messages': {
                  'base_url': 'https://opencode.ai/inference/go/anthropic/v1',
                },
              },
            },
            {
              'id': 'grok-4.7',
              'api': {'responses': {}},
            },
            {
              'id': 'gemini-4-argon',
              'api': {'generate-content': {}},
            },
            {
              'id': 'kimi-k3',
              'name': 'Kimi K3',
              'api': {'chat-completions': {}},
            },
          ],
        },
        providerId: 'opencode-go',
        vision: true,
      );
      expect(models.map((m) => m['id']), ['deepseek-v4.1-flash', 'kimi-k3']);
      final deepseek = models.first;
      expect(deepseek['name'], 'DeepSeek V4.1 Flash 1214');
      expect(deepseek['providerID'], 'opencode-go');
      expect((deepseek['capabilities'] as Map)['input'], ['text', 'image']);
      expect((deepseek['variants'] as List).map((v) => (v as Map)['id']), [
        'low',
        'high',
        'max',
      ]);
      expect((deepseek['limit'] as Map)['context'], 1000000);
      expect(deepseek['time'], {
        'released': DateTime.utc(2026, 12, 14).millisecondsSinceEpoch ~/ 1000,
      });

      final noVision = parseOpenCodeCatalogModels(
        {
          'data': [
            {
              'id': 'deepseek-v4.1-flash',
              'modalities': {
                'input': ['text', 'image/png'],
              },
              'api': {'chat-completions': {}},
            },
          ],
        },
        providerId: 'opencode-go',
        vision: false,
      );
      expect((noVision.first['capabilities'] as Map)['input'], ['text']);
    },
  );
}
