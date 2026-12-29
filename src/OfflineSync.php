<?php

namespace LaraTribe\OfflineSync;

use Illuminate\Contracts\Config\Repository;
use Illuminate\Contracts\Container\Container;
use Illuminate\Contracts\Events\Dispatcher;
use Illuminate\Support\Collection;
use LaraTribe\OfflineSync\Bridge\NativeBridge;
use LaraTribe\OfflineSync\Conflict\ConflictResolver;
use LaraTribe\OfflineSync\Conflict\Resolution;
use LaraTribe\OfflineSync\Data\Operation;
use LaraTribe\OfflineSync\Data\SyncStatus;
use LaraTribe\OfflineSync\Exceptions\InvalidOperationException;
use LaraTribe\OfflineSync\Exceptions\OperationNotFoundException;

class OfflineSync
{
    /** Settings already on the device, so they are only sent when they change. */
    private ?string $sentConfig = null;

    public function __construct(
        private readonly NativeBridge $bridge,
        private readonly Container $container,
        private readonly Dispatcher $events,
    ) {}

    /** Whether this build contains the native engine. */
    public function available(): bool
    {
        return $this->bridge->available();
    }

    /**
     * Store a request on the device and send it when possible. Returning means
     * it is persisted; any failure to do so throws.
     *
     * Keys: url (required), method, data, headers, files, depends_on,
     * unique_key, idempotency_key, priority, max_attempts, unmetered_only.
     *
     * @param  array<string, mixed>  $operation
     */
    public function enqueue(array $operation): Operation
    {
        $payload = (new OperationNormalizer($this->config()->get('offline-sync', [])))->normalize($operation);

        return Operation::fromNative($this->call('Enqueue', $payload));
    }

    /** Ask for a sync now. It runs in the background; listen for SyncFinished. */
    public function sync(): void
    {
        $this->call('Sync');
    }

    /** Stop sending until resume(). Survives restarts; enqueue() keeps working. */
    public function pause(): void
    {
        $this->call('Pause');
    }

    public function resume(): void
    {
        $this->call('Resume');
    }

    /**
     * Cancel an operation that is not being sent, along with every operation
     * that depends on it.
     */
    public function cancel(string $id): Operation
    {
        return Operation::fromNative($this->call('Cancel', ['id' => $id]));
    }

    /** Give one failed operation a fresh set of attempts. */
    public function retry(string $id): Operation
    {
        return Operation::fromNative($this->call('Retry', ['id' => $id])['operation'] ?? []);
    }

    /** Requeue every failed operation. Returns how many. */
    public function retryFailed(): int
    {
        return (int) ($this->call('Retry')['count'] ?? 0);
    }

    public function find(string $id): ?Operation
    {
        try {
            return Operation::fromNative($this->call('Find', ['id' => $id]));
        } catch (OperationNotFoundException) {
            return null;
        }
    }

    /**
     * Operations waiting or being sent, oldest first. To page, pass the last
     * operation's sequence as $after.
     *
     * @return Collection<int, Operation>
     */
    public function pending(int $limit = 100, int $after = 0): Collection
    {
        return $this->list(['pending', 'syncing'], $limit, $after);
    }

    /** @return Collection<int, Operation> */
    public function completed(int $limit = 100, int $after = 0): Collection
    {
        return $this->list(['completed'], $limit, $after);
    }

    /** @return Collection<int, Operation> */
    public function failed(int $limit = 100, int $after = 0): Collection
    {
        return $this->list(['failed'], $limit, $after);
    }

    /** @return Collection<int, Operation> */
    public function conflicts(int $limit = 100, int $after = 0): Collection
    {
        return $this->list(['conflict'], $limit, $after);
    }

    public function status(): SyncStatus
    {
        return SyncStatus::fromNative($this->call('Status'));
    }

    public function resolve(string $id, Resolution $resolution): Operation
    {
        $params = ['id' => $id, 'action' => $resolution->action];

        if ($resolution->headers !== []) {
            $params['headers'] = OperationNormalizer::headers($resolution->headers);
        }

        if ($resolution->data !== null) {
            $params['body'] = OperationNormalizer::json($resolution->data);
        }

        return Operation::fromNative($this->call('Resolve', $params));
    }

