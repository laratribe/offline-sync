# What has been verified

Version 1.0.0. Last updated 29 December 2026. This page lists only what was run and observed.

**Nothing has been tested on a physical phone yet.** Do not treat this version as production-ready on Android or iOS until the checks under [Still to run on real phones](#still-to-run-on-real-phones) have passed.

## Automated tests

| Suite | Where | Result |
|---|---|---|
| PHP API (Pest) | macOS | 59 of 59 |
| Kotlin engine (Robolectric) | API 26 and API 35 | 132 of 132 (66 tests on each) |
| Kotlin engine, with Keystore, bridge and WorkManager worker | Android emulator, API 37 | 73 of 73 (one of them on mobile data only) |
| Swift queue, transport and runner | macOS | 69 of 69 |

`RegressionTest.kt` and `RegressionTests.swift` hold tests for the engine bugs found in review. Those that could run on the earlier code were seen to fail there first.

The Swift suite does not cover `SyncEngine.swift` and `UploadSession.swift`. Those have only run in the example app.

## Example app

The Diagnostics screen sends real requests to `example/server.php`: a request, a dependent request, a lost answer, a rate limit, a rejection, a conflict, an upload and a resumable upload.

| Build | Result |
|---|---|
| iOS 27.2 simulator (iPhone 17), debug | 14 of 14 |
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

Most of these are single runs on an idle emulator and simulator. Real devices delay background work more.

## Still to run on real phones

Run on at least one physical Android phone and one iPhone, with the example app:

1. `/diagnostics` passes completely.
2. `/lifecycle`: queue in airplane mode, close the app, go online. Repeat with a reboot, and overnight.
3. On iPhone, repeat with a large upload, once leaving the app and once force quitting it.
4. Turn off Background App Refresh, or restrict background use on Android. `status()->backgroundAvailable` turns `false`, and the queue is sent when the app opens.
5. A signed release build passes `/diagnostics`.
6. On iPhone, leave the app closed with work queued until iOS runs a background task, and check that later tasks still run after one expires.
7. Turn Wi-Fi off during a resumable upload with `unmetered_only`. It must pause, and continue on Wi-Fi.
