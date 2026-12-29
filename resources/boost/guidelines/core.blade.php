## laratribe/offline-sync

Queues HTTP requests and uploads on the device and sends them when online. Use `LaraTribe\OfflineSync\Facades\OfflineSync` instead of `Http` for writes that must survive being offline.

@verbatim
<code-snippet name="Queue a request" lang="php">
$student = OfflineSync::enqueue(['url' => '/api/students', 'method' => 'POST', 'data' => ['name' => $name]]);
OfflineSync::enqueue(['url' => '/api/photos', 'files' => ['photo' => $path], 'depends_on' => $student]);
</code-snippet>
@endverbatim

- `enqueue()` returns once stored, not once sent. The answer comes later: `OfflineSync::find($id)->response()`.
- Read state from `status()`, `pending()`, `failed()`, `completed()`, `conflicts()`. Events (`#[On(OperationCompleted::class)]`) are dropped when no screen is open, so use them only to refresh.
- Call `OfflineSync::useAccount($id, $token)` after sign-in and `forgetAccount($id)` on sign-out. Do not put tokens in `headers`.
- The server must deduplicate on the `Idempotency-Key` header.
- Never promise background delivery at a certain time, least of all on iOS.
- In tests: `FakeBridge::enable()->fakeOfflineSync()`, then `->assertEnqueued(fn ($operation) => ...)`.
