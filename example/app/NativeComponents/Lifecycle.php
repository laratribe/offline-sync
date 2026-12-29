<?php

namespace App\NativeComponents;

use Illuminate\Support\Facades\Log;
use Illuminate\View\View;
use LaraTribe\OfflineSync\Facades\OfflineSync;
use Native\Mobile\Attributes\Poll;
use Native\Mobile\Edge\NativeComponent;

/**
 * For checks that end the app or cut the network. Queues four operations under
 * a fixed account whenever none are waiting. Compare idempotency keys in the
 * server's log: each must be stored once. The engine syncs before this screen
 * opens, so reopening the app online usually finds the queue empty and adds four.
 */
class Lifecycle extends NativeComponent
{
    public string $state = '';

    public function mount(): void
    {
        OfflineSync::configure(['retry.base_delay_seconds' => 2, 'timeout_seconds' => 5]);
        OfflineSync::useAccount('lifecycle', 'lifecycle-token');
        Log::info('OFFLINE-SYNC-LIFECYCLE OPENED');

        if (OfflineSync::pending()->isNotEmpty()) {
            return;
        }

        $file = storage_path('app/lifecycle.bin');
        @mkdir(dirname($file), recursive: true);
        file_put_contents($file, random_bytes(1_000_000));
        $data = ['sha' => hash_file('sha256', $file)];

        $student = OfflineSync::enqueue(['url' => '/api/students', 'data' => ['name' => 'राहुल']]);
        OfflineSync::enqueue(['url' => '/api/grades', 'depends_on' => $student, 'data' => ['grade' => 'A']]);
        OfflineSync::enqueue(['url' => '/api/photos', 'data' => $data, 'files' => ['photo' => $file]]);
        OfflineSync::enqueue(['url' => '/api/tus', 'data' => $data, 'files' => ['photo' => ['path' => $file, 'resumable' => true]]]);
        unlink($file); // The queue keeps its own copy.
    }

    #[Poll(1000)]
    public function refresh(): void {}

    public function render(): View
    {
        $status = OfflineSync::status();
        $state = json_encode([
            'connected' => $status->connected,
            'pending' => $status->pending,
            'syncing' => $status->syncing,
            'completed' => $status->completed,
            'failed' => $status->failed,
        ]);

        if ($state !== $this->state) {
            Log::info('OFFLINE-SYNC-LIFECYCLE '.$this->state = $state);
        }

        return view('native.lifecycle', ['status' => $status]);
    }
}
