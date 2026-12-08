// cheat_table.dart — the app's own cheat-table format (JSON).
// A table saves the addresses the user/agent found so they can be loaded
// back in a later session: pointer chains re-resolve after the game
// restarts, raw addresses may not. This is the app's own format — it is
// NOT Cheat Engine's .CT XML.
import 'dart:convert';
import 'dart:io';
import 'memory_engine.dart';

/// One saved value: what it is, how to find it again, and whether it was
/// frozen. Either [chain] (stable, preferred) or [rawAddress] is set.
class TableEntry {
  final String description;
  final String processName;
  final ValueType type;
  final PointerChain? chain;
  final int? rawAddress;
  final Object? frozenValue;
  final bool frozen;

  /// Hotkey assigned when this entry is exported to a trainer ("F1".."F12"
  /// or null). Written to the .ctj by the trainer export and ignored by
  /// plain table loads — a table without hotkeys still loads fine.
  final String? hotkey;

  /// Runtime state after [CheatTable.resolve] — not part of the file.
  int? resolvedAddress;
  Object? liveValue;
  bool unresolved = false;
  String unresolvedReason = '';

  TableEntry({
    required this.description,
    required this.processName,
    required this.type,
    this.chain,
    this.rawAddress,
    this.frozenValue,
    this.frozen = false,
    this.hotkey,
  });

  static String _hex(int v) => '0x${v.toRadixString(16).toUpperCase()}';

  static int _parseHex(dynamic v) {
    final s = v.toString().trim();
    if (s.startsWith('0x') || s.startsWith('0X')) {
      return int.parse(s.substring(2), radix: 16);
    }
    return int.parse(s, radix: 10);
  }

  static ValueType _typeFromName(dynamic v) {
    switch (v?.toString()) {
      case 'float':
        return ValueType.float;
      case 'double':
        return ValueType.double;
      case 'byte':
        return ValueType.byte;
      case 'string':
        return ValueType.string;
      default:
        return ValueType.int32;
    }
  }

  static Object? _valueFromJson(ValueType type, dynamic v) {
    if (v == null) return null;
    switch (type) {
      case ValueType.int32:
      case ValueType.byte:
        return (v as num).toInt();
      case ValueType.float:
      case ValueType.double:
        return (v as num).toDouble();
      case ValueType.string:
        return v.toString();
    }
  }

  Map<String, dynamic> toJson() {
    final m = <String, dynamic>{
      'description': description,
      'process': processName,
      'type': type.name,
      'frozen': frozen,
    };
    if (chain != null) {
      m['chain'] = {
        'module': chain!.moduleName,
        'baseOffset': _hex(chain!.baseOffset),
        'offsets': chain!.offsets.map(_hex).toList(),
      };
    } else if (rawAddress != null) {
      m['address'] = _hex(rawAddress!);
    }
    if (frozen && frozenValue != null) {
      m['frozenValue'] = frozenValue;
    }
    if (hotkey != null) {
      m['hotkey'] = hotkey;
    }
    return m;
  }

  factory TableEntry.fromJson(Map<String, dynamic> json) {
    final type = _typeFromName(json['type']);
    PointerChain? chain;
    int? rawAddress;
    final chainJson = json['chain'];
    if (chainJson is Map<String, dynamic>) {
      final offs = <int>[];
      final rawOffs = chainJson['offsets'];
      if (rawOffs is List) {
        for (final o in rawOffs) {
          offs.add(_parseHex(o));
        }
      }
      if (offs.isEmpty) {
        throw const FormatException(
            'Table entry has a chain with no offsets.');
      }
      chain = PointerChain(
        (chainJson['module'] ?? '').toString(),
        _parseHex(chainJson['baseOffset']),
        offs,
      );
      if (chain.moduleName.isEmpty) {
        throw const FormatException(
            'Table entry has a chain with no module.');
      }
    } else if (json['address'] != null) {
      rawAddress = _parseHex(json['address']);
    } else {
      throw const FormatException(
          'Table entry has neither a pointer chain nor an address.');
    }
    final frozen = json['frozen'] == true;
    final hk = json['hotkey'];
    return TableEntry(
      description: (json['description'] ?? '').toString(),
      processName: (json['process'] ?? '').toString(),
      type: type,
      chain: chain,
      rawAddress: rawAddress,
      frozen: frozen,
      frozenValue:
          frozen ? _valueFromJson(type, json['frozenValue']) : null,
      hotkey: hk is String && hk.isNotEmpty ? hk : null,
    );
  }
}

