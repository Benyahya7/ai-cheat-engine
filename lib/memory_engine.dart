// memory_engine.dart — Dart FFI wrapper around memory_engine.dll.
// All memory access goes through this class; the UI and the AI agent use it.
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:typed_data';
import 'package:ffi/ffi.dart';

/// The value types the scanner supports. The order MUST match the ME_*
/// type codes in windows/memory_engine/memory_engine.cpp.
enum ValueType { int32, float, double, byte, string }

extension ValueTypeX on ValueType {
  /// The code sent over FFI (== enum index).
  int get code => index;

  String get label {
    switch (this) {
      case ValueType.int32:
        return 'Int32';
      case ValueType.float:
        return 'Float';
      case ValueType.double:
        return 'Double';
      case ValueType.byte:
        return 'Byte';
      case ValueType.string:
        return 'String';
    }
  }

  /// Fixed byte size, or 0 for strings (variable, up to 64 bytes).
  int get fixedSize {
    switch (this) {
      case ValueType.int32:
      case ValueType.float:
        return 4;
      case ValueType.double:
        return 8;
      case ValueType.byte:
        return 1;
      case ValueType.string:
        return 0;
    }
  }

  bool get isNumeric => this != ValueType.string;
}

class ProcessInfo {
  final int pid;
  final String name;
  const ProcessInfo(this.pid, this.name);
  @override
  String toString() => '$name ($pid)';
}

/// Result of [MemoryEngine.processIcon]: the process's exe path ('' when it
/// could not be read) and its icon as PNG bytes, or null when the process
/// has no readable icon.
class ProcessIcon {
  final String exePath;
  final Uint8List? png;
  const ProcessIcon(this.exePath, this.png);
}

class ScanHit {
  final int address;

  /// The value type this hit was scanned as.
  final ValueType type;

  /// The current value: int for int32/byte, double for float/double,
  /// String for string.
  Object value;

  ScanHit(this.address, this.value, [this.type = ValueType.int32]);

  /// Display form: floats show ~7 significant digits (float32 precision),
  /// doubles show their shortest round-trip form, strings as-is.
  String get displayValue => MemoryEngine.formatValue(type, value);

  String get hexAddress =>
      '0x${address.toRadixString(16).toUpperCase().padLeft(8, '0')}';
}

enum ScanFilter { changed, unchanged, increased, decreased, exact }

/// An AOB (array-of-bytes) pattern: hex bytes separated by spaces, with
/// "??" (or "?") for wildcard bytes. Example: "48 8B 05 ?? ?? ?? ?? 48 85 C0".
class AobPattern {
  /// The pattern bytes (wildcards carry 0 here).
  final List<int> bytes;

  /// 1 = this byte must match, 0 = wildcard.
  final List<int> mask;

  const AobPattern(this.bytes, this.mask);

  static const int maxLength = 64;

  /// Parses a pattern string. Throws a [FormatException] with a short,
  /// human-readable message when the pattern is invalid — the UI shows
  /// this directly, so it must never contain raw input dumps or jargon.
  static AobPattern parse(String text) {
    final tokens =
        text.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
    if (tokens.isEmpty) {
      throw const FormatException(
          'Enter a pattern, e.g. 48 8B 05 ?? ?? ?? ?? — hex bytes separated by spaces, ?? for wildcards.');
    }
    if (tokens.length > maxLength) {
      throw const FormatException(
          'Pattern is too long — at most 64 bytes.');
    }
    final bytes = <int>[];
    final mask = <int>[];
    for (final token in tokens) {
      if (token == '?' || token == '??') {
        bytes.add(0);
        mask.add(0);
        continue;
      }
      if (token.length > 2 ||
          !RegExp(r'^[0-9A-Fa-f]+$').hasMatch(token)) {
        throw FormatException(
            "'$token' is not a hex byte. Use two hex digits per byte, like 48 or 8B, and ?? for wildcards.");
      }
      bytes.add(int.parse(token, radix: 16));
      mask.add(1);
    }
    if (!mask.contains(1)) {
      throw const FormatException(
          'A pattern needs at least one fixed byte — ?? on its own matches everywhere.');
    }
    return AobPattern(bytes, mask);
  }

  @override
  String toString() {
    final parts = <String>[];
    for (var i = 0; i < bytes.length; i++) {
      parts.add(mask[i] == 1
          ? bytes[i].toRadixString(16).toUpperCase().padLeft(2, '0')
          : '??');
    }
    return parts.join(' ');
  }
}

/// The result of an AOB scan. [total] is how many matches exist in memory;
/// [addresses] holds the first [addresses.length] of them (capped).
class AobScanResult {
  final List<int> addresses;
  final int total;
  const AobScanResult(this.addresses, this.total);

  bool get truncated => total > addresses.length;
}

class ModuleInfo {
  final String name;
  final int base;
  final int size;
  const ModuleInfo(this.name, this.base, this.size);
}

/// A stable multi-level pointer chain: module base + offset, then a list of
/// offsets applied after each dereference. Survives a process restart,
/// unlike a raw address.
class PointerChain {
  final String moduleName;
  final int baseOffset;
  final List<int> offsets;
  const PointerChain(this.moduleName, this.baseOffset, this.offsets);

  String get display {
    final sb = StringBuffer(
        '$moduleName+0x${baseOffset.toRadixString(16).toUpperCase()}');
    for (final o in offsets) {
      sb.write(' -> +0x${o.toRadixString(16).toUpperCase()}');
    }
    return sb.toString();
  }

  @override
  bool operator ==(Object other) =>
      other is PointerChain &&
      other.moduleName == moduleName &&
      other.baseOffset == baseOffset &&
      _listEquals(other.offsets, offsets);

  @override
  int get hashCode =>
      Object.hash(moduleName, baseOffset, Object.hashAll(offsets));

