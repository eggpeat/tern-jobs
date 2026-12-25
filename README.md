# Jobs for Tern

A [Tern](https://stencil.so/tern) plugin that watches the systemd user timers on the machine your panes run on. It lists every `systemctl --user` timer with the service it starts, plus any user service that has failed or keeps crashing, and toasts when a job fails or recovers.

- **Jobs block**: one row per job with its last result (`exit 3 · 8h ago`, `running 2m`, `ok · 40s ago`) and its next run. Failed jobs sort first, then running ones, then by next run.
- **Details**: the selected job's description, last start, run time, result, next run and timer.
- **Last-run log**: Enter shows the journal of the selected job's most recent run. An open log is read again when its job starts or ends a run.
- **Run now**: `s`, then `y` starts the selected job.
- **Toasts**: once per failure, and again when a job that failed later succeeds. The block's title counts failed or running jobs (`Jobs · 1 failed`).
- **Status**: while a failure is unresolved, the block reports an error status, which Tern shows on its tab, in the inbox and in the Agents widget.

## Requirements

- Tern 1.0 or newer.
- A Linux host with a systemd user manager, systemd 251 or newer (`systemctl --timestamp=unix`).
- Per-run logs need `journalctl --invocation` (systemd 257 or newer). With an older journalctl, the log shows the unit's most recent lines across runs and says so.

## Install

Run this in a Tern pane on the machine whose timers you want to watch:

```sh
tern plugin install github.com/eggpeat/tern-jobs
```

The plugin has only a host half: it runs where your panes run. For a remote host attached to your Tern window, run the install in a pane on that host, not on the machine showing the window.

## Use

Open the command palette and run **New Jobs block**.

| Key | Does |
| --- | --- |
| `↑` `↓` / `k` `j` | Move |
| `Home` `End` / `g` `G` | First / last job |
| `Enter` / `l` (or double-click) | Show or hide the selected job's last-run log |
| `s`, then `y` within 5 s | Start the selected job now (`systemctl --user start --no-block`) |
| `r` | Refresh now |
| `Esc` | Close the log |

The list refreshes every minute, and every 15 seconds while a job is running.

### Toasts need an open Jobs block

A Tern host plugin can only toast through one of its blocks, so failure and recovery toasts arrive while at least one Jobs block is open. Tern's session daemon keeps the block and its polling running while no window shows it, so a Jobs block left in a tab keeps watching. Tern drops a toast raised while no window is attached; the block's error status stays until the failure resolves, so you still see it when you come back. Each failure toasts once, keyed by its exit time, and the record survives restarts. A service that systemd restarts after each crash (`Restart=`) counts as failed while it waits for the next restart, and toasts once for the whole crash loop; it recovers once it has stayed up for 5 minutes. A recovery toasts when a run that ended after the failure succeeds, or, for a service no timer starts, when it is running again (a restarted daemon). `systemctl --user reset-failed` alone stays quiet. A failed service stays in the list until one of these happens, even after it leaves systemd's failed state. One gap: systemd unloads a service no timer starts as soon as it finishes successfully (unless it sets `RemainAfterExit=yes`), so such a one-shot job leaves the list without a recovery toast.

## What it runs

Every command is started as an argument vector, never through a shell, with a 20-second timeout and with `SYSTEMD_COLORS=0`, `SYSTEMD_PAGER=` and `SYSTEMD_URLIFY=0` (plain output) and `LC_ALL=C.UTF-8` (untranslated messages, so the plugin can tell when journalctl lacks `--invocation`) set:

| When | Command |
| --- | --- |
| Each refresh | `systemctl --user list-timers --all --output=json --no-pager` |
| Each refresh | `systemctl --user list-units --all --type=service --state=failed,auto-restart,auto-restart-queued --output=json --no-pager` |
| Each refresh | `systemctl --user show --timestamp=unix --no-pager --property=… -- <units>`, for the listed units plus failures already toasted |
| Enter, `r` with a log open, or a new run of its job | `journalctl --user --unit=<unit> --invocation=0 --lines=80 --no-pager --no-hostname --output=short-iso` (the log view keeps the last 64 KB) |
| `s`, then `y` | `systemctl --user start --no-block -- <unit>` |

Unit names come from systemd's own output, or from the plugin's own `notified` record, and are checked against systemd's unit-name character set (no leading `-`) before they reach a command line. The plugin makes no network requests. The only thing it writes is `notified` in its Tern key/value store (`plugin-data/jobs/kv.json`): the unit names of failed jobs and the exit times already toasted. Like any Tern block, the Jobs block's saved state (the selected unit and the unit whose log is open) is kept with the pane by Tern's session daemon.

### Security notes

- Anyone who can type into a Tern pane on the host, including attached remote, web and iOS clients, can start a listed job with `s` then `y`. That is the same reach a shell in that pane already has.
- The log view shows what `journalctl --user` shows you. If your jobs print secrets, the log view displays them, in every window attached to the session, Tern's web and iOS clients included.
- Installing any Tern plugin runs its code with your user's permissions; read `host.luau` and `lib/jobs.luau` before you install.

Report security problems privately through this repository's **Security → Report a vulnerability** page.

## Development

```sh
git clone https://github.com/eggpeat/tern-jobs
tern plugin link tern-jobs      # use the checkout in place
tern plugin reload              # after editing
```

Checks (CI runs the same ones with pinned versions):

```sh
tern plugin types .                                      # writes tern.d.luau for luau-lsp
luau-lsp analyze --definitions=tern.d.luau host.luau lib/jobs.luau tests/jobs.test.luau
luau tests/jobs.test.luau
stylua --check .
```

`lib/jobs.luau` holds everything that doesn't touch Tern: parsing systemd's output, job states and ordering, toast decisions and formatting. `host.luau` runs the commands, polls and draws the block.

## License

[MIT](LICENSE)
