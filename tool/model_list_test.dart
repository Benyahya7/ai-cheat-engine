// model_list_test.dart — headless checks for v1.8.5 model lists.
// Run from the project root on the laptop:
//   dart tool\model_list_test.dart [dllPath]
// Exit code 0 = all checks passed. Uses NO real API key and NO real
// provider: every provider is pointed at a local fake HTTP server via
// AiAgent.testModelsEndpointOverrides, which records each request and
// answers with a canned models list in that provider's shape. The
// custom provider is pointed at the same server through its base URL.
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
  RecordedRequest(this.method, this.path, this.headers);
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

  bool shortAndClean(String s) =>
      !s.contains('FormatException') &&
      !s.contains('HttpException') &&
      !s.contains('Stack Trace') &&
      !s.contains('Assertion failed') &&
      !s.contains('EpicGamesLauncher') &&
      s.length < 250;

  // The UI strips the exception-type prefix before showing a message,
  // so the test checks the same stripped text the user would see.
  String stripEx(String s) => s
      .replaceFirst('Exception: ', '')
      .replaceFirst('HttpException: ', '');

  // --- fake models server ---------------------------------------------
  final requests = <RecordedRequest>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = server.port;
  String openAiModels(List<String> ids) => jsonEncode({
        'object': 'list',
        'data': ids.map((id) => {'id': id, 'object': 'model'}).toList(),
      });
  server.listen((HttpRequest req) async {
    final headers = <String, String>{};
    req.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(', ');
    });
    requests.add(RecordedRequest(req.method, req.uri.path, headers));
    final path = req.uri.path;
    req.response.headers.contentType = ContentType.json;
    if (path == '/openai/v1/models') {
      req.response.write(openAiModels([
        'gpt-4o',
        'gpt-4o-mini',
        'text-embedding-3-small',
        'tts-1',
      ]));
    } else if (path == '/deepseek/v1/models') {
      req.response.write(openAiModels(['deepseek-chat', 'deepseek-reasoner']));
    } else if (path == '/anthropic/v1/models') {
      req.response.write(jsonEncode({
        'data': [
          {'id': 'claude-opus-4-1', 'type': 'model'},
          {'id': 'claude-sonnet-4-5', 'type': 'model'},
        ],
      }));
    } else if (path == '/cohere/v1/models') {
      req.response.write(jsonEncode({
        'models': [
          {
            'name': 'command-a-plus-05-2026',
            'endpoints': ['chat'],
          },
          {
            'name': 'embed-english-v3.0',
            'endpoints': ['embed'],
          },
          {
            'name': 'command-r-plus',
            'endpoints': ['chat'],
          },
        ],
      }));
    } else if (path == '/groq/openai/v1/models') {
      req.response.write(openAiModels(
          ['llama-3.3-70b-versatile', 'whisper-large-v3']));
    } else if (path == '/gemini/v1beta/openai/models') {
      req.response.write(openAiModels(
          ['gemini-2.5-pro', 'gemini-2.5-flash', 'text-embedding-004']));
    } else if (path == '/openrouter/api/v1/models') {
      req.response.write(openAiModels([
        'google/gemma-4-26b-a4b-it:free',
        'deepseek/deepseek-chat',
        'openai/gpt-4o',
      ]));
    } else if (path == '/custom/v1/models') {
      req.response.write(
          openAiModels(['my-test-model-1', 'my-test-model-2']));
    } else if (path == '/bad/v1/models') {
      req.response.statusCode = 401;
      req.response.write(jsonEncode({
        'error': {'message': 'Incorrect API key provided: fake-key-123'}
      }));
    } else if (path == '/empty/v1/models') {
      req.response.write(jsonEncode({'data': []}));
    } else if (path == '/badjson/v1/models') {
      req.response.write('{not json');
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

  // --- models endpoint URLs (no network) -------------------------------
  final agentProbe = AiAgent(engine);
  check(agentProbe.modelsEndpointFor('openai') ==
      'https://api.openai.com/v1/models', 'OpenAI models URL is /v1/models');
  check(agentProbe.modelsEndpointFor('deepseek') ==
      'https://api.deepseek.com/v1/models',
      'DeepSeek models URL is /v1/models');
  check(agentProbe.modelsEndpointFor('groq') ==
      'https://api.groq.com/openai/v1/models',
      'Groq models URL is /openai/v1/models');
  check(agentProbe.modelsEndpointFor('gemini') ==
      'https://generativelanguage.googleapis.com/v1beta/openai/models',
      'Gemini models URL is the OpenAI-compatible /models');
  check(agentProbe.modelsEndpointFor('openrouter') ==
      'https://openrouter.ai/api/v1/models',
      'OpenRouter models URL is /api/v1/models');
  check(agentProbe.modelsEndpointFor('cohere') ==
      'https://api.cohere.com/v1/models',
      'Cohere models URL is /v1/models (not /v2)');
  check(agentProbe.modelsEndpointFor('anthropic') ==
      'https://api.anthropic.com/v1/models',
      'Anthropic models URL is /v1/models');
  check(agentProbe.modelsEndpointFor('custom',
          customBase: 'https://api.example.com/v1') ==
      'https://api.example.com/v1/models',
      'custom models URL appends /models');
  check(agentProbe.modelsEndpointFor('custom',
          customBase: 'https://api.example.com/v1/') ==
      'https://api.example.com/v1/models',
      'custom models URL strips a trailing slash');
  check(agentProbe.modelsEndpointFor('custom',
          customBase: 'https://api.example.com/v1/chat/completions') ==
      'https://api.example.com/v1/models',
      'custom models URL strips a /chat/completions suffix');

  // --- parseModelIds fixtures (no network) ------------------------------
  check(
      AiAgent.parseModelIds({
            'data': [
              {'id': 'gpt-4o'},
              {'id': 'gpt-4o-mini'},
              {'id': 'text-embedding-3-small'},
            ]
          }, defaultModel: 'gpt-4o-mini')
          .join(',') ==
          'gpt-4o-mini,gpt-4o,text-embedding-3-small',
      'OpenAI fixture: default first, chat alphabetical, embedding last');
  check(
      AiAgent.parseModelIds({
            'data': [
              {'id': 'claude-opus-4-1', 'type': 'model'},
              {'id': 'claude-sonnet-4-5', 'type': 'model'},
            ]
          }, defaultModel: 'claude-sonnet-4-5')
          .join(',') ==
          'claude-sonnet-4-5,claude-opus-4-1',
      'Anthropic fixture: default first, rest alphabetical');
  check(
      AiAgent.parseModelIds({
            'models': [
              {'name': 'command-a-plus-05-2026', 'endpoints': ['chat']},
              {'name': 'embed-english-v3.0', 'endpoints': ['embed']},
              {'name': 'command-r-plus', 'endpoints': ['chat']},
            ]
          }, defaultModel: 'command-a-plus-05-2026')
          .join(',') ==
          'command-a-plus-05-2026,command-r-plus,embed-english-v3.0',
      'Cohere fixture: default first, chat before embed');
  check(AiAgent.parseModelIds({'data': []}).isEmpty,
      'empty data parses to an empty list');
  check(AiAgent.parseModelIds({'nothing': true}).isEmpty,
      'unknown shape parses to an empty list');
  check(AiAgent.parseModelIds(null).isEmpty,
      'null parses to an empty list');
  check(
      AiAgent.parseModelIds({
            'data': [
              {'id': 'b-model'},
              {'id': 'a-model'},
              {'id': 'a-model'},
            ]
          }).join(',') ==
          'a-model,b-model',
      'duplicate ids are dropped');

  // --- fetch against the fake server ------------------------------------
  Future<List<String>> fetchWithTimeout(String label) async {
    try {
      return await agent.fetchModels().timeout(const Duration(seconds: 15));
    } on Object catch (e) {
      failures++;
      stdout.writeln('FAIL: $label threw: $e');
      return [];
    }
  }

  Future<List<String>> fetchForWithTimeout(String label) async {
    try {
      return await agent
          .fetchModelsFor(agent.provider, agent.activeKey,
              customBaseUrl: agent.customBaseUrl)
          .timeout(const Duration(seconds: 15));
    } on Object catch (e) {
      failures++;
      stdout.writeln('FAIL: $label threw: $e');
      return [];
    }
  }

  // OpenAI
  AiAgent.testModelsEndpointOverrides['openai'] = '$base/openai/v1/models';
  agent.provider = 'openai';
  agent.openAiApiKey = goodKeys['openai']!;
  var models = await fetchWithTimeout('openai models fetch');
  check(models.join(',') ==
      'gpt-4o-mini,gpt-4o,text-embedding-3-small,tts-1',
      'OpenAI fetch: default first, chat, then embedding/TTS last');
  var req = lastFor('/openai/v1/models');
  check(req.method == 'GET', 'OpenAI models request is a GET');
  check(req.headers['authorization'] == 'Bearer ${goodKeys['openai']}',
      'OpenAI models request carries Bearer key');

  // DeepSeek
  AiAgent.testModelsEndpointOverrides['deepseek'] =
      '$base/deepseek/v1/models';
  agent.provider = 'deepseek';
  agent.deepSeekApiKey = goodKeys['deepseek']!;
  models = await fetchWithTimeout('deepseek models fetch');
  check(models.join(',') == 'deepseek-chat,deepseek-reasoner',
      'DeepSeek fetch lists deepseek-chat first, then reasoner');

  // Anthropic (own headers)
  AiAgent.testModelsEndpointOverrides['anthropic'] =
      '$base/anthropic/v1/models';
  agent.provider = 'anthropic';
  agent.anthropicApiKey = goodKeys['anthropic']!;
  models = await fetchWithTimeout('anthropic models fetch');
  check(models.join(',') == 'claude-sonnet-4-5,claude-opus-4-1',
      'Anthropic fetch lists sonnet first, then opus');
  req = lastFor('/anthropic/v1/models');
  check(req.method == 'GET', 'Anthropic models request is a GET');
  check(req.headers['x-api-key'] == goodKeys['anthropic'],
      'Anthropic models request carries x-api-key (not Bearer)');
  check(!req.headers.containsKey('authorization'),
      'Anthropic models request has no Authorization header');
  check(req.headers['anthropic-version'] == '2023-06-01',
      'Anthropic models request carries anthropic-version 2023-06-01');

  // Cohere
  AiAgent.testModelsEndpointOverrides['cohere'] = '$base/cohere/v1/models';
  agent.provider = 'cohere';
  agent.cohereApiKey = goodKeys['cohere']!;
  models = await fetchWithTimeout('cohere models fetch');
  check(models.join(',') ==
      'command-a-plus-05-2026,command-r-plus,embed-english-v3.0',
      'Cohere fetch: chat models first, embed last');
  req = lastFor('/cohere/v1/models');
  check(req.headers['authorization'] == 'Bearer ${goodKeys['cohere']}',
      'Cohere models request carries Bearer key');

  // Groq
  AiAgent.testModelsEndpointOverrides['groq'] = '$base/groq/openai/v1/models';
  agent.provider = 'groq';
  agent.groqApiKey = goodKeys['groq']!;
  models = await fetchWithTimeout('groq models fetch');
  check(models.join(',') == 'llama-3.3-70b-versatile,whisper-large-v3',
      'Groq fetch lists the chat model first, whisper last');

  // Gemini (OpenAI-compatible endpoint)
  AiAgent.testModelsEndpointOverrides['gemini'] =
      '$base/gemini/v1beta/openai/models';
  agent.provider = 'gemini';
  agent.geminiApiKey = goodKeys['gemini']!;
  models = await fetchWithTimeout('gemini models fetch');
  check(models.join(',') ==
      'gemini-2.5-flash,gemini-2.5-pro,text-embedding-004',
      'Gemini fetch lists flash first, then pro, embedding last');

  // OpenRouter
  AiAgent.testModelsEndpointOverrides['openrouter'] =
      '$base/openrouter/api/v1/models';
  agent.provider = 'openrouter';
  agent.apiKey = goodKeys['openrouter']!;
  models = await fetchWithTimeout('openrouter models fetch');
  check(models.join(',') ==
      'google/gemma-4-26b-a4b-it:free,deepseek/deepseek-chat,openai/gpt-4o',
      'OpenRouter fetch lists the Gemma default first, then alphabetical');

  // Custom (no override — the base URL points at the fake server)
  agent.provider = 'custom';
  agent.customBaseUrl = '$base/custom/v1';
  agent.customApiKey = goodKeys['custom']!;
  models = await fetchForWithTimeout('custom models fetch');
  check(models.join(',') == 'my-test-model-1,my-test-model-2',
      'Custom fetch lists the models from its own base URL');
  req = lastFor('/custom/v1/models');
  check(req.method == 'GET', 'Custom models request is a GET');
  check(req.headers['authorization'] == 'Bearer ${goodKeys['custom']}',
      'Custom models request carries Bearer key');

  // --- failures: friendly message, manual entry still possible ----------
  // 401 from the provider.
  AiAgent.testModelsEndpointOverrides['openai'] = '$base/bad/v1/models';
  agent.provider = 'openai';
  agent.openAiApiKey = goodKeys['openai']!;
  String msg = '';
  try {
    await agent.fetchModels().timeout(const Duration(seconds: 15));
    failures++;
    stdout.writeln('FAIL: 401 fetch should have thrown');
  } on Object catch (e) {
    msg = e.toString();
  }
  check(msg.contains('401'), '401 lists a friendly 401 message');
  check(shortAndClean(stripEx(msg)),
      '401 message is short and has no raw body');
  check(!msg.contains('fake-key-123'),
      '401 message does not leak the fake error body');

  // Empty list.
  AiAgent.testModelsEndpointOverrides['openai'] = '$base/empty/v1/models';
  try {
    await agent.fetchModels().timeout(const Duration(seconds: 15));
    failures++;
    stdout.writeln('FAIL: empty-list fetch should have thrown');
  } on Object catch (e) {
    msg = e.toString();
  }
  check(msg.contains('no models'), 'empty list says no models came back');
  check(shortAndClean(msg), 'empty-list message is short and clean');

  // Unparseable body.
  AiAgent.testModelsEndpointOverrides['openai'] = '$base/badjson/v1/models';
  try {
    await agent.fetchModels().timeout(const Duration(seconds: 15));
    failures++;
    stdout.writeln('FAIL: bad-JSON fetch should have thrown');
  } on Object catch (e) {
    msg = e.toString();
  }
  check(msg.contains('could not read'),
      'bad JSON says the list could not be read');
  check(shortAndClean(msg), 'bad-JSON message is short and clean');

  // Garbage key: friendly message, NO network call.
  AiAgent.testModelsEndpointOverrides['openai'] = '$base/openai/v1/models';
  final before = requests.length;
  agent.provider = 'openai';
  agent.openAiApiKey = crashLogKey;
  try {
    await agent.fetchModels().timeout(const Duration(seconds: 15));
    failures++;
    stdout.writeln('FAIL: garbage-key fetch should have thrown');
  } on Object catch (e) {
    msg = e.toString();
  }
  check(stripEx(msg) == AiAgent.invalidOpenAiKeyMessage,
      'garbage OpenAI key returns its friendly invalid-key message');
  check(requests.length == before, 'garbage key makes no network call');

  // Custom with a junk base URL: friendly message, NO network call.
  agent.provider = 'custom';
  agent.customApiKey = goodKeys['custom']!;
  agent.customBaseUrl = 'not a url';
  final beforeCustom = requests.length;
  try {
    await agent
        .fetchModelsFor('custom', goodKeys['custom']!,
            customBaseUrl: agent.customBaseUrl)
        .timeout(const Duration(seconds: 15));
    failures++;
    stdout.writeln('FAIL: junk-base-URL fetch should have thrown');
  } on Object catch (e) {
    msg = e.toString();
  }
  check(msg.contains('base URL'), 'junk base URL asks for a real one');
  check(requests.length == beforeCustom,
      'junk base URL makes no network call');

  await server.close(force: true);
  engine.detach();
  if (failures > 0) {
    stdout.writeln('MODEL LIST TEST: $failures check(s) FAILED');
    exit(1);
  }
  stdout.writeln('MODEL LIST TEST: ALL CHECKS PASSED');
}
