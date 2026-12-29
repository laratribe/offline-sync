# Platform behaviour

How the plugin behaves where Android and iOS differ, and what it cannot do.

## Android

- **Background sync** is a WorkManager job that needs a connection. WorkManager stores it, so it survives process death and reboots. Android delays it in Doze, in battery saver and for rarely used apps. Some manufacturers restrict background work further.
- **Force stop** (from Settings) removes all jobs. They are created again when the app is next opened.
- **A restart within a few seconds** of queueing can lose the job, because Android writes jobs to disk with a delay. The queue itself is kept, and sent when the app is next opened.
- **Background restriction** by the user stops background sync. `status()->backgroundAvailable` is then `false`.
- **A worker runs for about 10 minutes** at most. A long upload is then interrupted and tried again later, without using up an attempt. Use `resumable` for large files, so progress is kept.
- **Doze and network changes** do not affect the queue. An interrupted request is sent again with the same idempotency key, without using up an attempt when the phone lost or changed its network.
- **Connectivity** counts as available once Android has validated it, so Wi-Fi without internet does not trigger a sync.
- **PHP does not run in the background.** Workers use only the queue database.
- **With `auto_sync` off**, the job is created when the app is left. If the app crashes before that, its queue waits until the app is next used.

## iOS

- **Background sync** uses a `BGAppRefreshTask` and a `BGProcessingTask`. iOS decides if and when to run them, based on battery, network and how often the app is used. Neither runs in the simulator by itself.
- **When the app goes to the background**, or iOS wakes it for a finished upload, the current run gets up to about 30 seconds to finish.
- **Files** that are not `resumable` are handed to a background `URLSession`. iOS continues these while the app is suspended or after iOS has ended it, and wakes the app when they are done.
- **Signing out** with `forgetAccount()` cancels that account's uploads. A server may still have received one that was almost done.
- **Resumable uploads** run in the app itself, so they stop when it is suspended and continue at the server's offset later.
- **Force quit** (swiping the app away) cancels background uploads and stops background tasks until the app is opened. The uploads are then sent again.
- **Background App Refresh** turned off, or Low Power Mode, stops background sync. `status()->backgroundAvailable` is then `false`.
- **After a restart** the queue is unreadable until the phone is first unlocked. Background work before that ends without changes and is asked for again.
- **Connectivity**: iOS reports a route, not internet access. Set `health_url` if your users are often on captive Wi-Fi.
- **Redirects** are not followed, except by background file uploads, where iOS gives no way to prevent it. Do not redirect upload endpoints.
- **App delegate**: the plugin adds `application(_:handleEventsForBackgroundURLSession:completionHandler:)`, which NativePHP does not define. Another plugin adding the same method causes a build error.

## Storage

- The queue is excluded from backups, because its key cannot leave the device.
- **A corrupted database** is renamed to `queue.corrupt-<time>.sqlite` and every readable operation is copied to a new one. `status()->recoveredAt` and `recoveredOperations` tell that this happened. An operation whose dependency record was lost may then be sent before its parent.
- **A full disk** makes `enqueue()` throw `StorageException` (`STORAGE_FULL`). What was already queued stays.
- **Schema upgrades** run in one transaction. If one fails, the old data is untouched and calls throw `MIGRATION_FAILED`.
- **Downgrading** the app to a version with an older schema throws `MIGRATION_FAILED` rather than touching newer data.
- Request bodies are limited to 1 MB, and the stored request to 1.5 MB, because Android cannot read larger rows. Quotes and backslashes take more room when stored, so a body with very many of them can be refused below 1 MB. Send more as a file.
