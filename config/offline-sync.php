<?php

return [

    /*
    | Relative URLs passed to OfflineSync::enqueue() are resolved against this
    | when the operation is queued. The account token is only ever sent to this
    | origin.
    */
    'base_url' => env('OFFLINE_SYNC_BASE_URL'),

    /*
    | Plain http:// is refused unless this is on. Android and iOS block
    | cleartext traffic by default too, so the app must also allow it there.
    */
    'allow_insecure' => (bool) env('OFFLINE_SYNC_ALLOW_INSECURE', false),

    // Sync on enqueue, on app start/foreground and when a connection returns.
    // When off, an open app sends only on OfflineSync::sync(). Once it is left,
    // `background` decides.
    'auto_sync' => true,

    // Ask the operating system to sync while the app is closed. When (and on
    // iOS, whether) that happens is up to the system.
    'background' => true,

    // Only sync on unmetered connections. Can be set per operation too.
    'unmetered_only' => false,

    // Optional absolute or relative URL. When set, it must answer 2xx before a
    // run sends anything, to any server.
    'health_url' => null,

    'timeout_seconds' => 30,
    'upload_timeout_seconds' => 600,

    'retry' => [
        'max_attempts' => 8,
        'base_delay_seconds' => 5,
        'max_delay_seconds' => 3600,
        'jitter' => 0.5, // share of each delay that is random, 0 to 1
    ],

    'conflict' => [
        // manual, server_wins, client_wins, or a class implementing
        // LaraTribe\OfflineSync\Conflict\ConflictResolver.
        'strategy' => 'manual',

        // After this many conflicts an operation is left for manual handling.
        'max_auto_resolutions' => 3,
    ],

    // Header that carries the idempotency key. Your server must honour it.
    'idempotency_header' => 'Idempotency-Key',

    // Post a local notification after a background run that completed work.
    // Needs notification permission, which this plugin never asks for.
    'notifications' => [
        'enabled' => false,
        'title' => 'Sync complete',
        'body' => ':count change(s) synchronized',
    ],

    'limits' => [
        'operations' => 10000,          // unfinished operations per account
        'body_bytes' => 1024 * 1024,    // see "Storage" in docs/platform-behaviour.md
        'file_bytes' => 100 * 1024 * 1024,
        'response_bytes' => 256 * 1024, // stored part of a response body
    ],

    // Completed and cancelled operations are deleted after this many hours.
    'retention_hours' => 72,
];
