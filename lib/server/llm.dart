import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'settings.dart';

class LlmException implements Exception {
  LlmException(this.type, this.message, {this.statusCode});
  final String type;
  final String message;
  final int? statusCode;
  @override
  String toString() => 'LlmException($type, $statusCode): $message';
}

class LlmTextDelta {
  LlmTextDelta(this.delta);
  final String delta;
}

class LlmReasoningDelta {
  LlmReasoningDelta(this.delta);
  final String delta;
}

class LlmToolCall {
  LlmToolCall({required this.id, required this.name, required this.arguments});
  final String id;
  final String name;
  final String arguments;
}

class LlmUsage {
  LlmUsage({
    this.input = 0,
    this.output = 0,
    this.reasoning = 0,
    this.cacheRead = 0,
  });
  int input;
  int output;
  int reasoning;
  int cacheRead;
}

class LlmFinish {
  LlmFinish(this.finishReason, this.usage);
  final String? finishReason;
  final LlmUsage usage;
}

/// Minimal streaming client for OpenAI-compatible /chat/completions endpoints.
class OpenAiCompatibleClient {
  Uri endpointFor(String baseUrl) {
    var base = baseUrl.trim();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    if (base.endsWith('/chat/completions')) return Uri.parse(base);
    return Uri.parse('$base/chat/completions');
  }

  Stream<Object> streamChat({
    required LlmConfig config,
    required List<Map<String, dynamic>> messages,
    required List<Map<String, dynamic>> tools,
    required http.Client client,
    String? sessionId,
    String? reasoningEffort,
  }) async* {
    final body = <String, dynamic>{
      'model': config.model.trim(),
      'messages': messages,
      'stream': true,
    };
    if (tools.isNotEmpty) {
      body['tools'] = tools;
      body['tool_choice'] = 'auto';
    }
    final effort = reasoningEffort?.trim();
    if (effort != null && effort.isNotEmpty && effort != 'default') {
      body['reasoning_effort'] = effort;
    }
    final uri = endpointFor(config.baseUrl);
    final request = http.Request('POST', uri)
      ..headers['content-type'] = 'application/json'
      ..headers['accept'] = 'text/event-stream, application/json'
      ..headers['user-agent'] = 'opencode-mobile-server/1.0'
      ..body = jsonEncode(body);
    final key = config.apiKey.trim();
    if (key.isNotEmpty) request.headers['authorization'] = 'Bearer $key';
    // OpenCode Go routes requests by conversation and asks clients to send a stable
    // per-conversation session header. Without it Go answers 400 MissingSessionID.
    if (uri.host.toLowerCase().endsWith('opencode.ai') &&
        sessionId != null &&
        sessionId.isNotEmpty) {
      request.headers['x-opencode-session'] = sessionId;
    }

    http.StreamedResponse response;
    try {
      response = await client.send(request);
    } catch (error) {
      throw LlmException(
        'provider.unreachable',
        'Не удалось подключиться к провайдеру: $error',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final raw = await response.stream.bytesToString();
      var message = raw.trim();
      var type = 'provider.http_${response.statusCode}';
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final err = decoded['error'];
          if (err is Map) {
            message = (err['message'] ?? message).toString();
            type = (err['type'] ?? err['code'] ?? type).toString();
          } else if (decoded['message'] is String) {
            message = decoded['message'];
          }
        }
      } catch (_) {}
      if (message.length > 2000) message = message.substring(0, 2000);
      throw LlmException(
        type,
        message.isEmpty ? 'HTTP ${response.statusCode}' : message,
        statusCode: response.statusCode,
      );
    }

    final contentType = (response.headers['content-type'] ?? '').toLowerCase();
    if (!contentType.contains('text/event-stream')) {
      // Some compatible servers ignore stream=true and answer with JSON.
      final raw = await response.stream.bytesToString();
      yield* _jsonCompletion(raw);
      return;
    }

