<?php

namespace LaraTribe\OfflineSync\Data;

use Carbon\CarbonImmutable;
use LaraTribe\OfflineSync\Exceptions\InvalidNativeResponseException;

/**
 * A snapshot of one queued operation.
 */
final readonly class Operation
{
    /**
     * @param  array<string, string>  $headers
     * @param  list<array{name: string, filename: string, mime: string, size: int}>  $files
     * @param  list<string>  $dependsOn  operations that must complete first
     */
    public function __construct(
        public string $id,
        public int $sequence,
        public OperationStatus $status,
        public string $method,
        public string $url,
        public ?string $body,
        public array $headers,
        public array $files,
        public array $dependsOn,
        public string $idempotencyKey,
        public ?string $uniqueKey,
        public int $priority,
        public int $attempts,
        public int $maxAttempts,
        public int $conflicts,
        public ?string $errorCode,
        public ?string $errorMessage,
        public ?int $responseStatus,
        public ?string $responseBody,
        public int $bytesSent,
        public int $bytesTotal,
        public CarbonImmutable $createdAt,
        public ?CarbonImmutable $nextAttemptAt,
        public ?CarbonImmutable $completedAt,
        public bool $deduplicated,
    ) {}

    /** @param array<string, mixed> $data */
    public static function fromNative(array $data): self
    {
        $status = OperationStatus::tryFrom((string) ($data['status'] ?? ''));

        if (! is_string($data['id'] ?? null) || $status === null) {
            throw new InvalidNativeResponseException('The native engine returned a malformed operation.', 'INVALID_RESPONSE');
        }

        $time = fn (string $key) => empty($data[$key]) ? null : CarbonImmutable::createFromTimestampMs((int) $data[$key]);

        return new self(
            id: $data['id'],
            sequence: (int) ($data['sequence'] ?? 0),
            status: $status,
            method: (string) ($data['method'] ?? ''),
            url: (string) ($data['url'] ?? ''),
            body: $data['body'] ?? null,
            headers: (array) ($data['headers'] ?? []),
            files: array_values((array) ($data['files'] ?? [])),
            dependsOn: array_values((array) ($data['depends_on'] ?? [])),
            idempotencyKey: (string) ($data['idempotency_key'] ?? ''),
            uniqueKey: $data['unique_key'] ?? null,
            priority: (int) ($data['priority'] ?? 0),
            attempts: (int) ($data['attempts'] ?? 0),
            maxAttempts: (int) ($data['max_attempts'] ?? 0),
            conflicts: (int) ($data['conflicts'] ?? 0),
            errorCode: $data['error_code'] ?? null,
            errorMessage: $data['error_message'] ?? null,
            responseStatus: isset($data['response_status']) ? (int) $data['response_status'] : null,
            responseBody: $data['response_body'] ?? null,
            bytesSent: (int) ($data['bytes_sent'] ?? 0),
            bytesTotal: (int) ($data['bytes_total'] ?? 0),
            createdAt: $time('created_at') ?? CarbonImmutable::createFromTimestampMs(0),
            nextAttemptAt: $time('next_attempt_at'),
            completedAt: $time('completed_at'),
            deduplicated: (bool) ($data['deduplicated'] ?? false),
        );
    }

    /** The request data, when it was queued as JSON. */
    public function data(): mixed
    {
        return $this->body === null ? null : json_decode($this->body, true);
    }

    /** The server's last answer, when it was JSON. */
    public function response(): mixed
    {
        return $this->responseBody === null ? null : json_decode($this->responseBody, true);
    }
}
