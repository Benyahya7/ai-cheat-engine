// verify_pawn.dart — one-off read-only check: attach to a running target
// by pid (given as argv[0]) and print detect_engine + ue_find_player.
// Used to confirm the pawn address the GUI's Find player button showed
// is the real pawn. No writes, no UI interaction.
//   dart tool\verify_pawn.dart <pid>
import 'dart:io';
import 'package:ai_cheat_engine/memory_engine.dart';

void main(List<String> args) {
  final dllPath = r'C:\Users\AAA\ai-cheat-engine\windows\memory_engine.dll';
  final pid = int.parse(args[0]);
  final engine = MemoryEngine(dllPath: dllPath);
  if (!engine.attach(pid)) {
    stdout.writeln('ATTACH_FAILED');
    exit(1);
  }
  final det = engine.detectEngine();
  final pawn = engine.ueFindPlayer();
  final name = pawn == null ? 'null' : engine.ueObjectName(pawn);
  stdout.writeln('ENGINE=${det.kind.label} MODULE=${det.moduleName}');
  stdout.writeln(
      'PAWN=${pawn == null ? 'null' : '0x${pawn.toRadixString(16).toUpperCase()}'} NAME=$name');
  if (pawn != null) {
    stdout.writeln('HEALTH_AT_PAWN_PLUS_38=${engine.readInt32(pawn + 0x38)}');
  }
  engine.detach();
}
