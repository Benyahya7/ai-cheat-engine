// provider_test.dart — headless checks for v1.8.3 multi-provider support.
// Run from the project root on the laptop:
//   dart tool\provider_test.dart [dllPath]
// Exit code 0 = all checks passed. Uses NO real API key and NO real
// provider: every provider is pointed at a local fake HTTP server via
// AiAgent.testEndpointOverrides, which records each request and answers
// with a canned response in that provider's shape. The custom provider
// is pointed at the same server through its base URL (no override).
// This uses the SAME AiAgent class the Flutter UI uses.
import 'dart:convert';
import 'dart:io';
import 'package:ai_cheat_engine/ai_agent.dart';
import 'package:ai_cheat_engine/memory_engine.dart';

// The exact garbage the user pasted as a key (Unreal/Epic crash log chunk).
const crashLogKey = r'''Assertion failed: IsValid() [File:D:\build\++UE4\Sync\Engine\Source\Runtime\Core\Public\Templates\SharedPointer.h] [Line: 1082] 0x00007ff64fd6cba3 EpicGamesLauncher.exe!UnknownFunction []
0x00007ff64fd6cba3 EpicGamesLauncher.exe!UnknownFunction []
0x00007ff64fd6cba3 EpicGamesLauncher.exe!UnknownFunction []''';

/// One recorded request to the fake server.
class RecordedRequest {
  final String method;
  final String path;
  final Map<String, String> headers;
  final Map<String, dynamic> body;
  RecordedRequest(this.method, this.path, this.headers, this.body);
}

