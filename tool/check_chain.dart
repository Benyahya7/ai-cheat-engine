// One-off probe: attach to a pid, resolve aaa_target.exe+0x3F2E0 -> +0x10,
// print the resolved address + int32 value. Not part of the suite.
import 'dart:io';
import 'package:ai_cheat_engine/memory_engine.dart';

void main(List<String> args) {
  final pid = int.parse(args[0]);
  final engine = MemoryEngine(
      dllPath: r'C:\Users\AAA\ai-cheat-engine\windows\memory_engine.dll');
  if (!engine.attach(pid)) {
    stdout.writeln('pid $pid: attach FAILED');
    exit(1);
  }
  final mods = engine.listModules();
  final exe = mods.firstWhere((m) => m.name.toLowerCase() == 'aaa_target.exe');
  stdout.writeln('pid $pid: module base=0x${exe.base.toRadixString(16)}');
  final chain = PointerChain('aaa_target.exe', 0x3F2E0, [0x10]);
  final addr = engine.resolvePointerChain(chain);
  stdout.writeln('pid $pid: resolved=0x${addr?.toRadixString(16)} '
      'value=${addr == null ? 'null' : engine.readInt32(addr)}');
  engine.detach();
}