  static bool _listEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

typedef _ListProcessesNative = ffi.Int32 Function(
    ffi.Pointer<ffi.Int32> pids, ffi.Pointer<ffi.Uint8> names, ffi.Int32 max);
typedef _ListProcessesDart = int Function(
    ffi.Pointer<ffi.Int32> pids, ffi.Pointer<ffi.Uint8> names, int max);

typedef _ProcessIconNative = ffi.Int32 Function(
    ffi.Int32 pid,
    ffi.Pointer<ffi.Uint8> outPng,
    ffi.Int32 maxLen,
    ffi.Pointer<ffi.Uint8> outPath,
    ffi.Int32 pathLen);
typedef _ProcessIconDart = int Function(
    int pid,
    ffi.Pointer<ffi.Uint8> outPng,
    int maxLen,
    ffi.Pointer<ffi.Uint8> outPath,
    int pathLen);

typedef _AttachNative = ffi.Int64 Function(ffi.Int32 pid);
typedef _AttachDart = int Function(int pid);

typedef _DetachNative = ffi.Void Function(ffi.Int64 handle);
typedef _DetachDart = void Function(int handle);

typedef _FirstScanTypedNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Int32 type,
    ffi.Pointer<ffi.Uint8> value,
    ffi.Int32 valueLen,
    ffi.Pointer<ffi.Uint64> addrs,
    ffi.Pointer<ffi.Uint8> values,
    ffi.Int32 max);
typedef _FirstScanTypedDart = int Function(
    int handle,
    int type,
    ffi.Pointer<ffi.Uint8> value,
    int valueLen,
    ffi.Pointer<ffi.Uint64> addrs,
    ffi.Pointer<ffi.Uint8> values,
    int max);

typedef _NextScanTypedNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Int32 type,
    ffi.Int32 mode,
    ffi.Pointer<ffi.Uint8> exactValue,
    ffi.Int32 exactLen,
    ffi.Pointer<ffi.Uint64> addrs,
    ffi.Pointer<ffi.Uint8> values,
    ffi.Int32 max);
typedef _NextScanTypedDart = int Function(
    int handle,
    int type,
    int mode,
    ffi.Pointer<ffi.Uint8> exactValue,
    int exactLen,
    ffi.Pointer<ffi.Uint64> addrs,
    ffi.Pointer<ffi.Uint8> values,
    int max);

typedef _ReadTypedNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Int32 type,
    ffi.Uint64 addr,
    ffi.Pointer<ffi.Uint8> out,
    ffi.Pointer<ffi.Int32> outLen);
typedef _ReadTypedDart = int Function(int handle, int type, int addr,
    ffi.Pointer<ffi.Uint8> out, ffi.Pointer<ffi.Int32> outLen);

typedef _WriteTypedNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Int32 type,
    ffi.Uint64 addr,
    ffi.Pointer<ffi.Uint8> value,
    ffi.Int32 len);
typedef _WriteTypedDart = int Function(
    int handle, int type, int addr, ffi.Pointer<ffi.Uint8> value, int len);

typedef _ListModulesNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Pointer<ffi.Uint8> names,
    ffi.Pointer<ffi.Uint64> bases,
    ffi.Pointer<ffi.Uint64> sizes,
    ffi.Int32 max);
typedef _ListModulesDart = int Function(
    int handle,
    ffi.Pointer<ffi.Uint8> names,
    ffi.Pointer<ffi.Uint64> bases,
    ffi.Pointer<ffi.Uint64> sizes,
    int max);

typedef _FindPointersNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Uint64 target,
    ffi.Int32 maxLevel,
    ffi.Uint64 maxOffset,
    ffi.Pointer<ffi.Uint64> outChains,
    ffi.Int32 maxChains);
typedef _FindPointersDart = int Function(
    int handle,
    int target,
    int maxLevel,
    int maxOffset,
    ffi.Pointer<ffi.Uint64> outChains,
    int maxChains);

typedef _ResolveChainNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Pointer<ffi.Uint8> moduleName,
    ffi.Uint64 baseOffset,
    ffi.Pointer<ffi.Uint64> offsets,
    ffi.Int32 nOffsets,
    ffi.Pointer<ffi.Uint64> outAddr);
typedef _ResolveChainDart = int Function(
    int handle,
    ffi.Pointer<ffi.Uint8> moduleName,
    int baseOffset,
    ffi.Pointer<ffi.Uint64> offsets,
    int nOffsets,
    ffi.Pointer<ffi.Uint64> outAddr);

typedef _AobScanNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Pointer<ffi.Uint8> pattern,
    ffi.Pointer<ffi.Uint8> mask,
    ffi.Int32 len,
    ffi.Pointer<ffi.Uint64> out,
    ffi.Int32 maxOut);
typedef _AobScanDart = int Function(
    int handle,
    ffi.Pointer<ffi.Uint8> pattern,
    ffi.Pointer<ffi.Uint8> mask,
    int len,
    ffi.Pointer<ffi.Uint64> out,
    int maxOut);

/// One disassembled x86-64 instruction (Capstone).
class DisassembledInstruction {
  final int address;
  final int size;

  /// Raw bytes as hex, e.g. "48 8B 05 12 34 56 78".
  final String bytesHex;
  final String mnemonic;
  final String operands;

  const DisassembledInstruction(
      this.address, this.size, this.bytesHex, this.mnemonic, this.operands);

  String get hexAddress =>
      '0x${address.toRadixString(16).toUpperCase().padLeft(8, '0')}';

  /// "0x7FF6...  48 8B 05 ...  mov  rax, [rip+0x...]" — operands omitted
  /// when empty (some instructions, e.g. "ret", have none).
  String get display {
    final bytes = bytesHex.padRight(23);
    final op = operands.isEmpty ? '' : ' $operands';
    return '$hexAddress  $bytes $mnemonic$op';
  }
}

