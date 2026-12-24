# llm-tools

Push-to-Talk dictation (Speech-to-Text) and TTS for GNOME/X11.

Records audio via `arecord`, transcribes with the selected speech-to-text provider, and pastes the result into the active window. TTS reads text aloud via OpenAI or Mistral.

## Dependencies

```bash
sudo apt install python3-requests python3-bs4 alsa-utils xdotool xclip x11-utils w3m
pip install pynput
```

API keys are stored in `pass` (password-store):

```bash
pass insert GROQ_API_KEY
pass insert OPENAI_API_KEY  # for OpenAI TTS
pass insert MISTRAL_API_KEY
```

## Usage

```bash
./dictate_wrapper.sh groq
# or:
./dictate_wrapper.sh openai
./dictate_wrapper.sh mistral
```

Read a web page or thread aloud:

```bash
./read_aloud_web_wrapper.sh https://news.ycombinator.com/item?id=8863
```

## Keybindings

| Shortcut | Action                      |
| -------- | --------------------------- |
| Super+F5 | Start recording             |
| Super+F6 | Stop recording & transcribe |

## Architecture

A long-running pynput listener captures Super+F5/F6 keypresses. State files live in `$XDG_RUNTIME_DIR/dictate/` (mode 0700, cleaned at logout).

Wrapper scripts load API keys from `pass` for the selected provider before starting Python.

## Sandbox Agent clipboard

`sandbox-agent` runs agents in Herdr (default) or tmux, including inside an outer
tmux. Each session gets a private X server; the host's X11 socket and cookie stay
outside the sandbox. Native clipboard clients and ordinary `xclip` calls use
the same relay for text and images, with no agent-specific configuration.

Install the system dependencies:

```bash
sudo apt install python3-xlib xserver-xephyr xvfb xclip x11-utils x11-xserver-utils xdotool
```

Xephyr provides the GUI by default. `--no-gui` uses Xvfb without a window and
still supports the clipboard. The relay shares only the current `CLIPBOARD`
selection, reads its data on demand, and keeps transfer bytes in memory only.
There is no clipboard history, payload file, or focus-triggered copy. Replacing
or clearing the source, or closing its owner, cancels pending transfers.
`PRIMARY`, file transfers, and clipboard-manager history protocols are excluded.
Transfers are limited to 64 MiB of buffered data overall and 5 seconds without
progress.

The private screen tells its apps nothing of the host's density. Each session
gets `BROWSER_SCALE`, for a project's browser tools to pass to Chrome
(`--force-device-scale-factor`): 2 when every host screen is HiDPI (a laptop
panel alone), 1 once an ordinary monitor is plugged in, from `xrandr` at the
session's start. `BROWSER_SCALE` set where `sandbox-agent` runs forces it.

The private screen is drawn in a host window `sandbox-window.py` makes, already
on the last workspace and asking for no focus, so it never shows up on the one
in use. While you look at the last workspace, the sessions' windows lie side by
side in a grid: arriving there, or a session opening or closing then, lays them
out once, and a window you resize, maximize, minimize or take elsewhere is left
alone. Leaving it, a window still at its tile's size gets its own size back, and
so does the browser in it. Closing the window minimizes it: the screen lives as
long as the session.

