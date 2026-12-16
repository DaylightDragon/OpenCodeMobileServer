import 'dart:convert';
import 'dart:io';

import '../limits_meter/config.dart';
import 'secret_cipher.dart';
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

/// Settings stored in `settings.json`.
///
/// Secrets (OpenCode API key, sync token, local pairing token) are encrypted at rest
/// with AndroidKeyStore on Android (`enc:v1:...`). Legacy plaintext fields are migrated
/// on load. On non-Android hosts (unit tests/desktop dev) secrets use a pass-through cipher.
class ServerSettings {
  ServerSettings(this.dataDir, {LlmConfig? llm, SecretCipher? cipher})
    : settingsFile = File('$dataDir/settings.json'),
      llm = llm ?? LlmConfig(),
      cipher = cipher ?? defaultSecretCipher();

  final String dataDir;
  final File settingsFile;
  final SecretCipher cipher;
  String token = '';
  LlmConfig llm;
  LimitsConfig limits = LimitsConfig();
  String serverName = 'OpenCode Mobile';

  Future<String> _unprotect(Object? raw) async {
    final value = asString(raw) ?? '';
    if (value.isEmpty) return '';
    if (!SecretCipher.isProtected(value)) {
      return value; // legacy plaintext / test cipher
    }
    try {
      return await cipher.reveal(value);
    } catch (_) {
      return '';
    }
  }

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
    var migrate = false;
    final rawToken = asString(raw['token']) ?? '';
    if (rawToken.isNotEmpty && !SecretCipher.isProtected(rawToken)) {
      migrate = true;
    }
    token = await _unprotect(raw['token']);
    if (token.length < 16) {
      token = randomId(40);
      migrate = true;
    }
    serverName = asString(raw['serverName']) ?? serverName;
    if (raw['llm'] is Map) {
      final rawLlm = asMap(raw['llm']);
      llm = LlmConfig.fromJson(rawLlm);
      final rawApiKey = asString(rawLlm['apiKey']) ?? '';
      if (rawApiKey.isNotEmpty && !SecretCipher.isProtected(rawApiKey)) {
        migrate = true;
      }
      llm.apiKey = await _unprotect(rawApiKey);
    } else {
      migrate = true;
    }
    if (raw['limits'] is Map) {
      final rawLimits = asMap(raw['limits']);
      final rawSyncToken = asString(rawLimits['syncToken']) ?? '';
      if (rawSyncToken.isNotEmpty && !SecretCipher.isProtected(rawSyncToken)) {
        migrate = true;
      }
      final syncToken = await _unprotect(rawSyncToken);
      limits = LimitsConfig.fromJson(rawLimits, syncToken: syncToken);
    } else {
      migrate = true;
    }
    if (migrate) await save();
  }

  Future<void> save() async {
    await atomicWriteString(
      settingsFile,
      const JsonEncoder.withIndent('  ').convert({
        'token': await cipher.protect(token),
        'serverName': serverName,
        'llm': {...llm.toJson(), 'apiKey': await cipher.protect(llm.apiKey)},
        'limits': {
          ...limits.toJson(),
          'syncToken': await cipher.protect(limits.syncToken),
        },
      }),
    );
  }

  Future<void> updateLlm(LlmConfig config) async {
    llm = config.copy();
    await save();
  }

  Future<void> updateLimits(LimitsConfig config) async {
    limits = config.copy();
    await save();
  }
}
