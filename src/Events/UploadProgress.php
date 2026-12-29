<?php

namespace LaraTribe\OfflineSync\Events;

use Illuminate\Foundation\Events\Dispatchable;
use Native\Mobile\Events\Contracts\DispatchableFromNative;

/**
 * Bytes sent so far for a file operation.
 */
class UploadProgress implements DispatchableFromNative
{
    use Dispatchable;

    public function __construct(
        public string $operationId,
        public int $sent,
        public int $total,
    ) {}
}
