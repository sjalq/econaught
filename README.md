# econaught

A minimalist, self-upgrading AI coding agent written in 100% pure Elm and compiled to a single native executable with [eco](https://github.com/eco-lang/eco-compiler).

## Why it's cool

- **One self-contained native binary (~3 MB):** No Node, no Python runtime, no Docker. Just `./build/econaught`.
- **Self-upgrading with a safety net:** Ask it to add a feature to itself (markdown rendering, custom tools, new commands, whatever you want). When it edits `src/*.elm` or `elm.json`, it re-embeds its own source, compiles a new native binary with `eco`, persists the conversation, and hot-swaps live without losing your chat.
- **Hard to brick:** Compile errors automatically roll `src/` back to the last known-good snapshot (preserving the failed edit in `.econaught/broken/` so the agent can patch instead of rewriting from scratch). Runtime crashes right after a hot-swap automatically roll the executable back to `.prev`.
- **Self-extracting:** Even if you copy *only* the `econaught` executable onto another machine with no `src/` folder beside it, it carries its own source inside the binary and can unpack (`--extract-source`) and upgrade itself on demand.
- **Minimal footprint:** ~1,650 lines across 4 Elm modules (`Main`, `Provider`, `Shell`, `Types`) and a ~1.2 KB system prompt.

## Quick start

```sh
make
./build/econaught
```

`make` automatically downloads and SHA256-verifies `eco` v0.2.0 (for macOS arm64 and Linux x86_64) into `~/.local/eco-0.2.0` if it isn't already installed, then compiles `build/econaught`.

On first interactive launch, econaught checks for existing Codex (`~/.codex/auth.json`) or Grok (`XAI_API_KEY` / `GROK_API_KEY`) credentials, or lets you enter any OpenAI-compatible, Anthropic, or custom endpoint URL + hidden API key (saved with `0600` permissions in `.econaught/provider.json`).

You can also pass flags directly:

```sh
./build/econaught --url https://api.openai.com/v1/chat/completions --key "$OPENAI_API_KEY" --model gpt-4o
```

## Commands

- `/clear`: clear conversation history and reset the persisted snapshot.
- `/retry`: resend the last user turn after a transient network or API error.
- `/provider`: re-open the provider picker and switch endpoints/keys.
- `--extract-source DIR`: unpack the embedded Elm source tree and `elm.json` into `DIR`.

## Layout

```text
src/
  Main.elm      Mode dispatch, persistence, setup wizard, and agent loop
  Provider.elm  Endpoint/key resolution, saved-provider codec, HTTP & SSE/JSON parser
  Shell.elm     Supervisor loop, eco discovery, atomic swap/rollback, shell runner
  Types.elm     All shared Elm types
Makefile        Auto-fetches eco, embeds source, builds build/econaught
tests/          End-to-end integration test suite (make test)
```

## License

MIT, see [LICENSE](LICENSE).
