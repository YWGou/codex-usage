# Codex Usage

A tiny macOS floating panel that shows your current Codex usage remaining at a glance.

It reads the local Codex session logs under `~/.codex`, finds the most recent `token_count` event, and displays:

- remaining 5-hour Codex usage
- remaining weekly Codex usage
- reset countdowns
- a live/recent freshness indicator

The panel is always on top, follows all Spaces, can be dragged anywhere, and remembers its position.

## Screenshot

The app is distributed as `outputs/CodexUsage.app`.

## Build

```bash
./scripts/build.sh
```

Requirements:

- macOS 13 or newer
- Xcode Command Line Tools

## Privacy

Codex Usage reads local Codex JSONL session logs only to extract usage percentages and reset times from `token_count` events. It does not send data anywhere.

## License

MIT
