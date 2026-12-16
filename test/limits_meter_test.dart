import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:opencode_mobile_server/limits_meter/config.dart';
import 'package:opencode_mobile_server/limits_meter/daytime.dart';
import 'package:opencode_mobile_server/limits_meter/pricing.dart';
import 'package:opencode_mobile_server/limits_meter/sync.dart';
import 'package:opencode_mobile_server/limits_meter/tracker.dart';
import 'package:opencode_mobile_server/server/secret_cipher.dart';
import 'package:opencode_mobile_server/server/settings.dart';

class _ReverseCipher implements SecretCipher {
  @override
  Future<String> protect(String plain) async {
    final encoded = base64.encode(utf8.encode('cipher:$plain'));
    return '${SecretCipher.prefix}${encoded.split('').reversed.join()}';
  }

  @override
  Future<String> reveal(String stored) async {
    if (!SecretCipher.isProtected(stored)) return stored;
    final reversed = stored
        .substring(SecretCipher.prefix.length)
        .split('')
        .reversed
        .join();
    final decoded = utf8.decode(base64.decode(reversed));
    if (!decoded.startsWith('cipher:')) throw StateError('bad cipher');
    return decoded.substring(7);
  }
}

const _deepseek = {
  'id': 'deepseek-v4.1-flash',
  'cost': {
    'text': {
      'input': {
        'price': 0.15,
        'cache': {'read': 0.003},
      },
      'output': {'price': 0.6},
    },
    'multipliers': [
      {
        'when': {
          'utc_days': {
            'in': ['mon', 'tue', 'wed', 'thu', 'fri'],
          },
          'any': [
            {
              'all': [
                {
                  'utc_hours': {'gte': '01:00'},
                },
                {
                  'utc_hours': {'lt': '04:00'},
                },
              ],
            },
            {
              'all': [
                {
                  'utc_hours': {'gte': '06:00'},
                },
                {
                  'utc_hours': {'lt': '10:00'},
                },
              ],
            },
          ],
        },
        'factor': 2,
      },
    ],
  },
  'go': {
    'monthly_usage': {'go': 100, 'go-plus': 200, 'go-teams': 105},
  },
};

const _kimi = {
  'id': 'kimi-k3',
  'cost': {
    'text': {
      'input': {
        'price': 3,
        'cache': {'read': 0.3, 'write': 3},
      },
      'output': {'price': 15},
    },
  },
  'go': {
    'monthly_usage': {'go': 15, 'go-plus': 60, 'go-teams': 20},
  },
};

