import 'dart:convert';
import 'dart:io';

import 'util.dart';

class LlmConfig {
  LlmConfig({
    this.baseUrl = 'https://opencode.ai/inference/go/openai/v1',
    this.apiKey = '',
    this.model = 'deepseek-v4.1-flash',
    this.providerId = 'opencode-go',
    this.providerName = 'OpenCode Go',
    this.contextLimit = 128000,
    this.maxOutput = 8192,
    this.vision = true,
  });

  String baseUrl;
  String apiKey;
  String model;
  String providerId;
  String providerName;
  int contextLimit;
  int maxOutput;
  bool vision;

  bool get hasApiKey => apiKey.trim().isNotEmpty;
  bool get hasModel => model.trim().isNotEmpty && baseUrl.trim().isNotEmpty;

  factory LlmConfig.fromJson(Map<String, dynamic> json) => LlmConfig(
    baseUrl:
        asString(json['baseUrl']) ??
        'https://opencode.ai/inference/go/openai/v1',
    apiKey: asString(json['apiKey']) ?? '',
    model: asString(json['model']) ?? 'deepseek-v4.1-flash',
    providerId: asString(json['providerId']) ?? 'opencode-go',
    providerName: asString(json['providerName']) ?? 'OpenCode Go',
    contextLimit: (json['contextLimit'] as num?)?.toInt() ?? 128000,
    maxOutput: (json['maxOutput'] as num?)?.toInt() ?? 8192,
    vision: json['vision'] is bool ? json['vision'] as bool : true,
  );

  Map<String, dynamic> toJson() => {
    'baseUrl': baseUrl,
    'apiKey': apiKey,
    'model': model,
    'providerId': providerId,
    'providerName': providerName,
    'contextLimit': contextLimit,
    'maxOutput': maxOutput,
    'vision': vision,
  };

  LlmConfig copy() => LlmConfig.fromJson(toJson());
}

class ServerSettings {
  ServerSettings(this.dataDir, {LlmConfig? llm})
    : settingsFile = File('$dataDir/settings.json'),
      llm = llm ?? LlmConfig();

  final String dataDir;
  final File settingsFile;
  String token = '';
  LlmConfig llm;
  String serverName = 'OpenCode Mobile';

  Future<void> loadOrCreate() async {
    await Directory(dataDir).create(recursive: true);
    Map<String, dynamic> raw = {};
    if (await settingsFile.exists()) {
      try {
        raw = asMap(jsonDecode(await settingsFile.readAsString()));
      } catch (_) {
        raw = {};
      }
    }
    token = asString(raw['token']) ?? '';
    if (token.length < 16) token = randomId(40);
    serverName = asString(raw['serverName']) ?? serverName;
    if (raw['llm'] is Map) llm = LlmConfig.fromJson(asMap(raw['llm']));
    if (raw['llm'] == null) await save();
  }

  Future<void> save() async {
    await atomicWriteString(
      settingsFile,
      const JsonEncoder.withIndent('  ').convert({
        'token': token,
        'serverName': serverName,
        'llm': llm.toJson(),
      }),
    );
  }

  Future<void> updateLlm(LlmConfig config) async {
    llm = config.copy();
    await save();
  }
}
