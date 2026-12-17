# Multi-project performance regression tests

[简体中文](README.md) · **English** · [Desktop guide](../../docs/desktop.en.md)

Run `bash repeat.sh` from this directory on a Mac. Optional arguments are the source directory and the output directory, in that order. The script builds in a temporary folder and uses the same project storage, SwiftUI workspace and AppKit text controls as the desktop app. Local processes simulate agents. Tests leave your project library alone and require neither real models nor desktop control.

## Scenarios

- Grow from one empty project to 200, switch between them, delete projects and reload.
- Test 1, 4, 10, 50 and 100 projects, each with 24 messages and 400 activity entries. Measure creation, deletion, switching, reopening, encoding the same snapshot and writing it to disk.
- Run three simulated agents concurrently. They return 7,200 text fragments and 480 tool events. Repeat three times each with 1 and 100 historical projects while measuring main thread responsiveness.
- Switch projects in an offscreen window and wait for the destination’s final reply to enter the view tree.
- Repeat long-log layout and functional checks.

The script writes raw timing results in JSONL. Each test uses an isolated project directory and cleans it up after verification. The default P95 targets are 100 ms for adding, deleting and switching projects and 200 ms to show the destination reply. Functional checks and timing budgets are evaluated separately. A missed target returns a nonzero status and preserves the reports. Adjust targets in [check_budgets.py](check_budgets.py).
