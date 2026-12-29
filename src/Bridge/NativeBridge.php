<?php

namespace LaraTribe\OfflineSync\Bridge;

use JsonException;
use LaraTribe\OfflineSync\Exceptions\BridgeUnavailableException;
use LaraTribe\OfflineSync\Exceptions\InvalidNativeResponseException;
use LaraTribe\OfflineSync\Exceptions\InvalidOperationException;
use LaraTribe\OfflineSync\Exceptions\OfflineSyncException;
use Throwable;

/**
 * Calls the native engine and turns every kind of failure into an exception.
 * Success is only ever reported when native code said so explicitly.
 */
class NativeBridge
{
    public const PREFIX = 'OfflineSync.';

    public function available(): bool
    {
        return function_exists('nativephp_call')
            && (! function_exists('nativephp_can') || (bool) nativephp_can(self::PREFIX.'Status'));
    }

    /**
     * @param  array<string, mixed>  $params
     * @return array<string, mixed>
     */
    public function call(string $function, array $params = []): array
    {
        $method = self::PREFIX.$function;

        if (! function_exists('nativephp_call')) {
            throw new BridgeUnavailableException(
                'Offline sync needs a NativePHP Mobile app: the native bridge is not available here.',
                'BRIDGE_UNAVAILABLE',
            );
        }

        if (function_exists('nativephp_can') && ! nativephp_can($method)) {
            throw new BridgeUnavailableException(
                "[{$method}] is missing from this build. Run native:plugin:register laratribe/offline-sync and rebuild the app.",
                'FUNCTION_NOT_FOUND',
            );
        }

        try {
            $json = json_encode((object) $params, JSON_THROW_ON_ERROR | JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_PRESERVE_ZERO_FRACTION);
        } catch (JsonException $e) {
            throw new InvalidOperationException('The data cannot be encoded as JSON: '.$e->getMessage(), 'INVALID_OPERATION');
        }

        try {
            $raw = nativephp_call($method, $json);
        } catch (Throwable $e) {
            throw new BridgeUnavailableException("Calling [{$method}] failed: ".$e->getMessage(), 'BRIDGE_CALL_FAILED');
        }

        if (! is_string($raw) || $raw === '') {
            throw new InvalidNativeResponseException("[{$method}] returned no response.", 'EMPTY_RESPONSE');
        }

        $response = json_decode($raw, true);

        // The response body is left out of the message: it can hold user data.
        if (! is_array($response)) {
            throw new InvalidNativeResponseException("[{$method}] returned invalid JSON.", 'INVALID_RESPONSE');
        }

        if (($response['status'] ?? null) === 'error') {
            throw OfflineSyncException::fromNative(
                (string) ($response['code'] ?? 'UNKNOWN_ERROR'),
                (string) ($response['message'] ?? 'The native engine reported an error.'),
            );
        }

        if (($response['ok'] ?? null) !== true || ! is_array($response['data'] ?? null)) {
            throw new InvalidNativeResponseException("[{$method}] returned an unexpected response.", 'INVALID_RESPONSE');
        }

        return $response['data'];
    }
}
