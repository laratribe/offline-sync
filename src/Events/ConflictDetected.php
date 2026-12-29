<?php

namespace LaraTribe\OfflineSync\Events;

use Illuminate\Foundation\Events\Dispatchable;
use Native\Mobile\Events\Contracts\DispatchableFromNative;

/**
 * The server answered 409 or 412. The operation waits until it is resolved.
 */
class ConflictDetected implements DispatchableFromNative
{
    use Dispatchable;

    public function __construct(
        public string $operationId,
        public int $statusCode,
    ) {}
}
