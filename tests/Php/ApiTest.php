<?php

use LaraTribe\OfflineSync\Conflict\ConflictResolver;
use LaraTribe\OfflineSync\Conflict\Resolution;
use LaraTribe\OfflineSync\Data\Operation;
use LaraTribe\OfflineSync\Events;
use LaraTribe\OfflineSync\Exceptions\InvalidOperationException;
use LaraTribe\OfflineSync\Exceptions\OfflineSyncException;
use LaraTribe\OfflineSync\Facades\OfflineSync;
use Native\Mobile\Events\Contracts\DispatchableFromNative;

class MergeResolver implements ConflictResolver
{
    public function resolve(Operation $operation): ?Resolution
    {
        return Resolution::merge($operation->data() + $operation->response(), ['X-Base' => '2']);
    }
}

it('sends settings once, and again when they change', function () {
    OfflineSync::sync();
    OfflineSync::sync();
    $this->bridge->assertCalledTimes('OfflineSync.Configure', 1);

    OfflineSync::configure(['retry.max_attempts' => 3]);
    OfflineSync::sync();
    $this->bridge->assertCalledTimes('OfflineSync.Configure', 2)
        ->assertCalled('OfflineSync.Configure', fn ($p) => $p['max_attempts'] === 3);
});

it('sends settings again when the first try failed', function () {
    $this->bridge->respondTo('OfflineSync.Configure', ['status' => 'error', 'code' => 'DATABASE_LOCKED', 'message' => '']);
    expect(fn () => OfflineSync::sync())->toThrow(OfflineSyncException::class);
    $this->bridge->assertNotCalled('OfflineSync.Sync');

    $this->bridge->respondTo('OfflineSync.Configure', self::ok(['done' => true]));
    OfflineSync::sync();
    $this->bridge->assertCalled('OfflineSync.Sync');
});

it('clamps settings to what the engines can handle', function () {
    OfflineSync::configure(['retry.max_attempts' => -5, 'retry.jitter' => 9, 'limits.body_bytes' => PHP_INT_MAX, 'retry.base_delay_seconds' => 60, 'retry.max_delay_seconds' => 1]);

    $this->bridge->assertCalled('OfflineSync.Configure', fn ($p) => $p['max_attempts'] === 1
        && $p['jitter_percent'] === 100 && $p['max_body_bytes'] === 1048576 && $p['max_delay_ms'] === 60000);
});

it('lists by status', function (string $method, array $statuses) {
    $this->bridge->respondTo('OfflineSync.List', self::ok(['operations' => [self::native()]]));

    expect(OfflineSync::{$method}(10, 5)->first()->data())->toBe(['a' => 1]);
    $this->bridge->assertCalled('OfflineSync.List', fn ($p) => $p === ['statuses' => $statuses, 'limit' => 10, 'after' => 5]);
})->with([
    ['pending', ['pending', 'syncing']],
    ['completed', ['completed']],
    ['failed', ['failed']],
    ['conflicts', ['conflict']],
]);

it('reads the status', function () {
    $this->bridge->respondTo('OfflineSync.Status', self::ok([
        'account' => 'u1', 'counts' => ['pending' => 2, 'conflict' => 1], 'connected' => true, 'last_sync_at' => 1792000000000, 'platform' => 'ios',
    ]));

    $status = OfflineSync::status();
    expect($status->pending)->toBe(2)->and($status->conflicts)->toBe(1)->and($status->failed)->toBe(0)
        ->and($status->lastSyncAt->getTimestampMs())->toBe(1792000000000)->and($status->nextAttemptAt)->toBeNull()
        ->and($status->isIdle())->toBeFalse();
});

it('returns null for an unknown operation only', function () {
    $this->bridge->respondTo('OfflineSync.Find', ['status' => 'error', 'code' => 'NOT_FOUND', 'message' => '']);
    expect(OfflineSync::find('x'))->toBeNull();

    $this->bridge->respondTo('OfflineSync.Find', ['status' => 'error', 'code' => 'DATABASE_LOCKED', 'message' => '']);
    expect(fn () => OfflineSync::find('x'))->toThrow(OfflineSyncException::class);
});

