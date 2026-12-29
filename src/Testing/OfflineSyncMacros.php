<?php

namespace LaraTribe\OfflineSync\Testing;

use Native\Mobile\Testing\FakeBridge;

/**
 * Test vocabulary for apps using the plugin:
 *
 *     FakeBridge::enable()->fakeOfflineSync();
 *     Native::test(StudentForm::class)->call('save')
 *         ->assertEnqueued(fn (array $operation) => $operation['method'] === 'POST');
 */
final class OfflineSyncMacros
{
    public static function register(): void
    {
        FakeBridge::macro('fakeOfflineSync', function () {
            /** @var FakeBridge $this */
            $ok = fn (array $data = []) => ['ok' => true, 'data' => $data];

            foreach (['Configure', 'Sync', 'Pause', 'Resume', 'SetAccount', 'ClearAccount'] as $function) {
                $this->respondTo("OfflineSync.{$function}", $ok(['done' => true]));
            }

            $this->respondTo('OfflineSync.Purge', $ok(['count' => 0]));
            $this->respondTo('OfflineSync.Retry', $ok(['count' => 0]));
            $this->respondTo('OfflineSync.List', $ok(['operations' => []]));
            $this->respondTo('OfflineSync.Status', $ok(['account' => 'default', 'counts' => [], 'connected' => true]));

            return $this->respondTo('OfflineSync.Enqueue', fn (array $operation) => $ok([
                'id' => bin2hex(random_bytes(16)),
                'sequence' => count($this->callsTo('OfflineSync.Enqueue')),
                'status' => 'pending',
                'created_at' => (int) (microtime(true) * 1000),
                'idempotency_key' => $operation['idempotency_key'] ?? 'fake',
                'files' => [],
            ] + $operation));
        });

        FakeBridge::macro('assertEnqueued', function (?callable $filter = null) {
            /** @var FakeBridge $this */
            return $this->assertCalled('OfflineSync.Enqueue', $filter);
        });

        FakeBridge::macro('assertNothingEnqueued', function () {
            /** @var FakeBridge $this */
            return $this->assertNotCalled('OfflineSync.Enqueue');
        });
    }
}