/// The result of one what-writes poll: writers found so far, whether the
/// watch thread has finished, and whether the debugger attached at all.
class WhatWritesPoll {
  final List<int> writers;
  final bool done;
  final bool startedOk;
  const WhatWritesPoll(this.writers, this.done, this.startedOk);
}

typedef _DisassembleNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Uint64 address,
    ffi.Int32 count,
    ffi.Pointer<ffi.Uint64> outAddrs,
    ffi.Pointer<ffi.Int32> outSizes,
    ffi.Pointer<ffi.Uint8> outMnemonic,
    ffi.Pointer<ffi.Uint8> outOperands,
    ffi.Pointer<ffi.Uint8> outBytesHex,
    ffi.Int32 maxCount);
typedef _DisassembleDart = int Function(
    int handle,
    int address,
    int count,
    ffi.Pointer<ffi.Uint64> outAddrs,
    ffi.Pointer<ffi.Int32> outSizes,
    ffi.Pointer<ffi.Uint8> outMnemonic,
    ffi.Pointer<ffi.Uint8> outOperands,
    ffi.Pointer<ffi.Uint8> outBytesHex,
    int maxCount);

typedef _WhatWritesStartNative = ffi.Int64 Function(
    ffi.Int64 handle, ffi.Uint64 address, ffi.Int32 length);
typedef _WhatWritesStartDart = int Function(int handle, int address, int length);

typedef _WhatWritesPollNative = ffi.Int32 Function(
    ffi.Int64 watchId,
    ffi.Pointer<ffi.Uint64> outAddrs,
    ffi.Int32 maxOut,
    ffi.Pointer<ffi.Int32> isDone,
    ffi.Pointer<ffi.Int32> startedOk);
typedef _WhatWritesPollDart = int Function(
    int watchId,
    ffi.Pointer<ffi.Uint64> outAddrs,
    int maxOut,
    ffi.Pointer<ffi.Int32> isDone,
    ffi.Pointer<ffi.Int32> startedOk);

typedef _WhatWritesStopNative = ffi.Void Function(ffi.Int64 watchId);
typedef _WhatWritesStopDart = void Function(int watchId);

/// One field of a dissected structure: the candidate interpretations of
/// the bytes at one 4-byte-aligned offset from the dissected base.
class DissectField {
  /// Offset from the dissected base address, in bytes.
  final int offset;

  /// Absolute address of this field.
  final int address;

  final int intValue;
  final double floatValue;
  final double doubleValue;

  /// Printable-ASCII run starting here ('' when none — shorter than
  /// 4 printable chars).
  final String stringValue;

  /// True when the 8-byte value here points into readable memory.
  final bool isPointer;

  /// Where the pointer points (0 when not a pointer).
  final int pointerTarget;

  /// Module the pointer lands in ('' when it lands in no known module,
  /// e.g. heap).
  final String pointerModule;

  final bool floatPlausible;
  final bool doublePlausible;

  const DissectField({
    required this.offset,
    required this.address,
    required this.intValue,
    required this.floatValue,
    required this.doubleValue,
    required this.stringValue,
    required this.isPointer,
    required this.pointerTarget,
    required this.pointerModule,
    required this.floatPlausible,
    required this.doublePlausible,
  });

  String get hexOffset =>
      '+0x${offset.toRadixString(16).toUpperCase()}';

  /// The best guess at what this field is: a string when one starts
  /// here, else a plausible double (8-aligned offsets only), else a
  /// plausible float, else a plain int32.
  ValueType get bestType {
    if (stringValue.isNotEmpty) return ValueType.string;
    if (doublePlausible && !floatPlausible && offset % 8 == 0) {
      return ValueType.double;
    }
    if (floatPlausible) return ValueType.float;
    return ValueType.int32;
  }

  Object get bestValue {
    switch (bestType) {
      case ValueType.string:
        return stringValue;
      case ValueType.double:
        return doubleValue;
      case ValueType.float:
        return floatValue;
      case ValueType.byte:
        return intValue;
      case ValueType.int32:
        return intValue;
    }
  }

  String get bestDisplay => MemoryEngine.formatValue(bestType, bestValue);

  /// True when this field looks like something (not just zero padding):
  /// a string, a pointer, a plausible float/double, or a non-zero int.
  bool get isInteresting =>
      stringValue.isNotEmpty ||
      isPointer ||
      floatPlausible ||
      doublePlausible ||
      intValue != 0;

  /// "+0x10  Int32  100" — plus "→ 0x... (module)" when it is a pointer.
  String get display {
    var s = '$hexOffset  ${bestType.label}  $bestDisplay';
    if (isPointer) {
      s += '  → 0x${pointerTarget.toRadixString(16).toUpperCase()}'
          '${pointerModule.isEmpty ? '' : ' ($pointerModule)'}';
    }
    return s;
  }
}

typedef _DissectNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Uint64 address,
    ffi.Int32 size,
    ffi.Pointer<ffi.Int32> outInt32,
    ffi.Pointer<ffi.Float> outFloat,
    ffi.Pointer<ffi.Double> outDouble,
    ffi.Pointer<ffi.Uint8> outString,
    ffi.Pointer<ffi.Int32> outStrLen,
    ffi.Pointer<ffi.Int32> outFloatPlausible,
    ffi.Pointer<ffi.Int32> outDoublePlausible,
    ffi.Pointer<ffi.Uint64> outPointerTarget,
    ffi.Pointer<ffi.Int32> outIsPointer,
    ffi.Pointer<ffi.Uint8> outPointerModule,
    ffi.Int32 maxRecords);
