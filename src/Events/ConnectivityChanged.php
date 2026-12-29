<?php

namespace LaraTribe\OfflineSync\Events;

use Illuminate\Foundation\Events\Dispatchable;
use Native\Mobile\Events\Contracts\DispatchableFromNative;

/**
 * The device gained or lost validated internet access, or changed network.
 */
class ConnectivityChanged implements DispatchableFromNative
{
    use Dispatchable;

    public function __construct(
        public bool $connected,
        public string $type = 'unknown',
        public bool $metered = false,
    ) {}
}
