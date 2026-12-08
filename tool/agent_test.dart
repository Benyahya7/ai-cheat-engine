// agent_test.dart — headless checks for the v1.0.1 agent fixes.
// Run from the project root on the laptop:
//   dart tool\agent_test.dart [dllPath] [targetExe]
// Exit code 0 = all checks passed. Uses NO real API key.
// The two fake-key tests each make ONE real HTTPS call (OpenRouter / Cohere)
// with a fake key and expect a clean 401 (or an offline message).
// This uses the SAME AiAgent class the Flutter UI uses.
import 'dart:io';
import 'package:ai_cheat_engine/ai_agent.dart';
import 'package:ai_cheat_engine/memory_engine.dart';

// The exact garbage the user pasted as a key (Unreal/Epic crash log chunk).
const crashLogKey = r'''Assertion failed: IsValid() [File:D:\build\++UE4\Sync\Engine\Source\Runtime\Core\Public\Templates\SharedPointer.h] [Line: 1082] 0x00007ff64fd6cba3 EpicGamesLauncher.exe!UnknownFunction []
0x00007ff64fd6cba3 EpicGamesLauncher.exe!UnknownFunction []
0x00007ff64fd6cba3 EpicGamesLauncher.exe!UnknownFunction []''';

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

  bool clean(String s) =>
      !s.contains('FormatException') &&
      !s.contains('HttpException') &&
      !s.contains('Stack Trace') &&
      !s.contains('Assertion failed') &&
      !s.contains('EpicGamesLauncher') &&
      !s.contains('SharedPointer') &&
      s.length < 250;

  // --- key sanitize + validate, OpenRouter (no network) ---
  final sanitized = AiAgent.sanitizeKey(crashLogKey);
  check(!sanitized.contains(RegExp(r'\s')),
      'sanitize strips all whitespace/newlines from crash log');
  check(!AiAgent.isValidKeyFormat(sanitized),
      'crash log is not a valid OpenRouter key format');
  check(!AiAgent.isValidKeyFormat('sk-or-v1-abc'),
      'short OpenRouter key rejected');
  check(!AiAgent.isValidKeyFormat('sk-or-v1-'),
      'bare sk-or-v1- prefix rejected');
  final fakeOrKey = 'sk-or-v1-${'a' * 64}';
  check(AiAgent.isValidKeyFormat(fakeOrKey),
      'well-formed fake OpenRouter key accepted as format');
  check(AiAgent.sanitizeKey('  sk-or-v1-abc123  \n\t') == 'sk-or-v1-abc123',
      'sanitize trims surrounding whitespace');

  // --- Cohere key validation (no network) ---
  check(!AiAgent.isValidCohereKeyFormat('abc'),
      'tiny Cohere key rejected');
  check(!AiAgent.isValidCohereKeyFormat(''),
      'empty Cohere key rejected');
  check(AiAgent.isValidCohereKeyFormat('x' * 40),
      '40-char Cohere-style key accepted');

  // --- defaults: provider + models ---
  final engine = MemoryEngine(dllPath: dllPath);
  final agent = AiAgent(engine);
  check(agent.provider == 'openrouter', 'default provider is OpenRouter');
  check(agent.providerLabel == 'OpenRouter', 'provider label OpenRouter');
  check(agent.model == 'google/gemma-4-26b-a4b-it:free',
      'default OpenRouter model is Gemma free');
  check(AiAgent.defaultModelFor('openrouter') ==
      'google/gemma-4-26b-a4b-it:free', 'defaultModelFor openrouter');
  check(AiAgent.defaultModelFor('cohere') == 'command-a-plus-05-2026',
      'defaultModelFor cohere is command-a-plus-05-2026');
  agent.provider = 'cohere';
  agent.model = AiAgent.defaultModelFor('cohere');
  check(agent.providerLabel == 'Cohere', 'provider label Cohere');
  check(agent.model == 'command-a-plus-05-2026',
      'Cohere model can be set to flagship');
  agent.provider = 'openrouter';
  agent.model = AiAgent.defaultModelFor('openrouter');

  // --- prompt describes the find -> attach -> scan loop, in order ---
  final spec = AiAgent.toolSpec;
  check(spec.contains('find_process'), 'prompt lists find_process tool');
  check(spec.contains('attach'), 'prompt lists attach tool');
  check(spec.indexOf('find_process') < spec.indexOf('attach:') &&
      spec.indexOf('attach:') < spec.indexOf('first_scan:'),
      'prompt orders find -> attach -> scan');
  check(spec.contains('FIND the game -> ATTACH to it -> SCAN'),
      'prompt states the full loop in order');
  check(spec.contains("what's your health right now?"),
      'prompt tells agent to ask for the current number when needed');
  check(spec.contains('ready to freeze or edit'),
      'prompt ends the loop by reporting address + value');

  // --- find_process matching (no network) ---
  final fakeProcs = [
    const ProcessInfo(1111, 'eldenring.exe'),
    const ProcessInfo(2222, 'steamwebhelper.exe'),
    const ProcessInfo(3333, 'notepad.exe'),
  ];
  final found = AiAgent.matchProcesses(fakeProcs, 'elden');
  check(found.length == 1 && found.first.pid == 1111,
      'matchProcesses finds eldenring by substring "elden"');
  check(AiAgent.matchProcesses(fakeProcs, 'ELDEN').length == 1,
      'matchProcesses is case-insensitive');
  check(AiAgent.matchProcesses(fakeProcs, 'steamwebhelper').length == 1,
      'matchProcesses works without .exe in the query');
  check(AiAgent.matchProcesses(fakeProcs, 'minecraft').isEmpty,
      'matchProcesses returns empty when nothing matches');
  check(AiAgent.matchProcesses(fakeProcs, '').isEmpty,
      'matchProcesses returns empty for empty query');

  // --- pointer scan tools in the spec ---
  check(spec.contains('pointer_scan'), 'prompt lists pointer_scan tool');
  check(spec.contains('read_pointer_chain'),
      'prompt lists read_pointer_chain tool');
  check(spec.contains('survives a game restart'),
      'prompt says pointer scan makes the address survive a restart');
  final pPtr = AiAgent.parseAssistantMessage(
      '{"tool": "pointer_scan", "args": {"address": "0x1A2B3C"}}');
  check(pPtr is AgentToolCall &&
      (pPtr as AgentToolCall).tool == 'pointer_scan',
      'agent parses pointer_scan call');
  final pChain = AiAgent.parseAssistantMessage(
      '{"tool": "read_pointer_chain", "args": {"module": "game.exe", "baseOffset": "0x1234", "offsets": ["0x10", "0x28"]}}');
  check(pChain is AgentToolCall &&
      (pChain as AgentToolCall).tool == 'read_pointer_chain' &&
      ((pChain as AgentToolCall).args['offsets'] as List).length == 2,
      'agent parses read_pointer_chain call with offsets list');
  check(
      const PointerChain('game.exe', 0x1234, [0x10, 0x28]).display ==
          'game.exe+0x1234 -> +0x10 -> +0x28',
      'PointerChain display formats module+offset -> offsets');
  check(
      const PointerChain('game.exe', 0x1234, [0x10]) ==
          const PointerChain('game.exe', 0x1234, [0x10]),
      'PointerChain equality works');

  // --- response parsing (no network) ---
  final orSample = {
    'choices': [
      {
        'message': {'content': '{"reply": "hi"}'}
      }
    ]
  };
  check(AiAgent.parseOpenRouterContent(orSample) == '{"reply": "hi"}',
      'OpenRouter response shape parsed');
  final cohereSample = {
    'message': {
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': '{"reply": "hi"}'},
      ],
    },
  };
  check(AiAgent.parseCohereContent(cohereSample) == '{"reply": "hi"}',
      'Cohere v2 response shape parsed');
  check(AiAgent.parseCohereContent({'choices': []}) == null,
      'Cohere parser rejects OpenAI shape (proves shapes differ)');

  // --- cheat table tools in the spec ---
  check(spec.contains('save_table'), 'prompt lists save_table tool');
  check(spec.contains('load_table'), 'prompt lists load_table tool');
  check(spec.contains('offer to save a table'),
      'prompt tells agent to offer saving a table');
  final pSave = AiAgent.parseAssistantMessage(
      '{"tool": "save_table", "args": {"filename": "health-table.json"}}');
  check(pSave is AgentToolCall &&
      (pSave as AgentToolCall).tool == 'save_table',
      'agent parses save_table call');
  final pLoad = AiAgent.parseAssistantMessage(
      '{"tool": "load_table", "args": {"filename": "health-table.json"}}');
  check(pLoad is AgentToolCall &&
      (pLoad as AgentToolCall).tool == 'load_table',
      'agent parses load_table call');

  // --- live find against a real process (no network) ---
  Process? target;
  try {
    target = await Process.start(targetExe, []);
    await Future<void>.delayed(const Duration(seconds: 1));
    final live = AiAgent.matchProcesses(
        engine.listProcesses(), 'health_target');
    check(live.isNotEmpty, 'live find_process matches health_target.exe');
    check(live.any((p) => p.pid == target!.pid),
        'live find returns the spawned target pid');
  } catch (e) {
    failures++;
    stdout.writeln('FAIL: live find_process test threw: $e');
  } finally {
    target?.kill();
  }

  // --- garbage key: friendly message, no exception, no network ---
  agent.provider = 'openrouter';
  agent.apiKey = crashLogKey;
  final badKeyReply =
      await agent.run('find my health', [], (_) {});
  check(badKeyReply == AiAgent.invalidKeyMessage,
      'garbage key returns the friendly invalid-key message');
  check(clean(badKeyReply),
      'garbage-key reply has no raw exception/stack trace');

  // --- garbage key on Cohere: same friendly style, no network ---
  agent.provider = 'cohere';
  agent.cohereApiKey = crashLogKey;
  final badCohereReply =
      await agent.run('find my health', [], (_) {});
  check(badCohereReply == AiAgent.invalidCohereKeyMessage,
      'garbage Cohere key returns the friendly invalid-key message');
  check(clean(badCohereReply),
      'garbage Cohere-key reply has no raw exception/stack trace');

  // --- well-formed fake OpenRouter key: clean 401, no crash ---
  agent.provider = 'openrouter';
  agent.apiKey = fakeOrKey;
  final fakeOrReply = await agent.run('find my health', [], (_) {});
  stdout.writeln('INFO: fake OpenRouter-key reply was: $fakeOrReply');
  check(
      (fakeOrReply.contains('401') &&
              fakeOrReply.contains('rejected') &&
              clean(fakeOrReply)) ||
          fakeOrReply.contains('Could not reach OpenRouter'),
      'fake OpenRouter key fails cleanly (401 or offline), no raw exception');

  // --- well-formed fake Cohere key: clean 401, no crash ---
  agent.provider = 'cohere';
  agent.cohereApiKey = 'x' * 40;
  final fakeCohereReply =
      await agent.run('find my health', [], (_) {});
  stdout.writeln('INFO: fake Cohere-key reply was: $fakeCohereReply');
  check(
      (fakeCohereReply.contains('401') &&
              fakeCohereReply.contains('Cohere') &&
              clean(fakeCohereReply)) ||
          fakeCohereReply.contains('Could not reach Cohere'),
      'fake Cohere key fails cleanly (401 or offline), no raw exception');

  engine.detach();
  if (failures > 0) {
    stdout.writeln('AGENT TEST: $failures check(s) FAILED');
    exit(1);
  }
  stdout.writeln('AGENT TEST: ALL CHECKS PASSED');
}
