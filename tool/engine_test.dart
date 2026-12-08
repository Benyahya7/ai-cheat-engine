// engine_test.dart — headless verification of the memory engine + agent
// parsing, run against the test target. Run from the project root:
//   dart tool\engine_test.dart <dllPath> <targetExe>
// Exit code 0 = all checks passed.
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

  // --- agent JSON parsing (no network needed) ---
  final p1 = AiAgent.parseAssistantMessage(
      '{"tool": "first_scan", "args": {"value": 100}}');
  check(p1 is AgentToolCall &&
      (p1 as AgentToolCall).tool == 'first_scan' &&
      (p1 as AgentToolCall).args['value'] == 100, 'agent parses tool call');
  final p2 = AiAgent.parseAssistantMessage(
      'Sure! {"reply": "Found 3 addresses."}');
  check(p2 is AgentReply &&
      (p2 as AgentReply).text == 'Found 3 addresses.', 'agent parses reply');
  final p3 = AiAgent.parseAssistantMessage('just some plain text');
  check(p3 is AgentReply && (p3 as AgentReply).text == 'just some plain text',
      'agent treats plain text as reply');
  final p4 = AiAgent.parseAssistantMessage(
      '{"tool": "write_value", "args": {"address": "0x1A2B", "value": 5}}');
  check(p4 is AgentToolCall, 'agent parses write_value call');

  // --- launch the test target ---
  final proc = await Process.start(targetExe, []);
  final stdoutLines = <String>[];
  proc.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(stdoutLines.add);
  await Future.delayed(const Duration(seconds: 2));

  final engine = MemoryEngine(dllPath: dllPath);
  try {
    final procs = engine.listProcesses();
    check(procs.isNotEmpty, 'listProcesses returns processes');
    stdout.writeln('INFO: target pid=${proc.pid}');
    // Attach by the spawned pid, not by process name — several suites may
    // run health_target.exe at once and a name lookup can grab the wrong one.
    check(engine.attach(proc.pid), 'attach to health_target');

    // Read the current health from the target's own output.
    final lastHealthLine =
        stdoutLines.lastWhere((l) => l.startsWith('health='));
    final currentHealth =
        int.parse(lastHealthLine.split('=').last.trim());
    stdout.writeln('INFO: target reports health=$currentHealth');

    // First scan for the current health value.
    var hits = engine.firstScan(currentHealth);
    stdout.writeln('INFO: firstScan($currentHealth) -> ${hits.length} hits');
    check(hits.isNotEmpty, 'firstScan finds the health value');

    // Set a distinctive value via the target's stdin, then narrow.
    proc.stdin.writeln('set 4242');
    await Future.delayed(const Duration(milliseconds: 500));
    hits = engine.nextScan(ScanFilter.exact, exactValue: 4242);
    stdout.writeln('INFO: nextScan exact 4242 -> ${hits.length} hits');
    check(hits.isNotEmpty && hits.length <= 10,
        'nextScan exact 4242 narrows to <=10 (got ${hits.length})');

    proc.stdin.writeln('set 7777');
    await Future.delayed(const Duration(milliseconds: 500));
    hits = engine.nextScan(ScanFilter.exact, exactValue: 7777);
    stdout.writeln('INFO: nextScan exact 7777 -> ${hits.length} hits');
    check(hits.length == 1, 'nextScan exact 7777 narrows to exactly 1');
    if (hits.length == 1) {
      final addr = hits.first.address;
      stdout.writeln(
          'INFO: health address = 0x${addr.toRadixString(16).toUpperCase()}');
      check(engine.readInt32(addr) == 7777, 'readInt32 returns 7777');
      check(engine.writeInt32(addr, 5000), 'writeInt32 5000 succeeds');
      await Future.delayed(const Duration(milliseconds: 300));
      check(engine.readInt32(addr) == 5000, 'readInt32 returns 5000');

      // Freeze test: re-write every 200ms for 6s; the target decays by 1
      // every 5s, so without freezing the value would drop below 5000.
      final frozenAddr = addr;
      final timer = Timer.periodic(
          const Duration(milliseconds: 200),
          (_) => engine.writeInt32(frozenAddr, 5000));
      await Future.delayed(const Duration(seconds: 6));
      timer.cancel();
      final frozenVal = engine.readInt32(addr);
      check(frozenVal == 5000,
          'freeze holds 5000 for 6s (read $frozenVal)');

      // Unfreeze + restore.
      check(engine.writeInt32(addr, 100), 'writeInt32 restore 100');
      check(engine.readInt32(addr) == 100, 'readInt32 returns 100');

      // Changed / unchanged / increased / decreased filters, driven purely
      // through the engine (the stored value at addr is 100 now).
      check(engine.writeInt32(addr, 101), 'write 101 for changed test');
      final changed = engine.nextScan(ScanFilter.changed);
      check(changed.length == 1 && changed.first.address == addr,
          'nextScan changed finds the edited address');
      final unchanged = engine.nextScan(ScanFilter.unchanged);
      check(unchanged.length == 1 && unchanged.first.address == addr,
          'nextScan unchanged finds the untouched address');
      check(engine.writeInt32(addr, 150), 'write 150 for increased test');
      final increased = engine.nextScan(ScanFilter.increased);
      check(increased.length == 1 && increased.first.address == addr,
          'nextScan increased finds the raised address');
      check(engine.writeInt32(addr, 50), 'write 50 for decreased test');
      final decreased = engine.nextScan(ScanFilter.decreased);
      check(decreased.length == 1 && decreased.first.address == addr,
          'nextScan decreased finds the lowered address');
    }
  } finally {
    engine.detach();
    proc.stdin.writeln('quit');
    await Future.delayed(const Duration(milliseconds: 500));
    proc.kill();
  }

  stdout.writeln(failures == 0 ? 'ALL CHECKS PASSED' : '$failures CHECKS FAILED');
  exit(failures == 0 ? 0 : 1);
}
