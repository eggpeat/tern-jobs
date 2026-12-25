# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Jobs blocks report an error status while a failure is unresolved, so a failure that happened with no window attached is no longer missed. This needs Tern 1.0 or newer.
- Services that crash and restart in a loop are listed and count as failed, with one toast per crash loop. They recover once they have stayed up for 5 minutes.

### Changed

- Starting a job takes `s` then `y`; holding `s` no longer starts it.

### Fixed

- An open log is read again when its job starts or ends a run.
- Holding `r` or Enter no longer piles up `journalctl` processes.
- A toasted failure of a timer's job stays recorded across a reboot, so its recovery is toasted.
- A log whose last line is over 64 KB no longer shows as empty.

## [0.1.0] - 2026-10-23

### Added

- Jobs block listing every `systemctl --user` timer with its service, plus failed user services, with last result, run time and next run.
- Details card and last-run journal log for the selected job (its last 64 KB), falling back to recent lines where `journalctl --invocation` is unavailable.
- Start-now action that needs two presses of `s`.
- Toasts when a job newly fails and when a failed job later succeeds or, for a service no timer starts, runs again, recorded across restarts. A toasted failure stays listed until it resolves.
