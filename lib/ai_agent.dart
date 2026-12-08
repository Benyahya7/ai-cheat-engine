// ai_agent.dart — AI agent that drives the memory scanner in plain English.
// Talks to a chat model via OpenRouter or Cohere (provider is a Setting).
// The API keys are supplied at runtime by the user in the app's Settings and
// kept in memory only — never saved to disk, never hardcoded, never logged.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'cheat_table.dart';
import 'memory_engine.dart';

class ChatMessage {
  final String role; // 'user' | 'assistant' | 'tool'
  final String text;
  const ChatMessage(this.role, this.text);
}

class AgentStep {
  final String kind; // 'tool' | 'reply'
  final String text;
  const AgentStep(this.kind, this.text);
}

class AgentReply {
  final String text;
  const AgentReply(this.text);
}

class AgentToolCall {
  final String tool;
  final Map<String, dynamic> args;
  const AgentToolCall(this.tool, this.args);
}

/// One AI provider: endpoint, default model, key format, and where to
/// get a key. OpenAI-compatible providers share the request/response
/// shape; Cohere and Anthropic have their own.
class AiProviderConfig {
  final String id;
  final String label;
  final String endpoint;
  final String defaultModel;
  final String keyHint;
  final bool isCohere;
  final bool isAnthropic;
  final bool Function(String key) isValidKey;
  final String invalidMessage;

  const AiProviderConfig({
    required this.id,
    required this.label,
    required this.endpoint,
    required this.defaultModel,
    required this.keyHint,
    this.isCohere = false,
    this.isAnthropic = false,
    required this.isValidKey,
    required this.invalidMessage,
  });
}

class AiAgent {
  final MemoryEngine engine;

  /// Provider id: 'openrouter', 'cohere', 'openai', 'deepseek',
  /// 'gemini', 'anthropic', 'groq', or 'custom' (any OpenAI-compatible
  /// endpoint the user enters).
  String provider = 'openrouter';

  /// API keys, one field per provider, set by the user at runtime.
  /// Memory only — never saved to disk, never logged.
  String apiKey = ''; // OpenRouter
  String cohereApiKey = '';
  String openAiApiKey = '';
  String deepSeekApiKey = '';
  String geminiApiKey = '';
  String anthropicApiKey = '';
  String groqApiKey = '';
  String customApiKey = '';

  /// Custom provider: display name + base URL (OpenAI-compatible).
  String customProviderName = '';
  String customBaseUrl = '';

  /// Default model for OpenRouter: Google Gemma 4 (free tier).
  static const String defaultOpenRouterModel =
      'google/gemma-4-26b-a4b-it:free';

  /// Default model for Cohere: current flagship chat model.
  /// Verified against Cohere docs 2026-12-07: command-a-plus-05-2026 is
  /// the current flagship and the default in Cohere's API reference.
  static const String defaultCohereModel = 'command-a-plus-05-2026';

  static const String defaultOpenAiModel = 'gpt-4o-mini';
  static const String defaultDeepSeekModel = 'deepseek-chat';
  static const String defaultGeminiModel = 'gemini-2.5-flash';
  static const String defaultAnthropicModel = 'claude-sonnet-4-5';
  static const String defaultGroqModel = 'llama-3.3-70b-versatile';

  /// All providers, keyed by id. Unknown ids fall back to OpenRouter.
  /// Gemini uses Google's OpenAI-compatible endpoint
  /// (generativelanguage.googleapis.com/v1beta/openai/chat/completions)
  /// so it reuses the OpenAI request/response shape.
  static final Map<String, AiProviderConfig> providerConfigs = {
    'openrouter': AiProviderConfig(
      id: 'openrouter',
      label: 'OpenRouter',
      endpoint: 'https://openrouter.ai/api/v1/chat/completions',
      defaultModel: defaultOpenRouterModel,
      keyHint:
          'it should start with sk-or-v1-. Get one at openrouter.ai/keys.',
      isValidKey: isValidKeyFormat,
      invalidMessage: invalidKeyMessage,
    ),
    'cohere': AiProviderConfig(
      id: 'cohere',
      label: 'Cohere',
      endpoint: 'https://api.cohere.com/v2/chat',
      defaultModel: defaultCohereModel,
      keyHint: 'get one from dashboard.cohere.com.',
      isCohere: true,
      isValidKey: isValidCohereKeyFormat,
      invalidMessage: invalidCohereKeyMessage,
    ),
    'openai': AiProviderConfig(
      id: 'openai',
      label: 'OpenAI',
      endpoint: 'https://api.openai.com/v1/chat/completions',
      defaultModel: defaultOpenAiModel,
      keyHint: 'it should start with sk-. Get one at platform.openai.com.',
      isValidKey: isValidOpenAiKeyFormat,
      invalidMessage: invalidOpenAiKeyMessage,
    ),
    'deepseek': AiProviderConfig(
      id: 'deepseek',
      label: 'DeepSeek',
      endpoint: 'https://api.deepseek.com/v1/chat/completions',
      defaultModel: defaultDeepSeekModel,
      keyHint:
          'it should start with sk-. Get one at platform.deepseek.com.',
      isValidKey: isValidDeepSeekKeyFormat,
      invalidMessage: invalidDeepSeekKeyMessage,
    ),
    'gemini': AiProviderConfig(
      id: 'gemini',
      label: 'Google Gemini',
      endpoint:
          'https://generativelanguage.googleapis.com/v1beta/openai/chat/completions',
      defaultModel: defaultGeminiModel,
      keyHint: 'it should start with AIza. Get one at aistudio.google.com.',
      isValidKey: isValidGeminiKeyFormat,
      invalidMessage: invalidGeminiKeyMessage,
    ),
    'anthropic': AiProviderConfig(
      id: 'anthropic',
      label: 'Anthropic',
      endpoint: 'https://api.anthropic.com/v1/messages',
      defaultModel: defaultAnthropicModel,
      keyHint:
          'it should start with sk-ant-. Get one at console.anthropic.com.',
      isAnthropic: true,
      isValidKey: isValidAnthropicKeyFormat,
      invalidMessage: invalidAnthropicKeyMessage,
    ),
    'groq': AiProviderConfig(
      id: 'groq',
      label: 'Groq',
      endpoint: 'https://api.groq.com/openai/v1/chat/completions',
      defaultModel: defaultGroqModel,
      keyHint: 'it should start with gsk_. Get one at console.groq.com.',
      isValidKey: isValidGroqKeyFormat,
      invalidMessage: invalidGroqKeyMessage,
    ),
    'custom': AiProviderConfig(
      id: 'custom',
      label: 'Custom',
      endpoint: '',
      defaultModel: '',
      keyHint: 'paste the key your provider gave you.',
      isValidKey: isValidCustomKeyFormat,
      invalidMessage: invalidCustomKeyMessage,
    ),
  };

  static AiProviderConfig configFor(String id) =>
      providerConfigs[id] ?? providerConfigs['openrouter']!;

  static String defaultModelFor(String provider) =>
      configFor(provider).defaultModel;

