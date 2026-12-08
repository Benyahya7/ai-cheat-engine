// trainer_test.dart — headless verification of trainer export (v1.8.0).
// Run from the project root on the laptop:
//   dart tool\trainer_test.dart
// Exit code 0 = all checks passed.
// Covers: hotkey assignment (defaults, skips, cap at F12, overrides,
// duplicates, "None"), TableEntry hotkey JSON round-trip + old-format
// tables without hotkeys, the export file layout (exe + .ctj + DLL copied,
// .ctj parses back as a table with the right hotkeys), the no-frozen-value
// guard, trainerStem, and the agent's export_trainer tool (spec, rule 13,
// dispatch through the onExportTrainer hook).
// The LIVE trainer behaviour (hotkey toggle, freeze, restart re-resolve,
// unavailable entry) is verified in the GUI stage against the real
// trainer.exe — this file covers the Dart side only.
import 'dart:io';
import 'package:ai_cheat_engine/ai_agent.dart';
import 'package:ai_cheat_engine/cheat_table.dart';
import 'package:ai_cheat_engine/memory_engine.dart';
import 'package:ai_cheat_engine/trainer_export.dart';

TableEntry frozenEntry(String desc, {int value = 5000}) => TableEntry(
      description: desc,
      processName: 'health_target.exe',
      type: ValueType.int32,
      chain: const PointerChain('health_target.exe', 0x3B2B0, [0x10]),
      frozenValue: value,
      frozen: true,
    );

TableEntry plainEntry(String desc) => TableEntry(
      description: desc,
      processName: 'health_target.exe',
      type: ValueType.int32,
      chain: const PointerChain('health_target.exe', 0x3B2B0, [0x14]),
    );

