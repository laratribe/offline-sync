# Offline Sync for NativePHP Mobile

Queue HTTP requests and file uploads on the device, and send them when there is a connection. One PHP API, with the work done by a Kotlin engine on Android and a Swift engine on iOS.

```php
use LaraTribe\OfflineSync\Facades\OfflineSync;

OfflineSync::enqueue([
    'url' => '/api/students',
    'method' => 'POST',
    'data' => ['name' => 'Rahul', 'class' => '10th'],
]);
```

Once `enqueue()` returns, the request is stored in an encrypted SQLite queue on the device. It survives restarts, and is sent without PHP running, so it also works in the background.

> **Version 1.0.0.** Tested on an Android emulator and an iOS simulator, not yet on physical phones. See [what has been verified](docs/verification.md).

## Laravel queue or this package?

A Laravel queue runs PHP code later. This package delivers HTTP requests from the phone to your server later, also when there is no signal or the app is closed.

| | Laravel queue connection | Offline Sync |
|---|---|---|
| Stores | A PHP job | An HTTP request or file upload |
| Work is done by | A PHP worker. On the phone, NativePHP runs one while the app is running | Kotlin on Android and Swift on iOS, without PHP |
| No internet | The job runs anyway, and its API call fails | Waits for a connection, without using up an attempt |
| App closed | Jobs on the phone wait until the app is next opened | Android sends in the background. iOS decides when, or it is sent when the app is next opened |
| Sent twice | You handle it | Every retry has the same idempotency key, which [your server](#your-server) must check |
| Runs any PHP code | Yes | No, only HTTP requests |

Use a Laravel queue for emails, reports, imports and other PHP work. Use this package for data that the phone must get to your server. Many apps need both: this package delivers the request, and your server queues the work that follows. They are independent, so `QUEUE_CONNECTION` stays as it is.

## Requirements

- PHP 8.3+, `nativephp/mobile` ^4.0
- Android 8 (API 26) or later, iOS 18.2 or later
- An API that honours an idempotency key ([why](#your-server))

## Installation

```bash
composer require laratribe/offline-sync
php artisan vendor:publish --tag=nativephp-plugins-provider   # once per app
php artisan native:plugin:register laratribe/offline-sync
php artisan vendor:publish --tag=offline-sync-config          # optional
```

```dotenv
OFFLINE_SYNC_BASE_URL=https://api.example.com
```

Rebuild with `php artisan native:run`. No Kotlin, Swift or manifest changes are needed.

## Usage

### Queue a request

```php
$student = OfflineSync::enqueue([
    'url' => '/api/students',          // or an absolute https URL
    'method' => 'POST',                // GET, POST, PUT, PATCH, DELETE
    'data' => ['name' => 'Rahul'],     // sent as JSON
    'headers' => ['X-Source' => 'app'],
    'unique_key' => 'student-42',      // queue only one unfinished operation with this key
    'priority' => 10,                  // higher goes first, default 0
    'max_attempts' => 5,
    'unmetered_only' => true,          // wait for Wi-Fi
]);

OfflineSync::enqueue([
    'url' => '/api/grades',
    'data' => ['grade' => 'A'],
    'depends_on' => $student,          // an operation, an id, or an array of them
]);
```

A dependent operation waits until everything it depends on has completed. If a parent fails, its dependents wait until it is retried.

### Upload files

```php
OfflineSync::enqueue([
    'url' => '/api/photos',
    'data' => ['caption' => 'Class photo'],
    'files' => ['photo' => $path],
]);

OfflineSync::enqueue([
    'url' => '/api/videos',
    'files' => ['video' => [
        'path' => $path,
        'filename' => 'lesson.mp4',
        'mime' => 'video/mp4',
        'resumable' => true,   // your server must speak tus 1.0.0
        'copy' => true,        // default
    ]],
]);
```

The queue keeps its own copy of each file, so deleting the original does no harm. With `'copy' => false` it does not, and the operation fails with `FILE_NOT_FOUND` if the file is gone by then. Resumable uploads continue where they stopped, in 5 MB steps, using the [tus](https://tus.io) protocol.

### Control and inspect

```php
OfflineSync::sync();              // now, in the background
OfflineSync::pause();             // until resume(), also across restarts
OfflineSync::resume();
OfflineSync::cancel($id);         // and everything that depends on it
OfflineSync::retry($id);
OfflineSync::retryFailed();       // returns how many
OfflineSync::purge();             // delete finished operations now

OfflineSync::pending();           // Collection of Operation, oldest first
OfflineSync::completed();
OfflineSync::failed();
OfflineSync::conflicts();
OfflineSync::pending(limit: 50, after: $last->sequence);

$operation = OfflineSync::find($id);
$operation->status;               // OperationStatus enum
$operation->response();           // decoded JSON answer
$operation->errorCode;            // HTTP_422, TIMEOUT, SERVER_UNREACHABLE, ...

$status = OfflineSync::status();
$status->pending;
$status->connected;
$status->authenticationRequired;
```

By default the queue also syncs by itself: after `enqueue()`, when the app starts or returns to the foreground, when a connection comes back, and in the background.

### Accounts and tokens

```php
OfflineSync::useAccount((string) $user->id, $token);
OfflineSync::forgetAccount((string) $user->id);                          // sign out, keep the queue
OfflineSync::forgetAccount((string) $user->id, deleteOperations: true);  // and delete it
```

Every operation belongs to the account that was active when it was queued. Only the active account's operations are visible or sent, so one user's changes never go out with another user's token.

When the server answers 401, that account's queue is held and `AuthenticationRequired` is dispatched. Call `useAccount()` with a fresh token to continue. No attempts are lost.

### Events

```php
use LaraTribe\OfflineSync\Events\OperationCompleted;
use Native\Mobile\Attributes\On;

#[On(OperationCompleted::class)]
public function saved(string $operationId, int $statusCode): void {}

OfflineSync::listen(OperationCompleted::class, fn ($event) => /* ... */);
```

| Event | Properties |
|---|---|
| `ConnectivityChanged` | `connected`, `type`, `metered` |
| `SyncStarted` | `reason` |
| `SyncFinished` | `reason`, `completed`, `failed`, `conflicts`, `remaining` |
| `OperationCompleted` | `operationId`, `statusCode` |
| `OperationFailed` | `operationId`, `code`, `message`, `statusCode`, `willRetry` |
| `ConflictDetected` | `operationId`, `statusCode` |
| `AuthenticationRequired` | `account` |
| `UploadProgress` | `operationId`, `sent`, `total` |

NativePHP drops native events when no screen is open. Treat events as a hint to refresh, and read the actual state from `status()` and the lists.

### Conflicts

An answer of 409 or 412 puts the operation in `conflict` until it is resolved.

```php
use LaraTribe\OfflineSync\Conflict\Resolution;

$operation = OfflineSync::conflicts()->first();

OfflineSync::resolve($operation->id, Resolution::serverWins());   // drop the local change
OfflineSync::resolve($operation->id, Resolution::clientWins(['X-Overwrite' => '1']));
OfflineSync::resolve($operation->id, Resolution::merge([...$operation->response(), ...$operation->data()]));
```

To do this automatically, set `conflict.strategy` to `server_wins`, `client_wins`, or a class of your own:

```php
class KeepNewest implements ConflictResolver
{
    public function resolve(Operation $operation): ?Resolution
    {
        return /* a Resolution, or null to leave it */;
    }
}
```

Resolvers are PHP, so conflicts found in the background are resolved the next time the app is open.

### Errors

Every failure throws an `OfflineSyncException` with an `errorCode`. Subclasses: `BridgeUnavailableException`, `InvalidNativeResponseException`, `InvalidOperationException`, `OperationNotFoundException`, `QueueFullException`, `StorageException`, `FileException`, `SecureStorageException`.

## Retries

| Answer | What happens |
|---|---|
| 2xx | Completed |
| 408, 423, 425, 429, 500, 502, 503, 504, timeout, lost connection | Retried with exponential backoff and jitter, up to `max_attempts` |
| No route, DNS failure, connection refused | Retried without using up attempts |
| The phone went offline or changed networks while sending | Sent again on the next connection, without using up an attempt |
| 401 | Queue held until a new token arrives. If the request had its own `Authorization` header, or the token belongs to another server, only that operation fails |
| 409, 412 | Conflict |
| Anything else, including redirects | Failed at once |

`Retry-After` is respected, and holds back every operation for that server. Settings are in [config/offline-sync.php](config/offline-sync.php), and can be changed at runtime with `OfflineSync::configure(['retry.max_attempts' => 3])`.

## Your server

A phone cannot always know whether a request arrived: the connection may drop after the server saved the data but before the answer got through. The operation is then sent again with the same `Idempotency-Key` header. **Duplicates are only prevented if your server remembers these keys** and returns the first answer again:

```php
public function store(Request $request)
{
    $key = 'idempotency:'.$request->user()->id.':'.$request->header('Idempotency-Key');

    return Cache::lock($key.':lock', 30)->block(10, fn () => Cache::remember(
        $key, now()->addDays(7), fn () => Student::create($request->validated())->toArray(),
    ));
}
```

Prefer a unique database column over a cache where duplicates would be costly.

## Platforms

Both engines share one database schema, state machine and retry policy, and are tested against the same cases. The operating systems differ:

| | Android | iOS |
|---|---|---|
| Queue | SQLite | SQLite |
| Connectivity | Validated internet access | A network route exists; whether the internet answers shows on sending |
| Background sync | WorkManager | BGTaskScheduler |
| When it runs | Usually within minutes of a connection; later in Doze or battery saver | When iOS decides; possibly hours later, possibly never |
| Uploads in the background | Within a worker, about 10 minutes at a time | Background URLSession, also while the app is suspended |
| After a reboot | Yes | Once iOS launches the app again, or it is opened |
| After a force stop or force quit | Not until the app is opened | Not until the app is opened |
| Encryption key | Android Keystore | Keychain |

**Do not promise your users background delivery on iOS.** On both platforms the queue is kept on the device and sent when the app is next open and online. More in [docs/platform-behaviour.md](docs/platform-behaviour.md).

## Permissions

The plugin adds `INTERNET`, `ACCESS_NETWORK_STATE` and `POST_NOTIFICATIONS` on Android, and the `fetch` and `processing` background modes on iOS, which App Review may ask you about. It never prompts the user. Completion notifications are off by default and only appear when your app already has permission.

## Security

Request bodies, URLs, headers, answers and tokens are encrypted with AES-256-GCM before they are stored, with a key held in the Keystore or Keychain. Tokens are only sent to the origin of `base_url`, and redirects are not followed. See [SECURITY.md](SECURITY.md) for the limits of this.

## Testing your app

```php
FakeBridge::enable()->fakeOfflineSync();

Native::test(StudentForm::class)
    ->set('name', 'Rahul')
    ->call('save')
    ->assertEnqueued(fn (array $operation) => $operation['method'] === 'POST');
```

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for the test suites and the [example app](example), whose Diagnostics and Lifecycle screens check the real engine on a device.

## License

[MIT](LICENSE)

## 👤 Author

**Vishal Tiwadi**

- GitHub: [@Vishal09Software](https://github.com/Vishal09Software)
- Email: [vishaltiwadi09@gmail.com](mailto:vishaltiwadi09@gmail.com)

If you find this package useful, please give it a ⭐️ on [GitHub](https://github.com/laratribe/offline-sync)!