  /// Short placeholder for the key field of a provider.
  static String keyPlaceholderFor(String provider) {
    switch (provider) {
      case 'cohere':
        return 'Cohere key';
      case 'openai':
      case 'deepseek':
        return 'sk-...';
      case 'gemini':
        return 'AIza...';
      case 'anthropic':
        return 'sk-ant-...';
      case 'groq':
        return 'gsk_...';
      case 'custom':
        return 'your key';
      default:
        return 'sk-or-...';
    }
  }

  String get providerLabel {
    if (provider == 'custom') {
      final name = customProviderName.trim();
      return name.isEmpty ? 'Custom' : name;
    }
    return configFor(provider).label;
  }

  /// The key for the currently selected provider.
  String get activeKey {
    switch (provider) {
      case 'cohere':
        return cohereApiKey;
      case 'openai':
        return openAiApiKey;
      case 'deepseek':
        return deepSeekApiKey;
      case 'gemini':
        return geminiApiKey;
      case 'anthropic':
        return anthropicApiKey;
      case 'groq':
        return groqApiKey;
      case 'custom':
        return customApiKey;
      default:
        return apiKey;
    }
  }

  /// Stores a sanitized key into the currently selected provider's field.
  void _setActiveKey(String key) {
    switch (provider) {
      case 'cohere':
        cohereApiKey = key;
      case 'openai':
        openAiApiKey = key;
      case 'deepseek':
        deepSeekApiKey = key;
      case 'gemini':
        geminiApiKey = key;
      case 'anthropic':
        anthropicApiKey = key;
      case 'groq':
        groqApiKey = key;
      case 'custom':
        customApiKey = key;
      default:
        apiKey = key;
    }
  }

  /// Default model for the currently selected provider.
  String model = defaultOpenRouterModel;

  /// Strips ALL whitespace and control characters from a pasted key.
  /// Users sometimes paste a whole crash log by accident — this makes sure
  /// only the key itself ever reaches the HTTP header.
  static String sanitizeKey(String raw) {
    return raw.replaceAll(RegExp(r'[\s\x00-\x1F\x7F]+'), '');
  }

  /// A real OpenRouter key looks like sk-or-v1- followed by a long token.
  static bool isValidKeyFormat(String key) {
    if (!key.startsWith('sk-or-v1-')) return false;
    if (key.length < 24 || key.length > 200) return false;
    return RegExp(r'^sk-or-v1-[A-Za-z0-9_-]+$').hasMatch(key);
  }

  /// Cohere keys have no public prefix to check. After sanitizing, a real
  /// key is a long plain token — anything short, or containing characters
  /// a token never has (brackets, slashes, dots...), is clearly not a key.
  /// This catches a pasted crash log the same way the OpenRouter check does.
  static bool isValidCohereKeyFormat(String key) {
    if (key.length < 10 || key.length > 100) return false;
    return RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(key);
  }

  /// OpenAI keys start with sk- (older) or sk-proj- (newer) — never
  /// sk-or-v1-, which is an OpenRouter key, not an OpenAI one.
  static bool isValidOpenAiKeyFormat(String key) {
    if (!key.startsWith('sk-') || key.startsWith('sk-or-v1-')) return false;
    if (key.length < 20 || key.length > 200) return false;
    return RegExp(r'^sk-[A-Za-z0-9_-]+$').hasMatch(key);
  }

  /// DeepSeek keys start with sk- — never sk-or-v1- (OpenRouter).
  static bool isValidDeepSeekKeyFormat(String key) {
    if (!key.startsWith('sk-') || key.startsWith('sk-or-v1-')) return false;
    if (key.length < 20 || key.length > 200) return false;
    return RegExp(r'^sk-[A-Za-z0-9_-]+$').hasMatch(key);
  }

  /// Google AI Studio keys start with AIza and are 39 characters.
  static bool isValidGeminiKeyFormat(String key) {
    if (!key.startsWith('AIza')) return false;
    if (key.length < 30 || key.length > 60) return false;
    return RegExp(r'^AIza[A-Za-z0-9_-]+$').hasMatch(key);
  }

  /// Anthropic keys start with sk-ant-.
  static bool isValidAnthropicKeyFormat(String key) {
    if (!key.startsWith('sk-ant-')) return false;
    if (key.length < 20 || key.length > 200) return false;
    return RegExp(r'^sk-ant-[A-Za-z0-9_-]+$').hasMatch(key);
  }

  /// Groq keys start with gsk_.
  static bool isValidGroqKeyFormat(String key) {
    if (!key.startsWith('gsk_')) return false;
    if (key.length < 20 || key.length > 200) return false;
    return RegExp(r'^gsk_[A-Za-z0-9_-]+$').hasMatch(key);
  }

  /// Custom providers: no prefix to check — same generic token check as
  /// Cohere (long plain token, no brackets/slashes/dots).
  static bool isValidCustomKeyFormat(String key) {
    if (key.length < 10 || key.length > 200) return false;
    return RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(key);
  }

  static const String invalidKeyMessage =
      "That doesn't look like an OpenRouter key — it should start with "
      'sk-or-v1-. Paste your real key from openrouter.ai/keys.';

  static const String invalidCohereKeyMessage =
      "That doesn't look like a Cohere key — paste your real key from "
      'dashboard.cohere.com.';

  static const String invalidOpenAiKeyMessage =
      "That doesn't look like an OpenAI key — it should start with sk-. "
      'Paste your real key from platform.openai.com.';

  static const String invalidDeepSeekKeyMessage =
      "That doesn't look like a DeepSeek key — it should start with sk-. "
      'Paste your real key from platform.deepseek.com.';

  static const String invalidGeminiKeyMessage =
      "That doesn't look like a Google Gemini key — it should start with "
      'AIza. Paste your real key from aistudio.google.com.';

  static const String invalidAnthropicKeyMessage =
      "That doesn't look like an Anthropic key — it should start with "
      'sk-ant-. Paste your real key from console.anthropic.com.';

  static const String invalidGroqKeyMessage =
      "That doesn't look like a Groq key — it should start with gsk_. "
      'Paste your real key from console.groq.com.';

  static const String invalidCustomKeyMessage =
      "That doesn't look like a key — paste the key your provider gave "
      'you (a long token, no spaces or brackets).';

  /// Turns any request failure into one short, human message.
  /// Never returns raw exceptions, response bodies, or stack traces.
  /// [keyHelp] tells the user what a real key for this provider looks
  /// like and where to get one (e.g. "it should start with sk-or-v1-").
  static String friendlyError(Object e, String providerLabel,
      [String keyHelp = '']) {
    final msg = e.toString();
    if (msg.contains('401')) {
      final help = keyHelp.isNotEmpty
          ? keyHelp
          : 'check the key in Settings.';
      return '$providerLabel rejected the API key (401). Check the key in '
          'Settings — $help';
    }
    if (msg.contains('402')) {
      return '$providerLabel says this needs credits (402). Check your '
          'billing, or switch provider / model in Settings.';
    }
    if (msg.contains('429')) {
      return '$providerLabel is rate-limiting requests right now (429). '
          'Wait a moment and try again.';
    }
    if (e is SocketException) {
      return 'Could not reach $providerLabel. Check your internet '
          'connection and try again.';
    }
    if (msg.contains('400')) {
      return '$providerLabel rejected the request (400). Try a different '
          'model in Settings.';
    }
    return 'The AI request failed. Please try again.';
  }

