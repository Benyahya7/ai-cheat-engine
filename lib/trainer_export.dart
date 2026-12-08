// trainer_export.dart — turn a saved cheat table into a standalone
// trainer: a small folder with the generic trainer exe, a .ctj table file
// (the app's own table JSON + a "hotkey" per entry), and memory_engine.dll.
// The trainer exe is generic — it reads <its own name>.ctj next to it — so
// exporting needs no compile step: copy the exe, write the .ctj, copy the
// DLL. The .ctj is a valid table file the app can load back, too.
// Only entries with a frozen value are toggleable in the trainer (they are
// the ones with a value to apply); entries without one are listed in the
// .ctj with no hotkey and shown as "not toggleable" by the trainer.
import 'dart:io';
import 'cheat_table.dart';

/// The result of one trainer export: where it went and what made it in.
class TrainerExportResult {
  final String dir;
  final String exePath;
  final String ctjPath;
  final String dllPath;

  /// Entries the trainer can toggle (have a frozen value + a hotkey).
  final int exported;

  /// Entries written to the .ctj but not toggleable (no frozen value).
  final int skipped;

  final String message;

  const TrainerExportResult({
    required this.dir,
    required this.exePath,
    required this.ctjPath,
    required this.dllPath,
    required this.exported,
    required this.skipped,
    required this.message,
  });
}

class TrainerExport {
  /// The hotkeys a trainer understands: F1..F12. At most 12 entries get
  /// one; further toggleable entries are still listed in the .ctj and can
  /// be toggled by double-clicking them in the trainer window.
  static const List<String> functionKeys = [
    'F1',
    'F2',
    'F3',
    'F4',
    'F5',
    'F6',
    'F7',
    'F8',
    'F9',
    'F10',
    'F11',
    'F12',
  ];

  /// True when [entry] can be toggled in a trainer: it has a frozen value
  /// to apply.
  static bool isToggleable(TableEntry entry) =>
      entry.frozen && entry.frozenValue != null;

  /// Assign hotkeys to the toggleable entries, in table order: F1, F2,
  /// F3… Returns one hotkey per entry (null = no hotkey). [overrides] is
  /// an optional list aligned to the toggleable entries in order — an
  /// invalid or duplicate override falls back to the next free F-key (or
  /// null when none are left). "None" (any case) means no hotkey.
  static List<String?> assignHotkeys(List<TableEntry> entries,
      {List<String>? overrides}) {
    final toggleable =
        entries.where(isToggleable).toList(growable: false);
    final used = <String>{};
    final out = List<String?>.filled(entries.length, null);
    var nextFree = 0;
    String? takeFree() {
      while (nextFree < functionKeys.length) {
        final k = functionKeys[nextFree++];
        if (!used.contains(k)) {
          used.add(k);
          return k;
        }
      }
      return null;
    }

    for (var t = 0; t < toggleable.length; t++) {
      final entry = toggleable[t];
      final idx = entries.indexOf(entry);
      String? chosen;
      var explicitNone = false;
      if (overrides != null && t < overrides.length) {
        final raw = overrides[t].trim().toUpperCase();
        if (raw == 'NONE') {
          explicitNone = true;
        } else if (functionKeys.contains(raw) && !used.contains(raw)) {
          chosen = raw;
          used.add(raw);
        }
      }
      out[idx] = chosen ?? (explicitNone ? null : takeFree());
    }
    return out;
  }

  /// A safe file-name stem for the trainer: the process name without
  /// ".exe", plus "-trainer", with characters Windows forbids in file
  /// names replaced by "-".
  static String trainerStem(String processName) {
    var stem = processName.trim();
    if (stem.toLowerCase().endsWith('.exe')) {
      stem = stem.substring(0, stem.length - 4);
    }
    if (stem.isEmpty) stem = 'game';
    stem = stem.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '-');
    return '$stem-trainer';
  }

  /// The folder the app's own exe lives in — where trainer.exe and
  /// memory_engine.dll are bundled by the Flutter build.
  static String appDir() {
    final exe = Platform.resolvedExecutable;
    final sep = Platform.pathSeparator;
    return exe.contains(sep)
        ? exe.substring(0, exe.lastIndexOf(sep))
        : Directory.current.path;
  }

  /// Build the trainer folder. [table] is the table to export (usually
  /// built from the app's current results). [outputDir] is the folder the
  /// user picked; an empty string means a "trainers" folder next to the
  /// app. [trainerExePath] / [dllPath] override where the trainer exe and
  /// the engine DLL are copied from (tests pass their own paths).
  /// Throws [StateError] when there is nothing toggleable to export or a
  /// required file is missing.
  static Future<TrainerExportResult> export({
    required CheatTable table,
    required String outputDir,
    String? trainerName,
    String? trainerExePath,
    String? dllPath,
    List<String>? hotkeyOverrides,
  }) async {
    final toggleable =
        table.entries.where(isToggleable).toList(growable: false);
    if (toggleable.isEmpty) {
      throw StateError(
          'Nothing to export — freeze a value first (tick the ❄ box), '
          'so the trainer has something to apply.');
    }
    final hotkeys =
        assignHotkeys(table.entries, overrides: hotkeyOverrides);
    final withKeys = <TableEntry>[];
    for (var i = 0; i < table.entries.length; i++) {
      final e = table.entries[i];
      withKeys.add(TableEntry(
        description: e.description,
        processName: e.processName,
        type: e.type,
        chain: e.chain,
        rawAddress: e.rawAddress,
        frozenValue: e.frozenValue,
        frozen: e.frozen,
        hotkey: hotkeys[i],
      ));
    }
    final trainerTable =
        CheatTable(processName: table.processName, entries: withKeys);

    final stem = trainerName ?? trainerStem(table.processName);
    final dir = outputDir.trim().isEmpty
        ? '${appDir()}${Platform.pathSeparator}trainers'
        : outputDir;
    final sep = Platform.pathSeparator;
    final exePath = '$dir$sep$stem.exe';
    final ctjPath = '$dir$sep$stem.ctj';
    final outDllPath = '$dir${sep}memory_engine.dll';

    final srcExe = trainerExePath ??
        '${appDir()}${sep}trainer.exe';
    final srcDll = dllPath ??
        '${appDir()}${sep}memory_engine.dll';
    if (!await File(srcExe).exists()) {
      throw StateError(
          'trainer.exe is missing next to the app — reinstall the app.');
    }
    if (!await File(srcDll).exists()) {
      throw StateError(
          'memory_engine.dll is missing next to the app — reinstall the '
          'app.');
    }
    await Directory(dir).create(recursive: true);
    await File(srcExe).copy(exePath);
    await File(ctjPath).writeAsString(trainerTable.toJsonString());
    await File(srcDll).copy(outDllPath);

    final skipped = table.entries.length - toggleable.length;
    final onKeys = withKeys
        .where((e) => e.hotkey != null)
        .map((e) => '${e.hotkey} ${e.description}')
        .join(', ');
    final message = 'Trainer exported: ${toggleable.length} cheat(s) to '
        '$exePath'
        '${skipped > 0 ? ' ($skipped entr${skipped == 1 ? 'y' : 'ies'} '
            'skipped — no frozen value)' : ''}. '
        'Hotkeys: $onKeys. Give a friend the whole folder (exe + .ctj + '
        'memory_engine.dll).';
    return TrainerExportResult(
      dir: dir,
      exePath: exePath,
      ctjPath: ctjPath,
      dllPath: outDllPath,
      exported: toggleable.length,
      skipped: skipped,
      message: message,
    );
  }
}
