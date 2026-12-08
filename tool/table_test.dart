// table_test.dart — headless verification of cheat tables (v1.6.0).
// Run from the project root on the laptop:
//   dart tool\table_test.dart [dllPath] [targetExe]
// Exit code 0 = all checks passed.
// Covers: JSON round-trip + bad files, resolveTablePath, and the full
// save -> kill target -> restart target -> load round-trip: a saved
// pointer-chain entry must re-resolve to the NEW health address and read
// the new value, the frozen value must survive the round-trip, and bogus
// entries must come back as "unresolved" (never a crash, never a stale
// value). This uses the SAME CheatTable class the Flutter UI uses.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:ai_cheat_engine/cheat_table.dart';
import 'package:ai_cheat_engine/memory_engine.dart';

class TargetRun {
  final Process proc;
  final List<String> lines;
  TargetRun(this.proc, this.lines);

  int get pid => int.parse(_field('HEALTH_TARGET PID='));
  int get player => _hexField('PLAYER=');
  int get gPlayer => _hexField('G_PLAYER=');
  int get floatAddr => _hexField('FLOAT=');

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
}

Future<TargetRun> launchTarget(String targetExe) async {
  final proc = await Process.start(targetExe, []);
  final lines = <String>[];
  proc.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(lines.add);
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

  // ---------- JSON round-trip, no engine ----------
  final chainEntry = TableEntry(
    description: 'Int32 7777 @ 0x1A2B3C',
    processName: 'health_target.exe',
    type: ValueType.int32,
    chain: const PointerChain('health_target.exe', 0x3B2B0, [0x10]),
    frozenValue: 5000,
    frozen: true,
  );
  final rawEntry = TableEntry(
    description: 'Float 100.5 @ 0x9A8B7C',
    processName: 'health_target.exe',
    type: ValueType.float,
    rawAddress: 0x9A8B7C,
  );
  final stringEntry = TableEntry(
    description: 'String Hero @ 0x112233',
    processName: 'health_target.exe',
    type: ValueType.string,
    rawAddress: 0x112233,
    frozenValue: 'Hero',
    frozen: true,
  );
  final table = CheatTable(
    processName: 'health_target.exe',
    entries: [chainEntry, rawEntry, stringEntry],
  );
  final jsonText = table.toJsonString();
  final back = CheatTable.fromJsonString(jsonText);
  check(back.processName == 'health_target.exe', 'round-trip process name');
  check(back.entries.length == 3, 'round-trip keeps 3 entries');
  final b0 = back.entries[0];
  check(b0.description == chainEntry.description, 'round-trip description');
  check(b0.type == ValueType.int32, 'round-trip type int32');
  check(b0.chain == chainEntry.chain, 'round-trip pointer chain');
  check(b0.frozen && b0.frozenValue == 5000, 'round-trip frozen value 5000');
  final b1 = back.entries[1];
  check(b1.type == ValueType.float && b1.rawAddress == 0x9A8B7C,
      'round-trip raw float entry');
  check(b1.chain == null && !b1.frozen, 'raw entry has no chain, not frozen');
  final b2 = back.entries[2];
  check(b2.type == ValueType.string && b2.frozenValue == 'Hero',
      'round-trip frozen string value');
  check(jsonText.contains('"version": 1'), 'saved JSON has version 1');
  check(jsonText.contains('health_target.exe'),
      'saved JSON names the process');

  // ---------- bad files are rejected, never half-loaded ----------
  bool throwsFormat(String text) {
    try {
      CheatTable.fromJsonString(text);
      return false;
    } on FormatException {
      return true;
    }
  }

  check(throwsFormat('{"version": 99, "entries": []}'),
      'version 99 rejected');
  check(throwsFormat('{"version": 1}'), 'missing entries list rejected');
  check(throwsFormat('not json'), 'non-JSON rejected');
  check(throwsFormat(
          '{"version": 1, "entries": [{"description": "x", "type": "int32"}]}'),
      'entry with neither chain nor address rejected');
  check(throwsFormat(
          '{"version": 1, "entries": [{"description": "x", "type": "int32", "chain": {"module": "", "baseOffset": "0x10", "offsets": ["0x10"]}}]}'),
      'chain with empty module rejected');
  check(throwsFormat(
          '{"version": 1, "entries": [{"description": "x", "type": "int32", "chain": {"module": "a.exe", "baseOffset": "0x10", "offsets": []}}]}'),
      'chain with no offsets rejected');

  // ---------- resolveTablePath ----------
  final rel = CheatTable.resolveTablePath('health-table.json');
  check(rel.endsWith('health-table.json') && File(rel).isAbsolute,
      'bare file name resolves to an absolute path next to the exe');
  check(
      CheatTable.resolveTablePath(r'C:\Users\AAA\my-table.json') ==
          r'C:\Users\AAA\my-table.json',
      'absolute path is used as-is');

  // ---------- live save -> restart -> load round-trip ----------
  final engine = MemoryEngine(dllPath: dllPath);
  final tempDir =
      await Directory.systemTemp.createTemp('ace-table-test-');
  final tablePath = '${tempDir.path}${Platform.pathSeparator}table.json';
  TargetRun? run1;
  TargetRun? run2;
  try {
    run1 = await launchTarget(targetExe);
    stdout.writeln('INFO: run1 pid=${run1.pid} '
        'player=0x${run1.player.toRadixString(16).toUpperCase()}');
    check(engine.attach(run1.pid), 'attach to run 1');
    final exeMod = engine.listModules().firstWhere(
        (m) => m.name.toLowerCase() == 'health_target.exe',
        orElse: () => throw StateError('health_target.exe module not found'));
    run1.proc.stdin.writeln('set 7777');
    await Future.delayed(const Duration(milliseconds: 500));
    final hits = engine.firstScan(7777);
    check(hits.length == 1, 'firstScan 7777 narrows to exactly 1');
    if (hits.isEmpty) throw StateError('health address not found');
    final healthAddr = hits.first.address;
    check(healthAddr == run1.player + 0x10,
        'health address is player+0x10');

    final chains = engine.findPointers(healthAddr, maxLevel: 3);
    final expectedL1 = PointerChain('health_target.exe',
        run1.gPlayer - exeMod.base, [0x10]);
    check(chains.contains(expectedL1),
        'level-1 chain found: ${expectedL1.display}');

    // A dissected field: ammo sits at health+0x4.
    final fields = engine.dissect(healthAddr, size: 256);
    final ammoField = fields.firstWhere((f) => f.offset == 0x4,
        orElse: () => throw StateError('no +0x4 field'));
    check(ammoField.intValue == 30, 'dissect finds ammo 30 at +0x4');

    // Build the table: health via the chain (frozen), ammo via a chain
    // built from the same base (player+0x14), float via its raw address,
    // plus two deliberately broken entries.
    final ammoChain = PointerChain(
        'health_target.exe', run1.gPlayer - exeMod.base, [0x14]);
    final liveTable = CheatTable(
      processName: 'health_target.exe',
      entries: [
        TableEntry(
          description: 'Int32 7777 @ health',
          processName: 'health_target.exe',
          type: ValueType.int32,
          chain: expectedL1,
          frozenValue: 5000,
          frozen: true,
        ),
        TableEntry(
          description: 'Int32 30 @ ammo',
          processName: 'health_target.exe',
          type: ValueType.int32,
          chain: ammoChain,
        ),
        TableEntry(
          description: 'Float 100.5 @ floatHealth',
          processName: 'health_target.exe',
          type: ValueType.float,
          rawAddress: run1.floatAddr,
        ),
        TableEntry(
          description: 'broken chain',
          processName: 'health_target.exe',
          type: ValueType.int32,
          chain: const PointerChain('no_such_module.exe', 0x1234, [0x10]),
        ),
        TableEntry(
          description: 'broken raw',
          processName: 'health_target.exe',
          type: ValueType.int32,
          rawAddress: 0x1234,
        ),
      ],
    );
    await liveTable.saveToFile(tablePath);
    check(await File(tablePath).exists(), 'table file written to disk');
    stdout.writeln('INFO: table saved to $tablePath');

    engine.detach();
    await stopTarget(run1);
    run1 = null;

    // ---------- run 2: new process, new base address ----------
    run2 = await launchTarget(targetExe);
    stdout.writeln('INFO: run2 pid=${run2.pid} '
        'player=0x${run2.player.toRadixString(16).toUpperCase()}');
    check(run2.player != 0, 'run 2 has a player address');
    check(engine.attach(run2.pid), 'attach to run 2');
    run2.proc.stdin.writeln('set 4242');
    await Future.delayed(const Duration(milliseconds: 500));

    final loaded = await CheatTable.loadFromFile(tablePath);
    check(loaded.entries.length == 5, 'loaded table has 5 entries');
    loaded.resolve(engine);
    final health = loaded.entries[0];
    final newHealthAddr = run2.player + 0x10;
    check(!health.unresolved, 'saved health chain resolves after restart');
    check(health.resolvedAddress == newHealthAddr,
        'health chain resolves to the NEW health address after restart');
    check(health.liveValue == 4242,
        'health chain reads 4242 after restart');
    check(health.frozen && health.frozenValue == 5000,
        'frozen value 5000 survives the round-trip');
    final ammo = loaded.entries[1];
    check(!ammo.unresolved, 'saved ammo chain resolves after restart');
    check(ammo.resolvedAddress == run2.player + 0x14,
        'ammo chain resolves to player+0x14 after restart');
    check(ammo.liveValue == 30, 'ammo chain reads 30 after restart');
    final floatEntry = loaded.entries[2];
    stdout.writeln('INFO: float raw entry after restart: '
        'unresolved=${floatEntry.unresolved} liveValue=${floatEntry.liveValue}');
    // A raw address from run 1 is not expected to survive — whatever it
    // did, it must not crash and must not claim a wrong value is live.
    check(!floatEntry.unresolved || floatEntry.liveValue == null,
        'raw float entry is either resolved or cleanly unresolved');
    final brokenChain = loaded.entries[3];
    check(brokenChain.unresolved,
        'chain with unknown module comes back unresolved');
    check(brokenChain.unresolvedReason.contains('chain'),
        'broken chain reason mentions the chain');
    check(brokenChain.resolvedAddress == null &&
        brokenChain.liveValue == null,
        'broken chain has no address and no stale value');
    final brokenRaw = loaded.entries[4];
    check(brokenRaw.unresolved, 'bogus raw address comes back unresolved');
    check(brokenRaw.unresolvedReason.contains('restart'),
        'bogus raw reason says raw addresses do not survive a restart');
    check(brokenRaw.resolvedAddress == null && brokenRaw.liveValue == null,
        'bogus raw has no address and no stale value');

    // Frozen re-apply (what the UI's load flow does through the chain):
    // write the frozen value through the resolved chain and read it back.
    final frozenAddr = health.resolvedAddress!;
    check(engine.writeTyped(frozenAddr, ValueType.int32, 5000),
        'write frozen value 5000 through the resolved chain');
    check(engine.readTyped(frozenAddr, ValueType.int32) == 5000,
        'frozen value reads back as 5000');
    engine.detach();
  } finally {
    engine.detach();
    if (run1 != null) await stopTarget(run1);
    if (run2 != null) await stopTarget(run2);
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  }

  stdout.writeln(
      failures == 0 ? 'ALL CHECKS PASSED' : '$failures CHECKS FAILED');
  exit(failures == 0 ? 0 : 1);
}
