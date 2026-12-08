// pointer_test.dart — headless verification of pointer scanning.
// Run from the project root on the laptop:
//   dart tool\pointer_test.dart [dllPath] [targetExe]
// Exit code 0 = all checks passed.
// The test target has TWO known chains to health:
//   level 1: health_target.exe + off(g_player) -> +0x10
//   level 2: health_target.exe + off(g_world)  -> +0x20 -> +0x10
// The restart acceptance test: chains found in run 1 must resolve to the
// same health value in run 2 (new process, new base address).
// This uses the SAME MemoryEngine class the Flutter UI uses.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:ai_cheat_engine/memory_engine.dart';

class TargetRun {
  final Process proc;
  final List<String> lines;
  TargetRun(this.proc, this.lines);

  int get pid => int.parse(_field('HEALTH_TARGET PID='));
  int get player => _hexField('PLAYER=');
  int get world => _hexField('WORLD=');
  int get gPlayer => _hexField('G_PLAYER=');
  int get gWorld => _hexField('G_WORLD=');

  String _field(String prefix) {
    final line = lines.firstWhere((l) => l.startsWith(prefix));
    return line.substring(prefix.length).trim();
  }

  int _hexField(String key) {
    final line =
        lines.firstWhere((l) => l.contains(key), orElse: () => '');
    final m = RegExp('$key(0x[0-9A-Fa-f]+)').firstMatch(line);
    if (m == null) throw StateError('no $key in target output');
    final s = m.group(1)!;
    return int.parse(s.startsWith('0x') ? s.substring(2) : s, radix: 16);
  }

  int currentHealth() {
    final line = lines.lastWhere((l) => l.startsWith('health='));
    return int.parse(line.split('=').last.trim());
  }
}

Future<TargetRun> launchTarget(String targetExe) async {
  final proc = await Process.start(targetExe, []);
  final lines = <String>[];
  proc.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(lines.add);
  // Wait until the startup lines arrive.
  for (var i = 0; i < 50; i++) {
    await Future.delayed(const Duration(milliseconds: 100));
    if (lines.any((l) => l.contains('G_PLAYER=')) &&
        lines.any((l) => l.startsWith('health='))) {
      break;
    }
  }
  return TargetRun(proc, lines);
}

