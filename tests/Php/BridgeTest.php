<?php

use LaraTribe\OfflineSync\Exceptions as E;
use LaraTribe\OfflineSync\Facades\OfflineSync;

it('maps native error codes to exceptions', function (string $code, string $exception) {
    $this->bridge->respondTo('OfflineSync.Enqueue', ['status' => 'error', 'code' => $code, 'message' => 'Because.', 'data' => []]);

    try {
        OfflineSync::enqueue(['url' => '/x']);
        $this->fail('Nothing was thrown.');
    } catch (E\OfflineSyncException $e) {
        expect($e)->toBeInstanceOf($exception)->and($e->errorCode)->toBe($code)->and($e->getMessage())->toBe('Because.');
    }
})->with([
    ['DATABASE_LOCKED', E\StorageException::class],
    ['DATABASE_CORRUPT', E\StorageException::class],
    ['MIGRATION_FAILED', E\StorageException::class],
    ['STORAGE_FULL', E\StorageException::class],
    ['QUEUE_FULL', E\QueueFullException::class],
    ['DEPENDENCY_NOT_FOUND', E\InvalidOperationException::class],
    ['FILE_NOT_FOUND', E\FileException::class],
    ['SECURE_STORAGE_UNAVAILABLE', E\SecureStorageException::class],
    ['PAYLOAD_UNREADABLE', E\SecureStorageException::class],
    ['SOMETHING_NEW', E\OfflineSyncException::class],
]);

it('never takes a bad response for success', function (string|array|null $response) {
    $this->bridge->respondTo('OfflineSync.Sync', $response);

    expect(fn () => OfflineSync::sync())->toThrow(E\InvalidNativeResponseException::class);
})->with([
    'null' => [null],
    'empty' => [''],
    'not json' => ['<html>'],
    'json scalar' => ['true'],
    'empty object' => ['{}'],
    'not ok' => [['ok' => false, 'data' => []]],
    'no data' => [['ok' => true]],
]);

it('rejects malformed operations', function () {
    $this->bridge->respondTo('OfflineSync.Enqueue', ['ok' => true, 'data' => ['id' => 'x', 'status' => 'exploded']]);

    expect(fn () => OfflineSync::enqueue(['url' => '/x']))->toThrow(E\InvalidNativeResponseException::class);
});

it('says so when the plugin is not in the build', function () {
    $this->bridge->withoutCapability('OfflineSync.Status', 'OfflineSync.Configure');

    expect(OfflineSync::available())->toBeFalse()
        ->and(fn () => OfflineSync::status())->toThrow(E\BridgeUnavailableException::class, 'native:plugin:register');
});

it('turns an exploding bridge into an exception', function () {
    $this->bridge->respondTo('OfflineSync.Sync', fn () => throw new RuntimeException('JNI'));

    expect(fn () => OfflineSync::sync())->toThrow(E\BridgeUnavailableException::class);
});
