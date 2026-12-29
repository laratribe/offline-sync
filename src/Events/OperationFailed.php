<?php

namespace LaraTribe\OfflineSync\Events;

use Illuminate\Foundation\Events\Dispatchable;
use Native\Mobile\Events\Contracts\DispatchableFromNative;

/**
 * An attempt failed. When willRetry is false the operation is now failed and needs a retry() call.
 */
class OperationFailed implements DispatchableFromNative
{
    use Dispatchable;

    public function __construct(
        public string $operationId,
        public string $code,
        public string $message = '',
        public ?int $statusCode = null,
        public bool $willRetry = false,
    ) {}
}
