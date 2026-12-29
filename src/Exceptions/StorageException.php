<?php

namespace LaraTribe\OfflineSync\Exceptions;

/**
 * The on-device queue could not be read or written (locked, full, corrupted, or failed to migrate).
 */
class StorageException extends OfflineSyncException {}