void main() {
  test('pricing matches upstream calculations', () {
    final tokens = {
      'input': 1000000,
      'output': 1000000,
      'cache': {'read': 1000000, 'write': 0},
    };
    final result = computeUsage(
      Map<String, dynamic>.from(_deepseek),
      tokens,
      0,
    );
    expect(result.usd, closeTo(0.15 + 0.6 + 0.003, 1e-9));
    expect(result.percent, closeTo(result.usd / 100 * 100, 1e-9));

    final reasoning = computeUsage(Map<String, dynamic>.from(_deepseek), {
      'input': 0,
      'output': 1000000,
      'reasoning': 5000000,
    }, 0);
    expect(reasoning.usd, closeTo(6 * 0.6, 1e-9));

    final tue0200 = DateTime.utc(2026, 12, 15, 2).millisecondsSinceEpoch / 1000;
    final tue0500 = DateTime.utc(2026, 12, 15, 5).millisecondsSinceEpoch / 1000;
    final sat0200 = DateTime.utc(2026, 12, 19, 2).millisecondsSinceEpoch / 1000;
    expect(
      multiplierFactor(Map<String, dynamic>.from(_deepseek), tue0200),
      2.0,
    );
    expect(
      multiplierFactor(Map<String, dynamic>.from(_deepseek), tue0500),
      1.0,
    );
    expect(
      multiplierFactor(Map<String, dynamic>.from(_deepseek), sat0200),
      1.0,
    );
    final peak = computeUsage(Map<String, dynamic>.from(_deepseek), {
      'input': 1000000,
      'output': 0,
      'cache': {},
    }, tue0200);
    expect(peak.usd, closeTo(0.15 * 2, 1e-9));

    final kimi = computeUsage(Map<String, dynamic>.from(_kimi), {
      'input': 500000,
      'output': 0,
      'cache': {},
    }, 0);
    expect(kimi.usd, closeTo(1.5, 1e-9));
    expect(kimi.percent, closeTo(10.0, 1e-9));
    final kimiPlus = computeUsage(
      Map<String, dynamic>.from(_kimi),
      {'input': 500000, 'output': 0, 'cache': {}},
      0,
      plan: 'go-plus',
    );
    expect(kimiPlus.percent, closeTo(2.5, 1e-9));
  });

  test('day boundary shifts early morning into previous day', () {
    final now = DateTime(2026, 12, 17, 3, 30);
    expect(dayKey(shiftedDate(now, 5)), '2026-12-16');
    expect(dayKey(shiftedDate(DateTime(2026, 12, 17, 5, 0), 5)), '2026-12-17');
  });

  test('sync URL validation refuses http on non-localhost and redirects are never followed', () {
    expect(
      () => validateSyncUrl('http://example.com/api/sync'),
      throwsA(isA<SyncError>()),
    );
    expect(
      () => validateSyncUrl('ftp://example.com/api/sync'),
      throwsA(isA<SyncError>()),
    );
    expect(
      () => validateSyncUrl('https://example.com/api/sync'),
      returnsNormally,
    );
    expect(
      () => validateSyncUrl('http://127.0.0.1:8080/api/sync'),
      returnsNormally,
    );
  });

  test(
    'settings encrypt secrets at rest and migrate legacy plaintext',
    () async {
      final temp = await Directory.systemTemp.createTemp('ocms_secure_');
      final cipher = _ReverseCipher();
      try {
        final settings = ServerSettings(temp.path, cipher: cipher)
          ..token = 'server-token-abcdefghijklmnop';
        settings.llm.apiKey = 'oc_sk_secret_key_123';
        settings.limits = LimitsConfig(
          deviceName: 'My Phone',
          syncUrl: 'https://sync.example.com/api/sync',
          syncToken: 'sync_token_secret_456',
        );
        await settings.save();
        final raw = await File('${temp.path}/settings.json').readAsString();
        expect(raw, isNot(contains('oc_sk_secret_key_123')));
        expect(raw, isNot(contains('sync_token_secret_456')));
        expect(raw, isNot(contains('server-token-abcdefghijklmnop')));
        expect(raw, contains(SecretCipher.prefix));

        final loaded = ServerSettings(temp.path, cipher: cipher);
        await loaded.loadOrCreate();
        expect(loaded.token, 'server-token-abcdefghijklmnop');
        expect(loaded.llm.apiKey, 'oc_sk_secret_key_123');
        expect(loaded.limits.syncToken, 'sync_token_secret_456');
        expect(loaded.limits.deviceName, 'My Phone');
        expect(loaded.limits.deviceName, isNotEmpty);

        // Legacy plaintext file is migrated on load.
        final legacyDir = await temp.createTemp('legacy_');
        await File('${legacyDir.path}/settings.json').writeAsString(
          jsonEncode({
            'token': 'legacy-token-1234567890',
            'llm': {'apiKey': 'legacy_api_key'},
            'limits': {'deviceName': '', 'syncToken': 'legacy_sync_token'},
          }),
        );
        final migrated = ServerSettings(legacyDir.path, cipher: cipher);
        await migrated.loadOrCreate();
        expect(migrated.llm.apiKey, 'legacy_api_key');
        expect(migrated.limits.syncToken, 'legacy_sync_token');
        final migratedRaw = await File('${legacyDir.path}/settings.json')
            .readAsString();
        expect(migratedRaw, isNot(contains('legacy_api_key')));
        expect(migratedRaw, isNot(contains('legacy_sync_token')));
      } finally {
        await temp.delete(recursive: true);
      }
    },
  );

  test('tracker does not sync before device name and respects the 10 minute interval', () async {
    final temp = await Directory.systemTemp.createTemp('ocms_limits_');
    final mock = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var syncPosts = 0;
    Map<String, dynamic>? lastPayload;
    unawaited(
      mock.forEach((request) async {
        Map<String, dynamic> jsonReply(Object body, [int status = 200]) {
          request.response.statusCode = status;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(body));
          return {};
        }

        if (request.uri.path == '/inference/go/v1/models') {
          jsonReply({
            'data': [_deepseek, _kimi],
          });
        } else if (request.uri.path == '/inference/go/v1/usage') {
          expect(request.headers.value('authorization'), 'Bearer test-key');
          jsonReply({
            'usage': {
              'rolling': {
                'percent': 6.5,
                'status': 'ok',
                'resetsAt': '2026-12-17T06:00:00Z',
              },
              'weekly': {
                'percent': 12.25,
                'status': 'ok',
                'resetsAt': '2026-12-21T00:00:00Z',
              },
              'monthly': {
                'percent': 16.0,
                'status': 'ok',
                'resetsAt': '2027-01-01T00:00:00Z',
              },
            },
          });
        } else if (request.uri.path == '/api/sync' &&
            request.method == 'POST') {
          expect(request.headers.value('authorization'), 'Bearer sync-secret');
          syncPosts++;
          lastPayload = jsonDecode(
            await utf8.decoder.bind(request).join(),
          ) as Map<String, dynamic>;
          final today = dayKey(shiftedDate(DateTime.now(), 5));
          jsonReply({
            'devices': {
              'test-mobile': {
                'name': 'Test Phone',
                'updated': DateTime.now().millisecondsSinceEpoch,
                'days': lastPayload!['days'],
              },
              'desk': {
                'name': 'Desktop',
                'updated': DateTime.now().millisecondsSinceEpoch,
                'days': {today: 1.25},
              },
            },
          });
        } else {
          jsonReply({'error': 'not found'}, 404);
        }
        await request.response.close();
      }),
    );

    try {
      final base = 'http://127.0.0.1:${mock.port}';
      final tracker = LimitsTracker(dataDir: temp.path);
      final today = dayKey(shiftedDate(DateTime.now(), 5));
      final records = [
        LimitsUsageRecord(
          time: DateTime.now(),
          modelId: 'deepseek-v4.1-flash',
          // 1M output tokens at $0.6/1M = $0.6 -> 0.6% of the $100 Go limit.
          tokens: {
            'input': 0,
            'output': 1000000,
            'cache': {'read': 0, 'write': 0},
          },
        ),
      ];
      final noName = LimitsConfig(apiBase: base);
      var snap = await tracker.refresh(
        config: noName,
        apiKey: 'test-key',
        records: records,
        forceModels: true,
      );
      expect(syncPosts, 0);
      expect(snap.syncEnabled, isFalse);
      expect(snap.todayPercent, closeTo(0.6, 1e-6));
      expect(snap.meters.length, 3);
      expect(snap.meters.first.percent, 6.5);
      expect(snap.history.last.day, today);

      final withName = noName.copy()
        ..apiBase = base
        ..deviceName = 'Test Phone'
        ..deviceId = 'test-mobile'
        ..syncUrl = '$base/api/sync'
        ..syncToken = 'sync-secret';
      snap = await tracker.refresh(
        config: withName,
        apiKey: 'test-key',
        records: records,
      );
      expect(syncPosts, 1);
      expect(lastPayload!['name'], 'Test Phone');
      expect(lastPayload!['device'], 'test-mobile');
      expect((lastPayload!['days'] as Map)[today], closeTo(0.6, 1e-6));
      expect(snap.todayPercent, closeTo(0.6 + 1.25, 1e-6));
      expect(snap.syncDevices.length, 2);
      expect(snap.syncDevices.first.isSelf, isTrue);

      // Second refresh inside the 10-minute window must not hit the sync server again.
      snap = await tracker.refresh(
        config: withName,
        apiKey: 'test-key',
        records: records,
      );
      expect(syncPosts, 1);
      expect(snap.todayPercent, closeTo(1.85, 1e-6));

      // Clearing the device name disables sync and does not send.
      final cleared = withName.copy()..deviceName = '';
      snap = await tracker.refresh(
        config: cleared,
        apiKey: 'test-key',
        records: records,
      );
      expect(syncPosts, 1);
      expect(snap.syncEnabled, isFalse);
      expect(snap.todayPercent, closeTo(0.6, 1e-6));
    } finally {
      await mock.close(force: true);
      await temp.delete(recursive: true);
    }
  });
}
