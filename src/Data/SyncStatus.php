<?php

namespace LaraTribe\OfflineSync\Data;

use Carbon\CarbonImmutable;

/**
 * Queue counts for the active account, plus the state of the engine.
 */
final readonly class SyncStatus
{
    public function __construct(
        public string $account,
        public int $pending,
        public int $syncing,
        public int $completed,
        public int $failed,
        public int $conflicts,
        public int $cancelled,
        public bool $running,
        public bool $paused,
        public bool $authenticationRequired,
        public bool $connected,
        public string $connectionType,
        public bool $metered,
        /** False when the user or system has restricted background work. */
        public bool $backgroundAvailable,
        public ?CarbonImmutable $lastSyncAt,
        public ?CarbonImmutable $nextAttemptAt,
        /** Set once the engine has had to rebuild a corrupted database. */
        public ?CarbonImmutable $recoveredAt,
        public int $recoveredOperations,
        public string $platform,
    ) {}

    /** @param array<string, mixed> $data */
    public static function fromNative(array $data): self
    {
        $counts = (array) ($data['counts'] ?? []);
        $time = fn (string $key) => empty($data[$key]) ? null : CarbonImmutable::createFromTimestampMs((int) $data[$key]);

        return new self(
            account: (string) ($data['account'] ?? ''),
            pending: (int) ($counts['pending'] ?? 0),
            syncing: (int) ($counts['syncing'] ?? 0),
            completed: (int) ($counts['completed'] ?? 0),
            failed: (int) ($counts['failed'] ?? 0),
            conflicts: (int) ($counts['conflict'] ?? 0),
            cancelled: (int) ($counts['cancelled'] ?? 0),
            running: (bool) ($data['running'] ?? false),
            paused: (bool) ($data['paused'] ?? false),
            authenticationRequired: (bool) ($data['authentication_required'] ?? false),
            connected: (bool) ($data['connected'] ?? false),
            connectionType: (string) ($data['connection_type'] ?? 'unknown'),
            metered: (bool) ($data['metered'] ?? false),
            backgroundAvailable: (bool) ($data['background_available'] ?? false),
            lastSyncAt: $time('last_sync_at'),
            nextAttemptAt: $time('next_attempt_at'),
            recoveredAt: $time('recovered_at'),
            recoveredOperations: (int) ($data['recovered_operations'] ?? 0),
            platform: (string) ($data['platform'] ?? 'unknown'),
        );
    }

    public function isIdle(): bool
    {
        return ! $this->running && $this->pending === 0 && $this->syncing === 0;
    }
}