When i3 is installed, it runs inside the sandbox on the private screen, so
windows open as tabs, each as wide as the screen, instead of piling up at the
top left; `SANDBOX_WM=i3` tells agents they can arrange them with `i3-msg`.
`--no-wm` leaves it out. Its bindings use Ctrl+Alt (Super stays the host's, Alt
alone stays Chrome's) and never run a command; a bar at the bottom of the
screen recalls them (printing that fixed line is the only command i3 runs):

| Ctrl+Alt + | Does                           |
| ---------- | ------------------------------ |
| ← → ↑ ↓    | Focus the next window that way |
| w          | Tabs                           |
| s          | Stacked                        |
| e          | Tiled, toggling the split      |
| f          | Fullscreen                     |
| q          | Close the focused window       |

Existing sessions must be stopped and relaunched with `sandbox-agent` to load
changes to the relay. Reattaching to a multiplexer or restarting only the agent
does not replace the session's host-side relay. No desktop restart is needed.

Clipboard tests use disposable X servers, not the real desktop clipboard:

```bash
/usr/bin/ruby tests/sandbox_x11_test.rb
/usr/bin/python3 -B -m unittest discover -s tests -p test_sandbox_clipboard.py
/usr/bin/python3 -B -m unittest discover -s tests -p test_sandbox_window.py
```

The integration suite also needs Bubblewrap, tmux and Herdr installed at
`~/.local/bin/herdr`, and permission to create local sockets and namespaces.

## Agent catalog and picker

`agent-catalog` prints the coding agents this machine can start now, one per
line: `harness:model:effort`, the slash command that clears the agent's
context, and its command line, with permission prompts off. The harnesses are
claude, codex, grok, opencode, pi, vibe and agy (Antigravity CLI); their models
are asked of them at each run. `agent-lib.rb` is the only place that knows a harness's flags, and
says why opencode runs as `mini`. pi offers its scoped models (`enabledModels`),
without them only the models that think. vibe offers the Mistral catalog it
last fetched (`~/.vibe/model_catalog_cache.json`, written at its first start),
at each model's reasoning levels, for a week only: past that it offers no vibe
model until vibe runs again, and under the alias its own config
(`~/.vibe/config.toml`) keys a model by when that differs from the catalog id.
herdr knows no vibe agent: turn on Vibe's
own herdr plugin (`enabled_plugins = ["herdr"]` in `~/.vibe/config.toml`) and
herdr sees its state, but `herdr agent prompt` still refuses it: type into its
pane with `herdr pane run`. In `sandbox-agent`, vibe signs in through the
host: sign in once there (`vibe`, then follow its prompt), and every sandbox's
vibe asks the host for a 15-minute token when it needs one, never holding the
sign-in itself (`sandbox-vibe.rb`). Each sandbox's `~/.vibe` is its own for
the launch: a model picked inside changes no other sandbox, nor the host, and
is gone at the next launch; only the sessions are the repository's.

In `sandbox-agent`, agy uses a sign-in of the sandboxes' own, made once for all
of them: run `sandbox-agent agy-login` on the host, open the URL it prints, and
paste the code back. It is kept in `~/.sandbox-agent/agy-oauth-token` and given
to the sandboxes that may start agy; the host's own, in the keyring, never goes
in (`sandbox-agy.rb`). Run `agy` once on the host first: its first-run screens
cannot be passed inside. The sandboxes need these lines in
`~/.sandbox-agent/internet-allowlist` (not `googleapis.com` as a whole, which
would open every Google Cloud bucket):

```
daily-cloudcode-pa.googleapis.com
oauth2.googleapis.com
www.googleapis.com
```

`agent-pick --choices <file> <role>...` picks an agent per role with fzf,
remembers the picks in `<file>` and keeps them on Enter at the next run; a role
gone from the catalog is picked again alone, the others kept. It
prints `<role><TAB>` followed by the agent's catalog line. Symlink the two
to `~/.local/bin/`.

```bash
/usr/bin/ruby tests/agent_catalog_test.rb
/usr/bin/ruby tests/agent_pick_test.rb
```

## Token recap and quota gauges

`token-recap` totals this machine's tokens from the agents' local logs, one
box per subscription over its current window (Claude's week, Mistral's month
from the subscription day, Hyper's billing month from the 12th), priced at
each provider's API list rate.
Each box's `used` bar is the provider's own meter (Hyper's is daily, from
16:33 UTC), with a tick where an even pace would be.
`quota-gauges` prints just those meters, one line each (`--json` for scripts).
Codex's is asked of the endpoint behind its `/status` screen, with the login
in `~/.codex/auth.json`, and falls back to the last one Codex logged. The
token is never refreshed here: Codex owns that, so run Codex if it expires.

Mistral's budgets are asked of `api.mistral.ai/v1/billing/budget`, as
Vibe's own footer does, with the API key from `$MISTRAL_API_KEY` or Vibe's
`~/.vibe/.env`, else with Vibe's sign-in (`token_recap/vibe_credential.py`,
run with Vibe's own Python), read at run time. The plan has two, both
refilled on the subscription's day of the month: the Vibe budget, which since
2026-12-01 only Vibe CLI draws on, and the much smaller API budget, which
every other tool using the key (pi, opencode) draws on. The gauge is the Vibe month; the API
budget is a cap under it. `token-recap`'s Mistral box counts pi and opencode,
so its meter is the API budget.

OpenCode Go's three windows (5h, week, month) are asked of opencode itself,
`opencode api GET /api/experimental/usage/limits`, so the login stays
opencode's. Go has one budget, the month, from the subscription date; the 5h
window (from the first request) and the week (from Monday 00:00 UTC) only cap
it, at 20% and 50% of it. So only the month is paced: an even weekly pace
would spend it in two weeks.

Antigravity's week, shared by its Gemini models, is asked of its own CLI,
`agy usage --json`, so the login stays agy's.

Only the subscriptions held now are read: `ENABLED` in `quota_gauges/cli.py`
(Claude, OpenCode Go, Mistral and Antigravity today). Codex keeps its code; list it
there again, reinstall, and its gauge comes back, in the panel too.

A GNOME Shell extension (`quota-gauges-gnome/`, GNOME 42) keeps the enabled
weekly or monthly meters in the top bar, TopHat style: Claude's week (C),
OpenCode Go's month (G), Mistral's month (M) and Antigravity's week (A), with
Codex's week (O) when enabled, each a small bar coloured by how it stands against an even pace, with
a white tick at that pace. A click shows a card per meter, with a small bar
under it for each cap: the 5h window for Claude, the 5h and the week for Go.
A cap is grey until it is 70% full, with a faint mark where an even pace
through it would be. It runs the
installed `quota-gauges --json` every minute: GNOME runs it outside any
sandbox, so never from the repo, which sandboxed agents can edit.
`./quota-gauges install` copies the tools to `~/.local/lib/quota-gauges/` and
the extension to `~/.local/share/gnome-shell/extensions/`, neither of which
`sandbox-lib.rb` will mount writable; it says which files changed, so read
those changes before you run it. After the first install, restart GNOME Shell
(Alt+F2, `r` on Xorg; log out and in on Wayland), then:

```bash
gnome-extensions enable quota-gauges@benjamin-thomas
```

```bash
python3 -m pytest tests/test_token_recap_*.py tests/test_quota_gauges*.py
```
