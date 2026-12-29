# What has been verified

Version 1.0.0. Last updated 29 December 2026. This page lists only what was run and observed.

**These results come from an emulator, a simulator and macOS, not from physical phones.** Test your app on real devices before you release it.

## Automated tests

| Suite | Where | Result |
|---|---|---|
| PHP API (Pest) | macOS | 59 of 59 |
| Kotlin engine (Robolectric) | API 26 and API 35 | 134 of 134 (67 tests on each) |
| Kotlin engine, with Keystore, bridge and WorkManager worker | Android emulator, API 37 | 75 of 75 (one of them on mobile data only) |
| Swift queue, transport and runner | macOS | 70 of 70 |
| JavaScript helper (Node) | macOS | 4 of 4 |

`RegressionTest.kt` and `RegressionTests.swift` hold tests for the engine bugs found in review. Those that could run on the earlier code were seen to fail there first.

The Swift suite does not cover `SyncEngine.swift` and `UploadSession.swift`. Those have only run in the example app.

## Example app

The Diagnostics screen sends real requests to `example/server.php`: a request, a dependent request, a lost answer, a rate limit, a rejection, a conflict, an upload and a resumable upload.

| Build | Result |
|---|---|
| iOS 27.2 simulator (iPhone 17), debug | 14 of 14 |
| iOS 27.2 simulator (iPhone 17), release | 14 of 14 |
| Android emulator, API 37, debug | 14 of 14 |
| Android emulator, API 37, minified with R8 | 14 of 14 |

## Background jobs and accounts

The same scenario before and after the fixes made in review:

| Scenario | Before | After |
|---|---|---|
| Android, `health_url` on another server fails: jobs started in 8 seconds | 793 | 2 at most |
| Android on mobile data, one operation waiting for Wi-Fi: jobs started in 8 seconds | 524 | 2 at most |
| iOS simulator, sign-out during a file upload | Upload completed | Connection closed |
| iOS simulator, three uploads answered 401 after a new sign-in | Queue held | All sent with the new token |
| iOS simulator, `auto_sync` off, app reopened | Sent by itself | Nothing sent |
| Android emulator, `auto_sync` off, app open | Sent by itself | Sent when the app was left |

## Lifecycle

In every case the server received each operation with its original idempotency key.

| Android emulator | Observed |
|---|---|
| Queued in airplane mode, process ended, network back | All sent within 3 seconds, app not opened |
| Queued in airplane mode, device rebooted, network back | All sent within 6 seconds, app not opened |
| The same, but rebooted 1 second after leaving the app | Often not sent until the app is opened: Android had not stored the job yet |
| Forced Doze | Nothing sent in 20 seconds; all sent 5 seconds after Doze ended |
| Force stop | Nothing sent until the app was opened, then all sent |
| Process killed during an upload | Sent again with the same key after 51 seconds |

| iOS simulator | Observed |
|---|---|
| Server unreachable, app ended, server back, app opened | All sent once |
| App ended during a background upload | iOS finished the upload and started the app in the background, which recorded it; sent once |

Most of these are single runs on an idle emulator and simulator. They, and the R8 build above, were done before the latest engine changes. Real devices delay background work more.