typedef _DissectDart = int Function(
    int handle,
    int address,
    int size,
    ffi.Pointer<ffi.Int32> outInt32,
    ffi.Pointer<ffi.Float> outFloat,
    ffi.Pointer<ffi.Double> outDouble,
    ffi.Pointer<ffi.Uint8> outString,
    ffi.Pointer<ffi.Int32> outStrLen,
    ffi.Pointer<ffi.Int32> outFloatPlausible,
    ffi.Pointer<ffi.Int32> outDoublePlausible,
    ffi.Pointer<ffi.Uint64> outPointerTarget,
    ffi.Pointer<ffi.Int32> outIsPointer,
    ffi.Pointer<ffi.Uint8> outPointerModule,
    int maxRecords);

/// Engine kind reported by detect_engine.
/// Must match ME_ENGINE_* in memory_engine.cpp.
enum EngineKind {
  unknown,
  unreal,
  unityIl2cpp,
  unityMono;

  String get label => switch (this) {
        EngineKind.unknown => 'unknown',
        EngineKind.unreal => 'Unreal',
        EngineKind.unityIl2cpp => 'Unity IL2CPP',
        EngineKind.unityMono => 'Unity Mono',
      };
}

/// What detect_engine found: the engine kind and the module the answer
/// came from (the game exe for Unreal, the runtime DLL for Unity).
class EngineDetection {
  final EngineKind kind;
  final String moduleName;
  final int moduleBase;

  const EngineDetection(this.kind, this.moduleName, this.moduleBase);

  String get display => kind == EngineKind.unknown
      ? 'unknown'
      : '${kind.label} ($moduleName)';
}

/// Unity runtime info: the runtime kind, the runtime DLL base, and the
/// exported il2cpp_* / mono_* runtime function names.
class UnityInfo {
  final EngineKind kind;
  final int moduleBase;
  final List<String> functions;

  const UnityInfo(this.kind, this.moduleBase, this.functions);
}

typedef _DetectEngineNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Pointer<ffi.Int32> outKind,
    ffi.Pointer<ffi.Uint8> outModuleName,
    ffi.Pointer<ffi.Uint64> outModuleBase);
typedef _DetectEngineDart = int Function(
    int handle,
    ffi.Pointer<ffi.Int32> outKind,
    ffi.Pointer<ffi.Uint8> outModuleName,
    ffi.Pointer<ffi.Uint64> outModuleBase);

typedef _UeFindPlayerNative = ffi.Int32 Function(
    ffi.Int64 handle, ffi.Pointer<ffi.Uint64> outPawn);
typedef _UeFindPlayerDart = int Function(
    int handle, ffi.Pointer<ffi.Uint64> outPawn);

typedef _UeObjectNameNative = ffi.Int32 Function(ffi.Int64 handle,
    ffi.Uint64 address, ffi.Pointer<ffi.Uint8> outName, ffi.Int32 maxLen);
typedef _UeObjectNameDart = int Function(int handle, int address,
    ffi.Pointer<ffi.Uint8> outName, int maxLen);

typedef _UnityInfoNative = ffi.Int32 Function(
    ffi.Int64 handle,
    ffi.Pointer<ffi.Int32> outKind,
    ffi.Pointer<ffi.Uint64> outModuleBase,
    ffi.Pointer<ffi.Uint8> outNames,
    ffi.Int32 maxNames,
    ffi.Pointer<ffi.Int32> outCount);
typedef _UnityInfoDart = int Function(
    int handle,
    ffi.Pointer<ffi.Int32> outKind,
    ffi.Pointer<ffi.Uint64> outModuleBase,
    ffi.Pointer<ffi.Uint8> outNames,
    int maxNames,
    ffi.Pointer<ffi.Int32> outCount);

class MemoryEngine {
  final ffi.DynamicLibrary _lib;
  late final _ListProcessesDart _listProcesses;
  late final _ProcessIconDart _processIcon;
  late final _AttachDart _attach;
  late final _DetachDart _detach;
  late final _FirstScanTypedDart _firstScanTyped;
  late final _NextScanTypedDart _nextScanTyped;
  late final _ReadTypedDart _readTyped;
  late final _WriteTypedDart _writeTyped;
  late final _ListModulesDart _listModules;
  late final _FindPointersDart _findPointers;
  late final _ResolveChainDart _resolvePointerChain;
  late final _AobScanDart _aobScan;
  late final _DisassembleDart _disassemble;
  late final _WhatWritesStartDart _whatWritesStart;
  late final _WhatWritesPollDart _whatWritesPoll;
  late final _WhatWritesStopDart _whatWritesStop;
  late final _DissectDart _dissect;
  late final _DetectEngineDart _detectEngine;
  late final _UeFindPlayerDart _ueFindPlayer;
  late final _UeObjectNameDart _ueObjectName;
  late final _UnityInfoDart _unityInfo;

  int _handle = 0;
  bool get isAttached => _handle != 0;