  /// UI hooks so the agent can freeze / unfreeze values.
  void Function(int address, Object value, ValueType type)? onFreeze;
  void Function(int address)? onUnfreeze;

  /// UI hooks so the agent can save / load cheat tables. The UI owns the
  /// results list (with its pointer chains and frozen state), so it builds
  /// the entries and performs the load; the agent only passes the file
  /// name through.
  List<TableEntry> Function()? onBuildTable;
  Future<String> Function(String path)? onLoadTable;

  /// UI hook so the agent can export a trainer: the folder to put it in
  /// (empty = a "trainers" folder next to the app) and the hotkeys for the
  /// toggleable entries in table order (optional, "None" = no hotkey).
  Future<String> Function(String folder, List<String>? hotkeys)?
      onExportTrainer;

  /// Last scan results, kept so the agent can refer to them by index.
  List<ScanHit> lastResults = [];

  /// The value type of the last scan — read/write/freeze default to it
  /// when the model does not pass an explicit vartype.
  ValueType lastScanType = ValueType.int32;

  /// Last pointer-scan results, kept so the UI can offer them to the user.
  List<PointerChain> lastPointerChains = [];

  /// The address the last pointer scan was run on.
  int? lastPointerChainAddress;

  /// Name of the attached process, for the system prompt.
  String attachedName = '';

  AiAgent(this.engine);

  /// The full job, in this exact order. Exposed for tests.
  static String get toolSpec => _toolSpec;

  static const String _toolSpec = '''
You control a Cheat Engine-like memory scanner. On every turn reply with
EXACTLY ONE JSON object, no other text. Two shapes only:
{"reply": "<final answer to the user>"}
{"tool": "<name>", "args": {...}, "note": "<short note>"}
The job, in this exact order: FIND the game -> ATTACH to it -> SCAN for the
value the user wants -> report the found address and value back to the user,
ready to freeze or edit. After finding a value, offer a pointer scan so the
address survives a game restart: a raw address changes every time the game
restarts, a pointer chain (module base + offsets) does not.
Tools:
- find_process: {"name": "elden"} — find running processes whose name contains the given text (case-insensitive, ".exe" optional). Returns matches with name + pid.
- list_processes: {} — list running processes (name + pid).
- attach: {"pid": 1234} — attach to a process by pid.
- first_scan: {"value": 100, "vartype": "int32"} — first scan for an exact value in the attached process. Returns how many addresses matched (capped, may be thousands). vartype is one of "int32", "float", "double", "byte", "string" (default "int32"). For "string", value is the text to find.
- next_scan: {"mode": "changed"|"unchanged"|"increased"|"decreased"|"exact", "value": 0, "vartype": "int32"} — filter the previous scan results. "value" is only used for mode "exact". vartype must match the first scan (a different type needs a new first_scan). "increased"/"decreased" do not work for strings — use "changed"/"unchanged" for text.
- read_value: {"address": "0x1A2B3C", "vartype": "int32"} — read the current value at an address, in the given type (default: the last scan's type).
- write_value: {"address": "0x1A2B3C", "value": 999, "vartype": "int32"} — write a value in the given type (default: the last scan's type).
- freeze: {"address": "0x1A2B3C", "value": 999, "vartype": "int32"} — keep re-writing a value so it stays frozen.
- unfreeze: {"address": "0x1A2B3C"} — stop freezing an address.
- refresh_values: {} — re-read the current values of the last scan results.
- pointer_scan: {"address": "0x1A2B3C"} — find stable multi-level pointer chains to an address, so it still works after the game restarts. Returns the chains found, best first, as module+offset -> +offset -> ...
- read_pointer_chain: {"module": "game.exe", "baseOffset": "0x1234", "offsets": ["0x10", "0x28"], "vartype": "int32"} — resolve a pointer chain and read the value at the end, in the given type.
- aob_scan: {"pattern": "48 8B 05 ?? ?? ?? ?? 48 85 C0"} — scan all readable memory for a byte pattern. Bytes are hex separated by spaces; "??" is a wildcard byte (unknown or varying bytes). Returns matching addresses (capped). Use it when the user asks to find a code pattern or signature — a pattern stays valid across game updates even when addresses move, unlike a raw value scan.
- disassemble: {"address": "0x1A2B3C", "count": 16} — show the machine code at an address as readable instructions (mnemonic + operands). Use it when the user asks what the code at an address does.
- what_writes: {"address": "0x1A2B3C", "timeoutSeconds": 12} — find which instruction writes to a value: watches the address with a hardware breakpoint and reports the writing instruction(s) with their disassembly. Use it when the user asks what changes a value ("what changes my health?"). The user must change the value in the game while the watch runs — if nothing writes to it in time, say so and suggest they trigger the change (take damage, spend money...).
- dissect_structure: {"address": "0x1A2B3C", "size": 256} — map the structure around an address: for each 4-byte offset it reports the best-guess field type and value (int, float, double, string, pointer). Use it after finding a value to map the rest of the struct (health, ammo, position, name...) — report the fields found.
- detect_engine: {} — detect what engine the attached game runs on: Unreal (GWorld signature), Unity IL2CPP (GameAssembly.dll), Unity Mono (mono.dll), or unknown. Use it first for a game you do not know, before blind scanning.
- ue_find_player: {} — Unreal only: walk GWorld → GameInstance → LocalPlayer → PlayerController → AcknowledgedPawn and return the pawn address. Use it instead of scanning when the engine is Unreal, then dissect_structure on the pawn to map its fields (health, position...).
- unity_info: {} — Unity only: list the exported il2cpp_* (IL2CPP) or mono_* (Mono) runtime functions from the game's runtime DLL — the entry point for class/field lookup. Returns the runtime kind and the function names.
- save_table: {"filename": "health-table.json"} — save the current results as a cheat table (JSON) so they survive closing the app and restarting the game. Pointer chains are saved when one was picked, so the values still resolve after a restart; raw addresses may not. Give a full path or just a file name (a bare name is saved next to the app).
- load_table: {"filename": "health-table.json"} — load a cheat table: attaches to the game's process by name if it is running, re-resolves every pointer chain, and shows the live values. A chain that no longer resolves is reported as unresolved, not silently wrong.
- export_trainer: {"folder": "C:\\trainers", "hotkeys": ["F1", "F2"]} — build a standalone trainer exe from the current results: a folder with the trainer exe, a .ctj table file, and memory_engine.dll. Only entries with a frozen value become toggleable cheats (hotkeys F1, F2… in table order by default); "folder" may be empty (a "trainers" folder next to the app is used) and "hotkeys" may be omitted or use "None" for no hotkey.
Rules:
1. If nothing is attached yet, FIRST find the game with find_process, using the game name from the user's message. If no game name was given and you cannot tell which game it is, ask the user which game — do not guess.
2. Attach to the right process before scanning. If several processes match, ask the user which one.
3. Work out WHICH value the user wants from their words (health, ammo, gold, money...). If you need its current number for an exact-value scan, ask the user for it first ("what's your health right now?"). Otherwise narrow with changed/unchanged/increased/decreased: after a first scan with many results, ask the user to change the value in the game (take damage, pick something up, spend money...) and then use next_scan to narrow it down.
4. Never guess an address. When only a few results are left, read the values and report the found address and its current value to the user, ready to freeze or edit.
5. Keep replies short and plain.
6. After finding a value, offer a pointer scan: run pointer_scan on the found address and report the best chain, so the user can keep the value across restarts. Use read_pointer_chain to check a chain still reads the right value.
7. When the user asks to find a code pattern or signature (not a value), use aob_scan with the pattern they give. Pattern format: hex bytes separated by spaces, "??" for wildcard bytes. If the user only describes the code in words and gives no bytes, ask them for the pattern — do not invent bytes.
8. Pick the right value type. Health (and many other game values) is often stored as a float, not a whole number — if an int32 scan finds nothing sensible, try the same scan again with vartype "float" before giving up, and the other way round. Player names and other text are "string" scans; single-byte values (on/off flags, small counters) are "byte".
9. Code questions: when the user asks what the code at an address does, use disassemble and explain the instructions in plain words (what it reads, what it changes). When they ask what changes a value, first find the value's address, then use what_writes on it and report the writing instruction(s) — then explain in plain words what that code does (e.g. "the instruction subtracts the damage from your health").
10. Structure questions: after finding one value, use dissect_structure on its address (or the struct base) to map the surrounding fields, and report what you found — e.g. "health at +0x10, ammo at +0x14, position at +0x18, name at +0x30".
11. Tables: once you've found the values the user asked for — and pointer-scanned them so they survive a restart — offer to save a table (save_table) so they keep them for the next session. When the user asks to load a table, use load_table with the file name they give; if they give no file name, ask them which table file.
12. Engine first: for a game you do not know, run detect_engine right after attaching, before any value scan. If it is Unreal, use ue_find_player to get the player pawn, then dissect_structure on the pawn to find the fields (health, ammo, position...) instead of blind scanning. If it is Unity, use unity_info to see the runtime functions and say which runtime it is. If the engine is unknown, fall back to normal value scanning.
13. Trainer: after a table is saved and verified working (its chains re-resolve after a restart), offer to export a trainer (export_trainer) — a standalone exe the user can run without the app or give to a friend. A trainer only toggles entries that have a frozen value, so freeze the cheats first; if the user asks for a trainer before anything is frozen, say so and freeze first.
14. Providers are interchangeable: OpenRouter, Cohere, OpenAI, DeepSeek, Gemini, Anthropic, Groq, or a custom OpenAI-compatible endpoint — the user picks one in Settings. Your tool-call JSON must stay strict no matter which provider is driving: exactly one JSON object, no other text, no markdown fences.
''';

