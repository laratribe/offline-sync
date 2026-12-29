<?php

namespace LaraTribe\OfflineSync\Conflict;

use LaraTribe\OfflineSync\Data\Operation;

interface ConflictResolver
{
    /**
     * Decide what to do with an operation the server answered with 409 or 412.
     * The server's answer is in $operation->response(). Return null to leave
     * the operation in conflict.
     */
    public function resolve(Operation $operation): ?Resolution;
}