Future<void> stopTarget(TargetRun run) async {
  run.proc.stdin.writeln('quit');
  await Future.delayed(const Duration(milliseconds: 500));
  run.proc.kill();
}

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

  final engine = MemoryEngine(dllPath: dllPath);
  TargetRun? run1;
  TargetRun? run2;
  try {
    // ---------- run 1: find health, pointer-scan it ----------
    run1 = await launchTarget(targetExe);
    stdout.writeln('INFO: run1 pid=${run1.pid} '
        'player=0x${run1.player.toRadixString(16).toUpperCase()} '
        'g_player=0x${run1.gPlayer.toRadixString(16).toUpperCase()} '
        'g_world=0x${run1.gWorld.toRadixString(16).toUpperCase()}');
    check(engine.attach(run1.pid), 'attach to run 1');

    final mods = engine.listModules();
    final exeMod = mods.firstWhere(
        (m) => m.name.toLowerCase() == 'health_target.exe',
        orElse: () => throw StateError('health_target.exe module not found'));
    stdout.writeln('INFO: run1 module base='
        '0x${exeMod.base.toRadixString(16).toUpperCase()} '
        'size=0x${exeMod.size.toRadixString(16).toUpperCase()}');
    check(exeMod.base > 0, 'listModules finds health_target.exe');

    run1.proc.stdin.writeln('set 7777');
    await Future.delayed(const Duration(milliseconds: 500));
    var hits = engine.firstScan(7777);
    stdout.writeln('INFO: firstScan(7777) -> ${hits.length} hits');
    check(hits.length == 1, 'firstScan 7777 narrows to exactly 1');
    if (hits.isEmpty) throw StateError('health address not found');
    final healthAddr = hits.first.address;
    stdout.writeln('INFO: health address = '
        '0x${healthAddr.toRadixString(16).toUpperCase()}');
    check(healthAddr == run1.player + 0x10,
        'health address is player+0x10 (got 0x${healthAddr.toRadixString(16).toUpperCase()}, player+0x10 is 0x${(run1.player + 0x10).toRadixString(16).toUpperCase()})');

    // A bogus target finds nothing.
    final none = engine.findPointers(0x1234, maxLevel: 2, maxOffset: 0);
    check(none.isEmpty, 'pointer scan of a bogus address finds nothing');

    final chains = engine.findPointers(healthAddr, maxLevel: 3);
    stdout.writeln('INFO: findPointers -> ${chains.length} chains');
    for (final c in chains.take(10)) {
      stdout.writeln('INFO:   chain: ${c.display}');
    }
    check(chains.isNotEmpty, 'pointer scan finds chains');

    final expectedL1 = PointerChain('health_target.exe',
        run1.gPlayer - exeMod.base, [0x10]);
    final expectedL2 = PointerChain('health_target.exe',
        run1.gWorld - exeMod.base, [0x20, 0x10]);
    check(chains.contains(expectedL1),
        'level-1 chain found: ${expectedL1.display}');
    check(chains.contains(expectedL2),
        'level-2 chain found: ${expectedL2.display}');

    // Resolve both chains in run 1.
    final addrL1 = engine.resolvePointerChain(expectedL1);
    check(addrL1 == healthAddr,
        'level-1 chain resolves to the health address');
    check(engine.readChainValue(expectedL1) == 7777,
        'level-1 chain reads 7777');
    final addrL2 = engine.resolvePointerChain(expectedL2);
    check(addrL2 == healthAddr,
        'level-2 chain resolves to the health address');
    check(engine.readChainValue(expectedL2) == 7777,
        'level-2 chain reads 7777');

    // Write through a chain (this is how freeze/edit will work).
    final resolved = engine.resolvePointerChain(expectedL2)!;
    check(engine.writeInt32(resolved, 5000), 'write through chain succeeds');
    await Future.delayed(const Duration(milliseconds: 300));
    check(engine.readChainValue(expectedL2) == 5000,
        'chain reads 5000 after write');

    // A broken chain (wrong module) resolves to null, not a crash.
    final broken = PointerChain('no_such_module.exe', 0x1234, [0x10]);
    check(engine.resolvePointerChain(broken) == null,
        'chain with unknown module resolves to null');
    check(engine.readChainValue(broken) == null,
        'chain with unknown module reads null');

    engine.detach();

    // ---------- restart acceptance test: run 2 ----------
    await stopTarget(run1);
    run1 = null;
    run2 = await launchTarget(targetExe);
    stdout.writeln('INFO: run2 pid=${run2.pid} '
        'player=0x${run2.player.toRadixString(16).toUpperCase()}');
    check(engine.attach(run2.pid), 'attach to run 2');
    final exeMod2 = engine.listModules().firstWhere(
        (m) => m.name.toLowerCase() == 'health_target.exe',
        orElse: () => throw StateError('no module in run 2'));
    stdout.writeln('INFO: run2 module base='
        '0x${exeMod2.base.toRadixString(16).toUpperCase()}');
    run2.proc.stdin.writeln('set 4242');
    await Future.delayed(const Duration(milliseconds: 500));

    // The SAVED chains from run 1 (module name + offsets only) must still
    // resolve — to the NEW health address — and read the new value.
    final addrL1b = engine.resolvePointerChain(expectedL1);
    final addrL2b = engine.resolvePointerChain(expectedL2);
    final newHealthAddr = run2.player + 0x10;
    stdout.writeln('INFO: run2 health address (player+0x10) = '
        '0x${newHealthAddr.toRadixString(16).toUpperCase()}');
    check(addrL1b == newHealthAddr,
        'saved level-1 chain resolves to the NEW health address after restart');
    check(addrL2b == newHealthAddr,
        'saved level-2 chain resolves to the NEW health address after restart');
    check(engine.readChainValue(expectedL1) == 4242,
        'saved level-1 chain reads 4242 after restart');
    check(engine.readChainValue(expectedL2) == 4242,
        'saved level-2 chain reads 4242 after restart');
    engine.detach();
  } finally {
    engine.detach();
    if (run1 != null) await stopTarget(run1);
    if (run2 != null) await stopTarget(run2);
  }

  stdout.writeln(
      failures == 0 ? 'ALL CHECKS PASSED' : '$failures CHECKS FAILED');
  exit(failures == 0 ? 0 : 1);
}
