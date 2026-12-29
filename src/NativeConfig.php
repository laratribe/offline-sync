<?php

namespace LaraTribe\OfflineSync;

use LaraTribe\OfflineSync\Exceptions\InvalidOperationException;

/**
 * Translates config/offline-sync.php into the flat, bounded settings the
 * native engines store.
 */
final class NativeConfig
{
    /**
     * @param  array<string, mixed>  $config
     * @return array<string, mixed>
     */
    public static function from(array $config): array
    {
        $int = fn (string $key, int $default, int $min, int $max): int => max($min, min($max, (int) data_get($config, $key, $default)));

        $health = data_get($config, 'health_url');

        if (is_string($health) && $health !== '') {
            $health = OperationNormalizer::url($health, data_get($config, 'base_url'), (bool) data_get($config, 'allow_insecure'));
        }

        $header = (string) data_get($config, 'idempotency_header', 'Idempotency-Key');

        if (! preg_match("/^[A-Za-z0-9!#$%&'*+.^_`|~-]+$/", $header)) {
            throw new InvalidOperationException('offline-sync.idempotency_header is not a valid header name.', 'INVALID_CONFIGURATION');
        }

        $base = $int('retry.base_delay_seconds', 5, 1, 86400);

        return [
            'auto_sync' => (bool) data_get($config, 'auto_sync', true),
            'background' => (bool) data_get($config, 'background', true),
            'unmetered_only' => (bool) data_get($config, 'unmetered_only', false),
            'allow_insecure' => (bool) data_get($config, 'allow_insecure', false),
            'health_url' => $health ?: '',
            'timeout_ms' => $int('timeout_seconds', 30, 1, 600) * 1000,
            'upload_timeout_ms' => $int('upload_timeout_seconds', 600, 1, 86400) * 1000,
            'max_attempts' => $int('retry.max_attempts', 8, 1, 100),
            'base_delay_ms' => $base * 1000,
            'max_delay_ms' => max($base, $int('retry.max_delay_seconds', 3600, 1, 604800)) * 1000,
            'jitter_percent' => (int) round(100 * max(0.0, min(1.0, (float) data_get($config, 'retry.jitter', 0.5)))),
            'idempotency_header' => $header,
            'notify' => (bool) data_get($config, 'notifications.enabled', false),
            'notify_title' => (string) data_get($config, 'notifications.title', 'Sync complete'),
            'notify_body' => (string) data_get($config, 'notifications.body', ':count change(s) synchronized'),
            'max_operations' => $int('limits.operations', 10000, 1, 1000000),
            'max_body_bytes' => $int('limits.body_bytes', 1048576, 1024, 1048576),
            'max_file_bytes' => $int('limits.file_bytes', 104857600, 1, PHP_INT_MAX),
            'max_response_bytes' => $int('limits.response_bytes', 262144, 0, 524288),
            'retention_ms' => $int('retention_hours', 72, 0, 87600) * 3600000,
        ];
    }
}