  /// Case-insensitive substring match on process name (".exe" optional).
  static List<ProcessInfo> matchProcesses(
      List<ProcessInfo> procs, String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return const [];
    return procs.where((p) {
      final n = p.name.toLowerCase();
      return n.contains(q) || n.replaceAll('.exe', '').contains(q);
    }).toList();
  }

  /// Parses one assistant message. Returns an [AgentReply] or [AgentToolCall].
  /// Anything without a JSON object is treated as a plain reply.
  static Object parseAssistantMessage(String content) {
    final start = content.indexOf('{');
    final end = content.lastIndexOf('}');
    if (start < 0 || end <= start) return AgentReply(content.trim());
    try {
      final obj = jsonDecode(content.substring(start, end + 1));
      if (obj is! Map<String, dynamic>) return AgentReply(content.trim());
      if (obj['reply'] is String) return AgentReply(obj['reply'] as String);
      if (obj['tool'] is String) {
        final args = obj['args'];
        return AgentToolCall(obj['tool'] as String,
            args is Map<String, dynamic> ? args : <String, dynamic>{});
      }
    } catch (_) {
      // Fall through to plain reply.
    }
    return AgentReply(content.trim());
  }

  static int _parseAddress(dynamic v) {
    if (v is int) return v;
    final s = v.toString().trim();
    return int.parse(s.startsWith('0x') || s.startsWith('0X')
        ? s.substring(2)
        : s, radix: s.startsWith('0x') || s.startsWith('0X') ? 16 : 10);
  }

  /// Maps a vartype name from a tool call to a [ValueType].
  /// Accepts "int32", "float", "double", "byte", "string" (plus common
  /// aliases); anything else defaults to int32.
  static ValueType parseVarType(dynamic v) {
    final s = v?.toString().trim().toLowerCase() ?? '';
    switch (s) {
      case 'float':
      case 'f32':
      case 'float32':
        return ValueType.float;
      case 'double':
      case 'f64':
      case 'float64':
        return ValueType.double;
      case 'byte':
      case 'uint8':
      case 'u8':
        return ValueType.byte;
      case 'string':
      case 'str':
      case 'text':
        return ValueType.string;
      default:
        return ValueType.int32;
    }
  }

  /// Parses a tool-call value into the user-facing value for [type]:
  /// int for int32/byte, double for float/double, String for string.
  /// Returns null when the value is missing or not a number for a numeric
  /// type.
  static Object? parseTypedValue(ValueType type, dynamic raw) {
    if (raw == null) return null;
    if (type == ValueType.string) return raw.toString();
    if (raw is! num) return null;
    if (type == ValueType.int32 || type == ValueType.byte) {
      return raw.toInt();
    }
    return raw.toDouble();
  }

  /// Test-only endpoint overrides: provider id -> full request URL.
  /// The provider tests point every provider at a local fake server
  /// through this map, so no test ever touches a real provider.
  static final Map<String, String> testEndpointOverrides = {};

  /// The request URL for the current provider. Custom uses the user's
  /// base URL; every other provider uses its config endpoint.
  String endpointFor() {
    if (testEndpointOverrides.containsKey(provider)) {
      return testEndpointOverrides[provider]!;
    }
    if (provider == 'custom') return customEndpoint();
    return configFor(provider).endpoint;
  }

  /// Custom provider endpoint: the user's base URL + /chat/completions,
  /// unless they already pasted the full completions URL.
  String customEndpoint() {
    var base = customBaseUrl.trim();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    if (base.endsWith('/chat/completions')) return base;
    return '$base/chat/completions';
  }

  /// Test-only models-list endpoint overrides: provider id -> full URL.
  /// The model-list tests point every provider at a local fake server
  /// through this map, so no test ever touches a real provider.
  static final Map<String, String> testModelsEndpointOverrides = {};

