<?php

namespace App\NativeComponents;

use Illuminate\View\View;
use LaraTribe\OfflineSync\Events\ConnectivityChanged;
use LaraTribe\OfflineSync\Events\OperationCompleted;
use LaraTribe\OfflineSync\Events\OperationFailed;
use LaraTribe\OfflineSync\Events\SyncFinished;
use LaraTribe\OfflineSync\Facades\OfflineSync;
use Native\Mobile\Attributes\On;
use Native\Mobile\Edge\NativeComponent;

class Home extends NativeComponent
{
    public string $name = '';

    public function save(?string $submitted = null): void
    {
        $name = trim($submitted ?? $this->name);

        if ($name === '') {
            return;
        }

        OfflineSync::enqueue(['url' => '/api/students', 'method' => 'POST', 'data' => ['name' => $name]]);
        $this->name = '';
    }

    public function sync(): void
    {
        OfflineSync::sync();
    }

    public function togglePause(): void
    {
        OfflineSync::status()->paused ? OfflineSync::resume() : OfflineSync::pause();
    }

    public function retry(): void
    {
        OfflineSync::retryFailed();
    }

    // Each event only has to re-render: the queue itself holds the state.
    #[On(OperationCompleted::class)]
    #[On(OperationFailed::class)]
    #[On(SyncFinished::class)]
    #[On(ConnectivityChanged::class)]
    public function refresh(): void {}

    public function render(): View
    {
        return view('native.home', [
            'status' => OfflineSync::status(),
            'operations' => OfflineSync::pending()->concat(OfflineSync::failed())->concat(OfflineSync::completed()),
        ]);
    }
}
