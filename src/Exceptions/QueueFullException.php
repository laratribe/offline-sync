<?php

namespace LaraTribe\OfflineSync\Exceptions;

/**
 * The account already has the configured maximum of unfinished operations.
 */
class QueueFullException extends OfflineSyncException {}
