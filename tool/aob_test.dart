// aob_test.dart — headless verification of AOB (array-of-bytes) scanning.
// Run from the project root on the laptop:
//   dart tool\aob_test.dart [dllPath] [targetExe]
// Exit code 0 = all checks passed.
// The test target carries three known 12-byte signatures that differ in one
// byte (index 4) and are otherwise identical:
//   kSigA: DE AD BE EF 01 11 22 33 44 55 66 77
//   kSigB: DE AD BE EF 02 11 22 33 44 55 66 77
//   kSigC: DE AD BE EF 03 11 22 33 44 55 66 77
// So an exact pattern matches one, a wildcard pattern matches all three,
// and a pattern with FF at index 4 matches none.
// This uses the SAME MemoryEngine class the Flutter UI uses.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:ai_cheat_engine/ai_agent.dart';
import 'package:ai_cheat_engine/memory_engine.dart';

Future<void> main(List<String> args) async {
  final dllPath = args.isNotEmpty
      ? args[0]
      : r'C:\Users\AAA\ai-cheat-engine\windows\memory_engine.dll';
  final targetExe = args.length > 1
      ? args[1]
      : r'C:\Users\AAA\ai-cheat-engine\test_target\health_target.exe';

  var failures = 0;
  void check(bool ok, String label) {
    if (ok) {
      stdout.writeln('PASS: $label');
    } else {
      failures++;
      stdout.writeln('FAIL: $label');
    }
  }

  // ---------- pattern parsing (no process needed) ----------
  final exact = AobPattern.parse('DE AD BE EF 01 11 22 33 44 55 66 77');
  check(exact.bytes.length == 12, 'exact pattern parses to 12 bytes');
  check(exact.bytes[0] == 0xDE && exact.bytes[3] == 0xEF,
      'exact pattern bytes are right');
  check(exact.mask.every((m) => m == 1), 'exact pattern has no wildcards');

  final wild = AobPattern.parse('DE AD BE EF ?? 11 22 33 44 55 66 77');
  check(wild.mask[4] == 0 && wild.mask[0] == 1,
      '?? is a wildcard, other bytes are fixed');
  check(wild.toString() == 'DE AD BE EF ?? 11 22 33 44 55 66 77',
      'pattern round-trips to the same text');

  final single = AobPattern.parse('DE AD BE EF ? 11 22 33 44 55 66 77');
  check(single.mask[4] == 0, 'single ? is a wildcard too');

  final lower = AobPattern.parse('de ad be ef 1 11 22 33 44 55 66 77');
  check(lower.bytes[0] == 0xDE && lower.bytes[4] == 0x01,
      'lowercase hex and single-digit bytes parse');

  bool throwsFormat(String text) {
    try {
      AobPattern.parse(text);
      return false;
    } on FormatException {
      return true;
    }
  }

  check(throwsFormat(''), 'empty pattern is rejected');
  check(throwsFormat('   '), 'whitespace-only pattern is rejected');
  check(throwsFormat('DE ZZ'), 'non-hex token is rejected');
  check(throwsFormat('DE AD BEE'), '3-digit token is rejected');
  check(throwsFormat('?? ?? ??'), 'all-wildcard pattern is rejected');
  check(
      throwsFormat(List.filled(65, 'AA').join(' ')),
      'pattern over 64 bytes is rejected');

  // ---------- agent tool dispatch (parsing only, no network) ----------
  final p = AiAgent.parseAssistantMessage(
      '{"tool": "aob_scan", "args": {"pattern": "48 8B ?? ?? 48 85 C0"}}');
  check(p is AgentToolCall &&
      (p as AgentToolCall).tool == 'aob_scan' &&
      (p as AgentToolCall).args['pattern'] == '48 8B ?? ?? 48 85 C0',
      'agent parses aob_scan tool call');

  // ---------- live scan against the test target ----------
  final proc = await Process.start(targetExe, []);
  final lines = <String>[];
  proc.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(lines.add);
  for (var i = 0; i < 50; i++) {
    await Future.delayed(const Duration(milliseconds: 100));
    if (lines.any((l) => l.contains('SIGA=')) &&
        lines.any((l) => l.startsWith('health='))) {
      break;
    }
  }

  int sig(String key) {
    final line = lines.firstWhere((l) => l.contains(key), orElse: () => '');
    final m = RegExp('$key(0x[0-9A-Fa-f]+)').firstMatch(line);
    if (m == null) throw StateError('no $key in target output');
    return int.parse(m.group(1)!.substring(2), radix: 16);
  }

  final sigA = sig('SIGA=');
  final sigB = sig('SIGB=');
  final sigC = sig('SIGC=');
  stdout.writeln('INFO: SIGA=0x${sigA.toRadixString(16).toUpperCase()} '
      'SIGB=0x${sigB.toRadixString(16).toUpperCase()} '
      'SIGC=0x${sigC.toRadixString(16).toUpperCase()}');

  final engine = MemoryEngine(dllPath: dllPath);
  try {
    // Attach by the spawned pid, not by process name — several suites may
    // run health_target.exe at once and a name lookup can grab the wrong one.
    check(engine.attach(proc.pid), 'attach to health_target');

    final r1 =
        engine.aobScan(AobPattern.parse('DE AD BE EF 01 11 22 33 44 55 66 77'));
    stdout.writeln('INFO: exact pattern -> total=${r1.total}');
    check(r1.total == 1, 'exact pattern finds exactly 1 match');
    check(r1.addresses.length == 1 && r1.addresses.first == sigA,
        'exact pattern finds SIGA (got ${r1.addresses.map((a) => '0x${a.toRadixString(16).toUpperCase()}').join(', ')})');
    check(!r1.truncated, 'single match is not truncated');

    final r2 =
        engine.aobScan(AobPattern.parse('DE AD BE EF ?? 11 22 33 44 55 66 77'));
    stdout.writeln('INFO: wildcard pattern -> total=${r2.total}');
    check(r2.total == 3, 'wildcard pattern finds exactly 3 matches');
    check(
        r2.addresses.toSet().containsAll({sigA, sigB, sigC}),
        'wildcard pattern finds SIGA, SIGB and SIGC');

    final r3 =
        engine.aobScan(AobPattern.parse('DE AD BE EF ? 11 22 33 44 55 66 77'));
    check(r3.total == 3, 'single-? wildcard pattern finds 3 matches');

    final r4 =
        engine.aobScan(AobPattern.parse('DE AD BE EF FF 11 22 33 44 55 66 77'));
    check(r4.total == 0 && r4.addresses.isEmpty,
        'absent pattern finds nothing');

    // Cap: the 3-match wildcard pattern with max=2 reports total 3 but
    // stores only the first 2.
    final r5 = engine.aobScan(
        AobPattern.parse('DE AD BE EF ?? 11 22 33 44 55 66 77'),
        max: 2);
    check(r5.total == 3, 'capped scan still reports total 3');
    check(r5.addresses.length == 2, 'capped scan stores only 2 addresses');
    check(r5.truncated, 'capped scan reports truncated');

    engine.detach();
  } finally {
    engine.detach();
    proc.stdin.writeln('quit');
    await Future.delayed(const Duration(milliseconds: 500));
    proc.kill();
  }

  stdout.writeln(
      failures == 0 ? 'ALL CHECKS PASSED' : '$failures CHECKS FAILED');
  exit(failures == 0 ? 0 : 1);
}
