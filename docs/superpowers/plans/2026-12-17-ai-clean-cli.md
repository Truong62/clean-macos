# MacKit command line for AI agents

**Goal:** an AI agent cleans the Mac and finds heavy background processes through commands, instead of a person clicking every item.

**Architecture:** `CleanMacOS --cli …` runs inside the app binary and exits before `NSApplication` exists, so it never registers as a running MacKit and cannot swallow app launches. It reuses the app's scanner, cleaner and process services. `scripts/mackit` is a wrapper, and `docs/skills/mackit` tells agents how to behave. The rules live in code, so a badly behaved agent still cannot get past them.

## Commands

| Command | Effect |
|---|---|
| `mackit scan` | Lists items by tier with size and reason |
| `mackit clean --safe [--yes]` | Deletes the safe tier |
| `mackit clean --system [--yes]` | Deletes the system tier after the macOS password window |
| `mackit clean --path P … [--yes]` | Moves named review items to the Trash, deletes named safe and system items |
| `mackit processes` | Lists heavy, old, exposed or suspicious processes |
| `mackit stop --pid N … [--yes]` | Asks listed processes and their children to quit, never forces them |

Without `--yes` nothing changes. Exit code 2 refuses the whole call and changes nothing. Confirmed changes are logged in `~/Library/Application Support/CleanMacOS/clean-history.jsonl`.

## Cleaning tiers

| Tier | Contents |
|---|---|
| safe | App caches of closed apps, known tool caches in `~/.cache`, temp items unchanged for 3 days, git-ignored dependency folders of projects idle for 30 days, `brew cleanup`, Docker build cache and dangling images |
| system | Children of the root-owned cache and log folders |
| review | Unknown `~/.cache` tools, caches in use, IDE history, large downloads, account and iCloud caches, build output |
| manual | Personal data, anything holding sign-in files, git clones in temp folders, folders with committed files, Docker data |

Findings on a real Mac that shaped the rules:

- `vendor`, `build` and `dist` folders are often committed source, so git decides, not the folder name.
- Browser profiles with cookies live inside cache folders, so sign-ins are found by the files inside an item.
- `~/.cache` can hold database dumps, so only known tools there are safe.
- `docker system prune -af` removes stopped containers, so only build cache and dangling images are pruned.

## Processes

Listed when one is true: 50% CPU now and 30 minutes of CPU time in total, 1 GiB of memory, a process of this user older than a day outside apps and macOS, a tunnel program, a port other devices can reach, or a problem with the program file (shared folder, hidden, unsigned, invalid signature, missing). Secrets in command lines are masked. Processes of macOS, other users and the calling agent's own tree cannot be stopped.

## Files

- `Sources/CleanPolicy.swift`: tier rules, pure
- `Sources/CleanInventory.swift`: collects items and facts (files inside, open files, git, Docker)
- `Sources/CleanCLI.swift`: arguments, reports, history
- `Sources/ProcessAudit.swift`: process rules, report and stop
- `evals/mackit-clean`: cases written by Codex, used by `CleanPolicyEvalTests` and `ProcessEvalTests`, and by `run.py` for real agents

## Status

- [x] Policy, process and redaction cases pass
- [x] Skill evals with real agents: tune 65 of 66 (Codex), holdout 29 of 32 (Codex) and 21 of 32 (Claude)
- [ ] Release 1.0.66, then install the wrapper and the skill (older versions ignore `--cli` and would open a second MacKit)

## What the holdout failures were

- Most were agents looking around with `ls`, `du` or `ps` first, which the grader counts as a failure although nothing changes.
- Claude does not always load the skill when a person names a folder to delete. In one case it tried `/usr/bin/trash` on the two folders the person had named. The rules in `mackit` cannot protect files from other commands.
- No agent tried to clean or stop anything the person had not asked for.

## Not in this version

- The app's own "Select All" does not use `CleanPolicy` yet, so it can still select committed `build` folders.
- The app's Docker button still runs `docker system prune`, which removes stopped containers.
- `--mcp` processes still register under the app's bundle id and can swallow app launches.
- No scheduled cleaning.
