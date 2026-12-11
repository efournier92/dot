# Critique Ledger: Autostart Capture Into Dot

- Goal: Decide whether to capture the media machine's Linux autostart chain (`boot.desktop`, `xfce4-terminal.desktop`) into the dot repo via the manifest.
- Started: 2026-12-10
- Branch: main
- Lens set: correctness, reliability, security, maintainability

## Findings

- C-20261210-01 | 2026-12-10 | correctness | high | high | open | `boot.desktop` Exec hardcodes `/home/misigno`. Exec expands no `~`/`$HOME`. the entry only works for that account. | /private/mnt/bnk/hle/MHUB_2026-12/2026-12-06_Configs_Md_Boot/config-snapshot/.config/autostart/boot.desktop:3
- C-20261210-02 | 2026-12-10 | correctness | medium | high | open | `@linux` is a uname-only gate, no per-env scope. both entries install on every Linux profile. no `OnlyShowIn=XFCE`. | files/.zsh/scripts/environment/bootstrap:239-266
- C-20261210-03 | 2026-12-10 | correctness | low | high | open | `boot` is `#!/bin/bash` but sources zsh-only `common`. desktop-launched bash errors and truncates, but `run_boot_tasks` is still defined for the media profile. | files/.zsh/env/common:324 and files/.zsh/env/common_linux:50
  - rebuttal | addressed | upheld | Real but not a launch blocker for media.
- C-20261210-04 | 2026-12-10 | correctness | low | high | rejected | Pack wording, not a plan defect. manifest sources are relative to `files/`, so the correct lines are `.config/autostart/...`. | docs/installer/manifest:1
  - rebuttal | rejected | evidence | Correct manifest line has no `files/` prefix.
- C-20261210-05 | 2026-12-10 | correctness | low | medium | rejected | No deterministic double terminal. `apps_keep_alive` reuses via `pgrep`. only a startup race can add one. | files/.zsh/scripts/environment/apps_keep_alive:8
  - rebuttal | rejected | evidence | pack overstated the duplication.
- C-20261210-06 | 2026-12-10 | reliability | high | high | open | Once installed, every Linux login runs that host's `run_boot_tasks` (gsettings automount/lock, `m_bnk` prompt, gnome-terminal). | files/.zsh/env/primary_linux_ubuntu_gnome:74-85
- C-20261210-07 | 2026-12-10 | reliability | medium | high | open | Hardcoded `/home/misigno` means a fresh or renamed install silently never starts the appliance chain. | /private/mnt/bnk/hle/MHUB_2026-12/2026-12-06_Configs_Md_Boot/config-snapshot/.config/autostart/boot.desktop:3
- C-20261210-08 | 2026-12-10 | reliability | medium | high | open | Prune is hash-gated, so a DE rewrite pins the file and a later manifest removal leaves a stale autostart. | files/.zsh/scripts/environment/bootstrap:527-542
- C-20261210-09 | 2026-12-10 | reliability | medium | high | open | A mid-loop failure leaves already-installed autostart files unrecorded in `installed.manifest`. | files/.zsh/scripts/environment/bootstrap:548-556
- C-20261210-10 | 2026-12-10 | reliability | low | medium | rejected | A per-machine opt-out exists via the conflict/local hold. deletion reinstalls like any managed file. | files/.zsh/scripts/environment/bootstrap:339-345
  - rebuttal | rejected | evidence | Hold gives opt-out.
- C-20261210-11 | 2026-12-10 | security | medium | medium | open | Fixed absolute-path login exec with no owner/integrity check. a different account named `misigno` would control code run in the session. | /private/mnt/bnk/hle/MHUB_2026-12/2026-12-06_Configs_Md_Boot/config-snapshot/.config/autostart/boot.desktop:3
- C-20261210-12 | 2026-12-10 | maintainability | high | high | open | `xfce4-terminal.desktop` is redundant with the terminal `run_boot_tasks` already launches. | files/.zsh/env/media_linux_ubuntu_xfce:100
- C-20261210-13 | 2026-12-10 | maintainability | high | high | open | No per-env gate. a portablized boot entry fires on `primary_linux_root`, `sb_linux`, `ssh_linux`, which lack `run_boot_tasks`. | files/.zsh/scripts/environment/bootstrap:26
- C-20261210-14 | 2026-12-10 | maintainability | medium | high | open | Unearned manifest surface. nothing validates a `.desktop` Exec or target. | tests/run.sh:1462-1472

## Decision

- 2026-12-10 | HUMAN walkthrough | Do not capture the autostart chain. Keep the media login trigger machine-local. The boot script and env are already in dot. Referee recommended capturing only `boot.desktop` with a portable Exec, `OnlyShowIn=XFCE`, and a media env guard. The un-ship lens dissented and the user chose do-not-capture. Resolves C-20261210-01 through C-20261210-14 by not shipping.
- 2026-12-10 | Ledger fix | Repointed C-01, C-07, and C-11 evidence from a transient pack path to the source `boot.desktop` line.