it('binds a token to the configured origin', function () {
    OfflineSync::useAccount('u1', 'secret');
    $this->bridge->assertCalled('OfflineSync.SetAccount', fn ($p) => $p === ['account' => 'u1', 'authorization' => 'Bearer secret', 'origin' => 'https://api.test:443']);

    expect(fn () => OfflineSync::useAccount('u1', "a\r\nX: 1"))->toThrow(InvalidOperationException::class)
        ->and(fn () => OfflineSync::useAccount(' '))->toThrow(InvalidOperationException::class);

    config(['offline-sync.base_url' => null]);
    expect(fn () => OfflineSync::useAccount('u1', 'secret'))->toThrow(InvalidOperationException::class, 'base_url');
});

/** Conflicts are listed until resolved, like on a device. */
function conflicts(array $operations): void
{
    test()->bridge->respondTo('OfflineSync.List', fn ($p) => ['ok' => true, 'data' => [
        'operations' => array_values(array_filter($operations, fn ($o) => $o['sequence'] > $p['after'])),
    ]]);
    test()->bridge->respondTo('OfflineSync.Resolve', ['ok' => true, 'data' => $operations[0]]);
}

it('resolves conflicts after a sync with the configured strategy', function () {
    config(['offline-sync.conflict.strategy' => MergeResolver::class]);
    conflicts([self::native(['status' => 'conflict', 'conflicts' => 1, 'response_body' => '{"b":2}'])]);

    event(new Events\SyncFinished('manual', conflicts: 1));

    $this->bridge->assertCalledTimes('OfflineSync.Resolve', 1)->assertCalled('OfflineSync.Resolve', fn ($p) => $p === [
        'id' => 'op-1', 'action' => 'resend', 'headers' => ['X-Base' => '2'], 'body' => '{"a":1,"b":2}',
    ]);
});

it('leaves conflicts alone by default', function () {
    conflicts([self::native(['status' => 'conflict', 'conflicts' => 1])]);
    event(new Events\SyncFinished('manual', conflicts: 1));
    $this->bridge->assertNotCalled('OfflineSync.Resolve');
});

it('stops resolving an operation that keeps conflicting', function () {
    config(['offline-sync.conflict.strategy' => 'client_wins']);
    conflicts([
        self::native(['status' => 'conflict', 'conflicts' => 4]),
        self::native(['id' => 'op-2', 'sequence' => 2, 'status' => 'conflict', 'conflicts' => 1]),
    ]);

    expect(OfflineSync::resolveConflicts())->toBe(1);
    $this->bridge->assertCalled('OfflineSync.Resolve', fn ($p) => $p['id'] === 'op-2' && $p['action'] === 'resend');
});

it('rejects an unusable strategy', function () {
    config(['offline-sync.conflict.strategy' => stdClass::class]);
    expect(fn () => OfflineSync::resolveConflicts())->toThrow(InvalidOperationException::class);
});

it('registers listeners', function () {
    $seen = null;
    OfflineSync::listen(Events\OperationCompleted::class, function (Events\OperationCompleted $e) use (&$seen) {
        $seen = $e->operationId;
    });
    event(new Events\OperationCompleted('op-1', 201));
    expect($seen)->toBe('op-1');
});

it('declares every event and bridge function consistently', function () {
    $root = dirname(__DIR__, 2);
    $manifest = json_decode(file_get_contents("{$root}/nativephp.json"), true);
    $kotlin = file_get_contents("{$root}/resources/android/src/OfflineSyncFunctions.kt");
    $swift = file_get_contents("{$root}/resources/ios/Sources/OfflineSyncFunctions.swift");
    $js = file_get_contents("{$root}/resources/js/offline-sync.js");
    $engines = file_get_contents("{$root}/resources/android/src/SyncRunner.kt").file_get_contents("{$root}/resources/android/src/SyncEngine.kt");

    foreach ($manifest['bridge_functions'] as $function) {
        $name = substr($function['name'], strlen('OfflineSync.'));
        expect($kotlin)->toContain("class {$name}(context: Context)")
            ->and($swift)->toContain("class {$name}: Function")
            ->and($js)->toContain("'{$name}'");
    }

    foreach ($manifest['events'] as $event) {
        expect(is_subclass_of($event, DispatchableFromNative::class))->toBeTrue()
            ->and($engines)->toContain('"'.class_basename($event).'"');
    }
    expect($manifest['events'])->toHaveCount(count(glob("{$root}/src/Events/*.php")));
});