  MemoryEngine({String? dllPath})
      : _lib = ffi.DynamicLibrary.open(dllPath ?? 'memory_engine.dll') {
    _listProcesses =
        _lib.lookupFunction<_ListProcessesNative, _ListProcessesDart>(
            'me_list_processes');
    _processIcon =
        _lib.lookupFunction<_ProcessIconNative, _ProcessIconDart>(
            'me_process_icon');
    _attach =
        _lib.lookupFunction<_AttachNative, _AttachDart>('me_attach');
    _detach =
        _lib.lookupFunction<_DetachNative, _DetachDart>('me_detach');
    _firstScanTyped =
        _lib.lookupFunction<_FirstScanTypedNative, _FirstScanTypedDart>(
            'me_first_scan_t');
    _nextScanTyped =
        _lib.lookupFunction<_NextScanTypedNative, _NextScanTypedDart>(
            'me_next_scan_t');
    _readTyped =
        _lib.lookupFunction<_ReadTypedNative, _ReadTypedDart>('me_read_t');
    _writeTyped = _lib.lookupFunction<_WriteTypedNative, _WriteTypedDart>(
        'me_write_t');
    _listModules =
        _lib.lookupFunction<_ListModulesNative, _ListModulesDart>(
            'me_list_modules');
    _findPointers =
        _lib.lookupFunction<_FindPointersNative, _FindPointersDart>(
            'me_find_pointers');
    _resolvePointerChain = _lib.lookupFunction<_ResolveChainNative,
        _ResolveChainDart>('me_resolve_pointer_chain');
    _aobScan =
        _lib.lookupFunction<_AobScanNative, _AobScanDart>('me_aob_scan');
    _disassemble = _lib.lookupFunction<_DisassembleNative, _DisassembleDart>(
        'me_disassemble');
    _whatWritesStart = _lib.lookupFunction<_WhatWritesStartNative,
        _WhatWritesStartDart>('me_what_writes_start');
    _whatWritesPoll = _lib.lookupFunction<_WhatWritesPollNative,
        _WhatWritesPollDart>('me_what_writes_poll');
    _whatWritesStop = _lib.lookupFunction<_WhatWritesStopNative,
        _WhatWritesStopDart>('me_what_writes_stop');
    _dissect =
        _lib.lookupFunction<_DissectNative, _DissectDart>('me_dissect');
    _detectEngine = _lib.lookupFunction<_DetectEngineNative,
        _DetectEngineDart>('me_detect_engine');
    _ueFindPlayer = _lib.lookupFunction<_UeFindPlayerNative,
        _UeFindPlayerDart>('me_ue_find_player');
    _ueObjectName = _lib.lookupFunction<_UeObjectNameNative,
        _UeObjectNameDart>('me_ue_object_name');
    _unityInfo =
        _lib.lookupFunction<_UnityInfoNative, _UnityInfoDart>(
            'me_unity_info');
  }

  List<ProcessInfo> listProcesses({int max = 1024}) {
    final pids = calloc<ffi.Int32>(max);
    final names = calloc<ffi.Uint8>(max * 260);
    try {
      final n = _listProcesses(pids, names, max);
      final out = <ProcessInfo>[];
      for (var i = 0; i < n; i++) {
        final namePtr = names.elementAt(i * 260).cast<Utf8>();
        out.add(ProcessInfo(pids[i], namePtr.toDartString()));
      }
      return out;
    } finally {
      calloc.free(pids);
      calloc.free(names);
    }
  }

  bool attach(int pid) {
    _handle = _attach(pid);
    return _handle != 0;
  }

  /// PNG bytes of a process's own icon, plus its exe path.
  /// [png] is null when the process has no readable icon (protected or
  /// system process) — the caller shows a placeholder instead.
  /// Never throws for an unknown pid; returns an empty path + null png.
  static const _kIconMaxBytes = 65536;

  ProcessIcon processIcon(int pid) {
    final pngBuf = calloc<ffi.Uint8>(_kIconMaxBytes);
    final pathBuf = calloc<ffi.Uint8>(4096);
    try {
      final n = _processIcon(pid, pngBuf, _kIconMaxBytes, pathBuf, 4096);
      final path = pathBuf.cast<Utf8>().toDartString();
      if (n <= 0) return ProcessIcon(path, null);
      return ProcessIcon(path, Uint8List.fromList(pngBuf.asTypedList(n)));
    } finally {
      calloc.free(pngBuf);
      calloc.free(pathBuf);
    }
  }

  void detach() {
    if (_handle != 0) {
      _detach(_handle);
      _handle = 0;
    }
  }

  void _requireAttached() {
    if (_handle == 0) throw StateError('Not attached to any process.');
  }

  /// Byte size of the values in the current result set (set by the last
  /// first scan; strings use the search string's length).
  int _lastScanValueSize = 4;

  /// Encodes a user-facing value into the little-endian bytes the engine
  /// compares against. Throws [ArgumentError] for out-of-range values —
  /// the UI shows the message directly, so keep it short and plain.
  static List<int> encodeValue(ValueType type, Object value) {
    switch (type) {
      case ValueType.int32: {
        final v = value as int;
        if (v < -2147483648 || v > 2147483647) {
          throw ArgumentError('Int32 out of range: $v');
        }
        return (ByteData(4)..setInt32(0, v, Endian.little))
            .buffer
            .asUint8List();
      }
      case ValueType.float: {
        final v = (value as num).toDouble();
        return (ByteData(4)..setFloat32(0, v, Endian.little))
            .buffer
            .asUint8List();
      }
      case ValueType.double: {
        final v = (value as num).toDouble();
        return (ByteData(8)..setFloat64(0, v, Endian.little))
            .buffer
            .asUint8List();
      }
      case ValueType.byte: {
        final v = value as int;
        if (v < 0 || v > 255) {
          throw ArgumentError('Byte out of range (0–255): $v');
        }
        return [v];
      }
      case ValueType.string: {
        final s = value as String;
        if (s.isEmpty) throw ArgumentError('Enter a text value to scan for.');
        final bytes = utf8.encode(s);
        if (bytes.length > 64) {
          throw ArgumentError('Text too long — at most 64 characters.');
        }
        return bytes;
      }
    }
  }

  /// Decodes raw value bytes back into a user-facing value.
  static Object decodeValue(ValueType type, List<int> bytes) {
    final bd = ByteData.sublistView(Uint8List.fromList(bytes));
    switch (type) {
      case ValueType.int32:
        return bd.getInt32(0, Endian.little);
      case ValueType.float:
        return bd.getFloat32(0, Endian.little);
      case ValueType.double:
        return bd.getFloat64(0, Endian.little);
      case ValueType.byte:
        return bytes[0];
      case ValueType.string:
        return utf8.decode(bytes);
    }
  }

  /// Display form of a value: floats show ~7 significant digits (float32
  /// precision) with trailing zeros trimmed, doubles their shortest
  /// round-trip form, everything else as-is.
  static String formatValue(ValueType type, Object value) {
    if (value is double && type == ValueType.float) {
      var s = value.toStringAsPrecision(7);
      if (!s.contains('e') && s.contains('.')) {
        s = s.replaceAll(RegExp(r'0+$'), '').replaceAll(RegExp(r'\.$'), '');
      }
      return s;
    }
    return value.toString();
  }

