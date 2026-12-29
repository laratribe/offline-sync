<?php

namespace LaraTribe\OfflineSync;

use JsonException;
use LaraTribe\OfflineSync\Exceptions\InvalidOperationException;

/**
 * Validates what a developer passes to enqueue() and builds the one payload
 * both native engines accept.
 */
final class OperationNormalizer
{
    private const KEYS = [
        'url', 'method', 'data', 'headers', 'files', 'depends_on', 'unique_key',
        'idempotency_key', 'priority', 'max_attempts', 'unmetered_only',
    ];

    private const METHODS = ['GET', 'POST', 'PUT', 'PATCH', 'DELETE'];

    /** Set by the engine or the HTTP client. */
    private const RESERVED_HEADERS = ['content-length', 'host', 'connection', 'transfer-encoding'];

    /** @param array<string, mixed> $config */
    public function __construct(private readonly array $config) {}

    /**
     * @param  array<string, mixed>  $operation
     * @return array<string, mixed>
     */
    public function normalize(array $operation): array
    {
        if ($unknown = array_diff(array_keys($operation), self::KEYS)) {
            throw self::invalid('Unknown operation key(s): '.implode(', ', $unknown).'.');
        }

        $method = strtoupper((string) ($operation['method'] ?? 'POST'));

        if (! in_array($method, self::METHODS, true)) {
            throw self::invalid("Unsupported method [{$method}].");
        }

        $data = $operation['data'] ?? null;

        if ($data !== null && ! is_array($data)) {
            throw self::invalid('The operation data must be an array.');
        }

        $url = self::url((string) ($operation['url'] ?? ''), $this->config['base_url'] ?? null, (bool) ($this->config['allow_insecure'] ?? false));
        $headers = self::headers((array) ($operation['headers'] ?? []));
        $files = $this->files((array) ($operation['files'] ?? []));

        if ($files !== [] && ! in_array($method, ['POST', 'PUT', 'PATCH'], true)) {
            throw self::invalid("Files cannot be sent with {$method}.");
        }

        if (count($files) > 1 && in_array('tus', array_column($files, 'protocol'), true)) {
            throw self::invalid('A resumable upload carries exactly one file.');
        }

        $payload = ['method' => $method, 'headers' => (object) $headers, 'files' => $files];

        if ($files !== []) {
            $payload['fields'] = (object) self::fields($data ?? []);
        } elseif ($method === 'GET' && $data) {
            // Anything after a # is never sent to the server.
            $url = explode('#', $url, 2)[0];
            $url .= (str_contains($url, '?') ? '&' : '?').http_build_query($data);
        } elseif ($data !== null) {
            $payload['body'] = self::json($data);
        }

        $payload['url'] = $url;
        $payload['depends_on'] = array_values(array_unique(array_map(
            fn ($dependency) => $dependency instanceof Data\Operation ? $dependency->id : (string) $dependency,
            is_array($operation['depends_on'] ?? []) ? $operation['depends_on'] ?? [] : [$operation['depends_on']],
        )));

        foreach (['unique_key', 'idempotency_key'] as $key) {
            if (isset($operation[$key])) {
                $value = (string) $operation[$key];

                if ($value === '' || strlen($value) > 255 || preg_match('/[^\x21-\x7E]/', $value)) {
                    throw self::invalid("The {$key} must be 1 to 255 printable ASCII characters without spaces.");
                }

                $payload[$key] = $value;
            }
        }

        $payload['priority'] = max(-1000, min(1000, (int) ($operation['priority'] ?? 0)));

        if (isset($operation['max_attempts'])) {
            $payload['max_attempts'] = max(1, min(100, (int) $operation['max_attempts']));
        }

        if (isset($operation['unmetered_only'])) {
            $payload['unmetered_only'] = (bool) $operation['unmetered_only'];
        }

        return $payload;
    }

    /** @param array<string, mixed> $data */
    public static function json(array $data): string
    {
        try {
            // An empty array is an empty form, so it is sent as an object.
            return json_encode($data === [] ? (object) [] : $data, JSON_THROW_ON_ERROR | JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_PRESERVE_ZERO_FRACTION);
        } catch (JsonException $e) {
            throw self::invalid('The operation data cannot be encoded as JSON: '.$e->getMessage());
        }
    }

