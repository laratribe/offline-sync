<?php

namespace LaraTribe\OfflineSync\Exceptions;

use RuntimeException;

class OfflineSyncException extends RuntimeException
{
    final public function __construct(string $message, public readonly string $errorCode = 'UNKNOWN_ERROR')
    {
        parent::__construct($message);
    }

    /**
     * Turn an error code sent by the native engine into its exception.
     */
    public static function fromNative(string $code, string $message): self
    {
        $class = match ($code) {
            'FUNCTION_NOT_FOUND' => BridgeUnavailableException::class,
            'DATABASE_LOCKED', 'DATABASE_CORRUPT', 'DATABASE_ERROR',
            'MIGRATION_FAILED', 'STORAGE_FULL' => StorageException::class,
            'INVALID_OPERATION', 'INVALID_PARAMETERS', 'INVALID_JSON', 'INVALID_STATE',
            'DEPENDENCY_NOT_FOUND' => InvalidOperationException::class,
            'NOT_FOUND' => OperationNotFoundException::class,
            'QUEUE_FULL' => QueueFullException::class,
            'FILE_NOT_FOUND', 'FILE_UNREADABLE', 'FILE_TOO_LARGE' => FileException::class,
            'SECURE_STORAGE_UNAVAILABLE', 'PAYLOAD_UNREADABLE' => SecureStorageException::class,
            default => self::class,
        };

        return new $class($message, $code);
    }
}
