// main.dart — AI Cheat Engine MVP UI.
// Three panels: processes | scanner | AI chat. Dark theme, desktop layout.
// The API key lives in memory only — it is never written to disk.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'ai_agent.dart';
import 'cheat_table.dart';
import 'memory_engine.dart';
import 'trainer_export.dart';

void main() => runApp(const AiCheatEngineApp());

/// Theme preference: auto follows the laptop clock
/// (light 07:00-19:00, dark the rest of the night).
enum AppThemeMode { auto, day, night }

class AiCheatEngineApp extends StatefulWidget {
  const AiCheatEngineApp({super.key});

  @override
  State<AiCheatEngineApp> createState() => _AiCheatEngineAppState();
}

class _AiCheatEngineAppState extends State<AiCheatEngineApp> {
  AppThemeMode _themePref = AppThemeMode.auto;
  Timer? _themeTimer;

  bool get _isDark {
    switch (_themePref) {
      case AppThemeMode.day:
        return false;
      case AppThemeMode.night:
        return true;
      case AppThemeMode.auto:
        final hour = DateTime.now().hour;
        return hour < 7 || hour >= 19;
    }
  }

  @override
  void initState() {
    super.initState();
    // Re-check the clock so Auto flips at 07:00 / 19:00 while running.
    _themeTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (_themePref == AppThemeMode.auto) setState(() {});
    });
  }

  @override
  void dispose() {
    _themeTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AI Cheat Engine',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.teal,
          brightness: Brightness.light,
        ),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.teal,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      themeMode: _isDark ? ThemeMode.dark : ThemeMode.light,
      home: HomePage(
        themePref: _themePref,
        isDark: _isDark,
        onThemePrefChanged: (m) => setState(() => _themePref = m),
      ),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.themePref,
    required this.isDark,
    required this.onThemePrefChanged,
  });

  final AppThemeMode themePref;
  final bool isDark;
  final ValueChanged<AppThemeMode> onThemePrefChanged;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  MemoryEngine? _engine;
  String? _engineError;
  AiAgent? _agent;

  List<ProcessInfo> _processes = [];
  ProcessInfo? _selectedProcess;
  ProcessInfo? _attached;
  List<ScanHit> _results = [];

  /// Live process-list search text (filters the already-loaded list).
  final _processSearchCtrl = TextEditingController();
  String _processQuery = '';

  /// Process icons, cached by exe path (null = that exe has no readable
  /// icon). Filled lazily as rows become visible; survives refreshes.
  final Map<String, Uint8List?> _iconCache = {};

  /// pid -> exe path, filled by the icon lookup (lets the cache be
  /// consulted without a second FFI call).
  final Map<int, String> _pidExePath = {};
  final Set<int> _iconLoading = {};

  /// The value type picked in the dropdown (used for the next scan).
  ValueType _selectedType = ValueType.int32;

  /// The value type the current results were scanned as. The next-scan
  /// filters must use this type — changing the dropdown clears the results.
  ValueType _scanType = ValueType.int32;

  final Map<int, _FrozenValue> _frozen = {};
  Timer? _freezeTimer;
  int? _selectedAddress;

  // Pointer chains: chains found for the last scanned address, and the
  // chain the user picked per raw address (freeze/edit resolve through it).
  List<PointerChain> _pointerChains = [];
  int? _chainsAddress;
  final Map<int, PointerChain> _addressChains = {};
  final Map<int, _FrozenValue> _frozenChains = {}; // raw address -> frozen

  /// The table loaded most recently, if any — kept so unresolved entries
  /// can be shown instead of silently dropped.
  CheatTable? _loadedTable;

  final _scanValueCtrl = TextEditingController();
  final _exactCtrl = TextEditingController();
  final _editValueCtrl = TextEditingController();
  final _chatCtrl = TextEditingController();
  final _aobCtrl = TextEditingController();

  final List<ChatMessage> _chat = [];
  bool _agentBusy = false;
  String _status = 'Not attached';

  /// Engine detected on attach ("Unreal", "Unity IL2CPP", "Unity Mono",
  /// "unknown") — shown in the footer and gates the Find player button.
  String _engineLabel = 'unknown';

  /// Models fetched from the current provider's key (Load models button,
  /// or one auto-load right after a key is saved). Kept so the next
  /// Settings open can show the dropdown without fetching again.
  /// Empty when nothing was ever fetched for [_modelsProvider].
  List<String> _availableModels = [];
  String _modelsProvider = '';

  /// One background fetch of the model list for [providerId] using the
  /// key already in memory. Silent on failure — the list is a
  /// convenience, never a blocker; manual model entry still works.
  Future<void> _autoLoadModels(String providerId, String key) async {
    final agent = _agent;
    if (agent == null || key.isEmpty) return;
    try {
      final models = await agent.fetchModelsFor(providerId, key,
          customBaseUrl: agent.customBaseUrl);
      if (!mounted) return;
      setState(() {
        _availableModels = models;
        _modelsProvider = providerId;
      });
    } catch (_) {
      // Ignore: the user can still type a model name by hand.
    }
  }

  @override
  void initState() {
    super.initState();
    try {
      _engine = MemoryEngine();
      _agent = AiAgent(_engine!);
      _agent!.onFreeze = (address, value, type) =>
          _freezeValue(address, value, type);
      _agent!.onUnfreeze = _unfreezeValue;
      _agent!.onBuildTable = _buildTableEntries;
      _agent!.onLoadTable = _loadTableFromPath;
      _agent!.onExportTrainer = _exportTrainerFromAgent;
    } catch (e) {
      _engineError = 'Could not load memory_engine.dll: $e';
      _agent = null;
    }
    _refreshProcesses();
  }

  @override
  void dispose() {
    _freezeTimer?.cancel();
    _engine?.detach();
    _processSearchCtrl.dispose();
    _scanValueCtrl.dispose();
    _exactCtrl.dispose();
    _editValueCtrl.dispose();
    _chatCtrl.dispose();
    _aobCtrl.dispose();
    super.dispose();
  }

  // ---------- processes ----------

  void _refreshProcesses() {
    final engine = _engine;
    if (engine == null) return;
    setState(() {
      _processes = engine.listProcesses()
        ..sort((a, b) =>
            a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    });
  }

  /// The process list after the search filter — case-insensitive partial
  /// match on the name, over the already-loaded list (no re-scan per
  /// keystroke). Empty query shows the full list.
  List<ProcessInfo> get _filteredProcesses {
    if (_processQuery.isEmpty) return _processes;
    final q = _processQuery.toLowerCase();
    return _processes
        .where((p) => p.name.toLowerCase().contains(q))
        .toList();
  }

  /// Cached icon PNG bytes for a row, or null when not loaded yet or the
  /// exe has no readable icon (placeholder shows in both cases).
  Uint8List? _cachedIconFor(ProcessInfo p) {
    final path = _pidExePath[p.pid];
    return path == null ? null : _iconCache[path];
  }

  /// Lazily fetches one process's icon (once per pid) and caches it by
  /// exe path, so filtered rows never re-extract. Runs off the build so
  /// a slow disk never freezes a frame; a failed lookup just leaves the
  /// placeholder. Never throws.
  void _ensureIconLoaded(ProcessInfo p) {
    final engine = _engine;
    if (engine == null || _iconLoading.contains(p.pid)) return;
    final knownPath = _pidExePath[p.pid];
    if (knownPath != null && _iconCache.containsKey(knownPath)) return;
    _iconLoading.add(p.pid);
    Future(() {
      try {
        return engine.processIcon(p.pid);
      } catch (_) {
        return const ProcessIcon('', null);
      }
    }).then((icon) {
      _iconLoading.remove(p.pid);
      if (!mounted) return;
      if (icon.exePath.isNotEmpty) {
        _pidExePath[p.pid] = icon.exePath;
        if (!_iconCache.containsKey(icon.exePath)) {
          setState(() => _iconCache[icon.exePath] = icon.png);
        }
      }
    });
  }

  /// The 20px icon for a process row: the program's own icon when loaded,
  /// a neutral placeholder while loading or when it has no readable icon.
  Widget _processIconWidget(ProcessInfo p) {
    final png = _cachedIconFor(p);
    if (png != null) {
      return Image.memory(
        png,
        width: 20,
        height: 20,
        errorBuilder: (_, __, ___) =>
            const Icon(Icons.apps, size: 20),
      );
    }
    _ensureIconLoaded(p);
    return const Icon(Icons.apps, size: 20);
  }

  void _attach() {
    final engine = _engine;
    final proc = _selectedProcess;
    if (engine == null || proc == null) return;
    if (engine.attach(proc.pid)) {
      // Detect the engine right after attaching — a failed detection
      // must not block the attach, it just leaves the label "unknown".
      String engineLabel = 'unknown';
      try {
        engineLabel = engine.detectEngine().kind.label;
      } catch (_) {
        engineLabel = 'unknown';
      }
      setState(() {
        _attached = proc;
        _agent?.attachedName = proc.name;
        _results = [];
        _frozen.clear();
        _frozenChains.clear();
        _addressChains.clear();
        _pointerChains = [];
        _chainsAddress = null;
        _scanType = _selectedType;
        _engineLabel = engineLabel;
        _status =
            'Attached to ${proc.name} (${proc.pid}) · Engine: $engineLabel';
      });
    } else {
      setState(() => _status = 'Could not attach to ${proc.name} — try '
          'running the app as administrator.');
    }
  }

  void _detach() {
    _engine?.detach();
    _freezeTimer?.cancel();
    _freezeTimer = null;
    setState(() {
      _attached = null;
      _agent?.attachedName = '';
      _results = [];
      _frozen.clear();
      _frozenChains.clear();
      _addressChains.clear();
      _pointerChains = [];
      _chainsAddress = null;
      _scanType = _selectedType;
      _engineLabel = 'unknown';
      _status = 'Not attached';
    });
  }

  // ---------- scanning ----------

  /// Parses the value field for the selected type, or null with a short
  /// human message in the status line when it does not parse.
  Object? _parseScanValue(String text) {
    final type = _selectedType;
    if (type == ValueType.string) {
      final v = text.trim();
      if (v.isEmpty) {
        setState(() => _status = 'Enter some text to scan for.');
        return null;
      }
      if (v.length > 64) {
        setState(() => _status = 'Text too long — at most 64 characters.');
        return null;
      }
      return v;
    }
    if (type == ValueType.byte) {
      final v = int.tryParse(text.trim());
      if (v == null || v < 0 || v > 255) {
        setState(() => _status = 'Enter a byte value (0–255).');
        return null;
      }
      return v;
    }
    if (type == ValueType.int32) {
      final v = int.tryParse(text.trim());
      if (v == null) {
        setState(() => _status = 'Enter a whole number to scan for.');
        return null;
      }
      return v;
    }
    final v = double.tryParse(text.trim());
    if (v == null) {
      setState(() => _status = 'Enter a number (decimals allowed).');
      return null;
    }
    return v;
  }

  void _firstScan() {
    final engine = _engine;
    if (engine == null || !engine.isAttached) {
      setState(() => _status = 'Attach to a process first.');
      return;
    }
    final value = _parseScanValue(_scanValueCtrl.text);
    if (value == null) return;
    try {
      final hits = engine.firstScanTyped(_selectedType, value);
      setState(() {
        _results = hits;
        _agent?.lastResults = hits;
        _agent?.lastScanType = _selectedType;
        _addressChains.clear();
        _frozenChains.clear();
        _pointerChains = [];
        _chainsAddress = null;
        _scanType = _selectedType;
        _status = 'First scan for $value (${_selectedType.label}): '
            '${hits.length} addresses found.';
      });
    } on ArgumentError catch (e) {
      setState(() => _status = e.message);
    } catch (e) {
      setState(() => _status = 'Scan failed: $e');
    }
  }

  // ---------- AOB scan ----------

  Future<void> _aobScan() async {
    final engine = _engine;
    if (engine == null || !engine.isAttached) {
      setState(() => _status = 'Attach to a process first.');
      return;
    }
    late AobPattern pattern;
    try {
      pattern = AobPattern.parse(_aobCtrl.text);
    } on FormatException catch (e) {
      // Short, human message — no crash, no stack trace.
      setState(() => _status = e.message);
      return;
    }
    setState(() => _status = 'AOB scan running…');
    final result = await Future(() => engine.aobScan(pattern));
    if (!mounted) return;
    setState(() {
      // AOB hits become the results list, so they can be read, frozen,
      // edited, and pointer-scanned exactly like value-scan results.
      _results = result.addresses
          .map((a) => ScanHit(a, engine.readInt32(a) ?? 0))
          .toList();
      _agent?.lastResults = _results;
      _addressChains.clear();
      _frozenChains.clear();
      _pointerChains = [];
      _chainsAddress = null;
      _status = result.truncated
          ? 'AOB scan: ${result.total} matches '
              '(showing first ${result.addresses.length}).'
          : 'AOB scan: ${result.total} match(es) found.';
    });
  }

  void _nextScan(ScanFilter filter, {Object? exactValue}) {
    final engine = _engine;
    if (engine == null || !engine.isAttached) {
      setState(() => _status = 'Attach to a process first.');
      return;
    }
    try {
      final hits = engine.nextScanTyped(_scanType, filter,
          exactValue: exactValue);
      setState(() {
        _results = hits;
        _agent?.lastResults = hits;
        _status = 'Filter ${filter.name}: ${hits.length} addresses left.';
      });
    } catch (e) {
      setState(() => _status = 'Scan failed: $e');
    }
  }

  void _refreshValues() {
    final engine = _engine;
    if (engine == null) return;
    var ok = 0;
    for (final hit in _results) {
      final v = engine.readTyped(_effectiveAddress(hit.address), hit.type);
      if (v != null) {
        hit.value = v;
        ok++;
      }
    }
    setState(() => _status = 'Refreshed $ok values.');
  }

  // ---------- pointer chains ----------

  /// The address to actually read/write for a result: the resolved chain
  /// when the user picked one for it, otherwise the raw address.
  int _effectiveAddress(int rawAddress) {
    final chain = _addressChains[rawAddress];
    if (chain == null) return rawAddress;
    return _engine?.resolvePointerChain(chain) ?? rawAddress;
  }

  bool _isFrozen(int rawAddress) =>
      _frozen.containsKey(rawAddress) ||
      _frozenChains.containsKey(rawAddress);

  Future<void> _pointerScan() async {
    final engine = _engine;
    final address = _selectedAddress;
    if (engine == null || address == null || !engine.isAttached) return;
    setState(() => _status =
        'Pointer scan running — this can take a few seconds…');
    final chains = await Future(() => engine.findPointers(address));
    if (!mounted) return;
    setState(() {
      _pointerChains = chains;
      _chainsAddress = address;
      _status = chains.isEmpty
          ? 'Pointer scan: no stable chains found for '
              '0x${address.toRadixString(16).toUpperCase()}.'
          : 'Pointer scan: ${chains.length} chain(s) found.';
    });
    if (chains.isNotEmpty) _showChainsDialog();
  }

  Future<void> _showChainsDialog() async {
    final address = _chainsAddress;
    if (address == null || _pointerChains.isEmpty) return;
    final picked = await showDialog<PointerChain>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
            'Pointer chains for 0x${address.toRadixString(16).toUpperCase()}'),
        content: SizedBox(
          width: 560,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: _pointerChains.length,
            itemBuilder: (ctx, i) {
              final chain = _pointerChains[i];
              return ListTile(
                title: Text(chain.display,
                    style: const TextStyle(fontSize: 13)),
                subtitle: Text(
                    '${chain.offsets.length}-level chain — survives a restart'),
                onTap: () => Navigator.pop(ctx, chain),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, null),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
    if (picked != null) {
      setState(() {
        _addressChains[address] = picked;
        _status = 'Using chain: ${picked.display}';
      });
    }
  }

  void _clearChain() {
    final address = _selectedAddress;
    if (address == null) return;
    setState(() {
      _addressChains.remove(address);
      _frozenChains.remove(address);
      _status = 'Chain cleared — using the raw address again.';
    });
  }

  // ---------- cheat tables ----------

  /// Build table entries from the current results list: a picked pointer
  /// chain when one exists (stable across restarts), otherwise the raw
  /// address (which may not survive a restart). Frozen state is kept.
  List<TableEntry> _buildTableEntries() {
    final proc = _attached?.name ?? '';
    return _results.map((hit) {
      final chain = _addressChains[hit.address];
      final frozen = _frozen[hit.address] ?? _frozenChains[hit.address];
      return TableEntry(
        description:
            '${hit.type.label} ${hit.displayValue} @ ${hit.hexAddress}',
        processName: proc,
        type: hit.type,
        chain: chain,
        rawAddress: chain == null ? hit.address : null,
        frozenValue: frozen?.value,
        frozen: frozen != null,
      );
    }).toList();
  }

  Future<void> _saveTable() async {
    if (_results.isEmpty) {
      setState(() => _status = 'Nothing to save — find some values first.');
      return;
    }
    final table = CheatTable(
      processName: _attached?.name ?? '',
      entries: _buildTableEntries(),
    );
    try {
      // file_picker 13 writes the bytes itself and returns the picked
      // location as a Uri (null when the user cancels).
      final uri = await FilePicker.saveFile(
        dialogTitle: 'Save cheat table',
        fileName: 'ai-cheat-engine-table.json',
        bytes: utf8.encode(table.toJsonString()),
        allowedExtensions: ['json'],
      );
      if (uri == null) return; // user cancelled
      setState(() => _status = 'Table saved: ${table.entries.length} '
          'entries to ${uri.toFilePath()}');
    } catch (_) {
      setState(() => _status = 'Could not save the table.');
    }
  }

  Future<void> _loadTable() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: 'Load cheat table',
      type: FileType.custom,
      allowedExtensions: ['json'],
    );
    if (files.isEmpty) return; // user cancelled
    final path = files.first.path;
    if (path == null) return;
    await _loadTableFromPath(path);
  }

  /// Load a table file: attach to its process by name when it is running,
  /// re-resolve every pointer chain, show the live values, and re-freeze
  /// frozen entries. Returns a short status message (also shown in the
  /// status line). Used by the Load button and by the agent's load_table.
  Future<String> _loadTableFromPath(String path) async {
    final engine = _engine;
    if (engine == null) return 'Engine not loaded.';
    late final CheatTable table;
    try {
      table = await CheatTable.loadFromFile(path);
    } catch (_) {
      const msg =
          'Could not load that table — is it a table this app saved?';
      if (mounted) setState(() => _status = msg);
      return msg;
    }
    if (table.entries.isEmpty) {
      const msg = 'That table has no entries.';
      if (mounted) setState(() => _status = msg);
      return msg;
    }
    // Find the game's process by name (exact match, case-insensitive).
    final matches = engine.listProcesses().where((p) =>
        p.name.toLowerCase() == table.processName.toLowerCase()).toList();
    if (matches.isEmpty) {
      final msg = 'Table is for ${table.processName}, which is not running '
          '— start the game first.';
      if (mounted) setState(() => _status = msg);
      return msg;
    }
    final proc = matches.first;
    if (_attached?.pid != proc.pid) {
      engine.detach();
      if (!engine.attach(proc.pid)) {
        const msg = 'Could not attach to the game — try running the '
            'app as administrator.';
        if (mounted) setState(() => _status = msg);
        return msg;
      }
    }
    table.resolve(engine);
    final resolved = table.entries.where((e) => !e.unresolved).toList();
    final unresolved = table.entries.where((e) => e.unresolved).toList();
    // Rebuild the results from the resolved entries (plain assignments;
    // one setState at the end refreshes the UI).
    _attached = proc;
    _agent?.attachedName = proc.name;
    _loadedTable = table;
    _selectedAddress = null;
    _results = resolved
        .map((e) => ScanHit(e.resolvedAddress!, e.liveValue!, e.type))
        .toList();
    _agent?.lastResults = _results;
    _addressChains.clear();
    for (final e in resolved) {
      if (e.chain != null) {
        _addressChains[e.resolvedAddress!] = e.chain!;
      }
    }
    _frozen.clear();
    _frozenChains.clear();
    for (final e in resolved) {
      if (e.frozen && e.frozenValue != null) {
        if (e.chain != null) {
          _freezeChainValue(e.resolvedAddress!, e.frozenValue!, e.type);
        } else {
          _freezeValue(e.resolvedAddress!, e.frozenValue!, e.type);
        }
        // Write the frozen value once now (the timer keeps it there after
        // this) and show it in the row — otherwise the row keeps the
        // pre-freeze read until the next manual Refresh.
        engine.writeTyped(e.resolvedAddress!, e.type, e.frozenValue!);
        _results
            .firstWhere((h) => h.address == e.resolvedAddress)
            .value = e.frozenValue!;
      }
    }
    if (_frozen.isEmpty && _frozenChains.isEmpty) {
      _freezeTimer?.cancel();
      _freezeTimer = null;
    }
    _pointerChains = [];
    _chainsAddress = null;
    _scanType = _results.isEmpty ? _selectedType : _results.first.type;
    _selectedType = _scanType;
    final msg = 'Table loaded: ${resolved.length} resolved, '
        '${unresolved.length} could not resolve.'
        '${unresolved.isEmpty ? '' : ' See below for the ones that failed.'}';
    if (mounted) setState(() => _status = msg);
    return msg;
  }

  // ---------- trainer export ----------

  /// Export the current results as a standalone trainer: a folder with
  /// the generic trainer exe, a .ctj table (with hotkeys), and
  /// memory_engine.dll. The button flow lets the user pick each cheat's
  /// hotkey first (F1, F2, F3… by default, in table order) and then the
  /// output folder.
  Future<void> _exportTrainer() async {
    final entries = _buildTableEntries();
    if (entries.isEmpty) {
      setState(() => _status = 'Nothing to export — find some values first.');
      return;
    }
    final toggleable =
        entries.where(TrainerExport.isToggleable).toList(growable: false);
    if (toggleable.isEmpty) {
      setState(() => _status =
          'Nothing to export — freeze a value first (tick the ❄ box), '
          'so the trainer has something to apply.');
      return;
    }
    // Hotkey picker: one dropdown per toggleable entry, defaults F1, F2…
    final assigned = TrainerExport.assignHotkeys(entries);
    final picks = <int, String>{};
    for (var i = 0; i < entries.length; i++) {
      if (TrainerExport.isToggleable(entries[i])) {
        picks[i] = assigned[i] ?? 'None';
      }
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('Export trainer'),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                    'Pick a hotkey for each cheat. F1, F2, F3… by default, '
                    'in table order. The trainer toggles a cheat on its '
                    'hotkey (or a double-click).'),
                const SizedBox(height: 12),
                for (var i = 0; i < entries.length; i++)
                  if (TrainerExport.isToggleable(entries[i]))
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(entries[i].description,
                                style: const TextStyle(fontSize: 13)),
                          ),
                          DropdownButton<String>(
                            value: picks[i],
                            items: [
                              for (final k in TrainerExport.functionKeys)
                                DropdownMenuItem(value: k, child: Text(k)),
                              const DropdownMenuItem(
                                  value: 'None', child: Text('None')),
                            ],
                            onChanged: (v) => setDialogState(() {
                              if (v != null) picks[i] = v;
                            }),
                          ),
                        ],
                      ),
                    ),
                if (entries.length > toggleable.length)
                  Text(
                      '${entries.length - toggleable.length} entr${entries.length - toggleable.length == 1 ? 'y' : 'ies'} skipped — no frozen value.',
                      style: const TextStyle(fontSize: 12)),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Choose folder'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: 'Choose a folder for the trainer',
    );
    if (dir == null) return; // user cancelled
    await _runTrainerExport(entries, dir, _hotkeysFor(entries, picks));
  }

  /// The hotkey list for [TrainerExport.export], aligned to the toggleable
  /// entries in table order ("None" for entries the user left without one).
  List<String> _hotkeysFor(
      List<TableEntry> entries, Map<int, String> picks) {
    final out = <String>[];
    for (var i = 0; i < entries.length; i++) {
      if (TrainerExport.isToggleable(entries[i])) {
        out.add(picks[i] ?? 'None');
      }
    }
    return out;
  }

  /// Shared by the button flow and the agent's export_trainer: run the
  /// export and show the result in the status line.
  Future<String> _runTrainerExport(List<TableEntry> entries, String dir,
      List<String>? hotkeys) async {
    final table = CheatTable(
      processName:
          entries.isEmpty ? '' : entries.first.processName,
      entries: entries,
    );
    try {
      final result = await TrainerExport.export(
        table: table,
        outputDir: dir,
        hotkeyOverrides: hotkeys,
      );
      if (mounted) setState(() => _status = result.message);
      return result.message;
    } on StateError catch (e) {
      final msg = e.message;
      if (mounted) setState(() => _status = msg);
      return msg;
    } catch (_) {
      const msg = 'Could not export the trainer.';
      if (mounted) setState(() => _status = msg);
      return msg;
    }
  }

  /// Agent's export_trainer: same export, no dialog — the folder comes
  /// from the tool call (empty = a "trainers" folder next to the app).
  Future<String> _exportTrainerFromAgent(
      String folder, List<String>? hotkeys) async {
    final entries = _buildTableEntries();
    if (entries.isEmpty) {
      return 'Error: nothing to export yet — find some values first.';
    }
    return _runTrainerExport(entries, folder, hotkeys);
  }

  // ---------- disassembly / what-writes ----------

  Future<void> _showDisassembly() async {
    final engine = _engine;
    final address = _selectedAddress;
    if (engine == null || address == null || !engine.isAttached) return;
    late final List<DisassembledInstruction> insns;
    try {
      insns = engine.disassemble(address, count: 16);
    } catch (_) {
      setState(() => _status = 'Disassembly failed.');
      return;
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
            'Code at 0x${address.toRadixString(16).toUpperCase()}'),
        content: SizedBox(
          width: 640,
          child: insns.isEmpty
              ? const Text(
                  'Nothing to show — the address could not be read.')
              : ListView.builder(
                  shrinkWrap: true,
                  itemCount: insns.length,
                  itemBuilder: (ctx, i) => Text(
                    insns[i].display,
                    style: const TextStyle(
                        fontFamily: 'Consolas', fontSize: 12),
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _startWhatWrites() async {
    final engine = _engine;
    final address = _selectedAddress;
    if (engine == null || address == null || !engine.isAttached) return;
    final hit = _results
        .where((h) => h.address == address)
        .firstOrNull;
    // The breakpoint size matches the value's size (a byte watch is 1).
    final length = hit == null
        ? 4
        : (hit.type == ValueType.string ? 1 : hit.type.fixedSize);
    late final int watchId;
    try {
      watchId = engine.startWhatWrites(address, length: length);
    } catch (_) {
      setState(() => _status = 'Could not start the watch.');
      return;
    }
    if (watchId == 0) {
      setState(() => _status = 'Could not start the watch.');
      return;
    }
    final writers = <int>[];
    final writerLines = <String>[];
    var note = 'Watching — change the value in the game…';
    var stopped = false;
    var closed = false;
    Timer? timer;
    final startedAt = DateTime.now();
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          timer ??= Timer.periodic(const Duration(milliseconds: 300), (_) {
            if (closed) {
              timer?.cancel();
              return;
            }
            final poll = engine.pollWhatWrites(watchId);
            if (!poll.startedOk && poll.done) {
              note = 'Could not attach the debugger — is another '
                  'debugger already attached to this process?';
              stopped = true;
            } else {
              for (final w in poll.writers) {
                if (!writers.contains(w)) {
                  writers.add(w);
                  final insns = engine.disassemble(w, count: 3);
                  writerLines.add(insns.isEmpty
                      ? '0x${w.toRadixString(16).toUpperCase()}'
                      : insns.first.display);
                }
              }
              if (writers.isNotEmpty) {
                note = 'Found ${writers.length} writer(s).';
              }
            }
            if (DateTime.now().difference(startedAt).inSeconds >= 20 &&
                !stopped) {
              note = 'Watch timed out after 20s — nothing wrote to '
                  'the value.';
              stopped = true;
            }
            if (stopped) timer?.cancel();
            if (ctx.mounted) setDialogState(() {});
          });
          return AlertDialog(
            title: Text('What writes to '
                '0x${address.toRadixString(16).toUpperCase()}?'),
            content: SizedBox(
              width: 640,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(note),
                  if (writerLines.isNotEmpty) const SizedBox(height: 12),
                  ...writerLines.map((l) => Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(l,
                            style: const TextStyle(
                                fontFamily: 'Consolas', fontSize: 12)),
                      )),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  stopped = true;
                  timer?.cancel();
                  Navigator.pop(ctx);
                },
                child: const Text('Stop'),
              ),
            ],
          );
        },
      ),
    );
    closed = true;
    timer?.cancel();
    engine.stopWhatWrites(watchId);
    if (!mounted) return;
    setState(() {
      _status = writers.isEmpty
          ? 'What-writes watch stopped — no writer found.'
          : 'What-writes found ${writers.length} writer(s).';
    });
  }

  // ---------- Unreal player traversal ----------

  /// Unreal: walk GWorld → … → AcknowledgedPawn and jump to the pawn
  /// address, so the Dissect/scan tools work on it. The pawn's fields
  /// (health, position…) are found with Dissect — their offsets differ
  /// per game, so the pawn address itself is the result, not a value.
  void _findPlayer() {
    final engine = _engine;
    if (engine == null || _attached == null) return;
    setState(() => _status = 'Finding player pawn…');
    final pawn = engine.ueFindPlayer();
    if (pawn == null) {
      setState(() => _status = 'Could not find the player pawn — '
          'unsupported UE layout for this game.');
      return;
    }
    final value = engine.readInt32(pawn);
    setState(() {
      _results = [
        if (value != null) ScanHit(pawn, value, ValueType.int32),
      ];
      _selectedAddress = pawn;
      _scanType = ValueType.int32;
      _selectedType = ValueType.int32;
      _status = 'Player pawn at 0x${pawn.toRadixString(16).toUpperCase()} — '
          'use Dissect to map its fields.';
    });
  }

  // ---------- structure dissect ----------

  /// Map the structure around the selected address: one row per 4-byte
  /// offset with the best-guess field type and value. Tapping a row adds
  /// that field to the results list (so health + ammo + position can all
  /// be frozen/edited from one dissect). The dialog stays open so
  /// several fields can be added in a row.
  Future<void> _showDissect() async {
    final engine = _engine;
    final address = _selectedAddress;
    if (engine == null || address == null || !engine.isAttached) return;
    late final List<DissectField> fields;
    try {
      fields = engine.dissect(address, size: 256);
    } catch (_) {
      setState(() => _status = 'Dissect failed.');
      return;
    }
    if (!mounted) return;
    final added = <int>{};
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(
              'Structure at 0x${address.toRadixString(16).toUpperCase()}'),
          content: SizedBox(
            width: 640,
            child: fields.isEmpty
                ? const Text(
                    'Nothing to show — the address could not be read.')
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: fields.length,
                    itemBuilder: (ctx, i) {
                      final f = fields[i];
                      final isAdded = added.contains(f.address);
                      return ListTile(
                        dense: true,
                        title: Text(
                          f.display,
                          style: const TextStyle(
                              fontFamily: 'Consolas', fontSize: 12),
                        ),
                        trailing: isAdded
                            ? const Text('✓ added',
                                style: TextStyle(fontSize: 12))
                            : null,
                        onTap: () {
                          if (isAdded) return;
                          setState(() {
                            if (!_results.any(
                                (h) => h.address == f.address)) {
                              _results.add(ScanHit(
                                  f.address, f.bestValue, f.bestType));
                              _agent?.lastResults = _results;
                            }
                            _status =
                                'Added ${f.hexOffset} (${f.bestType.label} '
                                '${f.bestDisplay}) to the list.';
                          });
                          setDialogState(() {
                            added.add(f.address);
                          });
                        },
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Close'),
            ),
          ],
        ),
      ),
    );
  }

  // ---------- freeze / edit ----------

  void _startFreezeTimer() {
    _freezeTimer ??= Timer.periodic(
      const Duration(milliseconds: 250),
      (_) {
        for (final entry in _frozen.entries) {
          _engine?.writeTyped(
              entry.key, entry.value.type, entry.value.value);
        }
        // Chain freezes resolve the chain on every tick, so they keep
        // working after the game restarts and the base address moves.
        for (final entry in _frozenChains.entries) {
          final chain = _addressChains[entry.key];
          final addr =
              chain == null ? null : _engine?.resolvePointerChain(chain);
          if (addr != null) {
            _engine?.writeTyped(addr, entry.value.type, entry.value.value);
          }
        }
      },
    );
  }

  void _freezeValue(int address, Object value, ValueType type) {
    _frozen[address] = _FrozenValue(value, type);
    _startFreezeTimer();
    setState(() {});
  }

  void _freezeChainValue(int address, Object value, ValueType type) {
    _frozenChains[address] = _FrozenValue(value, type);
    _startFreezeTimer();
    setState(() {});
  }

  void _unfreezeValue(int address) {
    _frozen.remove(address);
    _frozenChains.remove(address);
    if (_frozen.isEmpty && _frozenChains.isEmpty) {
      _freezeTimer?.cancel();
      _freezeTimer = null;
    }
    setState(() {});
  }

  void _setValue() {
    final engine = _engine;
    final address = _selectedAddress;
    if (engine == null || address == null) return;
    final hit = _results.firstWhere(
        (h) => h.address == address,
        orElse: () => ScanHit(address, 0));
    final text = _editValueCtrl.text.trim();
    Object? value;
    if (hit.type == ValueType.string) {
      if (text.isEmpty) {
        setState(() => _status = 'Enter some text for the new value.');
        return;
      }
      value = text;
    } else if (hit.type == ValueType.byte) {
      final parsed = int.tryParse(text);
      if (parsed == null || parsed < 0 || parsed > 255) {
        setState(() => _status = 'Enter a byte value (0–255).');
        return;
      }
      value = parsed;
    } else if (hit.type == ValueType.int32) {
      value = int.tryParse(text);
      if (value == null) {
        setState(() => _status = 'Enter a whole number for the new value.');
        return;
      }
    } else {
      value = double.tryParse(text);
      if (value == null) {
        setState(() => _status = 'Enter a number for the new value.');
        return;
      }
    }
    final target = _effectiveAddress(address);
    try {
      if (engine.writeTyped(target, hit.type, value)) {
        setState(() {
          _status = 'Wrote $value to '
              '0x${target.toRadixString(16).toUpperCase()}.';
          _refreshValues();
        });
      } else {
        setState(() => _status = 'Write failed — address may be invalid.');
      }
    } on ArgumentError catch (e) {
      setState(() => _status = e.message);
    }
  }

  // ---------- AI chat ----------

  Future<void> _sendChat() async {
    final text = _chatCtrl.text.trim();
    if (text.isEmpty || _agentBusy) return;
    final agent = _agent;
    _chatCtrl.clear();
    setState(() {
      _chat.add(ChatMessage('user', text));
      _agentBusy = true;
    });
    if (agent == null) {
      setState(() {
        _chat.add(ChatMessage('assistant',
            'The memory engine failed to load, so the agent cannot run.'));
        _agentBusy = false;
      });
      return;
    }
    final reply = await agent.run(
      text,
      List.of(_chat),
      (step) {
        setState(() => _chat.add(ChatMessage('tool',
            step.kind == 'tool' ? step.text : '🤖 ${step.text}')));
      },
    );
    setState(() {
      _chat.add(ChatMessage('assistant', reply));
      _results = agent.lastResults;
      _agentBusy = false;
      if (agent.lastResults.isNotEmpty) {
        // The agent's scan type becomes the panel's scan type, so the
        // filter buttons and edit field match what the agent found.
        _scanType = agent.lastResults.first.type;
        _selectedType = _scanType;
      }
      if (agent.lastPointerChains.isNotEmpty) {
        _pointerChains = agent.lastPointerChains;
        _chainsAddress = agent.lastPointerChainAddress;
      }
    });
    if (agent.lastPointerChains.isNotEmpty) _showChainsDialog();
  }

  String _footerText() {
    final agent = _agent;
    if (agent == null) return 'Engine not loaded.';
    final label = agent.providerLabel;
    final enginePart =
        _attached == null ? '' : ' · Engine: $_engineLabel';
    if (agent.activeKey.isEmpty) {
      return 'No $label API key — tap the key icon to add one.$enginePart';
    }
    return 'API key set (memory only). $label · ${agent.model}$enginePart';
  }

  Future<void> _showSettingsDialog() async {
    final agent = _agent;
    if (agent == null) return;
    final openRouterKeyCtrl = TextEditingController(text: agent.apiKey);
    final cohereKeyCtrl = TextEditingController(text: agent.cohereApiKey);
    final openAiKeyCtrl = TextEditingController(text: agent.openAiApiKey);
    final deepSeekKeyCtrl =
        TextEditingController(text: agent.deepSeekApiKey);
    final geminiKeyCtrl = TextEditingController(text: agent.geminiApiKey);
    final anthropicKeyCtrl =
        TextEditingController(text: agent.anthropicApiKey);
    final groqKeyCtrl = TextEditingController(text: agent.groqApiKey);
    final customKeyCtrl = TextEditingController(text: agent.customApiKey);
    final customNameCtrl =
        TextEditingController(text: agent.customProviderName);
    final customBaseUrlCtrl =
        TextEditingController(text: agent.customBaseUrl);
    final modelCtrl = TextEditingController(text: agent.model);
    String provider = agent.provider;
    String? keyError;
    String? customError;

    // Models fetched from this provider's key (Load models button).
    // Starts with the stashed list when the dialog opens for the same
    // provider it was fetched for; otherwise empty until loaded.
    List<String> loadedModels =
        provider == _modelsProvider ? List.of(_availableModels) : [];
    String? modelsNote;
    bool modelsNoteIsError = false;
    bool loadingModels = false;

    TextEditingController keyCtrlFor(String p) {
      switch (p) {
        case 'cohere':
          return cohereKeyCtrl;
        case 'openai':
          return openAiKeyCtrl;
        case 'deepseek':
          return deepSeekKeyCtrl;
        case 'gemini':
          return geminiKeyCtrl;
        case 'anthropic':
          return anthropicKeyCtrl;
        case 'groq':
          return groqKeyCtrl;
        case 'custom':
          return customKeyCtrl;
        default:
          return openRouterKeyCtrl;
      }
    }
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('Settings'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DropdownButtonFormField<String>(
                  value: provider,
                  decoration: const InputDecoration(
                    labelText: 'Provider',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(
                        value: 'openrouter', child: Text('OpenRouter')),
                    DropdownMenuItem(
                        value: 'cohere', child: Text('Cohere')),
                    DropdownMenuItem(
                        value: 'openai', child: Text('OpenAI')),
                    DropdownMenuItem(
                        value: 'deepseek', child: Text('DeepSeek')),
                    DropdownMenuItem(
                        value: 'gemini', child: Text('Google Gemini')),
                    DropdownMenuItem(
                        value: 'anthropic', child: Text('Anthropic')),
                    DropdownMenuItem(
                        value: 'groq', child: Text('Groq')),
                    DropdownMenuItem(
                        value: 'custom', child: Text('Custom')),
                  ],
                  onChanged: (v) {
                    if (v == null) return;
                    setDialogState(() {
                      // Switching provider resets the model field to that
                      // provider's default, unless the user typed a custom
                      // model — then their choice is left alone.
                      final oldDefault = AiAgent.defaultModelFor(provider);
                      if (modelCtrl.text.trim().isEmpty ||
                          modelCtrl.text.trim() == oldDefault) {
                        modelCtrl.text = AiAgent.defaultModelFor(v);
                      }
                      provider = v;
                      keyError = null;
                      customError = null;
                      loadedModels = v == _modelsProvider
                          ? List.of(_availableModels)
                          : [];
                      modelsNote = null;
                      modelsNoteIsError = false;
                    });
                  },
                ),
                const SizedBox(height: 12),
                if (provider == 'custom') ...[
                  TextField(
                    controller: customNameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Provider name',
                      hintText: 'e.g. My Provider',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: customBaseUrlCtrl,
                    onChanged: (_) {
                      if (customError != null) {
                        setDialogState(() => customError = null);
                      }
                    },
                    decoration: const InputDecoration(
                      labelText: 'Base URL',
                      hintText: 'https://api.example.com/v1',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (customError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        customError!,
                        style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(ctx).colorScheme.error),
                      ),
                    ),
                  const SizedBox(height: 12),
                ],
                TextField(
                  controller: keyCtrlFor(provider),
                  obscureText: true,
                  onChanged: (_) {
                    if (keyError != null) {
                      setDialogState(() => keyError = null);
                    }
                  },
                  decoration: InputDecoration(
                    labelText:
                        '${AiAgent.configFor(provider).label} API key',
                    hintText: AiAgent.keyPlaceholderFor(provider),
                    border: const OutlineInputBorder(),
                  ),
                ),
                if (keyError != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      keyError!,
                      style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(ctx).colorScheme.error),
                    ),
                  ),
                const SizedBox(height: 12),
                const Text(
                  'Keys are kept in memory only and are never saved to disk.',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 16),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextField(
                        controller: modelCtrl,
                        decoration: InputDecoration(
                          labelText: 'Model',
                          hintText: provider == 'custom'
                              ? 'e.g. my-model'
                              : AiAgent.defaultModelFor(provider),
                          border: const OutlineInputBorder(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonal(
                      onPressed: loadingModels
                          ? null
                          : () async {
                              final config = AiAgent.configFor(provider);
                              final cleanKey = AiAgent.sanitizeKey(
                                  keyCtrlFor(provider).text);
                              if (cleanKey.isEmpty) {
                                setDialogState(() {
                                  modelsNote =
                                      'Paste your ${config.label} key first, then load the models it can use.';
                                  modelsNoteIsError = true;
                                });
                                return;
                              }
                              if (!config.isValidKey(cleanKey)) {
                                setDialogState(() {
                                  modelsNote = config.invalidMessage;
                                  modelsNoteIsError = true;
                                });
                                return;
                              }
                              setDialogState(() {
                                loadingModels = true;
                                modelsNote = null;
                              });
                              try {
                                final models =
                                    await agent.fetchModelsFor(provider,
                                        cleanKey,
                                        customBaseUrl:
                                            customBaseUrlCtrl.text.trim());
                                if (!ctx.mounted) return;
                                setDialogState(() {
                                  loadingModels = false;
                                  loadedModels = models;
                                  modelsNote =
                                      '${models.length} models from ${config.label} — pick one below, or type a model id above.';
                                  modelsNoteIsError = false;
                                });
                              } catch (e) {
                                if (!ctx.mounted) return;
                                setDialogState(() {
                                  loadingModels = false;
                                  modelsNote = e
                                      .toString()
                                      .replaceFirst('Exception: ', '')
                                      .replaceFirst('HttpException: ', '');
                                  modelsNoteIsError = true;
                                });
                              }
                            },
                      child:
                          Text(loadingModels ? 'Loading…' : 'Load models'),
                    ),
                  ],
                ),
                if (loadedModels.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    value: loadedModels.contains(modelCtrl.text.trim())
                        ? modelCtrl.text.trim()
                        : null,
                    hint: const Text('Pick a model'),
                    decoration: const InputDecoration(
                      labelText: 'Models from your key',
                      border: OutlineInputBorder(),
                    ),
                    items: loadedModels
                        .map((m) =>
                            DropdownMenuItem(value: m, child: Text(m)))
                        .toList(),
                    onChanged: (v) {
                      if (v == null) return;
                      setDialogState(() => modelCtrl.text = v);
                    },
                  ),
                ],
                if (modelsNote != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      modelsNote!,
                      style: TextStyle(
                          fontSize: 12,
                          color: modelsNoteIsError
                              ? Theme.of(ctx).colorScheme.error
                              : null),
                    ),
                  ),
                const SizedBox(height: 6),
                const Text(
                  'Any chat model on the selected provider works — use the full model id.',
                  style: TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                final config = AiAgent.configFor(provider);
                final cleanKey =
                    AiAgent.sanitizeKey(keyCtrlFor(provider).text);
                if (cleanKey.isNotEmpty && !config.isValidKey(cleanKey)) {
                  setDialogState(() {
                    keyError = config.invalidMessage;
                  });
                  return;
                }
                if (provider == 'custom') {
                  final base = customBaseUrlCtrl.text.trim();
                  final uri = Uri.tryParse(base);
                  if (base.isEmpty ||
                      uri == null ||
                      !uri.isAbsolute ||
                      (uri.scheme != 'https' && uri.scheme != 'http')) {
                    setDialogState(() {
                      customError =
                          'Enter the base URL of your provider (like https://api.example.com/v1).';
                    });
                    return;
                  }
                }
                Navigator.pop(ctx, true);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (saved == true) {
      setState(() {
        agent.provider = provider;
        agent.apiKey = AiAgent.sanitizeKey(openRouterKeyCtrl.text);
        agent.cohereApiKey = AiAgent.sanitizeKey(cohereKeyCtrl.text);
        agent.openAiApiKey = AiAgent.sanitizeKey(openAiKeyCtrl.text);
        agent.deepSeekApiKey = AiAgent.sanitizeKey(deepSeekKeyCtrl.text);
        agent.geminiApiKey = AiAgent.sanitizeKey(geminiKeyCtrl.text);
        agent.anthropicApiKey =
            AiAgent.sanitizeKey(anthropicKeyCtrl.text);
        agent.groqApiKey = AiAgent.sanitizeKey(groqKeyCtrl.text);
        agent.customApiKey = AiAgent.sanitizeKey(customKeyCtrl.text);
        agent.customProviderName = customNameCtrl.text.trim();
        agent.customBaseUrl = customBaseUrlCtrl.text.trim();
        final m = modelCtrl.text.trim();
        if (m.isNotEmpty) agent.model = m;
      });
      // One auto-load of the model list for the provider just saved,
      // using the key now in memory. Silent on failure — the list is
      // a convenience, never a blocker.
      final savedProvider = agent.provider;
      final savedKey = agent.activeKey;
      if (savedKey.isNotEmpty) _autoLoadModels(savedProvider, savedKey);
    }
    openRouterKeyCtrl.dispose();
    cohereKeyCtrl.dispose();
    openAiKeyCtrl.dispose();
    deepSeekKeyCtrl.dispose();
    geminiKeyCtrl.dispose();
    anthropicKeyCtrl.dispose();
    groqKeyCtrl.dispose();
    customKeyCtrl.dispose();
    customNameCtrl.dispose();
    customBaseUrlCtrl.dispose();
    modelCtrl.dispose();
  }

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(
        children: [
          // Single-line header — it never wraps. Left: logo + name.
          // Right: refresh first, then the theme switch (Auto, Night,
          // Day), then Settings. The logo swaps with the theme: the
          // dark-background logo at night, the light one during the
          // day, so there is never a black box on light. Tight space
          // shrinks the title (ellipsis) instead of wrapping.
          Container(
            width: double.infinity,
            color: Theme.of(context).colorScheme.surface,
            padding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Row(
              children: [
                // The user's logo symbol (gear + A) on a light tile, so
                // the black parts stay visible in both themes. The title
                // text next to it already says the name — the logo's own
                // text line is not shown here (no duplicated name).
                Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  padding: const EdgeInsets.all(3),
                  child: Image.asset(
                    'assets/logo_symbol.png',
                    height: 34,
                    errorBuilder: (ctx, err, st) =>
                        const SizedBox.shrink(),
                  ),
                ),
                const SizedBox(width: 8),
                const Flexible(
                  child: Text('AI Cheat Engine',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontWeight: FontWeight.bold, fontSize: 18)),
                ),
                const SizedBox(width: 8),
                IconButton(
                  icon: const Icon(Icons.refresh),
                  tooltip: 'Refresh processes',
                  onPressed: _refreshProcesses,
                ),
                const SizedBox(width: 4),
                SegmentedButton<AppThemeMode>(
                  segments: const [
                    ButtonSegment(
                        value: AppThemeMode.auto,
                        label: Text('Auto'),
                        icon: Icon(Icons.brightness_auto)),
                    ButtonSegment(
                        value: AppThemeMode.night,
                        label: Text('Night'),
                        icon: Icon(Icons.nights_stay)),
                    ButtonSegment(
                        value: AppThemeMode.day,
                        label: Text('Day'),
                        icon: Icon(Icons.wb_sunny)),
                  ],
                  selected: {widget.themePref},
                  onSelectionChanged: (s) =>
                      widget.onThemePrefChanged(s.first),
                ),
                IconButton(
                  icon: const Icon(Icons.key),
                  tooltip: 'Settings',
                  onPressed: _showSettingsDialog,
                ),
              ],
            ),
          ),
          if (_engineError != null)
            Container(
              width: double.infinity,
              color: Colors.red.shade900,
              padding: const EdgeInsets.all(8),
              child: Text(_engineError!),
            ),
          Container(
            width: double.infinity,
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            padding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Text(_status),
          ),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildProcessPanel(),
                const VerticalDivider(width: 1),
                _buildScanPanel(),
                const VerticalDivider(width: 1),
                _buildChatPanel(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProcessPanel() {
    return SizedBox(
      width: 280,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                const Text('Processes',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                const Spacer(),
                FilledButton(
                  onPressed: _selectedProcess == null ? null : _attach,
                  child: const Text('Attach'),
                ),
                const SizedBox(width: 6),
                if (_attached != null)
                  OutlinedButton(
                    onPressed: _detach,
                    child: const Text('Detach'),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
            child: TextField(
              controller: _processSearchCtrl,
              decoration: InputDecoration(
                hintText: 'Search processes...',
                prefixIcon: const Icon(Icons.search, size: 20),
                suffixIcon: _processQuery.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear, size: 20),
                        tooltip: 'Clear search',
                        onPressed: () {
                          _processSearchCtrl.clear();
                          setState(() => _processQuery = '');
                        },
                      ),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              onChanged: (v) => setState(() => _processQuery = v),
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: _filteredProcesses.length,
              itemBuilder: (ctx, i) {
                final p = _filteredProcesses[i];
                final attached = _attached?.pid == p.pid;
                return ListTile(
                  dense: true,
                  leading: _processIconWidget(p),
                  selected: _selectedProcess?.pid == p.pid,
                  selectedTileColor:
                      Theme.of(context).colorScheme.primaryContainer,
                  title: Text(p.name,
                      style: TextStyle(
                          fontWeight: attached
                              ? FontWeight.bold
                              : FontWeight.normal)),
                  subtitle: Text('PID ${p.pid}'),
                  onTap: () => setState(() => _selectedProcess = p),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildScanPanel() {
    final selectedHit = _selectedAddress == null
        ? null
        : _results
            .where((h) => h.address == _selectedAddress)
            .firstOrNull;
    return Expanded(
      flex: 3,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.all(8),
            child: Column(
              children: [
                Row(
                  children: [
                    SizedBox(
                      width: 108,
                      child: DropdownButtonFormField<ValueType>(
                        value: _selectedType,
                        decoration: const InputDecoration(
                          labelText: 'Type',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        items: ValueType.values
                            .map((t) => DropdownMenuItem(
                                value: t, child: Text(t.label)))
                            .toList(),
                        onChanged: (v) {
                          if (v == null) return;
                          setState(() {
                            _selectedType = v;
                            // Results belong to the old type — a new type
                            // needs a new first scan.
                            if (_results.isNotEmpty &&
                                v != _scanType) {
                              _results = [];
                              _agent?.lastResults = [];
                              _addressChains.clear();
                              _frozenChains.clear();
                              _pointerChains = [];
                              _chainsAddress = null;
                              _status =
                                  'Type changed to ${v.label} — run a new First Scan.';
                            }
                          });
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _scanValueCtrl,
                        keyboardType: _selectedType == ValueType.string
                            ? TextInputType.text
                            : TextInputType.number,
                        decoration: InputDecoration(
                          labelText: 'Value (${_selectedType.label})',
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                        onSubmitted: (_) => _firstScan(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _firstScan,
                      child: const Text('First Scan'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    OutlinedButton(
                      onPressed: () => _nextScan(ScanFilter.changed),
                      child: const Text('Changed'),
                    ),
                    OutlinedButton(
                      onPressed: () => _nextScan(ScanFilter.unchanged),
                      child: const Text('Unchanged'),
                    ),
                    OutlinedButton(
                      // Text has no ordering — increased/decreased make no
                      // sense for strings.
                      onPressed: _scanType == ValueType.string
                          ? null
                          : () => _nextScan(ScanFilter.increased),
                      child: const Text('Increased'),
                    ),
                    OutlinedButton(
                      onPressed: _scanType == ValueType.string
                          ? null
                          : () => _nextScan(ScanFilter.decreased),
                      child: const Text('Decreased'),
                    ),
                    SizedBox(
                      width: 110,
                      child: TextField(
                        controller: _exactCtrl,
                        keyboardType: _scanType == ValueType.string
                            ? TextInputType.text
                            : TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'Exact',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    OutlinedButton(
                      onPressed: () {
                        final text = _exactCtrl.text.trim();
                        if (_scanType == ValueType.string) {
                          if (text.isNotEmpty) {
                            _nextScan(ScanFilter.exact, exactValue: text);
                          }
                          return;
                        }
                        final v = _scanType == ValueType.int32 ||
                                _scanType == ValueType.byte
                            ? int.tryParse(text)
                            : double.tryParse(text);
                        if (v != null) {
                          _nextScan(ScanFilter.exact, exactValue: v);
                        }
                      },
                      child: const Text('Exact'),
                    ),
                    OutlinedButton(
                      onPressed: _refreshValues,
                      child: const Text('Refresh'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _aobCtrl,
                        decoration: const InputDecoration(
                          labelText:
                              'AOB pattern (hex bytes, ?? = wildcard)',
                          hintText: '48 8B 05 ?? ?? ?? ?? 48 85 C0',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        onSubmitted: (_) => _aobScan(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _aobScan,
                      child: const Text('AOB scan'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      'Results: ${_results.length}'
                      '${_results.length > 500 ? ' (showing first 500)' : ''}',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const Spacer(),
                    if (_selectedAddress != null &&
                        _addressChains.containsKey(_selectedAddress))
                      TextButton(
                        onPressed: _clearChain,
                        child: const Text('Clear chain'),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    OutlinedButton(
                      onPressed: _selectedAddress == null
                          ? null
                          : _showDisassembly,
                      child: const Text('Disassemble'),
                    ),
                    OutlinedButton(
                      onPressed: _selectedAddress == null
                          ? null
                          : _startWhatWrites,
                      child: const Text('What writes?'),
                    ),
                    OutlinedButton(
                      onPressed:
                          _selectedAddress == null ? null : _pointerScan,
                      child: const Text('Pointer scan'),
                    ),
                    OutlinedButton(
                      // Unreal only: the engine walk needs a GWorld
                      // signature, so this stays disabled for other games.
                      onPressed: _attached == null || _engineLabel != 'Unreal'
                          ? null
                          : _findPlayer,
                      child: const Text('Find player'),
                    ),
                    OutlinedButton(
                      onPressed:
                          _selectedAddress == null ? null : _showDissect,
                      child: const Text('Dissect'),
                    ),
                    OutlinedButton(
                      onPressed: _results.isEmpty ? null : _saveTable,
                      child: const Text('Save table'),
                    ),
                    OutlinedButton(
                      onPressed: _loadTable,
                      child: const Text('Load table'),
                    ),
                    OutlinedButton(
                      onPressed: _results.isEmpty ? null : _exportTrainer,
                      child: const Text('Export trainer'),
                    ),
                  ],
                ),
                if (_loadedTable != null &&
                    _loadedTable!.entries.any((e) => e.unresolved))
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      'Could not resolve: ${_loadedTable!.entries.where((e) => e.unresolved).map((e) => '${e.description} (${e.unresolvedReason})').join('; ')}',
                      style: TextStyle(
                          fontSize: 11,
                          color: Theme.of(context).colorScheme.error),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: _results.length > 500 ? 500 : _results.length,
              itemBuilder: (ctx, i) {
                final hit = _results[i];
                final frozen = _isFrozen(hit.address);
                final chain = _addressChains[hit.address];
                return ListTile(
                  dense: true,
                  selected: _selectedAddress == hit.address,
                  selectedTileColor:
                      Theme.of(context).colorScheme.primaryContainer,
                  title: Text(
                      '${hit.hexAddress}  =  ${hit.displayValue}'
                      '${frozen ? '  ❄ frozen' : ''}'),
                  subtitle: chain == null
                      ? null
                      : Text(chain.display,
                          style: const TextStyle(fontSize: 11)),
                  trailing: Checkbox(
                    value: frozen,
                    onChanged: (v) {
                      if (v == true) {
                        if (chain != null) {
                          _freezeChainValue(
                              hit.address, hit.value, hit.type);
                        } else {
                          _freezeValue(hit.address, hit.value, hit.type);
                        }
                      } else {
                        _unfreezeValue(hit.address);
                      }
                    },
                  ),
                  onTap: () => setState(() {
                    _selectedAddress = hit.address;
                    _editValueCtrl.text = hit.displayValue;
                  }),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _editValueCtrl,
                    keyboardType: selectedHit?.type == ValueType.string
                        ? TextInputType.text
                        : TextInputType.number,
                    decoration: InputDecoration(
                      labelText: selectedHit == null
                          ? 'New value'
                          : 'New value (${selectedHit.type.label})',
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    onSubmitted: (_) => _setValue(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _selectedAddress == null ? null : _setValue,
                  child: const Text('Set value'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildChatPanel() {
    return Expanded(
      flex: 3,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text('AI Agent',
                style: TextStyle(fontWeight: FontWeight.bold)),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: _chat.length,
              itemBuilder: (ctx, i) {
                final m = _chat[i];
                final isUser = m.role == 'user';
                final isTool = m.role == 'tool';
                return Container(
                  margin:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: isUser
                        ? Theme.of(context)
                            .colorScheme
                            .primaryContainer
                        : isTool
                            ? Colors.transparent
                            : Theme.of(context)
                                .colorScheme
                                .surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    m.text,
                    style: TextStyle(
                      fontSize: isTool ? 11 : 13,
                      color: isTool ? Colors.grey : null,
                    ),
                  ),
                );
              },
            ),
          ),
          if (_agentBusy)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 8),
              child: LinearProgressIndicator(),
            ),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _chatCtrl,
                    decoration: const InputDecoration(
                      hintText: 'e.g. find my health',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    onSubmitted: (_) => _sendChat(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _agentBusy ? null : _sendChat,
                  child: const Text('Send'),
                ),
              ],
            ),
          ),
          Padding(
            padding:
                const EdgeInsets.fromLTRB(8, 0, 8, 8),
            child: Text(
              _footerText(),
              style: const TextStyle(fontSize: 11, color: Colors.grey),
            ),
          ),
        ],
      ),
    );
  }
}

/// A frozen value: the value plus the type it was frozen as, so the freeze
/// timer re-writes it with the right byte size.
class _FrozenValue {
  final Object value;
  final ValueType type;
  const _FrozenValue(this.value, this.type);
}
