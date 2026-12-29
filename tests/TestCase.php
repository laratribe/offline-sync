<?php

namespace LaraTribe\OfflineSync\Tests;

use LaraTribe\OfflineSync\OfflineSyncServiceProvider;
use Native\Mobile\NativeServiceProvider;
use Native\Mobile\Testing\FakeBridge;
use Orchestra\Testbench\TestCase as Orchestra;

abstract class TestCase extends Orchestra
{
    public FakeBridge $bridge;

    protected function setUp(): void
    {
        parent::setUp();

        config(['offline-sync.base_url' => 'https://api.test/v1']);
        $this->bridge = FakeBridge::enable()->fakeOfflineSync();
    }

    protected function getPackageProviders($app): array
    {
        return [NativeServiceProvider::class, OfflineSyncServiceProvider::class];
    }

    /** A native operation, as both engines describe one. */
    public static function native(array $values = []): array
    {
        return $values + [
            'id' => 'op-1', 'sequence' => 1, 'status' => 'pending', 'method' => 'POST', 'url' => 'https://api.test/v1/x',
            'headers' => [], 'body' => '{"a":1}', 'files' => [], 'depends_on' => [], 'idempotency_key' => 'k', 'priority' => 0,
            'attempts' => 0, 'max_attempts' => 8, 'conflicts' => 0, 'bytes_sent' => 0, 'bytes_total' => 0, 'created_at' => 1792000000000,
        ];
    }

    public static function ok(array $data = []): array
    {
        return ['ok' => true, 'data' => $data];
    }
}
