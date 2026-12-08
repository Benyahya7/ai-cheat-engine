// process_icon_test.dart — headless verification of me_process_icon.
// Run from the project root:
//   dart tool\process_icon_test.dart <dllPath> <targetExe>
// Exit code 0 = all checks passed.
// This uses the SAME MemoryEngine class the Flutter UI uses.
import 'dart:io';
import 'dart:typed_data';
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

  bool isPng(Uint8List bytes) =>
      bytes.length > 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 && // P
      bytes[2] == 0x4E && // N
      bytes[3] == 0x47; // G

  final engine = MemoryEngine(dllPath: dllPath);

  // --- the test target (a plain cl.exe console exe: no embedded icon,
  // so this exercises the SHGetFileInfo fallback path) ---
  final proc = await Process.start(targetExe, []);
  await Future.delayed(const Duration(seconds: 1));
  try {
    final icon = engine.processIcon(proc.pid);
    stdout.writeln('INFO: target exePath=${icon.exePath}');
    check(icon.exePath.isNotEmpty &&
        icon.exePath.toLowerCase().endsWith('health_target.exe'),
        'exe path returned for test target');
    check(icon.png != null, 'icon bytes returned for test target');
    if (icon.png != null) {
      final png = icon.png!;
      check(isPng(png), 'PNG header valid (${png.length} bytes)');
      final w = ByteData.sublistView(png, 16, 20).getUint32(0);
      final h = ByteData.sublistView(png, 20, 24).getUint32(0);
      stdout.writeln('INFO: target icon is ${w}x$h');
      check(w == h && w >= 16 && w <= 256,
          'icon is square, 16..256px (got ${w}x$h)');
    }
    final icon2 = engine.processIcon(proc.pid);
    check(icon2.exePath == icon.exePath,
        'second call returns the same exe path');
    check((icon2.png == null) == (icon.png == null),
        'second call agrees on icon presence');
  } finally {
    proc.kill();
  }

  // --- a real GUI app with a real embedded icon: explorer.exe.
  // (Notepad cannot be used: a GUI app started from this session exits
  // immediately with no window station, so its pid is dead before the
  // lookup — that is a test-environment limit, not an engine bug.
  // explorer.exe is always running in the interactive session.)
  final explorer = engine
      .listProcesses()
      .where((p) => p.name.toLowerCase() == 'explorer.exe')
      .firstOrNull;
  check(explorer != null, 'explorer.exe is running');
  if (explorer != null) {
    final eIcon = engine.processIcon(explorer.pid);
    stdout.writeln('INFO: explorer exePath=${eIcon.exePath}');
    check(eIcon.exePath.toLowerCase().endsWith('explorer.exe'),
        'exe path returned for explorer');
    check(eIcon.png != null && eIcon.png!.length > 100,
        'explorer icon bytes returned (${eIcon.png?.length} bytes)');
    if (eIcon.png != null) {
      check(isPng(eIcon.png!), 'explorer icon is a valid PNG');
    }
  }

  // --- invalid pids: no crash, empty path, null icon ---
  final bad = engine.processIcon(999999);
  check(bad.png == null, 'invalid PID returns null icon, no crash');
  check(engine.processIcon(0).png == null,
      'pid 0 returns null icon, no crash');
  check(engine.processIcon(-5).png == null,
      'negative PID returns null icon, no crash');

  // --- a protected/system process (pid 4, System): must not crash ---
  final sys = engine.processIcon(4);
  check(sys.png == null || sys.png!.isNotEmpty,
      'system process returns without crashing');

  stdout.writeln(failures == 0
      ? 'ALL CHECKS PASSED'
      : '$failures CHECK(S) FAILED');
  exit(failures == 0 ? 0 : 1);
}
