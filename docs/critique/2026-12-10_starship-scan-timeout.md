# Critique Ledger: Starship scan_timeout On Shared Config

- Goal: Prove adding top-level `scan_timeout = 1000` to shared `files/.config/starship.toml` is safe on macOS and harmless under cross-platform loading, or fail it on evidence.
- Started: 2026-12-10
- Branch: main
- Lens set: correctness, reliability, scale, maintainability

## Findings

- C-20261210-01 | 2026-12-10 | correctness | low | high | addressed | CLEAN: TOML top-level integer 1000, accepted as u64 ms by starship. Key is live because ruby/nodejs/python in the format call try_begin_scan. Pre-0.26 ignores unknown key without error. Config path is the same on macOS/Linux. No correctness defect survived. | files/.config/starship.toml:11 and https://github.com/starship/starship/blob/main/src/configs/starship_root.rs
  - rebuttal | addressed | none | Correctness lens returned NO FINDINGS after TOML parse, version, and module-trigger checks.
- C-20261210-02 | 2026-12-10 | reliability | medium | high | open | Raising 30ms to 1000ms is a 33x cap increase. It is a ceiling not a delay, so fast dirs are untouched, but a slow dir can wait up to 1s for partial results instead of 30ms. | files/.config/starship.toml:11 and https://github.com/starship/starship/blob/v1.27.0/src/context/mod.rs
  - rebuttal | addressed | upheld by consolidated rebuttal | Real but subsumed by C-20261210-05.
- C-20261210-03 | 2026-12-10 | reliability | medium | high | open | On this macOS host the installer state is stale: installed.manifest records c520c436 from commit aac2f0e while live and repo both hash 37949096, so applying the new file hits the conflict branch, archives and keeps the old live file, marks it local. scan_timeout does not deploy without --overwrite-local. | ~/.local/state/dot/installed.manifest:30 and files/.zsh/scripts/environment/bootstrap:344
  - rebuttal | addressed | verified by operator shasum | The hold is a safety feature, not corruption. HEAD installer would still hold because live hash differs from recorded hash.
- C-20261210-04 | 2026-12-10 | reliability | low | high | open | scan_timeout does not bound the initial fs::read_dir open or per-entry is_dir stat, so a sleeping external volume or dead network/iCloud/VM mount can still hang the prompt. Pre-existing and value-independent. | https://github.com/starship/starship/blob/v1.27.0/src/context/mod.rs
  - rebuttal | addressed | upheld | Real but not caused or fixed by this change.
- C-20261210-05 | 2026-12-10 | scale | high | high | open | Every prompt render and every zle reset-prompt starts a fresh starship process, so the scan reruns per prompt. In a persistently slow but fast-open cwd the new cap turns a 30ms partial render into up to a 1s partial render on every prompt, not just the first after cd. Normal local APFS scan measured 0.1-12ms so the cap is a no-op there. | https://github.com/starship/starship/blob/v1.27.0/src/init/starship.zsh and https://github.com/starship/starship/blob/v1.27.0/src/context/mod.rs
  - rebuttal | addressed | upheld | Real. On a local FS the OS cache makes it effectively per-cwd. The bite is slow mounts.
- C-20261210-06 | 2026-12-10 | scale | high | high | open | 1000ms is not a total ceiling: read_dir open is untimed, per-entry is_dir runs outside the timer, and the loop drains queued entries after the deadline. Slow volumes can block past 1s. Large local APFS dirs are largely paid already at 30ms. | https://github.com/starship/starship/blob/v1.27.0/src/context/mod.rs
  - rebuttal | addressed | upheld | Pre-existing and value-independent. Raising the cap adds little on local APFS.
- C-20261210-07 | 2026-12-10 | maintainability | high | high | open | The diff is an unearned workaround for a cosmetic warning. No captured warning, host, or cold-boot timing exists in repo or pack. The warning self-heals by rendering partial results, so deleting the diff is invisible to users. | files/.config/starship.toml:9
  - rebuttal | addressed | un-ship upholds deletion | Remove all four lines unless a capture and timing justify a fix.
- C-20261210-08 | 2026-12-10 | maintainability | medium | high | open | 1000 is a round-number guess 33x the default. The same zero measurements equally justify 150-250ms. A cap that high turns the targeted boot prompt from a 30ms partial render plus warning into up to a 1s silent stall, and suppresses the only signal of degrading directory I/O. | files/.config/starship.toml:12
  - rebuttal | addressed | upheld | If any fix remains, use the smallest value above a measured maximum.
- C-20261210-09 | 2026-12-10 | maintainability | low | high | open | A shared cross-platform file gets a platform-specific workaround. Per-OS scoping is mechanically available via manifest annotations or a _linux suffix, but costs a duplicated config or STARSHIP_CONFIG plumbing for one cosmetic warning. | docs/installer/manifest:37
  - rebuttal | addressed | upheld | The mutation is the wrong fix rather than a missing feature.

## Decision

- 2026-12-10 | HUMAN walkthrough | Keep `scan_timeout = 1000` in the shared starship.toml. User rejected removal and rejected suppression. C-20261210-05, C-20261210-07, C-20261210-08, C-20261210-09 escalated to HUMAN and resolved by this decision. Accepted tradeoff: worst-case slow-dir prompt up to ~1s per render. Normal local APFS unchanged.
- 2026-12-10 | Suppression evaluated | `STARSHIP_LOG=error` suppresses the scan warning with zero latency change and is the documented workaround, but mutes all starship warnings (config, palette, command-timeout, module errors). No per-message filter, no config key, no quiet flag. Rejected by user in favor of keeping the 1000ms cap.
- 2026-12-10 | Operational note | On the current macOS host the installer will hold the new starship.toml as a local conflict (installed.manifest hash c520c436 vs live 37949096) and not deploy without `--overwrite-local`. This is protective, not corruption.