    /**
     * @param  array<array-key, mixed>  $headers
     * @return array<string, string>
     */
    public static function headers(array $headers): array
    {
        $clean = [];

        foreach ($headers as $name => $value) {
            if (! is_string($name) || ! preg_match("/^[A-Za-z0-9!#$%&'*+.^_`|~-]+$/", $name)) {
                throw self::invalid("Invalid header name [{$name}].");
            }

            if (in_array(strtolower($name), self::RESERVED_HEADERS, true)) {
                throw self::invalid("The {$name} header is set automatically.");
            }

            if (! is_scalar($value) || preg_match('/[^\x20-\x7E\t]/', (string) $value)) {
                throw self::invalid("The value of header [{$name}] must be printable ASCII.");
            }

            $clean[$name] = (string) $value;
        }

        return $clean;
    }

    public static function url(string $url, ?string $base, bool $allowInsecure): string
    {
        if ($url === '') {
            throw self::invalid('The operation needs a url.');
        }

        if (! preg_match('#^[a-z][a-z0-9+.-]*:#i', $url)) {
            if (! $base) {
                throw self::invalid('Relative URLs need offline-sync.base_url (OFFLINE_SYNC_BASE_URL).');
            }

            $url = rtrim($base, '/').'/'.ltrim($url, '/');
        }

        $parts = parse_url($url);
        $scheme = strtolower($parts['scheme'] ?? '');

        if (! $parts || empty($parts['host']) || ! in_array($scheme, ['http', 'https'], true) || preg_match('/[\s\x00-\x1F]/', $url)) {
            throw self::invalid('The url is not a valid http(s) URL.');
        }

        if (isset($parts['user']) || isset($parts['pass'])) {
            throw self::invalid('Credentials in the url are not allowed. Use useAccount() or a header.');
        }

        if ($scheme === 'http' && ! $allowInsecure) {
            throw self::invalid('Plain http is refused. Use https, or set offline-sync.allow_insecure for local development.');
        }

        return $url;
    }

    /** scheme://host:port, lower-cased, always with a port. */
    public static function origin(string $url): ?string
    {
        $parts = parse_url($url);

        if (! $parts || empty($parts['host']) || empty($parts['scheme'])) {
            return null;
        }

        $scheme = strtolower($parts['scheme']);

        return $scheme.'://'.strtolower($parts['host']).':'.($parts['port'] ?? ($scheme === 'https' ? 443 : 80));
    }

    /**
     * @param  array<array-key, mixed>  $files  name => path, or name => [path, filename, mime, copy, resumable, endpoint metadata]
     * @return list<array<string, mixed>>
     */
    private function files(array $files): array
    {
        $clean = [];

        foreach ($files as $name => $file) {
            $file = is_string($file) ? ['path' => $file] : $file;

            if (! is_string($name) || ! is_array($file) || ! is_string($file['path'] ?? null) || $file['path'] === '') {
                throw self::invalid('Files must be given as field name => path, or field name => [path => ...].');
            }

            $filename = (string) ($file['filename'] ?? basename($file['path']));

            if (preg_match('/["\r\n\x00]/', $name.$filename)) {
                throw self::invalid('File field names and filenames must not contain quotes or line breaks.');
            }

            $mime = (string) ($file['mime'] ?? 'application/octet-stream');

            if (! preg_match('#^[\w.+-]+/[\w.+-]+$#', $mime)) {
                throw self::invalid("Invalid mime type [{$mime}].");
            }

            $clean[] = [
                'name' => $name,
                'path' => preg_replace('#^file://#', '', $file['path']),
                'filename' => $filename,
                'mime' => $mime,
                'copy' => (bool) ($file['copy'] ?? true),
                'protocol' => ($file['resumable'] ?? false) ? 'tus' : 'multipart',
            ];
        }

        return $clean;
    }

    /**
     * Flatten nested data to multipart field names: address[city].
     *
     * @param  array<array-key, mixed>  $data
     * @return array<string, string>
     */
    private static function fields(array $data, string $prefix = ''): array
    {
        $fields = [];

        foreach ($data as $key => $value) {
            $name = $prefix === '' ? (string) $key : "{$prefix}[{$key}]";

            if (preg_match('/["\r\n\x00]/', $name)) {
                throw self::invalid('Field names must not contain quotes or line breaks.');
            }

            if (is_array($value)) {
                $fields += self::fields($value, $name);
            } elseif ($value === null || is_scalar($value)) {
                $fields[$name] = is_bool($value) ? ($value ? '1' : '0') : (string) $value;
            } else {
                throw self::invalid("Field [{$name}] is not a scalar.");
            }
        }

        return $fields;
    }

    private static function invalid(string $message): InvalidOperationException
    {
        return new InvalidOperationException($message, 'INVALID_OPERATION');
    }
}
