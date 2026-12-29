<?php

namespace LaraTribe\OfflineSync\Events;

use Illuminate\Foundation\Events\Dispatchable;
use Native\Mobile\Events\Contracts\DispatchableFromNative;

/**
 * A run ended. Remaining counts operations still waiting, including those in retry backoff.
 */
class SyncFinished implements DispatchableFromNative
{
    use Dispatchable;

    public function __construct(
        public string $reason,
        public int $completed = 0,
        public int $failed = 0,
        public int $conflicts = 0,
        public int $remaining = 0,
    ) {}
}
