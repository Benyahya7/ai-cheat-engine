// engine_detect_test.dart — headless verification of v1.7.0 engine
// detection + Unreal traversal + Unity runtime info.
// Run from the project root on the laptop:
//   dart tool\engine_detect_test.dart [dllPath] [targetExe]
// Exit code 0 = all checks passed.
// The test target carries a SIMULATED Unreal layout (World ->
// GameInstance -> LocalPlayer -> PlayerController -> Pawn, a GWorld
// signature, and a small name table) and can load test runtime DLLs:
//   no args  -> simulated Unreal layout only
//   "unity"  -> + GameAssembly.dll (fake IL2CPP runtime)
//   "mono"   -> + mono.dll (fake Mono runtime)
// Real-game verification is NOT claimed here: no real UE game or Unity
// game is installed on the laptop (checked separately — see build log).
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
      '{"tool": "detect_engine", "args": {}}');
  check(p1 is AgentToolCall && (p1 as AgentToolCall).tool == 'detect_engine',
      'agent parses detect_engine tool call');
  final p2 = AiAgent.parseAssistantMessage(
      '{"tool": "ue_find_player", "args": {}}');
  check(p2 is AgentToolCall &&
      (p2 as AgentToolCall).tool == 'ue_find_player',
      'agent parses ue_find_player tool call');
  final p3 = AiAgent.parseAssistantMessage(
      '{"tool": "unity_info", "args": {}}');
  check(p3 is AgentToolCall && (p3 as AgentToolCall).tool == 'unity_info',
      'agent parses unity_info tool call');
  check(AiAgent.toolSpec.contains('detect_engine'),
      'tool spec documents detect_engine');
  check(AiAgent.toolSpec.contains('ue_find_player'),
      'tool spec documents ue_find_player');
  check(AiAgent.toolSpec.contains('unity_info'),
      'tool spec documents unity_info');

  final engine = MemoryEngine(dllPath: dllPath);

  // ---------- error paths without an attached process ----------
  var threw = false;
  try {
    engine.detectEngine();
  } on StateError {
    threw = true;
  }
  check(threw, 'detect_engine without attach throws StateError');
  threw = false;
  try {
    engine.ueFindPlayer();
  } on StateError {
    threw = true;
  }
  check(threw, 'ue_find_player without attach throws StateError');
  threw = false;
  try {
    engine.unityInfo();
  } on StateError {
    threw = true;
  }
  check(threw, 'unity_info without attach throws StateError');

  // ---------- helper: launch the target in a mode, wait for its prints --
  Future<({Process proc, List<String> lines})> launch(
      List<String> modeArgs, List<String> waitKeys) async {
    final proc = await Process.start(targetExe, modeArgs);
    final lines = <String>[];
    proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(lines.add);
    for (var i = 0; i < 100; i++) {
      await Future.delayed(const Duration(milliseconds: 100));
      if (waitKeys.every((k) => lines.any((l) => l.contains(k)))) break;
    }
    return (proc: proc, lines: lines);
  }

  int addrOf(List<String> lines, String key) {
    final line = lines.firstWhere((l) => l.contains(key), orElse: () => '');
    // The key already ends with '=' (e.g. 'PAWN='), so no extra '=' here.
    final m = RegExp('$key(0x[0-9A-Fa-f]+)').firstMatch(line);
    if (m == null) throw StateError('no $key in target output');
    return int.parse(m.group(1)!.substring(2), radix: 16);
  }

  Future<void> stopProc(Process proc) async {
    try {
      proc.stdin.writeln('quit');
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 500));
    proc.kill();
  }

  // ---------- mode 1: simulated Unreal layout ----------
  final ue = await launch([], ['UEWORLD=', 'PAWN=', 'PLAYER=']);
  try {
    final pawn = addrOf(ue.lines, 'PAWN=');
    final world = addrOf(ue.lines, 'UEWORLD=');
    final controller = addrOf(ue.lines, 'CONTROLLER=');
    final localPlayer = addrOf(ue.lines, 'LOCALPLAYER=');
    final gameInstance = addrOf(ue.lines, 'GAMEINSTANCE=');
    final player = addrOf(ue.lines, 'PLAYER=');
    stdout.writeln('INFO: UEWORLD=0x${world.toRadixString(16).toUpperCase()} '
        'PAWN=0x${pawn.toRadixString(16).toUpperCase()} '
        'PLAYER=0x${player.toRadixString(16).toUpperCase()}');

    check(engine.attach(ue.proc.pid), 'attach to health_target (Unreal)');

    final det = engine.detectEngine();
    check(det.kind == EngineKind.unreal,
        'detect_engine reports Unreal on the simulated layout '
        '(got ${det.kind.label})');
    check(det.moduleName.toLowerCase().endsWith('health_target.exe'),
        'detect_engine module is the game exe (got ${det.moduleName})');
    check(det.moduleBase != 0, 'detect_engine module base is non-zero');

    final foundPawn = engine.ueFindPlayer();
    check(foundPawn == pawn,
        'ue_find_player returns the exact known pawn address '
        '(got ${foundPawn == null ? 'null' : '0x${foundPawn.toRadixString(16).toUpperCase()}'}'
        ', want 0x${pawn.toRadixString(16).toUpperCase()})');

    check(engine.ueObjectName(pawn) == 'SimPawn',
        'ue_object_name(pawn) is "SimPawn" '
        '(got "${engine.ueObjectName(pawn)}")');
    check(engine.ueObjectName(world) == 'SimWorld',
        'ue_object_name(world) is "SimWorld"');
    check(engine.ueObjectName(controller) == 'SimPlayerController',
        'ue_object_name(controller) is "SimPlayerController"');
    check(engine.ueObjectName(localPlayer) == 'SimLocalPlayer',
        'ue_object_name(localPlayer) is "SimLocalPlayer"');
    check(engine.ueObjectName(gameInstance) == 'SimGameInstance',
        'ue_object_name(gameInstance) is "SimGameInstance"');

    check(engine.ueObjectName(0x10) == null,
        'ue_object_name of an unreadable address is null');

    check(engine.unityInfo() == null,
        'unity_info is null for the non-Unity target');

    // Cross-check: health lives at pawn+0x38 (embedded Player +0x10).
    final fields = engine.dissect(pawn, size: 256);
    final healthField =
        fields.firstWhere((f) => f.offset == 0x38, orElse: () => throw StateError('no +0x38 field'));
    final liveHealth = engine.readInt32(player + 0x10);
    check(healthField.intValue == liveHealth,
        'dissect of the pawn shows health at +0x38 ($liveHealth)');
    check(engine.readInt32(pawn + 0x38) == liveHealth,
        'readInt32(pawn+0x38) is the live health ($liveHealth)');

    engine.detach();
  } finally {
    engine.detach();
    await stopProc(ue.proc);
  }

  // ---------- mode 2: Unity IL2CPP (test GameAssembly.dll) ----------
  final il = await launch(['unity'], ['UNITY=', 'PLAYER=']);
  try {
    check(engine.attach(il.proc.pid), 'attach to health_target (unity)');
    final det = engine.detectEngine();
    check(det.kind == EngineKind.unityIl2cpp,
        'detect_engine reports Unity IL2CPP with GameAssembly.dll loaded '
        '(got ${det.kind.label})');
    check(det.moduleName.toLowerCase() == 'gameassembly.dll',
        'detect_engine module is GameAssembly.dll '
        '(got ${det.moduleName})');
    final info = engine.unityInfo();
    check(info != null, 'unity_info returns info for the IL2CPP target');
    if (info != null) {
      check(info.kind == EngineKind.unityIl2cpp,
          'unity_info kind is IL2CPP (got ${info.kind.label})');
      check(info.moduleBase == det.moduleBase,
          'unity_info module base matches detect_engine');
      for (final fn in [
        'il2cpp_init',
        'il2cpp_domain_get',
        'il2cpp_class_from_name',
        'il2cpp_field_get_value',
        'il2cpp_string_new',
        'il2cpp_thread_attach',
      ]) {
        check(info.functions.contains(fn),
            'unity_info lists exported $fn');
      }
      stdout.writeln(
          'INFO: IL2CPP exports (${info.functions.length}): ${info.functions.join(', ')}');
    }
    // The simulated Unreal chain is still present in unity mode, and
    // detection priority (Unity first) keeps the two modes deterministic.
    final pawn = addrOf(il.lines, 'PAWN=');
    check(engine.ueFindPlayer() == pawn,
        'ue_find_player still resolves the pawn in unity mode');
    engine.detach();
  } finally {
    engine.detach();
    await stopProc(il.proc);
  }

  // ---------- mode 3: Unity Mono (test mono.dll) ----------
  final mo = await launch(['mono'], ['UNITY=', 'PLAYER=']);
  try {
    check(engine.attach(mo.proc.pid), 'attach to health_target (mono)');
    final det = engine.detectEngine();
    check(det.kind == EngineKind.unityMono,
        'detect_engine reports Unity Mono with mono.dll loaded '
        '(got ${det.kind.label})');
    check(det.moduleName.toLowerCase() == 'mono.dll',
        'detect_engine module is mono.dll (got ${det.moduleName})');
    final info = engine.unityInfo();
    check(info != null, 'unity_info returns info for the Mono target');
    if (info != null) {
      check(info.kind == EngineKind.unityMono,
          'unity_info kind is Mono (got ${info.kind.label})');
      for (final fn in [
        'mono_jit_init',
        'mono_domain_get',
        'mono_class_from_name',
        'mono_field_get_value',
        'mono_string_new',
        'mono_thread_attach',
      ]) {
        check(info.functions.contains(fn),
            'unity_info lists exported $fn');
      }
      stdout.writeln(
          'INFO: Mono exports (${info.functions.length}): ${info.functions.join(', ')}');
    }
    engine.detach();
  } finally {
    engine.detach();
    await stopProc(mo.proc);
  }

  stdout.writeln(
      failures == 0 ? 'ALL CHECKS PASSED' : '$failures CHECKS FAILED');
  exit(failures == 0 ? 0 : 1);
}
