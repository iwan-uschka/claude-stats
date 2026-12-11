# claude-stats

Menu bar app for macOS showing live Claude token usage. Sibling to
[exelban/stats](https://github.com/exelban/stats). Built with Swift +
SwiftUI, with [Sparkle](https://sparkle-project.org) as the only dependency (in-app updates).

In the menu bar it is one glyph — the Claude mark plus a thin bar per limit
(5-hour, 7-day, highest scoped weekly, and usage credits when the account has
any), filled bottom-up. Click it for the popover:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/screenshot-popover-dark.png">
  <img alt="Menu bar glyph and the popover below it, showing two accounts' 5-hour/7-day quota, a scoped weekly limit and usage credits in the left column, and two matching 30-day blocks in the right column: a stacked chart of tokens by source and one of estimated cost by model, each over a table of that window's tokens and spend per band with a total" src="assets/screenshot-popover-light.png" width="640">
</picture>

## Download

Pre-built releases (macOS app bundle, zipped) are available on the
[Releases page](https://github.com/iwan-uschka/claude-stats/releases).

> **Note:** the app is signed with a self-signed certificate, not an Apple Developer ID, and is not notarized. Right-click → Open on first launch to bypass Gatekeeper. After that, the app checks the appcast once a day and can update itself with [Sparkle](https://sparkle-project.org) once a release that publishes an appcast and carries Sparkle's public key is installed. **Settings → Updates** has switches for the daily check and for installing without asking, plus a "Check for Updates…" button. An update Sparkle downloads itself opens without a Gatekeeper prompt.

> **Note:** move the app to `/Applications` before enabling **Settings → General →
> Launch at login** — the login item records the bundle's location, so
> enabling it from `~/Downloads` and moving it afterwards breaks the entry.

## Features

- Menu bar glyph showing 5-hour and 7-day quota usage plus a per-model weekly limit as three thin bars, tinted for light/dark mode automatically — the third bar is empty when Claude Code reports no scoped limit
- A fourth, hatched bar for organisation usage credits, shown only while Claude Code reports any — most accounts never see it
- Popover with per-window usage and reset countdowns (hover a row for the reset date and time), one row per per-model weekly limit Claude Code reports, and a usage-credits row showing the percentage of the monthly cap used (`0%  of €33.00`, in whatever currency the account is billed in; the amount spent is in its tooltip)
- Two matching 30-day blocks with dated axes — **By source** (CLI / VS Code / SDK-agents, plus an "Other" band for anything unrecognised) stacking tokens, **By model** (Sonnet / Opus / Haiku / Fable, plus "Other") stacking estimated spend — each over a table of that window's tokens and cost per band, with a total the two blocks share
- Estimated spend computed locally from Anthropic's published per-token prices, so on a subscription it is what the usage would have cost, not what was billed
- Hover either chart to read one day back: that block's table swaps its caption for the day's date and every number with it, so a spike gets a figure without a tooltip covering the plot — and hovering one block leaves the other alone
- Local session-log parsing (`~/.claude/projects/*/*.jsonl`, plus `cswap run` sessions when the cswap toggle is on) — token counts and cost always available, no network or credentials needed
- The app starts without waiting for the logs: the menu bar icon and the quota bars appear at once, and the two usage blocks read "Reading session logs…" until the first background scan ends. The scan skips any log file last modified before the 30-day window (less a day) and keeps what it parsed in `~/Library/Caches` (log file paths, which include project folder names and, for `cswap run` sessions, the account's email address, session IDs, timestamps, token counts, cost, model and source, never message text), so a later launch reads only new or changed files (the first launch after an app update or a time zone change reads them all again). Deleting that cache is always safe
- Live 5-hour/7-day quota percentage straight from Claude Code's own cached reading — no setup, no hook to install; the `statusLine` hook is optional and just makes it fresher — see [Quota source](#quota-source)
- Account-aware: the quota section is titled with the Anthropic account Claude Code is logged in as (its login email, or the account's name/ID when no email is on file). Without cswap only that account's readings are shown, so swapping the global login no longer mixes two accounts' numbers. With cswap, every account it manages gets its own block (see [Quota source](#quota-source))
- Claude Code's own rate-limit promo notices, shown below the quota bars they apply to, with any link in them clickable
- FSEvents-driven refresh of local stats — updates on write; the quota reading is also re-polled on a background timer at the configured cadence

Full architecture and data-source design: see [AGENTS.md](AGENTS.md).

## Quota source

**No setup required.** The popover's 5-hour/7-day percentage bars read Claude
Code's own cached rate-limit numbers out of `~/.claude.json`, which it writes
for itself — tagged `cached` next to the quota title. Run Claude Code
once and the bars fill in. Claude Code refreshes that cache on its own
schedule, so a reading can be an hour or more old; anything older than 60
minutes is treated as stale.

**Optional: sharper freshness.** Claude Code's `statusLine` feature emits the
same rate-limit data the moment it renders a status line, which is seconds old
rather than minutes — but only if something is registered to receive it, and
this app is a menu bar app, not a shell hook, so a small script bridges the
two. Open **Settings → Quota source** and click **Set Up Automatically**: the
app shows the exact before/after change to `~/.claude/settings.json`, backs the
file up, and only edits the `statusLine` key (an existing statusline is
wrapped, not replaced). **Remove** reverts it. Prefer doing it yourself?
**Reveal Script in Finder** and follow the header comment. With the hook
installed and freshly fired, the `cached` tag disappears.

**Optional: cswap for per-account numbers.** If you switch between Anthropic
accounts with [cswap](https://github.com/realiti4/claude-swap), the app reads
every account's quota from `cswap list --json`. cswap fetches each account's
usage with that account's own login, so the bars are right straight after a
switch, when the two sources above can still show the previous account's
numbers for a while. The popover shows one block per account, in two columns
once a second account gets a block. A non-default account with no recent
reading, a login that expired, or an API key shrinks to a single dimmed line.
The default account always keeps its full block. The account Claude Code is
logged in to is marked `default`, and the menu bar glyph follows it. Running
`cswap list` can renew an expired token of an account that is not the default,
so the app's poll can do that too. The app looks for `cswap` in `~/.local/bin`,
`/opt/homebrew/bin` and `/usr/local/bin` and uses it when found. **Settings →
Quota source** has a toggle to turn it off and a field for a different path.
Usage credits still come from Claude Code's cached reading.

The same toggle makes the usage charts and the estimated cost count sessions
started with `cswap run <account>`. Those sessions keep their logs in
`~/.claude-swap-backup/sessions/<slot>-<email>/projects/` and not in
`~/.claude`. The app reads only that `projects` folder of each session
directory, never the credentials or state files next to it, and it skips a
`projects` that is a symbolic link, as `--share-history` creates. The charts
stay machine-wide, with no split by account. Removing an account in cswap
deletes its session directory, so that account's history leaves the charts
too, because the app keeps only its parsed-result cache, which drops
entries for files that no longer exist, and no copy of the logs themselves.

When cswap is installed and answers, it is the primary source. Otherwise the
statusline hook is primary and wins whenever it has a fresh reading, and Claude
Code's cached reading is the backup, used only when the hook is missing,
failing, or stale. So any one of them being quiet is invisible. There is
no estimate fallback: with none reporting, the popover shows an error rather
than a guessed number, and a real-but-old reading stays on screen with a
terracotta staleness warning. Token counts and cost (from local log parsing) work
regardless.

This tier is account-wide — it reflects usage from other machines/containers
on the same Anthropic account automatically. Without cswap, which account that
is comes from Claude Code's own `~/.claude.json`, so switching the global login
switches the bars with it.

## Building a release app

```bash
bash make_app.sh 0.1.0
```

This produces `ClaudeStats.app` in the project root — a release binary assembled into a proper macOS app bundle, compiled asset catalog (icon), the embedded Sparkle framework, and signed with the `Claude Stats Signing` certificate from your login keychain (override the name with `CLAUDE_STATS_SIGN_IDENTITY`; without the certificate the build is signed ad hoc and warns, and `CLAUDE_STATS_REQUIRE_IDENTITY=1` turns that into an error). If `Resources/SparklePublicKey.txt` holds Sparkle's public key, it goes into `Info.plist` as `SUPublicEDKey`; without it the app checks for updates but installs none. Omit the version to take the latest `[x.y.z]` entry from `CHANGELOG.md`.

## Publishing a release

```bash
bash make_release.sh 0.1.0
```

It checks first that it can sign (the public key in `Resources/SparklePublicKey.txt`, the `Claude Stats Signing` certificate, Sparkle's `sign_update`), that it runs on `main`, and that the version is above the newest item in `appcast.xml`, and stops with an error before changing anything if not. Unlike `make_app.sh`, it never signs ad hoc. Then it stamps `CHANGELOG.md`, commits `Release X.Y.Z`, tags `vX.Y.Z`, builds the app, zips it as `ClaudeStats-vX.Y.Z.zip` with a SHA-256 checksum, signs the zip with Sparkle's EdDSA key, checks the signature against the committed public key, and writes `build/ClaudeStats-vX.Y.Z-appcast-item.xml`. A failure after the commit removes the commit and tag and restores `CHANGELOG.md`. It prints `git push`, the `gh release create` command and the appcast step.

Once the GitHub release serves the zip, add it to the feed Sparkle reads:

```bash
bash scripts/appcast_add.sh v0.1.0
```

This puts the item first in `appcast.xml` on `main`, refuses a wrong branch, a malformed feed or a build number that is not higher than the newest item, and prints the `git commit` and `git push` to run. Installed copies see the release once that commit is pushed. Running it again with the same item changes nothing.

### One-time setup for the maintainer

1. Create the signing key once. `generate_keys --account claude-stats` (in `.build/artifacts/sparkle/Sparkle/bin/` after `swift package resolve`) stores the private key in the login keychain and prints the public key. The account name gives this app its own keychain entry, and `make_release.sh` signs with that entry. Commit the public key as `Resources/SparklePublicKey.txt`, and keep a backup of the private key (`generate_keys --account claude-stats -x <file>`, then delete the file) in a password manager. A lost key means every user installs the next release by hand once.
2. Make the self-signed `Claude Stats Signing` code-signing certificate in the login keychain.
3. Cut the first Sparkle release with `make_release.sh`, publish it, run `appcast_add.sh`, and push the appcast commit. Then install an older Sparkle build signed with the same identity on a second Mac or account and confirm it finds, downloads and installs the new release without a Gatekeeper prompt.

## Development

```bash
swift build && .build/debug/ClaudeStats
```

Runs straight from the build directory — no bundle, no icon, fastest loop for iterating on code. `swift test` runs the test suite (no UI).

## Status

Early development — [v0.1.0](https://github.com/iwan-uschka/claude-stats/releases/tag/v0.1.0) is out, but settings UI and live quota-source setup are still manual/incomplete.
