<?php

namespace LaraTribe\OfflineSync\Events;

use Illuminate\Foundation\Events\Dispatchable;
use Native\Mobile\Events\Contracts\DispatchableFromNative;

/**
 * A run started. Reason is one of manual, enqueue, launch, foreground, connectivity, timer, background.
 */
class SyncStarted implements DispatchableFromNative
{
    use Dispatchable;

    public function __construct(
        public string $reason,
    ) {}
}