/// A whole saved table: the process it belongs to and its entries.
class CheatTable {
  static const int formatVersion = 1;

  final String processName;
  final List<TableEntry> entries;

  CheatTable({required this.processName, required this.entries});

  Map<String, dynamic> toJson() => {
        'version': formatVersion,
        'app': 'ai-cheat-engine',
        'process': processName,
        'entries': entries.map((e) => e.toJson()).toList(),
      };

  String toJsonString() =>
      const JsonEncoder.withIndent('  ').convert(toJson());

  static CheatTable fromJson(Map<String, dynamic> json) {
    if (json['version'] != formatVersion) {
      throw FormatException(
          'Unsupported table version: ${json['version']} (this app writes version $formatVersion).');
    }
    final rawEntries = json['entries'];
    if (rawEntries is! List) {
      throw const FormatException('Table file has no entries list.');
    }
    final entries = <TableEntry>[];
    for (final e in rawEntries) {
      if (e is! Map<String, dynamic>) {
        throw const FormatException('Table entry is not an object.');
      }
      entries.add(TableEntry.fromJson(e));
    }
    return CheatTable(
      processName: (json['process'] ?? '').toString(),
      entries: entries,
    );
  }

  static CheatTable fromJsonString(String text) {
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Table file is not a JSON object.');
    }
    return fromJson(decoded);
  }

  static Future<CheatTable> loadFromFile(String path) async {
    final file = File(path);
    if (!await file.exists()) {
      throw FormatException('No table file at $path.');
    }
    return fromJsonString(await file.readAsString());
  }

  Future<void> saveToFile(String path) async {
    await File(path).writeAsString(toJsonString());
  }

  /// A bare file name (no directory) is saved next to the app's exe, so
  /// the agent can save a table with just "health-table.json". An
  /// absolute path is used as-is.
  static String resolveTablePath(String filename) {
    final name = filename.trim();
    if (name.isEmpty) return name;
    if (File(name).isAbsolute) return name;
    final exe = Platform.resolvedExecutable;
    final sep = Platform.pathSeparator;
    final dir = exe.contains(sep)
        ? exe.substring(0, exe.lastIndexOf(sep))
        : Directory.current.path;
    return '$dir$sep$name';
  }

  /// Re-resolve every entry against the attached process. Chain entries
  /// resolve through the chain; raw entries are read at their address.
  /// An entry that cannot be resolved is marked unresolved with a plain
  /// reason — never a stale value, never a crash.
  void resolve(MemoryEngine engine) {
    for (final e in entries) {
      e.resolvedAddress = null;
      e.liveValue = null;
      e.unresolved = false;
      e.unresolvedReason = '';
      final int addr;
      if (e.chain != null) {
        final resolved = engine.resolvePointerChain(e.chain!);
        if (resolved == null) {
          e.unresolved = true;
          e.unresolvedReason =
              'pointer chain does not resolve (module or pointer changed)';
          continue;
        }
        addr = resolved;
      } else if (e.rawAddress != null) {
        addr = e.rawAddress!;
      } else {
        e.unresolved = true;
        e.unresolvedReason = 'entry has no chain or address';
        continue;
      }
      final v = engine.readTyped(addr, e.type);
      if (v == null) {
        e.unresolved = true;
        e.unresolvedReason = e.chain != null
            ? 'chain resolves but the value could not be read'
            : 'address could not be read — raw addresses do not survive a game restart';
        continue;
      }
      e.resolvedAddress = addr;
      e.liveValue = v;
    }
  }
}
