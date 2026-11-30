# Progress

Statuses: pending / done / blocked / NEEDS HUMAN.

| Step | What | Status | Evidence |
|---|---|---|---|
| P0.0 | Get the repo, first push | done | f85ba20 (legacy spike scripts, SDK API dumps) |
| P0.1 | Scaffold: tree, packages, project.yml, Makefile, scripts, CI | done | make gen && swift build (8 pkgs) && make build PASS |
| P0.2 | API verification spike | done | swift build in Spikes/ApiCheck PASS |
| P1 | Core package | done | `Packages/Core: 31 tests passed`; `swift build -Xswiftc -warnings-as-errors` PASS |
| P2 | Output package | done | `Packages/Output: 10 tests passed` (golden Markdown, export links, atomic writes, folder checks) |
| P3 | Theme + EditorKit logic | done | `Theme: 3 tests passed`; `EditorKit: 4 tests passed` (34 tokenizer examples and 1,000 seeded range checks) |
| P4 | Capture software parts | done | 39 Capture tests pass normally and in 3 consecutive TSan runs; `scripts/check-realtime.sh` PASS; semaphore synchronizes stress-test consumer before assertions |
| P5 | Transcribe package | done | `Packages/Transcribe: 9 unit tests passed`; `AR_INTEGRATION=1 swift test --filter Integration` (`gatedSpeechIntegration`) passed in 5.279 s (2026-11-30) |
| P6 | Enhance + Pipeline packages | done | Enhance (20 tests) and Pipeline (10 tests) pass; `whisperUnloadedBeforeEnhancement` green; `CapsuleState` (9 tests) green; `syntheticFiveMinuteTranscript` integration passed in 40 s (macOS 27.0.1 / 26A434, 2026-11-25) |
| P7 | Hardware capture + selftests | NEEDS HUMAN | `TapSession`, `MicSession`, `AudioProcessEnumerator`, and `SelfTest` implemented; `make build` PASS; `make selftest` not run |
| P8 | App shell | NEEDS HUMAN | `MarkdownTextView`, `RootView`, `RecordCapsule`, `SettingsView`, `ConsentSheet`, `MenuBarContent`, `CommandPaletteView` implemented; `make build` PASS; UI tests not run |
| P9 | Integration | NEEDS HUMAN | `AppModel` and `AudioPlayerModel` wired to capture, finalizer, coordinator, exporter, and recovery; `make build` PASS; tests not run |
| P10 | Release | pending | |
