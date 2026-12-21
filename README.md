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
    - [Running without a cache folder](#running-without-a-cache-folder)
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

- This connector requires an **on-premise HelloID Agent** to be installed and running. The agent service account needs read/write access to the folder set in `CachePath`.
- The **IP addresses of the HelloID Agent server must be whitelisted by Ortec**. Please contact Ortec support to arrange this.

- **API access must be requested from Ortec**. They are responsible for configuring the SOAP API and providing the following connection details:
  - **Base URL**: The base URL of the OrtecWS SOAP API (e.g., `https://t4e-weu-soapsvc1-p.ortec-hosting.com`)
  - **Server Name**: The name of the server used in the SOAP endpoint path (e.g., `T4E_WEU_OWS_P`)
  - **API Key**: A pre-shared key (PSK) used to authenticate SOAP requests
  - **API Username** and **API Password**: Credentials required to authenticate with the OrtecWS API
    - The API Username and API Password is in some cases not required. Ortec, the supplier, decides what to configure in the Ortec implementation.

- **Ensure Aggregation Values Match Between Sources**
  - The OrtecWS source connector is not a full source. Its purpose is to **aggregate to the existing HR source** with employee shift data. This happens through **aggregation based on the `ExternalId`** of the primary source. Make sure the **aggregation value in the primary source matches the aggregation value in OrtecWS**, otherwise shift data won’t link correctly to the person.

- **Verify department codes in OrtecWS correspond to the codes used in the primary HR source**
  - Often, OrtecWS uses the short code (shortName) instead of the internal ID.
  - For Youforce, use the shortName in the departments script and mapping, not the ID.
  - Confirm codes match on both sides to avoid breaking business rules or dynamic/sub permissions.

### Connection settings

| Setting               | Description                                                                                                                                                                                  | Mandatory |
| --------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------- |
| BaseUrl               | The base URL of the OrtecWS API. <br>_e.g., `https://t4e-weu-soapsvc1-p.ortec-hosting.com`_                                                                                                  | Yes       |
| ServerName            | The server name used in the SOAP endpoint path. <br>_e.g., `T4E_WEU_OWS_P`_                                                                                                                  | Yes       |
| ApiKey                | The pre-shared key (PSK) for authenticating SOAP requests.                                                                                                                                   | Yes       |
| ApiUsername           | The username for authenticating with the API. <br>_e.g., `ORTEC-HOSTING\\T4E_WEU_OWS_WebS01_P`_                                                                                              | No        |
| ApiPassword           | The password associated with the API username.                                                                                                                                               | No        |
| HistoricalDays        | Number of days in the past to include (default 0, max 2). With a cache folder past shifts are not needed. Without one it is raised to at least 1.                                          | Yes       |
| FutureDays            | Number of days in the future to include (default 7, max 7).                                                                                                                                  | Yes       |
| CachePath             | Folder on the agent server for the contract state and the shared response cache. <br>_e.g., `C:\HelloID\OrtecCache`_. Leave empty to run without state, see [below](#running-without-a-cache-folder). | No        |
| ResponseCacheHours    | Maximum age of the response cached by the persons import that the departments import may reuse (default 10, 0 = always call Ortec).                                                         | No        |
| RequestTimeoutSeconds | Timeout for the OrtecWS call (default 300).                                                                                                                                                  | No        |
| MaxRetries            | Retries on a transient OrtecWS failure, with exponential backoff (default 2).                                                                                                                | No        |
| MaxShrinkPercentage   | Abort the import when the number of exported persons drops more than this percentage compared to the previous import (default 50, 0 disables the guard).                                     | No        |
| RetentionDays         | Days to keep state for contract groups without shifts; the departments import keeps their departments as long (default 90).                                                                 | No        |
| MaxGapDays            | Days without a shift that still count as one period (default 7, at most `FutureDays`).                                                                                                       | No        |
| ContractKeyFields     | Attributes that make shifts one contract: `dptCode`, `functionCode`, `dptCcrCode`, `prntDptCode` (default `dptCode,functionCode`). Changing it replaces every contract once.                | No        |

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
- A contract runs for a **period**: a run of shift days with gaps of at most `MaxGapDays`. Its `startAt` is the first shift day of the period, kept in a local state file, so a sliding window never moves it. `endAt` stays empty (HelloID reads a contract without an end date as active from `startAt` on); a concrete end date would slide with the window.
- A gap longer than `MaxGapDays` ends the period. When the next shift is already in the window, the contract stays and its `startAt` moves to that shift, so it is inactive until then: one field change instead of a departure and a return. When no shift is planned in the window, the contract is removed at the first import after the last shift: rights follow the roster.
- The departments import merges the departments recorded in that same state (`RetentionDays`), so a department nobody is rostered in this week does not flip out of the snapshot.
- The `employment` field is the union of the employment records (`empCon`) seen within `MaxGapDays`.
- Shifts of an employee without a function become a contract with empty function fields.

Measured over 30 consecutive simulated imports with a static roster: **0 mutations**.

### Cache folder

`CachePath` on the agent holds:

| File                            | Written by           | Purpose                                                           |
| ------------------------------- | -------------------- | ----------------------------------------------------------------- |
| `ortec-contract-state.json`     | persons              | Last worked day and period start per contract group (`.bak` kept) |
| `ortec-last-response.xml`       | persons, departments | Raw payload shared between both imports                           |
| `ortec-last-response.meta.json` | persons, departments | Timestamp of the cached payload                                   |

Deleting `ortec-contract-state.json` restarts every running period at the next import, which moves the start date of every contract in HelloID once.

### Running without a cache folder

Leave `CachePath` empty to run without state. Shifts are still aggregated per employee and `ContractKeyFields`, but:

- `startAt` and `endAt` are the first and last shift day in the import window, so they slide with the window: contracts change on most imports.
- `employment` holds the employment records of this window only.
- `HistoricalDays` is raised to 1 when set to 0, so yesterday's shifts stay in the window.
- The shrink guard is off (its baseline lives in the state).
- The departments import always calls Ortec itself and exports only the departments in the window.

Contract external ids are the same in both modes, so switching changes dates, not contracts.

### Fail-safe behaviour

The imports refuse to publish a snapshot they cannot trust:

- A SOAP fault, an empty `SendMessageResult` or an empty employee list fails the import instead of exporting zero persons; HelloID would read that as everybody having left.
- `MaxShrinkPercentage` aborts the import when the exported person count drops further than the configured percentage compared to the previous successful import. The baseline is derived from the state itself. Nothing is published, and the state and the response cache are left untouched. Raise the value for one import when a large drop is expected; set `0` to disable.
- Transient transport failures are retried `MaxRetries` times with exponential backoff.
- A Preview reads the state but writes neither the state nor the response cache, so trying other settings in a Preview does not move the start dates of the next real import.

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
- Import the new `mapping.json` and the new configuration fields, and set `CachePath` on the agent.

### Known limitations

- **The departments list can be one cycle stale.** HelloID starts both imports concurrently in arbitrary order; when the departments import runs first it reads the previous cycle's cached response rather than calling Ortec again.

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
