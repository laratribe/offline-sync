<?php

namespace LaraTribe\OfflineSync\Facades;

use Illuminate\Support\Facades\Facade;

/**
 * @method static \LaraTribe\OfflineSync\Data\Operation enqueue(array $operation)
 * @method static void sync()
 * @method static void pause()
 * @method static void resume()
 * @method static \LaraTribe\OfflineSync\Data\Operation cancel(string $id)
 * @method static \LaraTribe\OfflineSync\Data\Operation retry(string $id)
 * @method static int retryFailed()
 * @method static \LaraTribe\OfflineSync\Data\Operation|null find(string $id)
 * @method static \Illuminate\Support\Collection<int, \LaraTribe\OfflineSync\Data\Operation> pending(int $limit = 100, int $after = 0)
 * @method static \Illuminate\Support\Collection<int, \LaraTribe\OfflineSync\Data\Operation> completed(int $limit = 100, int $after = 0)
 * @method static \Illuminate\Support\Collection<int, \LaraTribe\OfflineSync\Data\Operation> failed(int $limit = 100, int $after = 0)
 * @method static \Illuminate\Support\Collection<int, \LaraTribe\OfflineSync\Data\Operation> conflicts(int $limit = 100, int $after = 0)
 * @method static \LaraTribe\OfflineSync\Data\SyncStatus status()
 * @method static \LaraTribe\OfflineSync\Data\Operation resolve(string $id, \LaraTribe\OfflineSync\Conflict\Resolution $resolution)
 * @method static int resolveConflicts(?\LaraTribe\OfflineSync\Conflict\ConflictResolver $resolver = null)
 * @method static void useAccount(string $account, ?string $token = null, string $scheme = 'Bearer')
 * @method static void forgetAccount(string $account, bool $deleteOperations = false)
 * @method static int purge()
 * @method static void configure(array $overrides)
 * @method static void listen(string $event, callable|string|array $listener)
 * @method static bool available()
 *
 * @see \LaraTribe\OfflineSync\OfflineSync
 */
class OfflineSync extends Facade
{
    protected static function getFacadeAccessor(): string
    {
        return \LaraTribe\OfflineSync\OfflineSync::class;
    }
}
