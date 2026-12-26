# Changelog

## [0.2.5](https://github.com/c2bw/glasgow/compare/v0.2.4...v0.2.5)

### Changed

- Upgrade Snappyrex to 0.2.0 so builds on supported platforms no longer require Rust.

## [0.2.4](https://github.com/c2bw/glasgow/compare/v0.2.3...v0.2.4)

### Added

- Opt-in sampling, structured key masking, custom event sanitization and trace context capture.
- Local health, Prometheus output, compression counters, runtime settings and a transport callback.
- Optional file-backed buffering, dead letters and explicit replay for registered handlers.
- Randomized queue and wire-format tests, network interruption tests and scheduled memory checks.

### Changed

- Pack size-limited requests using incremental Protobuf lengths and reuse encoded entries.
- Split validation into delivery, HTTP, label and policy modules. CI now tests two Loki versions.

## [0.2.3](https://github.com/c2bw/glasgow/compare/v0.2.2...v0.2.3)

### Fixed

- Ignore stale circuit outcomes after opening or claiming a recovery probe.
- Account for completed entries when a worker dies or shutdown interrupts a batch.
- Remove timed-out and terminated flush callers while delivery is stalled.
- Recover abandoned queue reservations and missed wake-ups after producer exits.

## [0.2.2](https://github.com/c2bw/glasgow/compare/v0.2.1...v0.2.2)

### Added

- Optional queue, batch and line byte limits, configurable shutdown timeout,
  per-tenant circuit breakers and runtime statistics.
- JSON formatting, dynamic labels, multi-stream pushes and tenant allowlists.
- Queue, batch, retry and flush Telemetry. CI now runs compatibility, dependency,
  coverage and static analysis checks.

### Changed

- Handler admission reserves space in ETS without waiting for the dispatcher.
- Unknown options and empty label lists now return errors. Transport errors
  include a tagged reason. See [migration notes](guides/operations.md#patch-upgrade).

### Fixed

- Avoid reporting a timeout drop for a queued event that can still be sent.

## [0.2.1](https://github.com/c2bw/glasgow/compare/v0.2.0...v0.2.1)

### Changed

- Separate the API reference from the README and add configuration, operations
  and benchmarking guides.

### Fixed

- Set the Mix package version and installation example to 0.2.1. The v0.2.0
  Git tag still declared package version 0.1.4.

## [0.2.0](https://github.com/c2bw/glasgow/compare/v0.1.4...v0.2.0) - 2026-12-22

### Added

- Per-handler queues, batching, bounded concurrency and explicit flushing.
- Configurable retries, failure callbacks, Telemetry and shutdown draining.
- Tenant headers, authentication, HTTP options, structured metadata and custom formatters.
- Live Loki integration tests and a local delivery benchmark.

### Changed

- Handler pushes default to batches of 100 or a one-second timer.
- Transient POST failures now receive up to three retries by default.
- Handler validation checks URL format and label names. See the
  [upgrade guide](guides/operations.md#upgrade-checklist).

### Fixed

- Forward OTP reports and format strings using the configured formatter.
- Escape label values, sort batches chronologically and normalize pre-epoch timestamps.

## [0.1.4](https://github.com/c2bw/glasgow/compare/0.1.3...v0.1.4) - 2026-07-27

### Changed

- Updated dependencies.