  /// First scan for an exact value of the given type.
  List<ScanHit> firstScanTyped(ValueType type, Object value,
      {int max = 200000}) {
    _requireAttached();
    final encoded = encodeValue(type, value);
    final valPtr = calloc<ffi.Uint8>(encoded.length);
    final addrs = calloc<ffi.Uint64>(max);
    final vals = calloc<ffi.Uint8>(max * encoded.length);
    try {
      for (var i = 0; i < encoded.length; i++) {
        valPtr[i] = encoded[i];
      }
      final n = _firstScanTyped(_handle, type.code, valPtr, encoded.length,
          addrs, vals, max);
      if (n < 0) throw StateError('First scan failed.');
      _lastScanValueSize = encoded.length;
      return List.generate(n, (i) {
        final bytes = [
          for (var j = 0; j < encoded.length; j++)
            vals[i * encoded.length + j]
        ];
        return ScanHit(addrs[i], decodeValue(type, bytes), type);
      });
    } finally {
      calloc.free(valPtr);
      calloc.free(addrs);
      calloc.free(vals);
    }
  }

  /// Filter the previous scan results. The type must match the first scan
  /// (the engine refuses a type change — run a new first scan instead).
  /// [exactValue] is only used for [ScanFilter.exact]; for strings it may
  /// be a different length than the first scan's string.
  List<ScanHit> nextScanTyped(ValueType type, ScanFilter filter,
      {Object? exactValue, int max = 200000}) {
    _requireAttached();
    final exact =
        filter == ScanFilter.exact ? encodeValue(type, exactValue!) : <int>[];
    // Modes 0–3 compare against the stored values, so the out buffer uses
    // the first scan's size; exact mode uses the new value's size.
    final valueSize =
        filter == ScanFilter.exact ? exact.length : _lastScanValueSize;
    final exactPtr = calloc<ffi.Uint8>(exact.length);
    final addrs = calloc<ffi.Uint64>(max);
    final vals = calloc<ffi.Uint8>(max * valueSize);
    try {
      for (var i = 0; i < exact.length; i++) {
        exactPtr[i] = exact[i];
      }
      final n = _nextScanTyped(_handle, type.code, filter.index, exactPtr,
          exact.length, addrs, vals, max);
      if (n < 0) throw StateError('Next scan failed.');
      if (filter == ScanFilter.exact) _lastScanValueSize = exact.length;
      return List.generate(n, (i) {
        final bytes = [
          for (var j = 0; j < valueSize; j++) vals[i * valueSize + j]
        ];
        return ScanHit(addrs[i], decodeValue(type, bytes), type);
      });
    } finally {
      calloc.free(exactPtr);
      calloc.free(addrs);
      calloc.free(vals);
    }
  }

  /// Read the value at [address] as [type], or null if unreadable.
  Object? readTyped(int address, ValueType type) {
    _requireAttached();
    final out = calloc<ffi.Uint8>(64);
    final outLen = calloc<ffi.Int32>();
    try {
      if (_readTyped(_handle, type.code, address, out, outLen) != 1) {
        return null;
      }
      final len =
          type == ValueType.string ? outLen.value : type.fixedSize;
      final bytes = [for (var i = 0; i < len; i++) out[i]];
      return decodeValue(type, bytes);
    } finally {
      calloc.free(out);
      calloc.free(outLen);
    }
  }

  /// Write [value] at [address] as [type]. Strings are written with a
  /// trailing NUL.
  bool writeTyped(int address, ValueType type, Object value) {
    _requireAttached();
    final encoded = encodeValue(type, value);
    final ptr = calloc<ffi.Uint8>(encoded.length);
    try {
      for (var i = 0; i < encoded.length; i++) {
        ptr[i] = encoded[i];
      }
      return _writeTyped(
              _handle, type.code, address, ptr, encoded.length) ==
          1;
    } finally {
      calloc.free(ptr);
    }
  }

  /// int32 convenience wrappers (kept so existing callers/tests are
  /// unchanged — they route through the typed functions).
  List<ScanHit> firstScan(int value, {int max = 200000}) =>
      firstScanTyped(ValueType.int32, value, max: max);

  List<ScanHit> nextScan(ScanFilter filter,
      {int exactValue = 0, int max = 200000}) =>
      nextScanTyped(ValueType.int32, filter,
          exactValue: filter == ScanFilter.exact ? exactValue : null,
          max: max);

  int? readInt32(int address) =>
      readTyped(address, ValueType.int32) as int?;

  bool writeInt32(int address, int value) =>
      writeTyped(address, ValueType.int32, value);

  List<ModuleInfo> listModules({int max = 1024}) {
    _requireAttached();
    final names = calloc<ffi.Uint8>(max * 260);
    final bases = calloc<ffi.Uint64>(max);
    final sizes = calloc<ffi.Uint64>(max);
    try {
      final n = _listModules(_handle, names, bases, sizes, max);
      if (n < 0) throw StateError('List modules failed.');
      final out = <ModuleInfo>[];
      for (var i = 0; i < n; i++) {
        final namePtr = (names + i * 260).cast<Utf8>();
        out.add(ModuleInfo(namePtr.toDartString(), bases[i], sizes[i]));
      }
      return out;
    } finally {
      calloc.free(names);
      calloc.free(bases);
      calloc.free(sizes);
    }
  }

