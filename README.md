# AI Cheat Engine

A Cheat Engine-style memory scanner for Windows, with an AI agent that drives
the scans for you. Tell it what you want in plain English — "find my health",
"freeze my ammo" — and it finds the game, scans, narrows the value down, and
freezes it. Single-player games only.

![AI Cheat Engine](docs/assets/logo.png)

**Latest release: v1.8.5** — download it from
[Releases](https://github.com/Benyahya7/ai-cheat-engine/releases/latest)
(no install: unzip and run `ai_cheat_engine.exe`).

Website: https://benyahya7.github.io/ai-cheat-engine/

## Features

- **Process list with icons** — every running process with its own icon, plus
  live search to filter by name. Attach with one click.
- **Memory scan** — Int32, Float, Double, Byte and String. First scan plus
  next-scan filters: changed, unchanged, increased, decreased.
- **Freeze & edit** — freeze any value so it stays put, or edit it directly.
- **Pointer scan** — find pointer chains that survive a game restart, and
  resolve through them on every read.
- **AOB scan** — byte-pattern search with `??` wildcards, so signatures
  survive game updates.
- **Disassembly** — see the real machine code at any address (Capstone), and
  **Find what writes here** — hardware breakpoints catch the exact instruction
  that changes a value.
- **Structure dissect** — map the fields around an address: health, ammo,
  position, names, pointers.
- **Cheat tables** — save your finds, close everything, reload later. Pointer
  chains re-resolve to the new addresses; frozen values come right back.
- **Unreal / Unity support** — detects the engine; for Unreal games it walks
  straight to your player instead of blind scanning.
- **Trainer export** — turn a table into a small standalone trainer exe with
  hotkeys (F1, F2, …) you can give to a friend.
- **AI agent** — a chat panel that runs the tools above for you: find the game,
  scan, narrow, freeze, explain disassembly. Works with **any provider**:
  OpenRouter, Cohere, OpenAI, DeepSeek, Google Gemini, Anthropic, Groq, or a
  custom OpenAI-compatible endpoint. Paste a key and the app shows the models
  that key can use — pick one from the list.
- **Day / night themes** — light by day, dark by night, switching
  automatically on your clock (07:00–19:00), with a manual Day / Night / Auto
  switch.

## Your API key stays yours

API keys are **entered at runtime in Settings and kept in memory only**. They
are never saved to disk, never written into the code, and never sent anywhere
except the provider you picked. Close the app and the key is gone.

## Requirements

- Windows 10 or 11, 64-bit.
- To run: nothing else — unzip the release and run `ai_cheat_engine.exe`
  (keep `memory_engine.dll`, `trainer.exe` and the `data/` folder beside it).
- To build from source: Flutter 3.50+ and
  [Visual Studio Build Tools 2022](https://visualstudio.microsoft.com/downloads/#build-tools-for-visual-studio-2022)
  with the C++ tools, plus Capstone 5.0.6 (see below).

## Build from source

```bat
:: 1. Capstone 5.0.6 (static, x86 only) — once
git clone --branch 5.0.6 https://github.com/capstone-engine/capstone.git C:\capstone
cd C:\capstone
cmake -G "Visual Studio 17 2022" -A x64 ^
  -DBUILD_SHARED_LIBS=OFF -DCAPSTONE_BUILD_TESTS=OFF -DCAPSTONE_BUILD_CSTOOL=OFF ^
  -DCAPSTONE_ARCHITECTURE_DEFAULT=OFF -DCAPSTONE_X86_SUPPORT=ON -B build
cmake --build build --config Release

:: 2. The native engine DLL (needs CAPSTONE_DIR set, default C:\capstone)
cd <repo>\windows\memory_engine
build-dll.bat

:: 3. The standalone trainer exe
cd <repo>\trainer
build-trainer.bat

:: 4. The Flutter app
cd <repo>
flutter pub get
flutter build windows --release
:: Run: build\windows\x64\runner\Release\ai_cheat_engine.exe
```

The `flutter build` step expects `windows\memory_engine.dll` and
`windows\trainer.exe` to exist — that is what steps 2 and 3 produce.

## Tests

Headless suites live in `tool/` and run with plain Dart (no `flutter test` —
their `main()` takes arguments):

```bat
dart tool\engine_test.dart
dart tool\agent_test.dart
dart tool\pointer_test.dart
dart tool\provider_test.dart
dart tool\model_list_test.dart
```

`tool/` also has `aob_test`, `types_test`, `disasm_test`, `dissect_test`,
`table_test`, `trainer_test`, `process_icon_test` and `engine_detect_test`.
`test_target/` is a small self-built test program the suites scan against.

## Use responsibly

For **single-player games only**. Do not use it on online multiplayer games —
that will get your account banned and ruins the game for others. Respect each
game's terms of service. The authors are not responsible for how you use it.

## License

MIT — see [LICENSE](LICENSE).
