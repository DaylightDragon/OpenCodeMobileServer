// Live smoke test for the limits sync port. Reads the sync URL/token from the
// desktop OpenCodeLimitsMeter config (never prints the token), pushes one temporary
// test device record and always deletes it afterwards, verifying it is gone.
//
// Run: dart --packages=.dart_tool/package_config.json tool/limits_sync_smoke.dart
import 'dart:convert';
import 'dart:io';

import 'package:opencode_mobile_server/limits_meter/sync.dart';

Future<void> main() async {
  final configFile = File(
    '${Platform.environment['HOME']}/.config/opencode-limits-meter/config.json',
  );
  if (!await configFile.exists()) {
    stderr.writeln('OpenCodeLimitsMeter config not found');
    exit(2);
  }
  final cfg =
      jsonDecode(await configFile.readAsString()) as Map<String, dynamic>;
  final url = (cfg['sync_url'] ?? '').toString().trim();
  final token = (cfg['sync_token'] ?? '').toString().trim();
  if (url.isEmpty || token.isEmpty) {
    stderr.writeln('sync_url/sync_token are not configured');
    exit(2);
  }
  final realDeviceId = (cfg['device_id'] ?? '').toString();
  final stamp = DateTime.now().millisecondsSinceEpoch;
  final testId = 'code-test-$stamp';
  final testName = 'CodeTesting (temp $stamp)';
  if (testId == realDeviceId) {
    stderr.writeln('refusing to use the real device id');
    exit(2);
  }
  var pushed = false;
  try {
    final today = DateTime.now();
    final key =
        '${today.year.toString().padLeft(4, '0')}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}';
    final payload = {
      'device': testId,
      'name': testName,
      'day_start_hour': 5,
      'days': {key: 0.01},
    };
    final afterPush = await syncPushRequest(
      url: url,
      token: token,
      payload: payload,
    );
    pushed = true;
    stdout.writeln(
      'push ok; test record present: ${afterPush.containsKey(testId)}; devices=${afterPush.length}',
    );
    if (!afterPush.containsKey(testId)) {
      throw StateError('pushed test device missing from response');
    }
    final listed = await syncList(url: url, token: token);
    stdout.writeln(
      'list ok; test record present: ${listed.containsKey(testId)}; devices=${listed.length}',
    );
  } finally {
    if (pushed) {
      final afterDelete = await syncDelete(
        url: url,
        token: token,
        deviceId: testId,
      );
      final stillThere = afterDelete.containsKey(testId);
      final listed = await syncList(url: url, token: token);
      stdout.writeln(
        'delete ok; still present: $stillThere; listed: ${listed.containsKey(testId)}; devices=${listed.length}',
      );
      if (stillThere || listed.containsKey(testId)) {
        stderr.writeln('WARNING: test device $testId was not deleted');
        exitCode = 1;
      } else {
        stdout.writeln('cleanup verified: test device $testId removed');
      }
    }
  }
}