    final toolCalls = <int, _ToolCallAccumulator>{};
    final usage = LlmUsage();
    String? finishReason;
    final lines = response.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    await for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith(':')) continue;
      if (!trimmed.startsWith('data:')) continue;
      final payload = trimmed.substring(5).trim();
      if (payload.isEmpty) continue;
      if (payload == '[DONE]') break;
      Map<String, dynamic> chunk;
      try {
        chunk = jsonDecode(payload) as Map<String, dynamic>;
      } catch (_) {
        continue;
      }
      if (chunk['error'] is Map) {
        final err = chunk['error'] as Map;
        throw LlmException(
          (err['type'] ?? err['code'] ?? 'provider.error').toString(),
          (err['message'] ?? 'Provider error').toString(),
        );
      }
      final rawUsage = chunk['usage'];
      if (rawUsage is Map) _readUsage(rawUsage, usage);
      final choices = chunk['choices'];
      if (choices is! List || choices.isEmpty) continue;
      final choice = choices.first;
      if (choice is! Map) continue;
      if (choice['finish_reason'] is String) {
        finishReason = choice['finish_reason'] as String;
      }
      final delta = choice['delta'];
      if (delta is! Map) continue;
      final reasoning = delta['reasoning_content'] ?? delta['reasoning'];
      if (reasoning is String && reasoning.isNotEmpty) {
        yield LlmReasoningDelta(reasoning);
      }
      final content = delta['content'];
      if (content is String && content.isNotEmpty) {
        yield LlmTextDelta(content);
      }
      final rawCalls = delta['tool_calls'];
      if (rawCalls is List) {
        for (final rawCall in rawCalls) {
          if (rawCall is! Map) continue;
          final index = (rawCall['index'] as num?)?.toInt() ?? 0;
          final acc = toolCalls.putIfAbsent(index, _ToolCallAccumulator.new);
          final id = rawCall['id'];
          if (id is String && id.isNotEmpty) acc.id = id;
          final fn = rawCall['function'];
          if (fn is Map) {
            final name = fn['name'];
            if (name is String && name.isNotEmpty) {
              if (acc.name.isEmpty) {
                acc.name = name;
              } else if (acc.name != name) {
                acc.name += name;
              }
            }
            final args = fn['arguments'];
            if (args is String) acc.arguments += args;
            if (args is Map) acc.arguments = jsonEncode(args);
          }
        }
      }
    }
    final ordered = toolCalls.keys.toList()..sort();
    for (final index in ordered) {
      final acc = toolCalls[index]!;
      if (acc.name.isEmpty) continue;
      yield LlmToolCall(
        id: acc.id.isEmpty
            ? 'call_${DateTime.now().microsecondsSinceEpoch}_$index'
            : acc.id,
        name: acc.name,
        arguments: acc.arguments.isEmpty ? '{}' : acc.arguments,
      );
    }
    yield LlmFinish(finishReason, usage);
  }

  Stream<Object> _jsonCompletion(String raw) async* {
    final usage = LlmUsage();
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final choices = decoded['choices'];
      final choice = (choices is List && choices.isNotEmpty)
          ? choices.first as Map
          : const {};
      final message = choice['message'] is Map
          ? choice['message'] as Map
          : const {};
      if (decoded['usage'] is Map) _readUsage(decoded['usage'] as Map, usage);
      final reasoning = message['reasoning_content'] ?? message['reasoning'];
      if (reasoning is String && reasoning.isNotEmpty) {
        yield LlmReasoningDelta(reasoning);
      }
      final content = message['content'];
      if (content is String && content.isNotEmpty) yield LlmTextDelta(content);
      final calls = message['tool_calls'];
      if (calls is List) {
        var i = 0;
        for (final call in calls) {
          if (call is! Map) continue;
          final fn = call['function'] is Map
              ? call['function'] as Map
              : const {};
          final name = (fn['name'] ?? '').toString();
          if (name.isEmpty) continue;
          final args = fn['arguments'];
          yield LlmToolCall(
            id:
                (call['id'] ??
                        'call_${DateTime.now().microsecondsSinceEpoch}_$i')
                    .toString(),
            name: name,
            arguments: args is String ? args : jsonEncode(args ?? {}),
          );
          i++;
        }
      }
      yield LlmFinish(choice['finish_reason'] as String?, usage);
    } catch (error) {
      throw LlmException(
        'provider.invalid_response',
        'Некорректный ответ провайдера: $error',
      );
    }
  }

  void _readUsage(Map raw, LlmUsage usage) {
    final input = raw['prompt_tokens'] ?? raw['input_tokens'];
    final output = raw['completion_tokens'] ?? raw['output_tokens'];
    if (input is num) usage.input = input.toInt();
    if (output is num) usage.output = output.toInt();
    final details = raw['completion_tokens_details'];
    if (details is Map && details['reasoning_tokens'] is num) {
      usage.reasoning = (details['reasoning_tokens'] as num).toInt();
    }
    final promptDetails = raw['prompt_tokens_details'];
    if (promptDetails is Map && promptDetails['cached_tokens'] is num) {
      usage.cacheRead = (promptDetails['cached_tokens'] as num).toInt();
    }
  }
}

class _ToolCallAccumulator {
  String id = '';
  String name = '';
  String arguments = '';
}
