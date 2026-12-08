// dissect_test.dart — headless verification of structure dissect.
// Run from the project root on the laptop:
//   dart tool\dissect_test.dart [dllPath] [targetExe]
// Exit code 0 = all checks passed.
// The test target's Player struct (heap) is known:
//   health int +0x10, ammo int +0x14, posX/Y/Z floats +0x18/+0x1C/+0x20,
//   name string "CheatEngineTestPlayer" at +0x30.
// The dissect must report each field at the right offset with the right
// value and best-guess type. g_player is a pointer to the Player struct:
// dissecting its address must flag offset 0 as a pointer to PLAYER.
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
      '{"tool": "dissect_structure", "args": {"address": "0x1A2B3C", "size": 256}}');
  check(p1 is AgentToolCall &&
      (p1 as AgentToolCall).tool == 'dissect_structure' &&
      (p1 as AgentToolCall).args['size'] == 256,
      'agent parses dissect_structure tool call');
  check(AiAgent.toolSpec.contains('dissect_structure'),
      'tool spec documents dissect_structure');

  // ---------- launch the test target ----------
  final proc = await Process.start(targetExe, []);
  final lines = <String>[];
  proc.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(lines.add);
  for (var i = 0; i < 50; i++) {
    await Future.delayed(const Duration(milliseconds: 100));
    if (lines.any((l) => l.contains('STRUCTNAME=')) &&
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
  final structName = addrOf('STRUCTNAME=');
  final gPlayer = addrOf('G_PLAYER=');
  stdout.writeln('INFO: PLAYER=0x${player.toRadixString(16).toUpperCase()} '
      'STRUCTNAME=0x${structName.toRadixString(16).toUpperCase()} '
      'G_PLAYER=0x${gPlayer.toRadixString(16).toUpperCase()}');

  final engine = MemoryEngine(dllPath: dllPath);
  try {
    // Attach by the spawned pid, not by process name — several suites may
    // run health_target.exe at once and a name lookup can grab the wrong one.
    check(engine.attach(proc.pid), 'attach to health_target');

    // ---------- dissect the Player struct ----------
    final fields = engine.dissect(player, size: 256);
    stdout.writeln('INFO: dissect of PLAYER (${fields.length} records):');
    for (final f in fields.where((f) => f.isInteresting)) {
      stdout.writeln('INFO:   ${f.display}');
    }
    check(fields.length == 64,
        'dissect of 256 bytes returns 64 records (got ${fields.length})');
    check(fields.isNotEmpty && fields.first.offset == 0,
        'first record is at offset +0x00');
    check(fields.every((f) => f.address == player + f.offset),
        'record addresses are base + offset');

    DissectField at(int offset) => fields.firstWhere(
        (f) => f.offset == offset,
        orElse: () => throw StateError('no field at +0x${offset.toRadixString(16)}'));

    // Health decays 1 per 5s, so compare against a live read, not 100.
    final liveHealth = engine.readInt32(player + 0x10);
    final health = at(0x10);
    check(health.bestType == ValueType.int32,
        'health best guess is Int32 (got ${health.bestType.label})');
    check(health.intValue == liveHealth,
        'health int32 matches the live read ($liveHealth)');
    check(!health.floatPlausible,
        'health bits are not a plausible float (denormal)');

    final ammo = at(0x14);
    check(ammo.bestType == ValueType.int32 && ammo.intValue == 30,
        'ammo at +0x14 is Int32 30 (got ${ammo.bestType.label} ${ammo.intValue})');
    check(!ammo.floatPlausible, 'ammo bits are not a plausible float');

    final posX = at(0x18);
    check(posX.bestType == ValueType.float && posX.floatValue == 12.5,
        'posX at +0x18 is Float 12.5 (got ${posX.bestType.label} ${posX.floatValue})');
    final posY = at(0x1C);
    check(posY.bestType == ValueType.float && posY.floatValue == -3.25,
        'posY at +0x1C is Float -3.25 (got ${posY.bestType.label} ${posY.floatValue})');
    final posZ = at(0x20);
    check(posZ.bestType == ValueType.float && posZ.floatValue == 100.0,
        'posZ at +0x20 is Float 100.0 (got ${posZ.bestType.label} ${posZ.floatValue})');

    final name = at(0x30);
    check(name.bestType == ValueType.string &&
        name.stringValue == 'CheatEngineTestPlayer',
        'name at +0x30 is String "CheatEngineTestPlayer" '
        '(got ${name.bestType.label} "${name.stringValue}")');
    check(name.address == structName,
        'name field address matches STRUCTNAME print');

    // Padding stays boring: int 0, no string, no pointer, not interesting.
    final pad = at(0x00);
    check(pad.intValue == 0 && !pad.isInteresting,
        'padding at +0x00 is zero and not interesting');
    final pad2 = at(0x24);
    check(pad2.intValue == 0 && !pad2.isInteresting,
        'padding at +0x24 is zero and not interesting');

    // The string run also shows at +0x34..+0x44 (inside the name) — the
    // first row of the name is the interesting one.
    check(at(0x34).stringValue == 'tEngineTestPlayer' ||
        at(0x34).stringValue.isNotEmpty,
        'string run continues inside the name at +0x34');

    // ---------- pointer heuristic: g_player points at the Player struct --
    final ptrFields = engine.dissect(gPlayer, size: 16);
    check(ptrFields.length == 4,
        'dissect of 16 bytes returns 4 records (got ${ptrFields.length})');
    final ptr0 = ptrFields.firstWhere((f) => f.offset == 0);
    check(ptr0.isPointer, 'g_player offset 0 is a pointer');
    check(ptr0.pointerTarget == player,
        'g_player pointer target is the Player base');
    stdout.writeln('INFO: g_player field: ${ptr0.display}');

    // ---------- error paths ----------
    check(engine.dissect(0x10).isEmpty,
        'dissect of an unreadable address is empty');
    check(engine.dissect(player, size: 0).isNotEmpty,
        'size 0 clamps to 4 and still dissects');
    final small = engine.dissect(player, size: 8);
    check(small.length == 2,
        'size 8 returns 2 records (got ${small.length})');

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
