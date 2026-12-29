<?php

namespace LaraTribe\OfflineSync\Conflict;

use LaraTribe\OfflineSync\Data\Operation;

/** Answers every conflict the same way. */
final readonly class FixedResolver implements ConflictResolver
{
    public function __construct(private Resolution $resolution) {}

    public function resolve(Operation $operation): Resolution
    {
        return $this->resolution;
    }
}
