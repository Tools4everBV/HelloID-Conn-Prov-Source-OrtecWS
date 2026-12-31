# HelloID-Conn-Prov-Source-OrtecWS

> [!IMPORTANT]  
> This repository contains the connector and configuration code only. The implementer is responsible for acquiring the connection details such as username, password, certificate, etc. You may need to sign a contract or agreement with the supplier before using this connector. Coordinate with the client’s application manager to arrange the required access and credentials.

<p align="center">
  <img src="https://raw.githubusercontent.com/Tools4everBV/HelloID-Conn-Prov-Source-OrtecWS/refs/heads/main/Logo.png">
</p>

## Table of contents

- [HelloID-Conn-Prov-Source-OrtecWS](#helloid-conn-prov-source-ortecws)
  - [Table of contents](#table-of-contents)
  - [Introduction](#introduction)
  - [Getting started](#getting-started)
    - [Requirements](#requirements)
    - [Connection settings](#connection-settings)
  - [Remarks](#remarks)
    - [Stable contracts](#stable-contracts)
    - [Cache folder](#cache-folder)
    - [Running without the cache](#running-without-the-cache)
    - [Fail-safe behaviour](#fail-safe-behaviour)
    - [Choosing MaxGapDays](#choosing-maxgapdays)
    - [Upgrading from 1.x](#upgrading-from-1x)
    - [Known limitations](#known-limitations)
  - [Development resources](#development-resources)
    - [API endpoints](#api-endpoints)
  - [Getting help](#getting-help)
  - [HelloID docs](#helloid-docs)

## Introduction

_HelloID-Conn-Prov-Source-OrtecWS_ is a _source_ connector. It imports _employees_ and their _shifts_ from Ortec using a SOAP-based web service.

Ortec is an **additive** source on top of an HR master system: the person object stays minimal (correlation and name only) and the value of this connector is the contracts it adds, so HelloID business rules can act on department and function.

## Getting started

### Requirements

- This connector requires an **on-premise HelloID Agent** to be installed and running. With `UseCache` on, the agent service account needs read/write access to the folder set in `CachePath`.
- The **IP addresses of the HelloID Agent server must be whitelisted by Ortec**. Please contact Ortec support to arrange this.

- **API access must be requested from Ortec**. They are responsible for configuring the SOAP API and providing the following connection details:
  - **Base URL**: The base URL of the OrtecWS SOAP API (e.g., `https://t4e-weu-soapsvc1-p.ortec-hosting.com`)
  - **Server Name**: The name of the server used in the SOAP endpoint path (e.g., `T4E_WEU_OWS_P`)
  - **API Key**: A pre-shared key (PSK) used to authenticate SOAP requests
  - **API Username** and **API Password**: Credentials required to authenticate with the OrtecWS API
    - The API Username and API Password is in some cases not required. Ortec, the supplier, decides what to configure in the Ortec implementation.

- **Decide how to handle shifts without a function**
  - Shifts can be scheduled for employees who have no function (position) in Ortec. By default, these shifts are imported as contracts with empty function fields.
  - Enable the `ExcludeShiftsWithoutFunction` setting if these shifts should not be imported.

- **Decide whether to use the cache**
  - By default nothing is stored on the agent and a running contract has a fixed start date. With the cache on, contracts have their real start date and longer gaps are bridged. See [Running without the cache](#running-without-the-cache) for the difference.

- **Ensure Aggregation Values Match Between Sources**
  - The OrtecWS source connector is not a full source. Its purpose is to **aggregate to the existing HR source** with employee shift data. This happens through **aggregation based on the `ExternalId`** of the primary source. Make sure the **aggregation value in the primary source matches the aggregation value in OrtecWS**, otherwise shift data won’t link correctly to the person.

- **Verify department codes in OrtecWS correspond to the codes used in the primary HR source**
  - Often, OrtecWS uses the short code (shortName) instead of the internal ID.
  - For Youforce, use the shortName in the departments script and mapping, not the ID.
  - Confirm codes match on both sides to avoid breaking business rules or dynamic/sub permissions.

### Connection settings

| Setting | Description | Mandatory |
| --- | --- | --- |
| BaseUrl | The base URL of the OrtecWS API. <br>_e.g., `https://t4e-weu-soapsvc1-p.ortec-hosting.com`_ | Yes |
| ServerName | The server name used in the SOAP endpoint path. <br>_e.g., `T4E_WEU_OWS_P`_ | Yes |
| ApiKey | The pre-shared key (PSK) for authenticating SOAP requests. | Yes |
| ApiUsername | The username for authenticating with the API. <br>_e.g., `ORTEC-HOSTING\\T4E_WEU_OWS_WebS01_P`_ | No |
| ApiPassword | The password associated with the API username. | No |
| RequestTimeoutSeconds | Timeout for the OrtecWS call (default 300). | No |
| MaxRetries | Retries on a transient OrtecWS failure, with exponential backoff (default 2). | No |
| HistoricalDays | Number of days in the past to include (default 2, max 2). At least 2 without the cache, at least 1 recommended with it. | Yes |
| FutureDays | Number of days in the future to include (default 7, max 7). | Yes |
| MaxGapDays | Days without a shift that still count as one period (default 7, at most `FutureDays`). | No |
| ContractKeyFields | Attributes that make shifts one contract: `dptCode`, `functionCode`, `dptCcrCode`, `prntDptCode` (default `dptCode,functionCode`). Changing it replaces every contract once. | No |
| ExcludeShiftsWithoutFunction | When enabled, shifts of employees without a function (position) are not imported. Default: off (shifts are imported). | No |
| UseCache | Keep contract start dates stable by storing data on the agent server, see [Cache folder](#cache-folder). The settings below are only used when this is on. Default: off. | No |
| CachePath | Folder on the agent server, a separate one for every source system. <br>_e.g., `C:\HelloID\OrtecCache\Production`_ | With `UseCache` |
| ResponseCacheHours | Maximum age in hours of the departments saved by the persons import that the departments import may reuse (default 10, 0 = always call Ortec). | No |
| RetentionDays | Days a department stays in the departments import after its last shift (default 90). | No |
| MaxShrinkPercentage | Fail the import when the number of persons drops more than this percentage compared to the previous import (default 50, 0 = off). | No |

## Remarks

**Soap XML**  
The connector makes use of an xml soap request to retrieve the data that is necessary for the connector.

**Time Window Restrictions**  
The API enforces a time window of **-2 to +7 days**, without delta or filter parameters. This is the maximum supported range by Ortec. Contact Ortec if you need to widen this.

**Aggregation Value**  
The connector uses a custom `Aggregation` value to support automatic person linking in HelloID:  
By default, the `Aggregation` value is based on the `ExternalId` from the OrtecWS data.

- This value is prefixed and suffixed with `'XXXXX'`.  
  This pattern helps avoid accidental matches when `ExternalId` values are partially similar across sources.

**Department Codes in OrtecWS**  
The department code used in OrtecWS is often the short code (shortName) of a department from the primary source system, not the internal ID. The internal ID usually exists only in the primary system.  
For example, when using Beaufort as the primary system, the short code must be used in the departments script and mapping instead of the ID.  
This may differ per primary source system, but the key is that the codes match on both sides to ensure existing business rules and any dynamic/sub permissions keep working without changes. This is usually desired but may vary per client.

**Primary contract**  
The mapping sets `Details.Fte`, `Details.HoursPerWeek` and `Details.Sequence` to `0` on Ortec contracts, so a contract from the HR source wins the primary contract determination.

### Stable contracts

Exporting one contract per shift means the payload, and therefore the HelloID snapshot, changes on every import purely because the window slid one day. That triggers account updates for the entire population, several times a day. This connector removes that churn:

- Shifts are aggregated into one contract per **employee and `ContractKeyFields`** (default department and function) instead of one contract per shift. The contract `externalId` is `ORTEC-{EmpNum}|{key values}`. Fields outside the key are filled only when they have a single value within the contract.
- A contract runs for a **period**: a run of shift days with gaps of at most `MaxGapDays`. Its `startAt` is the first shift day of the period, kept in the [cache](#cache-folder), so a sliding window never moves it. Without the cache it is a [fixed date](#running-without-the-cache). `endAt` stays empty (HelloID reads a contract without an end date as active from `startAt` on); a concrete end date would slide with the window.
- A gap longer than `MaxGapDays` ends the period. When the next shift is already in the window, the contract stays and its `startAt` moves to that shift, so it is inactive until then: one field change instead of a departure and a return. When no shift is planned in the window, the contract is removed at the first import after the last shift: rights follow the roster.
- A shift counts for every calendar day it touches, so a night shift keeps its contract after midnight. A shift that ends at exactly 00:00 does not count for the new day. Ortec selects shifts on their start, so this needs `HistoricalDays` 1 or higher.
- One department or function code can have several ids or names in Ortec. The contract then uses the first combination in a fixed order, so the fields of the contract key are never empty for that reason.
- With the cache on, the departments import keeps departments for `RetentionDays`, so a department nobody is rostered in this week does not flip out of the snapshot.
- The `employment` field is the union of the employment records (`empCon`) seen within `MaxGapDays`.
- Shifts of an employee without a function become a contract with empty function fields, unless `ExcludeShiftsWithoutFunction` is on.

### Cache folder

Turn on `UseCache` and set `CachePath` to a folder on the agent server. It holds:

| File                        | Written by           | Purpose                                                                                                                           |
| --------------------------- | -------------------- | --------------------------------------------------------------------------------------------------------------------------------- |
| `ortec-contract-state.json` | persons              | Per employee number, department and function: last worked day, start of the period and employment records. Kept for 14 days after the last shift in the window (`.bak` is the previous version) |
| `ortec-departments.json`    | persons, departments | Department codes and names, with the day they were last seen. Kept for `RetentionDays`                                            |

- **Every source system needs its own folder.** The file names are fixed, so two source systems on one agent with the same folder, such as test and production, mix each other's persons and departments.
- **Restrict the folder.** The files hold no names or contact data, but they do hold employee numbers with the department and function someone works in. Give access only to the agent service account and administrators, with inheritance turned off, for example `icacls C:\HelloID\OrtecCache\Production /inheritance:r /grant:r "<agent account>:(OI)(CI)M" "Administrators:(OI)(CI)F"`.
- Deleting `ortec-contract-state.json` restarts every running period at the next import, which moves the start date of every contract in HelloID once.

### Running without the cache

With `UseCache` off (the default) nothing is stored on the agent. Shifts are still combined into the same contracts, with the same external ids, but:

- The real start of a running contract is unknown, so its `startAt` is the fixed date `2000-01-01`. A contract that has yet to start has the date of its first shift.
- A gap is only bridged while the last shift is still in the import window, so at most 2 days back. `HistoricalDays` is raised to 2 when it is lower, otherwise a normal weekend is not bridged.
- `MaxShrinkPercentage`, `RetentionDays` and `ResponseCacheHours` have no effect. The departments import always calls Ortec itself and exports only the departments in the window.

Someone who works Monday to Friday keeps one unchanged contract in both modes. The difference shows with longer gaps. For someone who only works Monday and Tuesday, with `MaxGapDays` 7:

| Import         | With cache              | Without cache                                  |
| -------------- | ----------------------- | ---------------------------------------------- |
| Tue 5 Jan      | 4 Jan, no end date      | 2000-01-01, no end date                        |
| Thu 7 Jan      | 4 Jan, no end date      | 2000-01-01, no end date                        |
| Fri 8 Jan      | 4 Jan, no end date      | 11 Jan, no end date: **not active** until then |
| Mon 11 Jan     | 4 Jan, no end date      | 2000-01-01, no end date                        |
| Person changed | no                      | twice a week                                   |

Use the cache when that is not acceptable.

### Fail-safe behaviour

The imports refuse to publish a snapshot they cannot trust:

- Set the [source system thresholds](https://docs.helloid.com/provisioning/source-imports/source-system-thresholds/) in HelloID. They are the first safeguard against an import that suddenly contains fewer persons, and work with and without the cache.
- A SOAP fault, an empty `SendMessageResult` or an empty employee list fails the import instead of exporting zero persons; HelloID would read that as everybody having left. Error messages hold the length of the response, never its content.
- With the cache on, `MaxShrinkPercentage` also fails the import when the number of persons drops further than that percentage compared to the previous successful import. Nothing is published and the cache files are left untouched. Raise the value for one import when a large drop is expected; set `0` to disable.
- Transient transport failures are retried `MaxRetries` times with exponential backoff.
- A Preview reads the cache but writes nothing, so trying other settings in a Preview does not move the start dates of the next real import.

### Choosing MaxGapDays

The connector exists to show who has rights where right now. `MaxGapDays` is how many days without a shift still count as working on a department and function:

- Lower values follow the roster more closely: a weekend or a day off already makes the contract inactive. Each such gap is a `startAt` change the HelloID change engine processes, twice per gap.
- Higher values keep a contract active through short gaps with fewer mutations, but also keep the department rights of someone who has a few days off.
- Only a gap whose next shift is in the import window can be bridged, so the value is capped at `FutureDays`. A contract never stays active after the last planned shift: with nothing planned in the window it is removed at the first import after that shift.

### Upgrading from 1.x

Version 2.0.0 is a breaking change:

- Contracts are aggregated, so every contract gets a new `externalId`: HelloID replaces all Ortec contracts once at the first import.
- The person object only carries `ExternalId`, `DisplayName` and the name fields. E-mail, phone and function fields are no longer exported; the HR source owns them.
- Shift fields (`shtId`, `shtName`, `sklShift*`) are no longer on the contract. Business rules on those fields need to move to department and function.
- `Type.Code` and `Type.Description` are no longer mapped. Business rules on these fields need to move as well.
- `dptCcrIdName` is now called `dptCcrName`: a custom mapping on the old name becomes empty.
- `startAt` and `endAt` only contain a date, without a time, and `endAt` is always empty.
- Export the current mapping before importing the new `mapping.json`: the import can overwrite custom changes.
- Import the new configuration fields. `UseCache` is off by default: turn it on and set `CachePath` to keep the real start dates.

### Known limitations

- **The departments list can be one cycle stale.** HelloID starts both imports concurrently in arbitrary order; when the departments import runs first it uses the departments saved by the previous import rather than calling Ortec again (only with the cache on).

## Development resources

### API endpoints

The following SOAP endpoint is used:

| Endpoint                                           | Description                          |
| -------------------------------------------------- | ------------------------------------ |
| `/CAIS/ApplicationIntegration/{ServerName}/SOAP12` | Retrieves employees and their shifts |

## Getting help

> [!NOTE]
> _For more information on how to configure a HelloID PowerShell connector, please refer to our [documentation](https://docs.helloid.com/hc/en-us/articles/360012557600-Configure-a-custom-PowerShell-source-system) pages_

## HelloID docs

The official HelloID documentation can be found at: https://docs.helloid.com/