  /// Find stable multi-level pointer chains to [targetAddress].
  /// Each chain record is 8 uint64: [moduleBase, baseOffset, nOffsets,
  /// off0..off4]. Chains are rooted in a loaded module, so they survive a
  /// process restart.
  List<PointerChain> findPointers(int targetAddress,
      {int maxLevel = 3, int maxOffset = 0x1000, int maxChains = 256}) {
    _requireAttached();
    final modules = listModules();
    final byBase = {for (final m in modules) m.base: m.name};
    final out = calloc<ffi.Uint64>(maxChains * 8);
    try {
      final n = _findPointers(
          _handle, targetAddress, maxLevel, maxOffset, out, maxChains);
      if (n < 0) throw StateError('Pointer scan failed.');
      final chains = <PointerChain>[];
      for (var i = 0; i < n; i++) {
        final rec = out + i * 8;
        final modBase = rec[0];
        final name = byBase[modBase] ??
            '0x${modBase.toRadixString(16).toUpperCase()}';
        final nOffs = rec[2];
        final offs = List<int>.generate(nOffs, (j) => rec[3 + j]);
        chains.add(PointerChain(name, rec[1], offs));
      }
      return chains;
    } finally {
      calloc.free(out);
    }
  }

  /// Resolve a pointer chain to its current final address, or null if the
  /// chain breaks (module gone, pointer changed).
  int? resolvePointerChain(PointerChain chain) {
    _requireAttached();
    final namePtr = chain.moduleName.toNativeUtf8();
    final offs = calloc<ffi.Uint64>(chain.offsets.length);
    final outAddr = calloc<ffi.Uint64>();
    try {
      for (var i = 0; i < chain.offsets.length; i++) {
        offs[i] = chain.offsets[i];
      }
      final ok = _resolvePointerChain(_handle, namePtr.cast<ffi.Uint8>(),
          chain.baseOffset, offs, chain.offsets.length, outAddr);
      return ok == 1 ? outAddr.value : null;
    } finally {
      calloc.free(namePtr);
      calloc.free(offs);
      calloc.free(outAddr);
    }
  }

  /// Read the value at the end of a pointer chain, or null if it breaks.
  int? readChainValue(PointerChain chain) =>
      readChainValueTyped(chain, ValueType.int32) as int?;

  /// Read the value at the end of a pointer chain as [type].
  Object? readChainValueTyped(PointerChain chain, ValueType type) {
    final addr = resolvePointerChain(chain);
    if (addr == null) return null;
    return readTyped(addr, type);
  }

  /// Scan all readable memory for a byte pattern with wildcards.
  /// Returns the first [max] matches plus the total match count (which may
  /// be larger when the result is capped).
  AobScanResult aobScan(AobPattern pattern, {int max = 512}) {
    _requireAttached();
    final pat = calloc<ffi.Uint8>(pattern.bytes.length);
    final msk = calloc<ffi.Uint8>(pattern.bytes.length);
    final out = calloc<ffi.Uint64>(max);
    try {
      for (var i = 0; i < pattern.bytes.length; i++) {
        pat[i] = pattern.bytes[i];
        msk[i] = pattern.mask[i];
      }
      final total = _aobScan(
          _handle, pat, msk, pattern.bytes.length, out, max);
      if (total < 0) throw StateError('AOB scan failed.');
      final stored = total < max ? total : max;
      final addrs = List<int>.generate(stored, (i) => out[i]);
      return AobScanResult(addrs, total);
    } finally {
      calloc.free(pat);
      calloc.free(msk);
      calloc.free(out);
    }
  }

  /// Disassemble up to [count] instructions at [address] in the attached
  /// process (Capstone, x86-64). Returns an empty list when the address
  /// cannot be read.
  List<DisassembledInstruction> disassemble(int address,
      {int count = 16}) {
    _requireAttached();
    final addrs = calloc<ffi.Uint64>(count);
    final sizes = calloc<ffi.Int32>(count);
    final mnem = calloc<ffi.Uint8>(count * 64);
    final ops = calloc<ffi.Uint8>(count * 64);
    final hex = calloc<ffi.Uint8>(count * 48);
    try {
      final n = _disassemble(
          _handle, address, count, addrs, sizes, mnem, ops, hex, count);
      if (n < 0) throw StateError('Disassembly failed.');
      return List.generate(n, (i) {
        final mPtr = (mnem + i * 64).cast<Utf8>();
        final oPtr = (ops + i * 64).cast<Utf8>();
        final hPtr = (hex + i * 48).cast<Utf8>();
        return DisassembledInstruction(addrs[i], sizes[i],
            hPtr.toDartString(), mPtr.toDartString(), oPtr.toDartString());
      });
    } finally {
      calloc.free(addrs);
      calloc.free(sizes);
      calloc.free(mnem);
      calloc.free(ops);
      calloc.free(hex);
    }
  }

  /// Start watching [address] for writes (hardware write breakpoint).
  /// [length] is the breakpoint size in bytes (1, 2, 4 or 8 — use the
  /// value's size). Returns a watch id, or 0 when the handle is invalid.
  /// Whether the debugger actually attached is reported by
  /// [pollWhatWrites] (it fails when another debugger is already
  /// attached to the process).
  int startWhatWrites(int address, {int length = 4}) {
    _requireAttached();
    return _whatWritesStart(_handle, address, length);
  }

  /// Poll a watch started by [startWhatWrites]: writers found so far,
  /// whether the watch thread finished, and whether the debugger
  /// attached. Throws [StateError] when the watch id is unknown.
  WhatWritesPoll pollWhatWrites(int watchId, {int max = 8}) {
    final out = calloc<ffi.Uint64>(max);
    final isDone = calloc<ffi.Int32>();
    final startedOk = calloc<ffi.Int32>();
    try {
      final n =
          _whatWritesPoll(watchId, out, max, isDone, startedOk);
      if (n < 0) throw StateError('Unknown watch.');
      return WhatWritesPoll(
          List.generate(n, (i) => out[i]),
          isDone.value == 1,
          startedOk.value == 1);
    } finally {
      calloc.free(out);
      calloc.free(isDone);
      calloc.free(startedOk);
    }
  }

