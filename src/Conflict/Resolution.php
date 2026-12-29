<?php

namespace LaraTribe\OfflineSync\Conflict;

final readonly class Resolution
{
    /**
     * @param  array<string, mixed>|null  $data
     * @param  array<string, string>  $headers
     */
    private function __construct(
        public string $action,
        public ?array $data = null,
        public array $headers = [],
    ) {}

    /** Accept the server's version and drop the local change. */
    public static function serverWins(): self
    {
        return new self('discard');
    }

    /**
     * Send the same change again. If-Match and similar preconditions are
     * removed; pass $headers to tell your server to overwrite.
     *
     * @param  array<string, string>  $headers
     */
    public static function clientWins(array $headers = []): self
    {
        return new self('resend', null, $headers);
    }

    /**
     * Send $data instead.
     *
     * @param  array<string, mixed>  $data
     * @param  array<string, string>  $headers
     */
    public static function merge(array $data, array $headers = []): self
    {
        return new self('resend', $data, $headers);
    }
}
