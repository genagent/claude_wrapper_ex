# claudew (spike)

An escript front end for `claude_wrapper`, built with [cheer](https://hex.pm/packages/cheer).
It lives in its own Mix project so the library keeps its two runtime deps.
Spike status: not released and not part of CI.

## Build

```sh
cd cli
mix deps.get
mix escript.build      # ./claudew (needs Erlang/OTP on the machine)
mix test
```

## Commands

| Command | What it does |
|---|---|
| `claudew ask [PROMPT...]` | One prompt. Streams text deltas; footer (session, cost, ms) on stderr. Reads stdin when no prompt or `-`. |
| `claudew ask -c ...` / `-r REF` | Continue the latest session here / resume by id, prefix, or `latest` |
| `claudew ask --json` | Full `Result` as JSON (no streaming) |
| `claudew last [REF]` | Last assistant answer (default: latest session in this directory) |
| `claudew sessions list [-a] [-n N] [--json]` | Sessions for this directory (or all), newest first |
| `claudew sessions show [REF] [-t] [--raw]` | Render a transcript (`-t` adds tool calls/results) |
| `claudew sessions follow [REF] [--until-turn-end] [--idle-timeout S] [--json]` | Tail a transcript as Claude Code writes it |
| `claudew sessions path [REF]` | Transcript file path |
| `claudew version` | `claude --version` |
| `claudew completion SHELL` | bash / zsh / fish / powershell |

`REF` is a full session id, a unique prefix, or `latest`. Subcommands and
their prefixes work (`claudew s ls`, `claudew ses sh`). Global options:
`--claude-bin` (`CLAUDE_CLI`), `--history-root` (`CLAUDEW_HISTORY_ROOT`).

Exit codes: `0` ok, `1` command failed (claude error, `is_error` result,
session not found), `2` usage error.

```sh
claudew ask "summarize the README" -m sonnet
git diff | claudew ask --permission-mode plan -
claudew ask -c "now write the tests"
claudew last
claudew s follow --until-turn-end -t      # watch another session's turn finish
```

## Checked

| Check | Result |
|---|---|
| `mix test` (Cheer.Test, fake `claude`, temp history) | 14 tests, 0 failures |
| `mix compile --warnings-as-errors` | clean |
| Real `claude` 2.1.340: `version`, `ask`, `ask -c`, `s ls`, `s show`, `last` | worked |

## Findings

- **Follow now uses the library.** `claudew sessions follow` is a thin
  wrapper over `ClaudeWrapper.History.follow/2` (Rust parity:
  `read_transcript_from` / `TranscriptPosition`), which handles partial
  lines and truncated or replaced files. `Claudew.Follow` only maps CLI
  options and turns typed entries back into maps for rendering.
- **Turn end is guessed** from `stop_reason`; the Rust `turn_end/1`
  accessor would replace that, and `content/1` would replace `Claudew.Render`'s
  block walking.
- **Session resolution belongs in the library**: "latest session for a
  directory" and unique-prefix lookup (`Claudew.Sessions`) are small and
  generally useful (`History.latest_session/2`, prefix support in
  `find_session/2`).
- `list_sessions(sort: :recency_desc)` sorts by recorded timestamps, not
  file mtime.
- Escripts crash with a stack trace on EPIPE (`claudew --help | head`);
  `Claudew.main/1` now exits quietly. Possibly worth handling in cheer.
- Options are hand-mapped onto `Query.apply_opts/2` keys. That's fine for a
  curated surface, but drift is possible as `Query` grows.
- An escript needs Erlang on the target machine. For a standalone binary, use
  Burrito (`Cheer.argv/0` already supports it).
