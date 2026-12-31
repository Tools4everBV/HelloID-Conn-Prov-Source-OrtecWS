# Change Log

All notable changes to this project will be documented in this file. The format is based on [Keep a Changelog](https://keepachangelog.com), and this project adheres to [Semantic Versioning](https://semver.org).

## [2.0.0] - 2026-12-31

#### Added

- persons.ps1: Shifts are combined into one contract per employee and `ContractKeyFields` (default department and function) instead of one contract per shift, so the HelloID snapshot no longer changes on every import because the shift window slid. Gaps of at most `MaxGapDays` count as one period.
- persons.ps1: Optional cache (`UseCache`, off by default) that keeps the real start date of a contract stable between imports. Without it a running contract has the fixed start date `2000-01-01`.
- persons.ps1: Fail-safe import: a SOAP fault, an empty employee list or, with the cache on, a drop beyond `MaxShrinkPercentage` fails the import instead of publishing a partial snapshot. Transient failures are retried.
- persons.ps1: A night shift counts for every calendar day it touches.
- departments.ps1: With the cache on, reuses the departments saved by the persons import and keeps departments seen within `RetentionDays`.
- configuration.json: Added `UseCache`, `CachePath`, `ResponseCacheHours`, `RequestTimeoutSeconds`, `MaxRetries`, `MaxShrinkPercentage`, `RetentionDays`, `MaxGapDays` and `ContractKeyFields`.

#### Changed

- persons.ps1: Contract `externalId` is now `ORTEC-{EmpNum}|{key values}`; all existing contracts are replaced once after the upgrade.
- persons.ps1: `startAt` only contains a date, without a time, and `endAt` is always empty.
- persons.ps1: `dptCcrIdName` is now called `dptCcrName`.
- persons.ps1: The person object only carries `ExternalId`, `DisplayName` and the name fields; contact and function fields are left to the HR source.
- persons.ps1: `ExcludeShiftsWithoutFunction` applies to the combined contracts.
- persons.ps1, departments.ps1: Errors about an unusable response no longer contain a part of that response.
- mapping.json: Mapped the combined contract fields; `Details.Fte`, `Details.HoursPerWeek` and `Details.Sequence` are `0` so the HR contract stays primary. Export the current mapping before importing the new one: the import can overwrite custom changes.

#### Removed

- persons.ps1: Shift fields (`shtId`, `shtName`, `sklShift`, `sklShiftId`, `sklLvlShift`) and the person contact fields.
- mapping.json: `Type.Code` and `Type.Description` are no longer mapped.

## [1.0.7] - 2026-11-10

#### Added

- configuration.json: Added the `ExcludeShiftsWithoutFunction` setting to exclude shifts of employees without a function.

#### Changed

- persons.ps1: Shifts of employees without a function are now imported as contracts with empty function fields, unless `ExcludeShiftsWithoutFunction` is enabled.

## [1.0.6] - 2026-08-14

#### Changed

- persons.ps1: Added the shift skill level to contract external IDs to prevent duplicate IDs when a person is planned on multiple shifts with different skill levels.

## [1.0.5] - 2026-05-12

#### Changed
- mapping.json:
  - Removed custom fields which prevent sourceconnector import when fields are not available

## [1.0.4] - 2026-04-23

#### Changed

- persons.ps1:
  - Added new available fields from OrtecWS endpoint.
  - Added shift per title (person can have multiple titles in Ortec)
    - fixed interpret datatype, if multiple titles datatype is array, if single title datatype is string
- mapping.json: Mapped newly added fields

## [1.0.3] - 2026-03-18

#### Changed

- persons.ps1: Added support for multiple employments.
- configuration.json: API username and password optional
- readme.md: Changed requirements and removed reference to forum.

## [1.0.2] - 2025-02-12

#### Changed

- persons.ps1: Added new available fields from OrtecWS endpoint.
- departments.ps1: Added new available fields from OrtecWS endpoint.
- mapping.json: Mapped newly added fields

## [1.0.1] - 2025-10-10

#### Changed

- persons.ps1: Minor fixes after first implementation.

## [1.0.0] - 2025-01-17

This is the first official release of _HelloID-Conn-Prov-Source-OrtecWS_.

### Added

### Changed

### Deprecated

### Removed