    /**
     * Run the configured (or given) resolver over conflicted operations.
     * Returns how many were resolved.
     */
    public function resolveConflicts(?ConflictResolver $resolver = null): int
    {
        $automatic = $resolver === null;
        $resolver ??= $this->configuredResolver();

        if ($resolver === null) {
            return 0;
        }

        $limit = (int) $this->config()->get('offline-sync.conflict.max_auto_resolutions', 3);
        $resolved = 0;
        $after = 0;

        while (($page = $this->conflicts(100, $after))->isNotEmpty()) {
            foreach ($page as $operation) {
                $after = $operation->sequence;

                // A server that keeps answering 409 must not cause a loop.
                if ($automatic && $operation->conflicts > $limit) {
                    continue;
                }

                if ($resolution = $resolver->resolve($operation)) {
                    $this->resolve($operation->id, $resolution);
                    $resolved++;
                }
            }
        }

        return $resolved;
    }

    /**
     * Switch to an account. Only the active account's operations are visible
     * or sent. The token goes to the Keystore/Keychain, is attached to
     * requests for the configured base_url only, and lifts a hold caused by a
     * 401. Without a token, one stored earlier is kept.
     */
    public function useAccount(string $account, ?string $token = null, string $scheme = 'Bearer'): void
    {
        if (trim($account) === '') {
            throw new InvalidOperationException('The account must not be empty.', 'INVALID_OPERATION');
        }

        $params = ['account' => $account];

        if ($token !== null) {
            $base = (string) $this->config()->get('offline-sync.base_url');
            $origin = OperationNormalizer::origin($base);

            if ($token === '' || preg_match('/[\r\n]/', $token.$scheme)) {
                throw new InvalidOperationException('The token is empty or contains line breaks.', 'INVALID_OPERATION');
            }

            if ($origin === null) {
                throw new InvalidOperationException('Set offline-sync.base_url before storing a token: tokens are bound to that origin.', 'INVALID_OPERATION');
            }

            $params += ['authorization' => trim($scheme.' '.$token), 'origin' => $origin];
        }

        $this->call('SetAccount', $params);
    }

    /**
     * Sign out: delete the account's token and stop sending its operations.
     * They stay on the device for the next sign-in unless told otherwise.
     */
    public function forgetAccount(string $account, bool $deleteOperations = false): void
    {
        $this->call('ClearAccount', ['account' => $account, 'delete_operations' => $deleteOperations]);
    }

    /** Delete completed and cancelled operations now. Returns how many. */
    public function purge(): int
    {
        return (int) ($this->call('Purge')['count'] ?? 0);
    }

    /**
     * Override settings from config/offline-sync.php (dot keys work). They are
     * stored on the device, so background runs use them too.
     *
     * @param  array<string, mixed>  $overrides
     */
    public function configure(array $overrides): void
    {
        foreach ($overrides as $key => $value) {
            $this->config()->set("offline-sync.{$key}", $value);
        }

        $this->pushConfig();
    }

    /** Listen for one of the LaraTribe\OfflineSync\Events classes. */
    public function listen(string $event, callable|string|array $listener): void
    {
        $this->events->listen($event, $listener);
    }

    /**
     * @param  list<string>  $statuses
     * @return Collection<int, Operation>
     */
    private function list(array $statuses, int $limit, int $after): Collection
    {
        $data = $this->call('List', [
            'statuses' => $statuses,
            'limit' => max(1, min(500, $limit)),
            'after' => max(0, $after),
        ]);

        return collect($data['operations'] ?? [])->map(fn (array $item) => Operation::fromNative($item))->values();
    }

    /**
     * @param  array<string, mixed>  $params
     * @return array<string, mixed>
     */
    private function call(string $function, array $params = []): array
    {
        $this->pushConfig();

        return $this->bridge->call($function, $params);
    }

    private function pushConfig(): void
    {
        $config = NativeConfig::from($this->config()->get('offline-sync', []));
        $hash = serialize($config);

        if ($hash !== $this->sentConfig) {
            $this->bridge->call('Configure', $config);
            $this->sentConfig = $hash;
        }
    }

    private function configuredResolver(): ?ConflictResolver
    {
        $strategy = $this->config()->get('offline-sync.conflict.strategy', 'manual');

        return match ($strategy) {
            null, 'manual' => null,
            'server_wins' => new Conflict\FixedResolver(Resolution::serverWins()),
            'client_wins' => new Conflict\FixedResolver(Resolution::clientWins()),
            default => $this->makeResolver($strategy),
        };
    }

    private function makeResolver(mixed $strategy): ConflictResolver
    {
        $resolver = is_string($strategy) && class_exists($strategy) ? $this->container->make($strategy) : null;

        return $resolver instanceof ConflictResolver ? $resolver : throw new InvalidOperationException(
            'offline-sync.conflict.strategy must be manual, server_wins, client_wins or a ConflictResolver class.',
            'INVALID_CONFIGURATION',
        );
    }

    private function config(): Repository
    {
        return $this->container->make(Repository::class);
    }
}
