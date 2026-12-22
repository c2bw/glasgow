# Changelog

## Unreleased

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