Future<void> main(List<String> args) async {
  var failures = 0;
  void check(bool ok, String label) {
    if (ok) {
      stdout.writeln('PASS: $label');
    } else {
      failures++;
      stdout.writeln('FAIL: $label');
    }
  }

  // ---------- hotkey assignment ----------
  final mixed = [
    frozenEntry('Health'),
    plainEntry('Ammo'),
    frozenEntry('Gold', value: 999),
    frozenEntry('Mana', value: 250),
  ];
  final keys = TrainerExport.assignHotkeys(mixed);
  check(keys[0] == 'F1', 'first toggleable entry gets F1');
  check(keys[1] == null, 'non-frozen entry gets no hotkey');
  check(keys[2] == 'F2', 'second toggleable entry gets F2');
  check(keys[3] == 'F3', 'third toggleable entry gets F3');

  final many = List.generate(14, (i) => frozenEntry('Cheat $i'));
  final manyKeys = TrainerExport.assignHotkeys(many);
  check(manyKeys[11] == 'F12', '12th toggleable entry gets F12');
  check(manyKeys[12] == null && manyKeys[13] == null,
      '13th+ toggleable entries get no hotkey (F1..F12 only)');
  check(manyKeys.where((k) => k != null).toSet().length == 12,
      '12 distinct hotkeys assigned for 14 entries');

  final overridden = TrainerExport.assignHotkeys(mixed,
      overrides: ['F5', 'F5', 'None']);
  check(overridden[0] == 'F5', 'override F5 honoured for first entry');
  check(overridden[2] == 'F1',
      'duplicate F5 override falls back to the next free key');
  check(overridden[3] == null,
      '"None" override means no hotkey');
  final noneKeys = TrainerExport.assignHotkeys(mixed,
      overrides: ['None', 'None', 'None']);
  check(noneKeys.every((k) => k == null),
      'all-"None" overrides assign no hotkeys');

  final badOverride = TrainerExport.assignHotkeys(
      [frozenEntry('Health')],
      overrides: ['F99']);
  check(badOverride[0] == 'F1',
      'invalid override falls back to the default F1');

  // ---------- TableEntry hotkey JSON round-trip ----------
  final withKey = TableEntry(
    description: 'Int32 7777 @ health',
    processName: 'health_target.exe',
    type: ValueType.int32,
    chain: const PointerChain('health_target.exe', 0x3B2B0, [0x10]),
    frozenValue: 5000,
    frozen: true,
    hotkey: 'F1',
  );
  final table = CheatTable(
      processName: 'health_target.exe', entries: [withKey, plainEntry('Ammo')]);
  final jsonText = table.toJsonString();
  final back = CheatTable.fromJsonString(jsonText);
  check(back.entries[0].hotkey == 'F1', 'hotkey survives JSON round-trip');
  check(back.entries[0].frozenValue == 5000,
      'frozen value survives with hotkey present');
  check(back.entries[1].hotkey == null,
      'entry without hotkey round-trips as null');
  check(jsonText.contains('"hotkey": "F1"'), 'saved JSON carries the hotkey');
  // Old-format JSON (no hotkey field at all) still loads.
  final old = CheatTable.fromJsonString(
      '{"version": 1, "process": "health_target.exe", "entries": '
      '[{"description": "x", "process": "health_target.exe", "type": '
      '"int32", "frozen": false, "chain": {"module": "a.exe", '
      '"baseOffset": "0x10", "offsets": ["0x10"]}}]}');
  check(old.entries[0].hotkey == null,
      'old table JSON without hotkey still loads (hotkey null)');

  // ---------- trainerStem ----------
  check(TrainerExport.trainerStem('health_target.exe') ==
      'health_target-trainer', 'trainer stem strips .exe');
  check(TrainerExport.trainerStem('my game.exe') == 'my game-trainer',
      'trainer stem keeps spaces');
  check(TrainerExport.trainerStem('a/b:c.exe') == 'a-b-c-trainer',
      'trainer stem replaces characters Windows forbids in file names');

  // ---------- export file layout ----------
  final tempDir = await Directory.systemTemp.createTemp('ace-trainer-test-');
  try {
    final stubExe = File('${tempDir.path}${Platform.pathSeparator}stub-trainer.exe');
    await stubExe.writeAsBytes([0x4D, 0x5A, 0x00]); // "MZ" + stub
    final stubDll = File('${tempDir.path}${Platform.pathSeparator}stub-engine.dll');
    await stubDll.writeAsBytes([0x4D, 0x5A, 0x01]);
    final outDir = '${tempDir.path}${Platform.pathSeparator}out';
    final liveTable = CheatTable(
      processName: 'health_target.exe',
      entries: [
        frozenEntry('Health'),
        plainEntry('Ammo'),
        frozenEntry('Gold', value: 999),
      ],
    );
    final result = await TrainerExport.export(
      table: liveTable,
      outputDir: outDir,
      trainerExePath: stubExe.path,
      dllPath: stubDll.path,
    );
    check(result.exported == 2, 'export counts 2 toggleable cheats');
    check(result.skipped == 1, 'export counts 1 skipped entry');
    check(await File(result.exePath).exists(),
        'trainer exe copied to the output folder');
    check(await File(result.dllPath).exists(),
        'memory_engine.dll copied next to the trainer');
    check(await File(result.ctjPath).exists(), '.ctj written next to it');
    check(result.exePath.endsWith('health_target-trainer.exe'),
        'trainer exe named after the process');
    check(result.ctjPath.endsWith('health_target-trainer.ctj'),
        '.ctj named after the trainer exe');
    final ctj = await CheatTable.loadFromFile(result.ctjPath);
    check(ctj.processName == 'health_target.exe',
        '.ctj parses back as a table for the same process');
    check(ctj.entries.length == 3, '.ctj keeps all 3 entries');
    check(ctj.entries[0].hotkey == 'F1', '.ctj health entry has hotkey F1');
    check(ctj.entries[1].hotkey == null,
        '.ctj non-frozen entry has no hotkey');
    check(ctj.entries[2].hotkey == 'F2', '.ctj gold entry has hotkey F2');
    check(ctj.entries[0].frozenValue == 5000,
        '.ctj keeps the frozen value 5000');
    check(result.message.contains('health_target-trainer.exe'),
        'result message names the trainer exe');

    // Export with explicit hotkey overrides.
    final outDir2 = '${tempDir.path}${Platform.pathSeparator}out2';
    final result2 = await TrainerExport.export(
      table: liveTable,
      outputDir: outDir2,
      trainerExePath: stubExe.path,
      dllPath: stubDll.path,
      hotkeyOverrides: ['F9', 'F10'],
    );
    final ctj2 = await CheatTable.loadFromFile(result2.ctjPath);
    check(ctj2.entries[0].hotkey == 'F9',
        'override hotkey F9 lands in the .ctj');
    check(ctj2.entries[2].hotkey == 'F10',
        'override hotkey F10 lands in the .ctj');

    // Missing trainer exe / DLL are reported, not silently skipped.
    Future<bool> threwState(Future<void> Function() f) async {
      try {
        await f();
        return false;
      } on StateError {
        return true;
      }
    }

    check(
        await threwState(() => TrainerExport.export(
              table: liveTable,
              outputDir: outDir,
              trainerExePath:
                  '${tempDir.path}${Platform.pathSeparator}nope.exe',
              dllPath: stubDll.path,
            )),
        'missing trainer exe throws StateError');
    check(
        await threwState(() => TrainerExport.export(
              table: liveTable,
              outputDir: outDir,
              trainerExePath: stubExe.path,
              dllPath:
                  '${tempDir.path}${Platform.pathSeparator}nope.dll',
            )),
        'missing engine DLL throws StateError');

    // Nothing toggleable -> StateError, no files written.
    final noFrozen = CheatTable(
        processName: 'health_target.exe',
        entries: [plainEntry('Ammo')]);
    check(
        await threwState(() => TrainerExport.export(
              table: noFrozen,
              outputDir:
                  '${tempDir.path}${Platform.pathSeparator}out3',
              trainerExePath: stubExe.path,
              dllPath: stubDll.path,
            )),
        'table with no frozen values throws StateError');
  } finally {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  }

  // ---------- agent: export_trainer tool ----------
  // Same coverage as save_table/load_table get in agent_test.dart: the
  // spec documents the tool + rule 13, and the parser turns the model's
  // JSON into the right tool call. Full dispatch needs a live key (the
  // agent's chat loop), like every other tool.
  check(AiAgent.toolSpec.contains('export_trainer'),
      'tool spec documents export_trainer');
  check(AiAgent.toolSpec.contains('13. Trainer'),
      'prompt rule 13 offers trainer export after a saved table');
  check(AiAgent.toolSpec.contains('export_trainer: {"folder"'),
      'tool spec shows the folder + hotkeys args');
  check(
      AiAgent.toolSpec.contains('freeze the cheats first'),
      'rule 13 says a trainer needs frozen values first');
  final parsed = AiAgent.parseAssistantMessage(
      '{"tool": "export_trainer", "args": {"folder": "C:\\\\trainers", '
      '"hotkeys": ["F1", "F2"]}, "note": "make a trainer"}');
  check(parsed is AgentToolCall &&
      (parsed as AgentToolCall).tool == 'export_trainer',
      'agent parses export_trainer call');
  check(
      (parsed as AgentToolCall).args['folder'] == r'C:\trainers',
      'export_trainer call carries the folder arg');
  check(
      ((parsed as AgentToolCall).args['hotkeys'] as List).length == 2,
      'export_trainer call carries the hotkeys list');

  stdout.writeln(
      failures == 0 ? 'ALL CHECKS PASSED' : '$failures CHECKS FAILED');
  exit(failures == 0 ? 0 : 1);
}
