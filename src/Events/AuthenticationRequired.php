<?php

namespace LaraTribe\OfflineSync\Events;

use Illuminate\Foundation\Events\Dispatchable;
use Native\Mobile\Events\Contracts\DispatchableFromNative;

/**
 * The server answered 401. The account's queue is on hold until useAccount() is called with a new token.
 */
class AuthenticationRequired implements DispatchableFromNative
{
    use Dispatchable;

    public function __construct(
        public string $account,
    ) {}
}
