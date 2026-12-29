<?php

namespace LaraTribe\OfflineSync\Events;

use Illuminate\Foundation\Events\Dispatchable;
use Native\Mobile\Events\Contracts\DispatchableFromNative;

/**
 * The server accepted an operation.
 */
class OperationCompleted implements DispatchableFromNative
{
    use Dispatchable;

    public function __construct(
        public string $operationId,
        public int $statusCode,
    ) {}
}