  /// Stop a watch: clears the debug registers, detaches the debugger,
  /// and frees the watch. Safe to call twice.
  void stopWhatWrites(int watchId) {
    _whatWritesStop(watchId);
  }

  /// Map the structure around [address]: one field guess per 4-byte
  /// offset, [size] bytes (default 256, clamped to 4..1024). Returns an
  /// empty list when the address cannot be read.
  List<DissectField> dissect(int address, {int size = 256}) {
    _requireAttached();
    final clamped = size.clamp(4, 1024);
    final maxRecords = (clamped - 4) ~/ 4 + 1;
    final outInt32 = calloc<ffi.Int32>(maxRecords);
    final outFloat = calloc<ffi.Float>(maxRecords);
    final outDouble = calloc<ffi.Double>(maxRecords);
    final outString = calloc<ffi.Uint8>(maxRecords * 64);
    final outStrLen = calloc<ffi.Int32>(maxRecords);
    final outFloatPlausible = calloc<ffi.Int32>(maxRecords);
    final outDoublePlausible = calloc<ffi.Int32>(maxRecords);
    final outPointerTarget = calloc<ffi.Uint64>(maxRecords);
    final outIsPointer = calloc<ffi.Int32>(maxRecords);
    final outPointerModule = calloc<ffi.Uint8>(maxRecords * 260);
    try {
      final n = _dissect(_handle, address, clamped, outInt32, outFloat,
          outDouble, outString, outStrLen, outFloatPlausible,
          outDoublePlausible, outPointerTarget, outIsPointer,
          outPointerModule, maxRecords);
      if (n < 0) throw StateError('Dissect failed.');
      return List.generate(n, (i) {
        final sPtr = (outString + i * 64).cast<Utf8>();
        final mPtr = (outPointerModule + i * 260).cast<Utf8>();
        return DissectField(
          offset: i * 4,
          address: address + i * 4,
          intValue: outInt32[i],
          floatValue: outFloat[i],
          doubleValue: outDouble[i],
          stringValue: outStrLen[i] > 0 ? sPtr.toDartString() : '',
          isPointer: outIsPointer[i] == 1,
          pointerTarget: outPointerTarget[i],
          pointerModule:
              outIsPointer[i] == 1 ? mPtr.toDartString() : '',
          floatPlausible: outFloatPlausible[i] == 1,
          doublePlausible: outDoublePlausible[i] == 1,
        );
      });
    } finally {
      calloc.free(outInt32);
      calloc.free(outFloat);
      calloc.free(outDouble);
      calloc.free(outString);
      calloc.free(outStrLen);
      calloc.free(outFloatPlausible);
      calloc.free(outDoublePlausible);
      calloc.free(outPointerTarget);
      calloc.free(outIsPointer);
      calloc.free(outPointerModule);
    }
  }

  /// Detect what engine the attached game runs on: Unreal (GWorld
  /// signature), Unity IL2CPP (GameAssembly.dll), Unity Mono (mono.dll),
  /// or unknown.
  EngineDetection detectEngine() {
    _requireAttached();
    final kindPtr = calloc<ffi.Int32>();
    final namePtr = calloc<ffi.Uint8>(260);
    final basePtr = calloc<ffi.Uint64>();
    try {
      if (_detectEngine(_handle, kindPtr, namePtr, basePtr) < 0) {
        throw StateError('Engine detection failed.');
      }
      final kind = EngineKind.values[kindPtr.value.clamp(0, 3)];
      return EngineDetection(
          kind, namePtr.cast<Utf8>().toDartString(), basePtr.value);
    } finally {
      calloc.free(kindPtr);
      calloc.free(namePtr);
      calloc.free(basePtr);
    }
  }

  /// Unreal only: walk GWorld → GameInstance → LocalPlayer →
  /// PlayerController → AcknowledgedPawn. Returns the pawn address, or
  /// null when the walk does not validate ("unsupported UE layout").
  int? ueFindPlayer() {
    _requireAttached();
    final out = calloc<ffi.Uint64>();
    try {
      return _ueFindPlayer(_handle, out) == 1 ? out.value : null;
    } finally {
      calloc.free(out);
    }
  }

  /// Read the name of the UObject at [address] from its FName index.
  /// Returns null when the name table is not located (real UE games use
  /// the FNamePool, which is not parsed yet) or the name cannot be read.
  String? ueObjectName(int address) {
    _requireAttached();
    final out = calloc<ffi.Uint8>(256);
    try {
      if (_ueObjectName(_handle, address, out, 256) != 1) return null;
      return out.cast<Utf8>().toDartString();
    } finally {
      calloc.free(out);
    }
  }

  /// Unity only: the runtime kind, the runtime DLL base, and the
  /// exported il2cpp_* / mono_* runtime function names. Returns null
  /// when the attached process is not a Unity game.
  UnityInfo? unityInfo({int maxNames = 128}) {
    _requireAttached();
    final kindPtr = calloc<ffi.Int32>();
    final basePtr = calloc<ffi.Uint64>();
    final namesPtr = calloc<ffi.Uint8>(maxNames * 128);
    final countPtr = calloc<ffi.Int32>();
    try {
      final rc = _unityInfo(
          _handle, kindPtr, basePtr, namesPtr, maxNames, countPtr);
      if (rc < 0) throw StateError('Unity info failed.');
      if (rc == 0) return null;
      final kind = EngineKind.values[kindPtr.value.clamp(0, 3)];
      final names = <String>[];
      for (var i = 0; i < countPtr.value; i++) {
        names.add((namesPtr + i * 128).cast<Utf8>().toDartString());
      }
      return UnityInfo(kind, basePtr.value, names);
    } finally {
      calloc.free(kindPtr);
      calloc.free(basePtr);
      calloc.free(namesPtr);
      calloc.free(countPtr);
    }
  }
}
