import 'dart:io';

import 'package:flutter/services.dart';

/// At-rest protection for API keys and sync tokens.
///
/// Android uses a non-exportable AES-256-GCM key in AndroidKeyStore via the
/// `opencode_mobile_server/secure` method channel. The ciphertext format is
/// `enc:v1:<base64(iv|ciphertext|tag)>`. Other platforms (tests, desktop host) use
/// a pass-through implementation only for local development.
abstract class SecretCipher {
  static const prefix = 'enc:v1:';
  static bool isProtected(String value) => value.startsWith(prefix);

  Future<String> protect(String plain);
  Future<String> reveal(String stored);
}

class PlainSecretCipher implements SecretCipher {
  const PlainSecretCipher();

  @override
  Future<String> protect(String plain) async => plain;

  @override
  Future<String> reveal(String stored) async => stored;
}

class AndroidKeystoreCipher implements SecretCipher {
  static const _channel = MethodChannel('opencode_mobile_server/secure');

  const AndroidKeystoreCipher();

  @override
  Future<String> protect(String plain) async {
    if (plain.isEmpty) return '';
    final encrypted = await _channel.invokeMethod<String>('encrypt', {
      'plain': plain,
    });
    if (encrypted == null || encrypted.isEmpty) {
      throw StateError('Keystore encryption failed');
    }
    return '${SecretCipher.prefix}$encrypted';
  }

  @override
  Future<String> reveal(String stored) async {
    if (stored.isEmpty) return '';
    if (!SecretCipher.isProtected(stored)) return stored;
    final decrypted = await _channel.invokeMethod<String>('decrypt', {
      'data': stored.substring(SecretCipher.prefix.length),
    });
    return decrypted ?? '';
  }
}

SecretCipher defaultSecretCipher() {
  if (Platform.isAndroid) return const AndroidKeystoreCipher();
  return const PlainSecretCipher();
}
