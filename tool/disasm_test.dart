// disasm_test.dart — headless verification of disassembly + what-writes.
// Run from the project root on the laptop:
//   dart tool\disasm_test.dart [dllPath] [targetExe]
// Exit code 0 = all checks passed.
// The test target has a known noinline function takeDamage(int) that writes
// to health (PLAYER+0x10); its address is printed as DAMAGE=0x... at
// startup. The what-writes test watches the health address, sends
// "damage 7", and checks the reported writer falls inside takeDamage —
// and that the target is still alive afterwards.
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

  // ---------- agent tool dispatch (parsing only, no network) ----------
  final p1 = AiAgent.parseAssistantMessage(
      '{"tool": "disassemble", "args": {"address": "0x1A2B3C", "count": 8}}');
  check(p1 is AgentToolCall &&
      (p1 as AgentToolCall).tool == 'disassemble' &&
      (p1 as AgentToolCall).args['count'] == 8,
      'agent parses disassemble tool call');
  final p2 = AiAgent.parseAssistantMessage(
      '{"tool": "what_writes", "args": {"address": "0x1A2B3C", "timeoutSeconds": 10}}');
  check(p2 is AgentToolCall &&
      (p2 as AgentToolCall).tool == 'what_writes',
      'agent parses what_writes tool call');
  check(AiAgent.toolSpec.contains('what_writes') &&
      AiAgent.toolSpec.contains('disassemble'),
      'tool spec documents disassemble + what_writes');

  // ---------- launch the test target ----------
  final proc = await Process.start(targetExe, []);
  final lines = <String>[];
  proc.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(lines.add);
  for (var i = 0; i < 50; i++) {
    await Future.delayed(const Duration(milliseconds: 100));
    if (lines.any((l) => l.contains('DAMAGE=')) &&
        lines.any((l) => l.contains('PLAYER=')) &&
        lines.any((l) => l.startsWith('health='))) {
      break;
    }
  }

  int addrOf(String key) {
    final line = lines.firstWhere((l) => l.contains(key), orElse: () => '');
    final m = RegExp('$key(0x[0-9A-Fa-f]+)').firstMatch(line);
    if (m == null) throw StateError('no $key in target output');
    return int.parse(m.group(1)!.substring(2), radix: 16);
  }

  final player = addrOf('PLAYER=');
  final damageFn = addrOf('DAMAGE=');
  final healthAddr = player + 0x10;
  stdout.writeln('INFO: PLAYER=0x${player.toRadixString(16).toUpperCase()} '
      'HEALTH=0x${healthAddr.toRadixString(16).toUpperCase()} '
      'DAMAGE=0x${damageFn.toRadixString(16).toUpperCase()}');

  final engine = MemoryEngine(dllPath: dllPath);
  try {
    // Attach by the spawned pid, not by process name — several suites may
    // run health_target.exe at once and a name lookup can grab the wrong one.
    check(engine.attach(proc.pid), 'attach to health_target');

    // ---------- disassembly ----------
    final insns = engine.disassemble(damageFn, count: 12);
    stdout.writeln('INFO: disassembly of takeDamage:');
    for (final insn in insns) {
      stdout.writeln('INFO:   ${insn.display}');
    }
    check(insns.isNotEmpty, 'disassemble returns instructions');
    check(insns.isNotEmpty && insns.first.address == damageFn,
        'first instruction starts at the requested address');
    check(insns.length >= 3,
        'disassemble returns at least 3 instructions (got ${insns.length})');
    var increasing = true;
    for (var i = 1; i < insns.length; i++) {
      if (insns[i].address <= insns[i - 1].address) increasing = false;
      if (insns[i].size < 1 || insns[i].size > 15) increasing = false;
    }
    check(increasing, 'instruction addresses increase, sizes 1..15');
    check(
        insns.any((i) =>
            (i.mnemonic == 'sub' || i.mnemonic == 'mov') &&
            i.operands.contains('0x10')),
        'takeDamage disassembly has a sub/mov touching [..+0x10] (health)');
    check(insns.any((i) => i.bytesHex.isNotEmpty),
        'instructions carry their raw bytes');

    // Disassembling a DATA address (the heap health int): its first bytes
    // (0x67 0x1F ...) are not valid x86-64, so without CS_OPT_SKIPDATA
    // cs_disasm returns 0 instructions and the GUI dialog shows
    // "could not be read" even though the address reads fine. With
    // skipdata the dialog shows the bytes as .byte lines instead.
    final heapInsns = engine.disassemble(healthAddr, count: 16);
    stdout.writeln('INFO: disassembly of heap health address:');
    for (final insn in heapInsns) {
      stdout.writeln('INFO:   ${insn.display}');
    }
    check(heapInsns.isNotEmpty,
        'disassemble of a data (heap) address returns instructions (skipdata)');
    check(heapInsns.isNotEmpty && heapInsns.first.address == healthAddr,
        'heap disassembly starts at the requested address');

    // Disassembling an unreadable address returns an empty list, not a crash.
    final bad = engine.disassemble(0x10, count: 8);
    check(bad.isEmpty, 'disassemble of an unreadable address is empty');

    // ---------- what-writes ----------
    final watchId = engine.startWhatWrites(healthAddr, length: 4);
    check(watchId != 0, 'what-writes watch starts');
    // Wait for the debugger to attach (startedOk), up to 5s.
    var attached = false;
    for (var i = 0; i < 25; i++) {
      final poll = engine.pollWhatWrites(watchId);
      if (poll.startedOk) {
        attached = true;
        break;
      }
      if (poll.done) break;
      await Future.delayed(const Duration(milliseconds: 200));
    }
    check(attached, 'debugger attached to the target');

    // Trigger a write from the known function.
    proc.stdin.writeln('damage 7');
    List<int> writers = [];
    for (var i = 0; i < 50; i++) {
      final poll = engine.pollWhatWrites(watchId);
      writers = poll.writers;
      if (writers.isNotEmpty) break;
      await Future.delayed(const Duration(milliseconds: 200));
    }
    stdout.writeln('INFO: writers found: ${writers.map((w) => '0x${w.toRadixString(16).toUpperCase()}').join(', ')}');
    check(writers.isNotEmpty, 'what-writes reports a writer after damage');
    check(
        writers.any((w) => w >= damageFn && w < damageFn + 64),
        'a writer falls inside takeDamage (0x${damageFn.toRadixString(16).toUpperCase()}..+64)');
    if (writers.isNotEmpty) {
      final wInsns = engine.disassemble(writers.first, count: 3);
      stdout.writeln('INFO: writer disassembly:');
      for (final insn in wInsns) {
        stdout.writeln('INFO:   ${insn.display}');
      }
      check(wInsns.isNotEmpty, 'writer address disassembles');
    }
    engine.stopWhatWrites(watchId);

    // The target must still be alive and responsive after the watch.
    final before = lines.length;
    proc.stdin.writeln('set 100');
    var sawSet = false;
    for (var i = 0; i < 25; i++) {
      await Future.delayed(const Duration(milliseconds: 200));
      if (lines.skip(before).any((l) => l.contains('health set to 100'))) {
        sawSet = true;
        break;
      }
    }
    check(sawSet, 'target still responds to stdin after the watch');
    check(engine.readInt32(healthAddr) == 100,
        'health reads 100 after set (target alive, memory intact)');

    // Timeout path: watch an address that is never written (the static
    // AOB signature bytes). No writers in 2s, and the watch stops cleanly.
    final sigA = addrOf('SIGA=');
    final quietId = engine.startWhatWrites(sigA, length: 4);
    check(quietId != 0, 'second watch starts');
    await Future.delayed(const Duration(seconds: 2));
    final quiet = engine.pollWhatWrites(quietId);
    check(quiet.writers.isEmpty, 'no writers for an unwritten address');
    engine.stopWhatWrites(quietId);
    var throwsState = false;
    try {
      engine.pollWhatWrites(quietId);
    } on StateError {
      throwsState = true;
    }
    check(throwsState, 'polling a stopped watch throws StateError');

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
