# Culprit

A tiny macOS menu bar app that shows what's draining your battery. It groups power use by app, then by terminal tab or container, then by process, and lets you kill the culprit.

- Lives in the menu bar. Toggle the panel with **⌃⌥B**.
- Breaks terminal usage down per tab (iTerm2 and Terminal.app) and can jump to a tab.
- Groups container processes together.
- `Culprit --dump [seconds]` prints the same breakdown to stdout.

## Requirements

- Apple Silicon Mac, macOS 14+
- Xcode Command Line Tools (`xcode-select --install`). The full Xcode isn't needed.

## Build & install

```sh
git clone https://github.com/AmoghM/Culprit.git
cd Culprit
./build.sh install   # builds, copies to /Applications, and launches
```

`./build.sh` on its own just builds `build/Culprit.app`.

The first time it reads terminal tab names, macOS will ask for Automation permission for iTerm2/Terminal. Allow it so you get the per-tab breakdown.
