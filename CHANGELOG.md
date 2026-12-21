# Change Log

All notable changes to this project will be documented in this file. The format is based on [Keep a Changelog](https://keepachangelog.com), and this project adheres to [Semantic Versioning](https://semver.org).

## [2.0.0] - 21-12-2026

#### Added

- persons.ps1: Contracts are aggregated per employee and `ContractKeyFields` (default department and function) instead of one contract per shift, so the HelloID snapshot no longer changes on every import because the shift window slid.
- persons.ps1: A state file in `CachePath` keeps the start date of a contract stable across imports; gaps of at most `MaxGapDays` count as one period.
- persons.ps1: Fail-safe import: a SOAP fault, an empty employee list or a drop beyond `MaxShrinkPercentage` fails the import instead of publishing a partial snapshot. Transient failures are retried.
- departments.ps1: Reuses the response cached by the persons import and keeps departments seen within `RetentionDays`.
- configuration.json: Added `CachePath`, `ResponseCacheHours`, `RequestTimeoutSeconds`, `MaxRetries`, `MaxShrinkPercentage`, `RetentionDays`, `MaxGapDays` and `ContractKeyFields`.
- Without `CachePath` the connector runs without state: contracts are still aggregated, dated by the first and last shift in the window.

#### Changed

- persons.ps1: Contract `externalId` is now `ORTEC-{EmpNum}|{key values}`; all existing contracts are replaced once after the upgrade.
- persons.ps1: The person object only carries `ExternalId`, `DisplayName` and the name fields; contact and function fields are left to the HR source.
- mapping.json: Mapped the aggregated contract fields; `Details.Fte`, `Details.HoursPerWeek` and `Details.Sequence` are `0` so the HR contract stays primary.

#### Removed

- persons.ps1: Shift fields (`shtId`, `shtName`, `sklShift`, `sklShiftId`, `sklLvlShift`) and the person contact fields.

## [1.0.6] - 14-08-2026

#### Changed

- persons.ps1: Added the shift skill level to contract external IDs to prevent duplicate IDs when a person is planned on multiple shifts with different skill levels.

## [1.0.5] - 12-05-2026

#### Changed
- mapping.json:
  - Removed custom fields which prevent sourceconnector import when fields are not available

## [1.0.4] - 23-04-2026

#### Changed

- persons.ps1:
  - Added new available fields from OrtecWS endpoint.
  - Added shift per title (person can have multiple titles in Ortec)
    - fixed interpret datatype, if multiple titles datatype is array, if single title datatype is string
- mapping.json: Mapped newly added fields

## [1.0.3] - 18-03-2026

#### Changed

- persons.ps1: Added support for multiple employments.
- configuration.json: API username and password optional
- readme.md: Changed requirements and removed reference to forum.

## [1.0.2] - 12-02-2025

#### Changed

- persons.ps1: Added new available fields from OrtecWS endpoint.
- departments.ps1: Added new available fields from OrtecWS endpoint.
- mapping.json: Mapped newly added fields

## [1.0.1] - 10-10-2025

#### Changed

- persons.ps1: Minor fixes after first implementation.

## [1.0.0] - 17-01-2025

This is the first official release of _HelloID-Conn-Prov-Source-OrtecWS_.

### Added

### Changed

### Deprecated

### Removed
