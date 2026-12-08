// types_test.dart — headless verification of the v1.3.0 value types.
// Run from the project root on the laptop:
//   dart tool\types_test.dart [dllPath] [targetExe]
// Exit code 0 = all checks passed.
// The test target carries one known value of each new type:
//   float  g_floatHealth  = 100.5f        (FLOAT= address)
//   double g_doubleValue  = 12345.6789    (DOUBLE= address)
//   byte   g_byteValue    = 0xAB (171)    (BYTE= address)
//   string g_playerName   = "CheatEngineTestPlayer" (NAME= address)
// This uses the SAME MemoryEngine + AiAgent classes the Flutter UI uses.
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

  // ---------- encode / decode / format (no process needed) ----------
  check(MemoryEngine.encodeValue(ValueType.int32, 100).length == 4,
      'int32 encodes to 4 bytes');
  check(MemoryEngine.encodeValue(ValueType.float, 100.5).length == 4,
      'float encodes to 4 bytes');
  check(MemoryEngine.encodeValue(ValueType.double, 100.5).length == 8,
      'double encodes to 8 bytes');
  check(MemoryEngine.encodeValue(ValueType.byte, 171).length == 1,
      'byte encodes to 1 byte');
  check(
      MemoryEngine.encodeValue(ValueType.string, 'abc').length == 3,
      'string encodes to its bytes');
  check(
      MemoryEngine.decodeValue(ValueType.float,
              MemoryEngine.encodeValue(ValueType.float, 100.5)) ==
          100.5,
      'float round-trips through encode/decode');
  check(
      MemoryEngine.decodeValue(ValueType.double,
              MemoryEngine.encodeValue(ValueType.double, 12345.6789)) ==
          12345.6789,
      'double round-trips through encode/decode');
  check(
      MemoryEngine.decodeValue(
              ValueType.string, MemoryEngine.encodeValue(ValueType.string, 'hi')) ==
          'hi',
      'string round-trips through encode/decode');
  check(MemoryEngine.formatValue(ValueType.float, 100.5) == '100.5',
      'float formats as 100.5 (not float32 noise)');
  check(
      MemoryEngine.formatValue(ValueType.double, 12345.6789) == '12345.6789',
      'double formats as 12345.6789');
  check(MemoryEngine.formatValue(ValueType.int32, 42) == '42',
      'int32 formats as 42');
  bool throwsArgError(void Function() f) {
    try {
      f();
      return false;
    } on ArgumentError {
      return true;
    }
  }

  check(throwsArgError(
          () => MemoryEngine.encodeValue(ValueType.int32, 3000000000)),
      'int32 out of range is rejected');
  check(throwsArgError(
          () => MemoryEngine.encodeValue(ValueType.byte, 256)),
      'byte out of range is rejected');
  check(throwsArgError(
          () => MemoryEngine.encodeValue(ValueType.string, '')),
      'empty string is rejected');
  check(throwsArgError(() =>
          MemoryEngine.encodeValue(ValueType.string, 'x' * 65)),
      'string over 64 chars is rejected');

  // ---------- agent vartype parsing (no network) ----------
  check(AiAgent.parseVarType('float') == ValueType.float,
      'agent parses vartype float');
  check(AiAgent.parseVarType('double') == ValueType.double,
      'agent parses vartype double');
  check(AiAgent.parseVarType('byte') == ValueType.byte,
      'agent parses vartype byte');
  check(AiAgent.parseVarType('string') == ValueType.string,
      'agent parses vartype string');
  check(AiAgent.parseVarType('int32') == ValueType.int32,
      'agent parses vartype int32');
  check(AiAgent.parseVarType(null) == ValueType.int32,
      'agent defaults to int32 with no vartype');
  check(AiAgent.parseVarType('bogus') == ValueType.int32,
      'agent defaults to int32 for unknown vartype');
  check(AiAgent.parseTypedValue(ValueType.float, 100) == 100.0,
      'agent parses a float value from a number');
  check(AiAgent.parseTypedValue(ValueType.string, 'hello') == 'hello',
      'agent parses a string value');
  check(AiAgent.parseTypedValue(ValueType.byte, 200) == 200,
      'agent parses a byte value');
  check(AiAgent.parseTypedValue(ValueType.int32, null) == null,
      'agent returns null for a missing value');
  final p = AiAgent.parseAssistantMessage(
      '{"tool": "first_scan", "args": {"value": 100.5, "vartype": "float"}}');
  check(p is AgentToolCall &&
      (p as AgentToolCall).tool == 'first_scan' &&
      (p as AgentToolCall).args['vartype'] == 'float',
      'agent parses first_scan with vartype');
  check(AiAgent.toolSpec.contains('vartype'),
      'agent prompt documents vartype');
  check(AiAgent.toolSpec.contains('often stored as a float'),
      'agent prompt tells the agent health is often a float');

  // ---------- live scans against the test target ----------
  final proc = await Process.start(targetExe, []);
  final lines = <String>[];
  proc.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(lines.add);
  for (var i = 0; i < 50; i++) {
    await Future.delayed(const Duration(milliseconds: 100));
    if (lines.any((l) => l.contains('FLOAT=')) &&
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

  final floatAddr = addrOf('FLOAT=');
  final doubleAddr = addrOf('DOUBLE=');
  final byteAddr = addrOf('BYTE=');
  final nameAddr = addrOf('NAME=');
  // v1.5.0: the same name string also lives inside the Player struct
  // (STRUCTNAME=, PLAYER+0x30), so a scan for it finds three copies:
  // the string literal in .rdata, the global g_playerName (NAME=), and
  // the struct copy (STRUCTNAME=).
  final structNameAddr = addrOf('STRUCTNAME=');
  stdout.writeln('INFO: FLOAT=0x${floatAddr.toRadixString(16).toUpperCase()} '
      'DOUBLE=0x${doubleAddr.toRadixString(16).toUpperCase()} '
      'BYTE=0x${byteAddr.toRadixString(16).toUpperCase()} '
      'NAME=0x${nameAddr.toRadixString(16).toUpperCase()}');

  final engine = MemoryEngine(dllPath: dllPath);
  try {
    // Attach by the spawned pid, not by process name — several suites may
    // run health_target.exe at once and a name lookup can grab the wrong one.
    check(engine.attach(proc.pid), 'attach to health_target');

    // --- float ---
    var floatHits = engine.firstScanTyped(ValueType.float, 100.5);
    stdout.writeln('INFO: float first scan 100.5 -> ${floatHits.length} hits');
    check(floatHits.any((h) => h.address == floatAddr),
        'float first scan finds the float health');
    check(floatHits.every((h) => h.type == ValueType.float),
        'float hits carry the float type');
    check(floatHits.firstWhere((h) => h.address == floatAddr).value == 100.5,
        'float hit value reads 100.5');
    proc.stdin.writeln('setfloat 200.25');
    await Future.delayed(const Duration(milliseconds: 500));
    floatHits = engine.nextScanTyped(ValueType.float, ScanFilter.exact,
        exactValue: 200.25);
    check(floatHits.any((h) => h.address == floatAddr),
        'float exact 200.25 narrows to the float health');
    check(engine.readTyped(floatAddr, ValueType.float) == 200.25,
        'readTyped float returns 200.25');
    check(engine.writeTyped(floatAddr, ValueType.float, 42.5),
        'writeTyped float 42.5 succeeds');
    check(engine.readTyped(floatAddr, ValueType.float) == 42.5,
        'readTyped float returns 42.5 after write');
    check(engine.writeTyped(floatAddr, ValueType.float, 43.5),
        'write 43.5 for changed test');
    var f = engine.nextScanTyped(ValueType.float, ScanFilter.changed);
    check(f.any((h) => h.address == floatAddr),
        'float changed finds the edited float');
    f = engine.nextScanTyped(ValueType.float, ScanFilter.unchanged);
    check(f.any((h) => h.address == floatAddr),
        'float unchanged finds the untouched float');
    check(engine.writeTyped(floatAddr, ValueType.float, 50.0),
        'write 50.0 for increased test');
    f = engine.nextScanTyped(ValueType.float, ScanFilter.increased);
    check(f.any((h) => h.address == floatAddr),
        'float increased finds the raised float');
    check(engine.writeTyped(floatAddr, ValueType.float, 40.0),
        'write 40.0 for decreased test');
    f = engine.nextScanTyped(ValueType.float, ScanFilter.decreased);
    check(f.any((h) => h.address == floatAddr),
        'float decreased finds the lowered float');
    check(engine.writeTyped(floatAddr, ValueType.float, 100.5),
        'restore float to 100.5');

    // --- double ---
    var doubleHits = engine.firstScanTyped(ValueType.double, 12345.6789);
    stdout.writeln(
        'INFO: double first scan -> ${doubleHits.length} hits');
    check(doubleHits.any((h) => h.address == doubleAddr),
        'double first scan finds the double value');
    check(engine.readTyped(doubleAddr, ValueType.double) == 12345.6789,
        'readTyped double returns 12345.6789');
    check(engine.writeTyped(doubleAddr, ValueType.double, 42.5),
        'writeTyped double 42.5 succeeds');
    check(engine.readTyped(doubleAddr, ValueType.double) == 42.5,
        'readTyped double returns 42.5 after write');
    check(engine.writeTyped(doubleAddr, ValueType.double, 12345.6789),
        'restore double to 12345.6789');

    // --- byte ---
    var byteHits = engine.firstScanTyped(ValueType.byte, 171);
    stdout.writeln('INFO: byte first scan 171 -> ${byteHits.length} hits');
    check(byteHits.any((h) => h.address == byteAddr),
        'byte first scan finds the byte value');
    proc.stdin.writeln('setbyte 200');
    await Future.delayed(const Duration(milliseconds: 500));
    byteHits = engine.nextScanTyped(ValueType.byte, ScanFilter.exact,
        exactValue: 200);
    check(byteHits.any((h) => h.address == byteAddr),
        'byte exact 200 narrows to the byte value');
    check(engine.readTyped(byteAddr, ValueType.byte) == 200,
        'readTyped byte returns 200');
    check(engine.writeTyped(byteAddr, ValueType.byte, 0xAB),
        'restore byte to 0xAB');

    // --- string ---
    var nameHits =
        engine.firstScanTyped(ValueType.string, 'CheatEngineTestPlayer');
    stdout.writeln(
        'INFO: string first scan -> ${nameHits.length} hits');
    check(nameHits.length == 3 &&
        nameHits.any((h) => h.address == nameAddr) &&
        nameHits.any((h) => h.address == structNameAddr),
        'string first scan finds the player name 3x (literal + global + struct)');
    check(nameHits.first.value == 'CheatEngineTestPlayer',
        'string hit value reads the player name');
    check(engine.readTyped(nameAddr, ValueType.string) ==
        'CheatEngineTestPlayer', 'readTyped string returns the player name');
    proc.stdin.writeln('setname PlayerTwo99');
    await Future.delayed(const Duration(milliseconds: 500));
    nameHits = engine.nextScanTyped(ValueType.string, ScanFilter.exact,
        exactValue: 'PlayerTwo99');
    check(nameHits.length == 1 && nameHits.first.address == nameAddr,
        'string exact PlayerTwo99 narrows to the same address');
    proc.stdin.writeln('setname PlayerThree');
    await Future.delayed(const Duration(milliseconds: 500));
    nameHits = engine.nextScanTyped(ValueType.string, ScanFilter.changed);
    check(nameHits.any((h) => h.address == nameAddr),
        'string changed finds the edited name');
    nameHits = engine.nextScanTyped(ValueType.string, ScanFilter.unchanged);
    check(nameHits.any((h) => h.address == nameAddr),
        'string unchanged finds the untouched name');
    check(engine.writeTyped(nameAddr, ValueType.string, 'CheatEngineTestPlayer'),
        'writeTyped string restores the player name');
    check(engine.readTyped(nameAddr, ValueType.string) ==
        'CheatEngineTestPlayer', 'readTyped string returns the restored name');

    // --- type guard: next scan with a different type than the first ---
    engine.firstScanTyped(ValueType.float, 100.5);
    var threw = false;
    try {
      engine.nextScanTyped(ValueType.int32, ScanFilter.changed);
    } on StateError {
      threw = true;
    }
    check(threw,
        'next scan with a changed type is refused (StateError)');

    // --- int32 still works through the typed path (regression) ---
    final intHits = engine.firstScan(100);
    check(intHits.isNotEmpty, 'int32 first scan still finds values');
    check(engine.readInt32(intHits.first.address) != null,
        'readInt32 still works');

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