  /// The models-list URL for a provider. OpenAI-compatible providers use
  /// their base URL + /models; Cohere and Anthropic have their own paths
  /// (their chat endpoints do not share the /v1 prefix).
  String modelsEndpointFor(String providerId, {String customBase = ''}) {
    if (testModelsEndpointOverrides.containsKey(providerId)) {
      return testModelsEndpointOverrides[providerId]!;
    }
    if (providerId == 'custom') {
      var base = customBase.trim();
      while (base.endsWith('/')) {
        base = base.substring(0, base.length - 1);
      }
      if (base.endsWith('/chat/completions')) {
        base = base.substring(0, base.length - '/chat/completions'.length);
      }
      return '$base/models';
    }
    if (providerId == 'cohere') return 'https://api.cohere.com/v1/models';
    if (providerId == 'anthropic') {
      return 'https://api.anthropic.com/v1/models';
    }
    var base = configFor(providerId).endpoint;
    if (base.endsWith('/chat/completions')) {
      base = base.substring(0, base.length - '/chat/completions'.length);
    }
    return '$base/models';
  }

  /// A model id that is almost certainly not a chat model (embeddings,
  /// speech, image, moderation). Those sort last in the model list.
  static bool _isNonChatModelId(String id) {
    final lower = id.toLowerCase();
    if (lower.contains('embed')) return true;
    if (lower.contains('moderation')) return true;
    for (final prefix in [
      'tts-',
      'whisper-',
      'dall-e-',
      'gpt-image',
      'sora-',
    ]) {
      if (lower.startsWith(prefix)) return true;
    }
    return false;
  }

  /// Parses a provider's models-list response into sorted model ids.
  /// OpenAI shape: {"data": [{"id": ...}]}. Anthropic: the same shape
  /// (each entry also has "type": "model"). Cohere shape: {"models":
  /// [{"name": ..., "endpoints": ["chat"]}]}.
  /// Sort: the provider's default model first (when present), then
  /// chat-like models alphabetically, then non-chat models last.
  /// Returns [] when nothing parses.
  static List<String> parseModelIds(dynamic data, {String? defaultModel}) {
    final entries = <({String id, bool chat})>[];
    if (data is Map<String, dynamic>) {
      final list = data['data'];
      if (list is List) {
        for (final item in list) {
          if (item is Map<String, dynamic> && item['id'] is String) {
            final id = item['id'] as String;
            if (id.isNotEmpty) {
              entries.add((id: id, chat: !_isNonChatModelId(id)));
            }
          }
        }
      }
      final models = data['models'];
      if (models is List) {
        for (final item in models) {
          if (item is Map<String, dynamic> && item['name'] is String) {
            final name = item['name'] as String;
            var chat = true;
            final endpoints = item['endpoints'];
            if (endpoints is List && endpoints.isNotEmpty) {
              chat = endpoints.any((e) => e.toString() == 'chat');
            }
            if (name.isNotEmpty) entries.add((id: name, chat: chat));
          }
        }
      }
    }
    final seen = <String>{};
    final unique = <({String id, bool chat})>[];
    for (final e in entries) {
      if (seen.add(e.id)) unique.add(e);
    }
    unique.sort((a, b) {
      if (defaultModel != null) {
        if (a.id == defaultModel && b.id != defaultModel) return -1;
        if (b.id == defaultModel && a.id != defaultModel) return 1;
      }
      if (a.chat != b.chat) return a.chat ? -1 : 1;
      return a.id.compareTo(b.id);
    });
    return unique.map((e) => e.id).toList();
  }