Future<void> main(List<String> args) async {
  final dllPath = args.isNotEmpty
      ? args[0]
      : r'C:\Users\AAA\ai-cheat-engine\windows\memory_engine.dll';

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

  // --- fake provider server -------------------------------------------
  final requests = <RecordedRequest>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = server.port;
  String openAiReply(String who) => jsonEncode({
        'choices': [
          {
            'message': {'content': '{"reply": "hi from $who"}'}
          }
        ]
      });
  server.listen((HttpRequest req) async {
    final raw = await utf8.decoder.bind(req).join();
    Map<String, dynamic> body = {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) body = decoded;
    } catch (_) {}
    final headers = <String, String>{};
    req.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(', ');
    });
    requests.add(RecordedRequest(
        req.method, req.uri.path, headers, body));
    final path = req.uri.path;
    req.response.headers.contentType = ContentType.json;
    if (path == '/cohere/v2/chat') {
      req.response.write(jsonEncode({
        'message': {
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': '{"reply": "hi from cohere"}'},
          ],
        },
      }));
    } else if (path == '/anthropic/v1/messages') {
      req.response.write(jsonEncode({
        'id': 'msg_fake',
        'type': 'message',
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': '{"reply": "hi from anthropic"}'},
        ],
        'model': 'claude-sonnet-4-5',
        'stop_reason': 'end_turn',
      }));
    } else if (path == '/custom/v1/chat/completions') {
      req.response.write(openAiReply('custom'));
    } else if (path == '/custom2/v1/chat/completions') {
      req.response.write(openAiReply('custom2'));
    } else if (path == '/openai/v1/chat/completions') {
      req.response.write(openAiReply('openai'));
    } else if (path == '/deepseek/v1/chat/completions') {
      req.response.write(openAiReply('deepseek'));
    } else if (path == '/gemini/v1beta/openai/chat/completions') {
      req.response.write(openAiReply('gemini'));
    } else if (path == '/groq/openai/v1/chat/completions') {
      req.response.write(openAiReply('groq'));
    } else if (path == '/openrouter/api/v1/chat/completions') {
      req.response.write(openAiReply('openrouter'));
    } else {
      req.response.statusCode = 404;
      req.response.write(jsonEncode({'error': 'unknown path $path'}));
    }
    await req.response.close();
  });
  final base = 'http://127.0.0.1:$port';

  RecordedRequest lastFor(String path) =>
      requests.lastWhere((r) => r.path == path);

  final engine = MemoryEngine(dllPath: dllPath);
  final agent = AiAgent(engine);

  // --- provider registry ------------------------------------------------
  check(AiAgent.providerConfigs.length == 8, '8 providers registered');
  for (final id in [
    'openrouter',
    'cohere',
    'openai',
    'deepseek',
    'gemini',
    'anthropic',
    'groq',
    'custom'
  ]) {
    check(AiAgent.providerConfigs.containsKey(id), 'provider $id exists');
  }
  check(AiAgent.configFor('nope').id == 'openrouter',
      'unknown provider id falls back to OpenRouter');
  check(AiAgent.defaultModelFor('openai') == 'gpt-4o-mini',
      'default OpenAI model is gpt-4o-mini');
  check(AiAgent.defaultModelFor('deepseek') == 'deepseek-chat',
      'default DeepSeek model is deepseek-chat');
  check(AiAgent.defaultModelFor('gemini') == 'gemini-2.5-flash',
      'default Gemini model is gemini-2.5-flash');
  check(AiAgent.defaultModelFor('anthropic') == 'claude-sonnet-4-5',
      'default Anthropic model is claude-sonnet-4-5');
  check(AiAgent.defaultModelFor('groq') == 'llama-3.3-70b-versatile',
      'default Groq model is llama-3.3-70b-versatile');
  check(AiAgent.defaultModelFor('openrouter') ==
      'google/gemma-4-26b-a4b-it:free', 'default OpenRouter model unchanged');
  check(AiAgent.defaultModelFor('cohere') == 'command-a-plus-05-2026',
      'default Cohere model unchanged');
  agent.provider = 'custom';
  agent.customProviderName = 'My Brain';
  check(agent.providerLabel == 'My Brain',
      'custom provider label uses the custom name');
  agent.customProviderName = '';
  check(agent.providerLabel == 'Custom',
      'custom provider label falls back to Custom');
  agent.provider = 'openrouter';

  // --- key validators ----------------------------------------------------
  final goodKeys = {
    'openrouter': 'sk-or-v1-${'a' * 64}',
    'cohere': 'x' * 40,
    'openai': 'sk-${'b' * 48}',
    'deepseek': 'sk-${'c' * 32}',
    'gemini': 'AIza${'d' * 35}',
    'anthropic': 'sk-ant-${'e' * 40}',
    'groq': 'gsk_${'f' * 40}',
    'custom': 'tok_${'g' * 20}',
  };
  for (final entry in goodKeys.entries) {
    final config = AiAgent.configFor(entry.key);
    check(config.isValidKey(entry.value),
        'well-formed fake ${entry.key} key accepted');
    check(!config.isValidKey(AiAgent.sanitizeKey(crashLogKey)),
        'crash log rejected as ${entry.key} key');
  }
  check(!AiAgent.isValidOpenAiKeyFormat('sk-or-v1-${'a' * 64}'),
      'OpenRouter key is not an OpenAI key (sk-or-v1- prefix differs)');
  check(!AiAgent.isValidGeminiKeyFormat('sk-${'a' * 40}'),
      'sk- key is not a Gemini key');
  check(!AiAgent.isValidAnthropicKeyFormat('sk-${'a' * 40}'),
      'plain sk- key is not an Anthropic key');
  check(!AiAgent.isValidGroqKeyFormat('sk-${'a' * 40}'),
      'sk- key is not a Groq key');
  check(!AiAgent.isValidOpenAiKeyFormat('abc'),
      'tiny OpenAI key rejected');
  check(!AiAgent.isValidGeminiKeyFormat('AIza'),
      'bare AIza prefix rejected');

  // --- response parsers (fixtures, no network) --------------------------
  final anthropicSample = {
    'content': [
      {'type': 'text', 'text': '{"reply": "one"}'},
      {'type': 'text', 'text': ' two'},
      {'type': 'tool_use', 'id': 'x', 'name': 't', 'input': {}},
    ],
  };
  check(AiAgent.parseAnthropicContent(anthropicSample) ==
      '{"reply": "one"} two', 'Anthropic content blocks joined, non-text ignored');
  check(AiAgent.parseAnthropicContent({'content': []}) == null,
      'Anthropic parser returns null for empty content');
  check(AiAgent.parseAnthropicContent({'choices': []}) == null,
      'Anthropic parser rejects OpenAI shape');
  final orSegments = {
    'choices': [
      {
        'message': {
          'content': [
            {'type': 'text', 'text': 'a'},
            {'type': 'text', 'text': 'b'},
          ]
        }
      }
    ]
  };
  check(AiAgent.parseOpenRouterContent(orSegments) == 'ab',
      'OpenAI parser joins list-of-segments content');

  // --- custom endpoint building (no network) ----------------------------
  agent.provider = 'custom';
  agent.customBaseUrl = 'https://api.example.com/v1';
  check(agent.customEndpoint() ==
      'https://api.example.com/v1/chat/completions',
      'custom endpoint appends /chat/completions');
  agent.customBaseUrl = 'https://api.example.com/v1/';
  check(agent.customEndpoint() ==
      'https://api.example.com/v1/chat/completions',
      'custom endpoint strips trailing slash');
  agent.customBaseUrl = 'https://api.example.com/v1/chat/completions';
  check(agent.customEndpoint() ==
      'https://api.example.com/v1/chat/completions',
      'custom endpoint keeps a full completions URL as-is');
  agent.customBaseUrl = '';

  // --- live round-trips against the fake server -------------------------
  // Each provider gets a well-formed fake key, its endpoint override,
  // and one run() that must return the fake reply — proving the request
  // shape and the response parser for that provider.
  Future<String> runWithTimeout(String label) async {
    try {
      return await agent
          .run('hello', [], (_) {})
          .timeout(const Duration(seconds: 15));
    } on Object catch (e) {
      failures++;
      stdout.writeln('FAIL: $label threw: $e');
      return '';
    }
  }

  // OpenRouter (override, not the real endpoint)
  AiAgent.testEndpointOverrides['openrouter'] =
      '$base/openrouter/api/v1/chat/completions';
  agent.provider = 'openrouter';
  agent.apiKey = goodKeys['openrouter']!;
  agent.model = AiAgent.defaultModelFor('openrouter');
  var reply = await runWithTimeout('openrouter fake-server round-trip');
  check(reply == 'hi from openrouter',
      'OpenRouter round-trip returns the fake reply');
  var req = lastFor('/openrouter/api/v1/chat/completions');
  check(req.headers['authorization'] == 'Bearer ${goodKeys['openrouter']}',
      'OpenRouter request carries Bearer key');
  check(req.body['model'] == 'google/gemma-4-26b-a4b-it:free',
      'OpenRouter request carries the Gemma model');
  check(req.headers.containsKey('http-referer'),
      'OpenRouter request carries the HTTP-Referer header');

  // Cohere
  AiAgent.testEndpointOverrides['cohere'] = '$base/cohere/v2/chat';
  agent.provider = 'cohere';
  agent.cohereApiKey = goodKeys['cohere']!;
  agent.model = AiAgent.defaultModelFor('cohere');
  reply = await runWithTimeout('cohere fake-server round-trip');
  check(reply == 'hi from cohere', 'Cohere round-trip returns the fake reply');
  req = lastFor('/cohere/v2/chat');
  check(req.headers['authorization'] == 'Bearer ${goodKeys['cohere']}',
      'Cohere request carries Bearer key');
  check(req.body['model'] == 'command-a-plus-05-2026',
      'Cohere request carries its model');

  // OpenAI
  AiAgent.testEndpointOverrides['openai'] = '$base/openai/v1/chat/completions';
  agent.provider = 'openai';
  agent.openAiApiKey = goodKeys['openai']!;
  agent.model = AiAgent.defaultModelFor('openai');
  reply = await runWithTimeout('openai fake-server round-trip');
  check(reply == 'hi from openai', 'OpenAI round-trip returns the fake reply');
  req = lastFor('/openai/v1/chat/completions');
  check(req.headers['authorization'] == 'Bearer ${goodKeys['openai']}',
      'OpenAI request carries Bearer key');
  check(req.body['model'] == 'gpt-4o-mini',
      'OpenAI request carries gpt-4o-mini');
  check((req.body['messages'] as List).length == 2,
      'OpenAI request carries system + user messages');

  // DeepSeek
  AiAgent.testEndpointOverrides['deepseek'] =
      '$base/deepseek/v1/chat/completions';
  agent.provider = 'deepseek';
  agent.deepSeekApiKey = goodKeys['deepseek']!;
  agent.model = AiAgent.defaultModelFor('deepseek');
  reply = await runWithTimeout('deepseek fake-server round-trip');
  check(reply == 'hi from deepseek',
      'DeepSeek round-trip returns the fake reply');
  req = lastFor('/deepseek/v1/chat/completions');
  check(req.body['model'] == 'deepseek-chat',
      'DeepSeek request carries deepseek-chat');

  // Gemini (OpenAI-compatible endpoint)
  AiAgent.testEndpointOverrides['gemini'] =
      '$base/gemini/v1beta/openai/chat/completions';
  agent.provider = 'gemini';
  agent.geminiApiKey = goodKeys['gemini']!;
  agent.model = AiAgent.defaultModelFor('gemini');
  reply = await runWithTimeout('gemini fake-server round-trip');
  check(reply == 'hi from gemini', 'Gemini round-trip returns the fake reply');
  req = lastFor('/gemini/v1beta/openai/chat/completions');
  check(req.headers['authorization'] == 'Bearer ${goodKeys['gemini']}',
      'Gemini request carries Bearer key');
  check(req.body['model'] == 'gemini-2.5-flash',
      'Gemini request carries gemini-2.5-flash');

  // Anthropic (own request shape)
  AiAgent.testEndpointOverrides['anthropic'] =
      '$base/anthropic/v1/messages';
  agent.provider = 'anthropic';
  agent.anthropicApiKey = goodKeys['anthropic']!;
  agent.model = AiAgent.defaultModelFor('anthropic');
  reply = await runWithTimeout('anthropic fake-server round-trip');
  check(reply == 'hi from anthropic',
      'Anthropic round-trip returns the fake reply');
  req = lastFor('/anthropic/v1/messages');
  check(req.headers['x-api-key'] == goodKeys['anthropic'],
      'Anthropic request carries x-api-key (not Bearer)');
  check(!req.headers.containsKey('authorization'),
      'Anthropic request has no Authorization header');
  check(req.headers['anthropic-version'] == '2023-06-01',
      'Anthropic request carries anthropic-version 2023-06-01');
  check(req.body['system'] is String &&
      (req.body['system'] as String).contains('Cheat Engine'),
      'Anthropic request sends the system prompt separately');
  check((req.body['messages'] as List)
          .every((m) => m['role'] != 'system'),
      'Anthropic request messages contain no system role');
  check(req.body['max_tokens'] == 4096,
      'Anthropic request sets max_tokens');
  check(req.body['model'] == 'claude-sonnet-4-5',
      'Anthropic request carries claude-sonnet-4-5');

  // Groq
  AiAgent.testEndpointOverrides['groq'] =
      '$base/groq/openai/v1/chat/completions';
  agent.provider = 'groq';
  agent.groqApiKey = goodKeys['groq']!;
  agent.model = AiAgent.defaultModelFor('groq');
  reply = await runWithTimeout('groq fake-server round-trip');
  check(reply == 'hi from groq', 'Groq round-trip returns the fake reply');
  req = lastFor('/groq/openai/v1/chat/completions');
  check(req.headers['authorization'] == 'Bearer ${goodKeys['groq']}',
      'Groq request carries Bearer key');
  check(req.body['model'] == 'llama-3.3-70b-versatile',
      'Groq request carries llama-3.3-70b-versatile');

  // Custom (no override — the base URL points at the fake server)
  agent.provider = 'custom';
  agent.customProviderName = 'My Brain';
  agent.customBaseUrl = '$base/custom/v1';
  agent.customApiKey = goodKeys['custom']!;
  agent.model = 'my-test-model';
  reply = await runWithTimeout('custom fake-server round-trip');
  check(reply == 'hi from custom', 'Custom round-trip returns the fake reply');
  req = lastFor('/custom/v1/chat/completions');
  check(req.headers['authorization'] == 'Bearer ${goodKeys['custom']}',
      'Custom request carries Bearer key');
  check(req.body['model'] == 'my-test-model',
      'Custom request carries the user-typed model');
  check(agent.providerLabel == 'My Brain',
      'custom label is the custom name during the run');

  // Custom with a full completions URL as the base URL
  agent.customBaseUrl = '$base/custom2/v1/chat/completions';
  reply = await runWithTimeout('custom full-URL round-trip');
  check(reply == 'hi from custom2',
      'Custom accepts a base URL that already ends in /chat/completions');

  // --- garbage keys: friendly message, NO network call -------------------
  for (final id in [
    'openrouter',
    'cohere',
    'openai',
    'deepseek',
    'gemini',
    'anthropic',
    'groq',
    'custom'
  ]) {
    final before = requests.length;
    agent.provider = id;
    agent.customBaseUrl = '$base/custom/v1';
    agent.model = 'my-test-model';
    switch (id) {
      case 'openrouter':
        agent.apiKey = crashLogKey;
      case 'cohere':
        agent.cohereApiKey = crashLogKey;
      case 'openai':
        agent.openAiApiKey = crashLogKey;
      case 'deepseek':
        agent.deepSeekApiKey = crashLogKey;
      case 'gemini':
        agent.geminiApiKey = crashLogKey;
      case 'anthropic':
        agent.anthropicApiKey = crashLogKey;
      case 'groq':
        agent.groqApiKey = crashLogKey;
      case 'custom':
        agent.customApiKey = crashLogKey;
    }
    final badReply = await agent.run('find my health', [], (_) {});
    final config = AiAgent.configFor(id);
    check(badReply == config.invalidMessage,
        'garbage $id key returns its friendly invalid-key message');
    check(clean(badReply), 'garbage $id key reply has no raw exception');
    check(requests.length == before,
        'garbage $id key makes no network call');
  }

  // --- custom guards: base URL and model, no network call ---------------
  agent.provider = 'custom';
  agent.customApiKey = goodKeys['custom']!;
  agent.model = 'my-test-model';
  agent.customBaseUrl = '';
  var before = requests.length;
  reply = await agent.run('hello', [], (_) {});
  check(reply.contains('base URL'), 'custom with no base URL asks for one');
  check(requests.length == before, 'custom with no base URL makes no call');
  agent.customBaseUrl = 'not a url';
  reply = await agent.run('hello', [], (_) {});
  check(reply.contains('base URL'),
      'custom with a junk base URL asks for a real one');
  check(requests.length == before, 'custom with junk base URL makes no call');
  agent.customBaseUrl = '$base/custom/v1';
  agent.model = '';
  reply = await agent.run('hello', [], (_) {});
  check(reply.contains('model name'), 'custom with no model asks for one');
  check(requests.length == before, 'custom with no model makes no call');

  // --- prompt: provider interchangeability -------------------------------
  final spec = AiAgent.toolSpec;
  check(spec.contains('Providers are interchangeable'),
      'prompt says providers are interchangeable');
  check(spec.contains('no markdown fences'),
      'prompt keeps tool JSON strict regardless of provider');

  await server.close(force: true);
  engine.detach();
  if (failures > 0) {
    stdout.writeln('PROVIDER TEST: $failures check(s) FAILED');
    exit(1);
  }
  stdout.writeln('PROVIDER TEST: ALL CHECKS PASSED');
}
