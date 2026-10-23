# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [0.1.0] - 2026-10-23

### Added

- Jobs block listing every `systemctl --user` timer with its service, plus failed user services, with last result, run time and next run.
- Details card and last-run journal log for the selected job (its last 64 KB), falling back to recent lines where `journalctl --invocation` is unavailable.
- Start-now action that needs two presses of `s`.
- Toasts when a job newly fails and when a failed job later succeeds or, for a service no timer starts, runs again, recorded across restarts. A toasted failure stays listed until it resolves.