  /// Asks the provider which models the given key can use. Returns the
  /// sorted model ids (the provider's default first when present).
  /// Throws a short friendly message on failure — the caller shows it and
  /// keeps manual model entry working. The key is validated first, so
  /// garbage never reaches the network, and the fetch only ever runs
  /// when the user asks (Load models button) or once after saving a key
  /// — never on every keystroke.
  Future<List<String>> fetchModelsFor(String providerId, String key,
      {String customBaseUrl = ''}) async {
    final config = configFor(providerId);
    final cleanKey = sanitizeKey(key);
    if (cleanKey.isEmpty || !config.isValidKey(cleanKey)) {
      throw Exception(config.invalidMessage);
    }
    if (providerId == 'custom') {
      final base = customBaseUrl.trim();
      final uri = Uri.tryParse(base);
      if (base.isEmpty ||
          uri == null ||
          !uri.isAbsolute ||
          (uri.scheme != 'https' && uri.scheme != 'http')) {
        throw const FormatException(
            'Add your custom provider\'s base URL in Settings first '
            '(like https://api.example.com/v1).');
      }
    }
    final url = modelsEndpointFor(providerId, customBase: customBaseUrl);
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.getUrl(Uri.parse(url));
      if (config.isAnthropic) {
        req.headers.set('x-api-key', cleanKey);
        req.headers.set('anthropic-version', '2023-06-01');
      } else {
        req.headers.set('Authorization', 'Bearer $cleanKey');
      }
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode == 401) {
        throw HttpException(
            '${config.label} rejected the API key (401). Check the key in Settings.');
      }
      if (resp.statusCode != 200) {
        throw HttpException(
            '${config.label} could not list models (${resp.statusCode}). '
            'You can still type a model name by hand.');
      }
      final models =
          parseModelIds(jsonDecode(body), defaultModel: config.defaultModel);
      if (models.isEmpty) {
        throw Exception(
            '${config.label} sent back no models. You can still type a '
            'model name by hand.');
      }
      return models;
    } on SocketException {
      throw Exception(
          'Could not reach ${config.label}. Check your internet connection '
          'and try again — or type a model name by hand.');
    } on TimeoutException {
      throw Exception(
          '${config.label} took too long to list models. Try again, or '
          'type a model name by hand.');
    } on FormatException {
      throw Exception(
          '${config.label} sent back a list the app could not read. You '
          'can still type a model name by hand.');
    } finally {
      client.close();
    }
  }

  /// Lists the models for the currently selected provider and key.
  Future<List<String>> fetchModels() => fetchModelsFor(provider, activeKey,
      customBaseUrl: customBaseUrl);

  Future<String> _complete(List<Map<String, dynamic>> messages) async {
    final config = configFor(provider);
    final client = HttpClient();
    try {
      final req = await client.postUrl(Uri.parse(endpointFor()));
      // The key is sanitized + validated in run() before any request;
      // sanitize again here so a bad value can never reach the header.
      if (config.isAnthropic) {
        // Anthropic Messages API: key in x-api-key (not Bearer), version
        // header, and the system prompt sent separately from messages.
        req.headers.set('x-api-key', sanitizeKey(activeKey));
        req.headers.set('anthropic-version', '2023-06-01');
        req.headers.set('Content-Type', 'application/json');
        final system = messages.firstWhere(
          (m) => m['role'] == 'system',
          orElse: () => <String, dynamic>{},
        );
        final rest =
            messages.where((m) => m['role'] != 'system').toList();
        req.add(utf8.encode(jsonEncode({
          'model': model,
          'max_tokens': 4096,
          'system': system['content'] ?? '',
          'messages': rest,
          'temperature': 0.2,
        })));
      } else {
        req.headers.set('Authorization', 'Bearer ${sanitizeKey(activeKey)}');
        req.headers.set('Content-Type', 'application/json');
        if (provider == 'openrouter') {
          req.headers
              .set('HTTP-Referer', 'https://localhost/ai-cheat-engine');
          req.headers.set('X-Title', 'AI Cheat Engine');
        }
        req.add(utf8.encode(jsonEncode({
          'model': model,
          'messages': messages,
          'temperature': 0.2,
        })));
      }
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode != 200) {
        // Status code only — the body may contain junk; never surface it.
        throw HttpException('${config.label} error ${resp.statusCode}');
      }
      final data = jsonDecode(body);
      final content = config.isCohere
          ? parseCohereContent(data)
          : config.isAnthropic
              ? parseAnthropicContent(data)
              : parseOpenRouterContent(data);
      if (content == null || content.isEmpty) {
        throw const FormatException('Empty reply from model.');
      }
      return content;
    } finally {
      client.close();
    }
  }

  /// OpenRouter (OpenAI-compatible) response: choices[0].message.content.
  /// Content is usually a string; handles the list-of-segments shape too.
  static String? parseOpenRouterContent(dynamic data) {
    if (data is! Map<String, dynamic>) return null;
    final content = data['choices']?[0]?['message']?['content'];
    if (content is String) return content;
    if (content is List) {
      final parts = <String>[];
      for (final seg in content) {
        if (seg is Map<String, dynamic> && seg['text'] is String) {
          parts.add(seg['text'] as String);
        }
      }
      return parts.isEmpty ? null : parts.join();
    }
    return null;
  }

  /// Cohere v2 native response: message.content is a list of segments
  /// ({type: 'text', text: '...'}). Joins the text segments.
  /// NOTE: Cohere's v2/chat REQUEST matches OpenAI's shape ({model,
  /// messages}), but the RESPONSE does not — it is NOT
  /// choices[0].message.content. Verified against Cohere's API reference
  /// (docs.cohere.com/v2/reference/chat) 2026-12-07.
  static String? parseCohereContent(dynamic data) {
    if (data is! Map<String, dynamic>) return null;
    final segments = data['message']?['content'];
    if (segments is! List) return null;
    final parts = <String>[];
    for (final seg in segments) {
      if (seg is Map<String, dynamic> && seg['type'] == 'text') {
        final text = seg['text'];
        if (text is String && text.isNotEmpty) parts.add(text);
      }
    }
    return parts.isEmpty ? null : parts.join();
  }

  /// Anthropic Messages API response: content is a list of blocks
  /// ({type: 'text', text: '...'}). Joins the text blocks.
  static String? parseAnthropicContent(dynamic data) {
    if (data is! Map<String, dynamic>) return null;
    final blocks = data['content'];
    if (blocks is! List) return null;
    final parts = <String>[];
    for (final block in blocks) {
      if (block is Map<String, dynamic> && block['type'] == 'text') {
        final text = block['text'];
        if (text is String && text.isNotEmpty) parts.add(text);
      }
    }
    return parts.isEmpty ? null : parts.join();
  }

  String _systemPrompt() {
    final attached = engine.isAttached
        ? 'Attached to: $attachedName. Last scan results: ${lastResults.length}.'
        : 'Not attached to any process yet.';
    return '$_toolSpec\nCurrent state: $attached';
  }

  Future<String> _execute(AgentToolCall call) async {
    try {
      // Memory tools need an attached process. If the agent skipped the
      // find -> attach steps, send it back to do them instead of failing.
      const needsAttach = {
        'first_scan',
        'next_scan',
        'read_value',
        'write_value',
        'freeze',
        'unfreeze',
        'refresh_values',
        'pointer_scan',
        'read_pointer_chain',
        'aob_scan',
        'disassemble',
        'what_writes',
        'dissect_structure',
        'detect_engine',
        'ue_find_player',
        'unity_info',
      };
      if (needsAttach.contains(call.tool) && !engine.isAttached) {
        return 'Not attached to any process yet. Use find_process to find '
            'the game, then attach, before scanning.';
      }
      switch (call.tool) {
        case 'find_process': {
          final query = (call.args['name'] ?? '').toString();
          if (query.trim().isEmpty) {
            return 'Error: find_process needs a name.';
          }
          final matches = matchProcesses(engine.listProcesses(), query);
          if (matches.isEmpty) {
            return 'No running process matches "$query". Ask the user for '
                'the exact game name, or to start the game first.';
          }
          final shown =
              matches.map((p) => '${p.name} (pid ${p.pid})').join(', ');
          return 'Found ${matches.length} match(es): $shown. '
              'Attach with the pid to continue.';
        }
        case 'list_processes': {
          final procs = engine.listProcesses();
          final shown = procs.take(40).map((p) => p.toString()).join(', ');
          return 'Running processes (${procs.length}): $shown';
        }
        case 'attach': {
          final pid = (call.args['pid'] as num?)?.toInt();
          if (pid == null) return 'Error: attach needs a pid.';
          if (!engine.attach(pid)) {
            return 'Error: could not attach to pid $pid (access denied or process gone).';
          }
          attachedName = engine
                  .listProcesses()
                  .where((p) => p.pid == pid)
                  .map((p) => p.name)
                  .firstOrNull ??
              'pid $pid';
          lastResults = [];
          return 'Attached to $attachedName ($pid).';
        }
        case 'first_scan': {
          final type = parseVarType(call.args['vartype']);
          final value = parseTypedValue(type, call.args['value']);
          if (value == null) {
            return 'Error: first_scan needs a value (a number for '
                '${type.label}, text for String).';
          }
          try {
            lastResults = engine.firstScanTyped(type, value);
          } on ArgumentError catch (e) {
            return 'Error: ${e.message}';
          }
          lastScanType = type;
          return 'First scan for $value (${type.label}) found '
              '${lastResults.length} addresses.';
        }
        case 'next_scan': {
          final modeName = (call.args['mode'] ?? 'changed').toString();
          final mode = ScanFilter.values.firstWhere(
              (f) => f.name == modeName,
              orElse: () => ScanFilter.changed);
          final type = call.args.containsKey('vartype')
              ? parseVarType(call.args['vartype'])
              : lastScanType;
          if (type != lastScanType) {
            return 'Error: that changes the value type from '
                '${lastScanType.label} to ${type.label}. Run a new '
                'first_scan with vartype "${type.label.toLowerCase()}" '
                'instead.';
          }
          if ((mode == ScanFilter.increased ||
                  mode == ScanFilter.decreased) &&
              type == ValueType.string) {
            return 'Error: increased/decreased do not work for strings — '
                'use changed/unchanged for text.';
          }
          Object? exact;
          if (mode == ScanFilter.exact) {
            exact = parseTypedValue(type, call.args['value']);
            if (exact == null) {
              return 'Error: next_scan exact needs a value.';
            }
          }
          lastResults =
              engine.nextScanTyped(type, mode, exactValue: exact);
          return 'Next scan ($modeName) narrowed it to ${lastResults.length} addresses.';
        }
        case 'read_value': {
          final addr = _parseAddress(call.args['address']);
          final type = call.args.containsKey('vartype')
              ? parseVarType(call.args['vartype'])
              : lastScanType;
          final v = engine.readTyped(addr, type);
          return v == null
              ? 'Error: could not read that address.'
              : 'Value at 0x${addr.toRadixString(16).toUpperCase()} is '
                  '${MemoryEngine.formatValue(type, v)} (${type.label}).';
        }
        case 'write_value': {
          final addr = _parseAddress(call.args['address']);
          final type = call.args.containsKey('vartype')
              ? parseVarType(call.args['vartype'])
              : lastScanType;
          final value = parseTypedValue(type, call.args['value']);
          if (value == null) return 'Error: write_value needs a value.';
          try {
            return engine.writeTyped(addr, type, value)
                ? 'Wrote $value to 0x${addr.toRadixString(16).toUpperCase()}.'
                : 'Error: could not write to that address.';
          } on ArgumentError catch (e) {
            return 'Error: ${e.message}';
          }
        }
        case 'freeze': {
          final addr = _parseAddress(call.args['address']);
          final type = call.args.containsKey('vartype')
              ? parseVarType(call.args['vartype'])
              : lastScanType;
          final value = parseTypedValue(type, call.args['value']);
          if (value == null) return 'Error: freeze needs a value.';
          try {
            MemoryEngine.encodeValue(type, value);
          } on ArgumentError catch (e) {
            return 'Error: ${e.message}';
          }
          onFreeze?.call(addr, value, type);
          return 'Freezing 0x${addr.toRadixString(16).toUpperCase()} at $value (${type.label}).';
        }
        case 'unfreeze': {
          final addr = _parseAddress(call.args['address']);
          onUnfreeze?.call(addr);
          return 'Stopped freezing 0x${addr.toRadixString(16).toUpperCase()}.';
        }
        case 'refresh_values': {
          var ok = 0;
          for (final hit in lastResults) {
            final v = engine.readTyped(hit.address, hit.type);
            if (v != null) {
              hit.value = v;
              ok++;
            }
          }
          return 'Refreshed $ok addresses. ${lastResults.length} results in total.';
        }
        case 'pointer_scan': {
          final addr = _parseAddress(call.args['address']);
          lastPointerChains = engine.findPointers(addr);
          lastPointerChainAddress = addr;
          if (lastPointerChains.isEmpty) {
            return 'Pointer scan found no stable chains for '
                '0x${addr.toRadixString(16).toUpperCase()}. The value may '
                'only exist as a raw address this run.';
          }
          final shown = lastPointerChains.take(5).toList();
          final lines = <String>[];
          for (var i = 0; i < shown.length; i++) {
            lines.add('${i + 1}. ${shown[i].display}');
          }
          final more = lastPointerChains.length > 5
              ? ' (${lastPointerChains.length - 5} more)'
              : '';
          return 'Pointer scan found ${lastPointerChains.length} '
              'chain(s)$more:\n${lines.join('\n')}\nUse '
              'read_pointer_chain to check one, or pick one in the app to '
              'freeze/edit through it.';
        }
        case 'read_pointer_chain': {
          final module = (call.args['module'] ?? '').toString();
          if (module.isEmpty) {
            return 'Error: read_pointer_chain needs a module name.';
          }
          final baseOff = _parseAddress(call.args['baseOffset']);
          final rawOffs = call.args['offsets'];
          final offs = <int>[];
          if (rawOffs is List) {
            for (final o in rawOffs) {
              offs.add(_parseAddress(o));
            }
          }
          if (offs.isEmpty) {
            return 'Error: read_pointer_chain needs at least one offset.';
          }
          final chain = PointerChain(module, baseOff, offs);
          final addr = engine.resolvePointerChain(chain);
          if (addr == null) {
            return 'Error: that chain does not resolve right now (module or '
                'pointer changed).';
          }
          final type = call.args.containsKey('vartype')
              ? parseVarType(call.args['vartype'])
              : lastScanType;
          final v = engine.readTyped(addr, type);
          return v == null
              ? 'Chain resolves to '
                  '0x${addr.toRadixString(16).toUpperCase()} but the value '
                  'could not be read.'
              : 'Chain ${chain.display} resolves to '
                  '0x${addr.toRadixString(16).toUpperCase()} with value '
                  '${MemoryEngine.formatValue(type, v)} (${type.label}).';
        }
        case 'aob_scan': {
          final patternText = (call.args['pattern'] ?? '').toString();
          if (patternText.trim().isEmpty) {
            return 'Error: aob_scan needs a pattern like '
                '"48 8B 05 ?? ?? ?? ?? 48 85 C0".';
          }
          late AobPattern pattern;
          try {
            pattern = AobPattern.parse(patternText);
          } on FormatException catch (e) {
            return 'Error: ${e.message}';
          }
          final result = engine.aobScan(pattern);
          if (result.addresses.isEmpty) {
            return 'AOB scan found no matches for "$patternText". The '
                'pattern may be wrong, or the code changed in this game '
                'version.';
          }
          // Make the matches the current results so the agent can
          // read/freeze them like any other scan result.
          lastResults = result.addresses
              .map((a) => ScanHit(a, engine.readInt32(a) ?? 0))
              .toList();
          final shown = result.addresses
              .take(10)
              .map((a) => '0x${a.toRadixString(16).toUpperCase()}')
              .join(', ');
          final more = result.truncated
              ? ' (showing first ${result.addresses.length} of '
                  '${result.total})'
              : '';
          return 'AOB scan found ${result.total} match(es)$more: $shown';
        }
        case 'disassemble': {
          final addr = _parseAddress(call.args['address']);
          final count = (call.args['count'] as num?)?.toInt() ?? 16;
          final insns =
              engine.disassemble(addr, count: count.clamp(1, 64));
          if (insns.isEmpty) {
            return 'Error: could not disassemble '
                '0x${addr.toRadixString(16).toUpperCase()} — the address '
                'may be unreadable.';
          }
          return 'Code at 0x${addr.toRadixString(16).toUpperCase()}:\n'
              '${insns.map((i) => i.display).join('\n')}';
        }
        case 'what_writes': {
          final addr = _parseAddress(call.args['address']);
          final timeoutSeconds =
              (call.args['timeoutSeconds'] as num?)?.toInt() ?? 12;
          final timeout =
              timeoutSeconds.clamp(3, 60);
          final watchId = engine.startWhatWrites(addr, length: 4);
          if (watchId == 0) {
            return 'Error: could not start the watch (not attached).';
          }
          try {
            final deadline =
                DateTime.now().add(Duration(seconds: timeout));
            while (DateTime.now().isBefore(deadline)) {
              final poll = engine.pollWhatWrites(watchId);
              if (!poll.startedOk && poll.done) {
                return 'Error: could not attach the debugger to this '
                    'process — is another debugger already attached?';
              }
              if (poll.writers.isNotEmpty) {
                final lines = <String>[];
                for (final w in poll.writers.take(5)) {
                  final insns = engine.disassemble(w, count: 3);
                  final first = insns.isEmpty
                      ? '0x${w.toRadixString(16).toUpperCase()}'
                      : insns.first.display;
                  lines.add(first);
                }
                final more = poll.writers.length > 5
                    ? ' (${poll.writers.length - 5} more)'
                    : '';
                return 'These instruction(s) write to '
                    '0x${addr.toRadixString(16).toUpperCase()}$more:\n'
                    '${lines.join('\n')}';
              }
              if (poll.done) break;
              await Future.delayed(const Duration(milliseconds: 300));
            }
            return 'Nothing wrote to '
                '0x${addr.toRadixString(16).toUpperCase()} in $timeout '
                'seconds. Ask the user to trigger the change in the game '
                '(take damage, spend money...) and try again.';
          } finally {
            engine.stopWhatWrites(watchId);
          }
        }
        case 'dissect_structure': {
          final addr = _parseAddress(call.args['address']);
          final size = (call.args['size'] as num?)?.toInt() ?? 256;
          final fields = engine.dissect(addr, size: size.clamp(4, 1024));
          if (fields.isEmpty) {
            return 'Error: could not dissect '
                '0x${addr.toRadixString(16).toUpperCase()} — the address '
                'may be unreadable.';
          }
          final interesting =
              fields.where((f) => f.isInteresting).take(20).toList();
          final lines = interesting.map((f) => f.display).join('\n');
          final more = fields.where((f) => f.isInteresting).length > 20
              ? '\n(and more fields — ask for the full list if needed)'
              : '';
          return 'Structure at 0x${addr.toRadixString(16).toUpperCase()} '
              '(${fields.length} offsets, showing the interesting ones):\n'
              '$lines$more';
        }
        case 'save_table': {
          final filename = (call.args['filename'] ?? '').toString().trim();
          if (filename.isEmpty) {
            return 'Error: save_table needs a filename, e.g. '
                '"health-table.json".';
          }
          final build = onBuildTable;
          if (build == null) {
            return 'Error: saving a table needs the app UI.';
          }
          final entries = build();
          if (entries.isEmpty) {
            return 'Error: nothing to save yet — find some values first.';
          }
          final table = CheatTable(
            processName: entries.first.processName,
            entries: entries,
          );
          final path = CheatTable.resolveTablePath(filename);
          try {
            await table.saveToFile(path);
          } catch (_) {
            return 'Error: could not save the table to $path.';
          }
          return 'Saved ${entries.length} entries to $path.';
        }
        case 'load_table': {
          final filename = (call.args['filename'] ?? '').toString().trim();
          if (filename.isEmpty) {
            return 'Error: load_table needs a filename, e.g. '
                '"health-table.json".';
          }
          final load = onLoadTable;
          if (load == null) {
            return 'Error: loading a table needs the app UI.';
          }
          return await load(CheatTable.resolveTablePath(filename));
        }
        case 'export_trainer': {
          final export = onExportTrainer;
          if (export == null) {
            return 'Error: exporting a trainer needs the app UI.';
          }
          final folder = (call.args['folder'] ?? '').toString().trim();
          List<String>? hotkeys;
          final rawKeys = call.args['hotkeys'];
          if (rawKeys is List) {
            hotkeys = rawKeys.map((k) => k.toString()).toList();
          }
          return await export(folder, hotkeys);
        }
        case 'detect_engine': {
          final det = engine.detectEngine();
          return det.kind == EngineKind.unknown
              ? 'Engine: unknown — no Unreal GWorld signature and no '
                  'Unity runtime DLL found. Fall back to normal value '
                  'scanning.'
              : 'Engine: ${det.kind.label} (module ${det.moduleName} at '
                  '0x${det.moduleBase.toRadixString(16).toUpperCase()}).';
        }
        case 'ue_find_player': {
          final pawn = engine.ueFindPlayer();
          if (pawn == null) {
            return 'Error: could not walk to the player pawn — '
                'unsupported UE layout for this game. Fall back to value '
                'scanning.';
          }
          return 'Player pawn at '
              '0x${pawn.toRadixString(16).toUpperCase()}. Use '
              'dissect_structure on it to map its fields.';
        }
        case 'unity_info': {
          final info = engine.unityInfo();
          if (info == null) {
            return 'Not a Unity game — no GameAssembly.dll or mono.dll '
                'found.';
          }
          final shown = info.functions.take(20).join(', ');
          final more = info.functions.length > 20
              ? ' (and ${info.functions.length - 20} more)'
              : '';
          return 'Unity runtime: ${info.kind.label} at '
              '0x${info.moduleBase.toRadixString(16).toUpperCase()}. '
              'Exported runtime functions (${info.functions.length}): '
              '$shown$more';
        }
        default:
          return 'Error: unknown tool "${call.tool}".';
      }
    } catch (e) {
      return 'Error running ${call.tool}.';
    }
  }

  /// Runs one user request through the agent loop. Each step is reported via
  /// [onStep] so the UI can show what the agent is doing.
  Future<String> run(String userText, List<ChatMessage> history,
      void Function(AgentStep) onStep) async {
    // Clean the key for the selected provider and check it looks real
    // BEFORE any network request, so pasted garbage (e.g. a crash log)
    // never reaches the HTTP header.
    final config = configFor(provider);
    final key = sanitizeKey(activeKey);
    if (key.isEmpty) {
      return 'No API key set for $providerLabel. Paste your $providerLabel key in Settings first — it stays in memory only and is never saved.';
    }
    if (provider == 'custom') {
      final base = customBaseUrl.trim();
      final uri = Uri.tryParse(base);
      if (base.isEmpty ||
          uri == null ||
          !uri.isAbsolute ||
          (uri.scheme != 'https' && uri.scheme != 'http')) {
        return 'Add your custom provider\'s base URL in Settings first '
            '(like https://api.example.com/v1).';
      }
      if (model.trim().isEmpty) {
        return 'Add a model name for your custom provider in Settings '
            'first.';
      }
    }
    if (!config.isValidKey(key)) return config.invalidMessage;
    _setActiveKey(key);
    final messages = <Map<String, dynamic>>[
      {'role': 'system', 'content': _systemPrompt()},
      ...history.map((m) => {
            'role': m.role == 'tool' ? 'user' : m.role,
            'content': m.text,
          }),
      {'role': 'user', 'content': userText},
    ];
    for (var step = 0; step < 12; step++) {
      late final String content;
      try {
        content = await _complete(messages);
      } catch (e) {
        return friendlyError(e, providerLabel, config.keyHint);
      }
      final parsed = parseAssistantMessage(content);
      if (parsed is AgentReply) {
        onStep(AgentStep('reply', parsed.text));
        return parsed.text;
      }
      final call = parsed as AgentToolCall;
      onStep(AgentStep(
          'tool', '▶ ${call.tool} ${jsonEncode(call.args)}'));
      final result = await _execute(call);
      messages.add({'role': 'assistant', 'content': content});
      messages.add({
        'role': 'user',
        'content': 'Tool result (${call.tool}): $result'
      });
    }
    return 'I ran out of steps. Try a shorter, more specific instruction.';
  }
}
