<?php

use LaraTribe\OfflineSync\Data\Operation;
use LaraTribe\OfflineSync\Data\OperationStatus;
use LaraTribe\OfflineSync\Exceptions\InvalidOperationException;
use LaraTribe\OfflineSync\Facades\OfflineSync;

/** What the native side received. */
function sent(string $function = 'Enqueue'): array
{
    $calls = test()->bridge->callsTo("OfflineSync.{$function}");

    return end($calls)['params'];
}

it('queues the documented example', function () {
    $operation = OfflineSync::enqueue([
        'url' => '/api/students',
        'method' => 'POST',
        'data' => ['name' => 'Rahul', 'class' => '10th'],
    ]);

    expect($operation)->toBeInstanceOf(Operation::class)
        ->and($operation->status)->toBe(OperationStatus::Pending)
        ->and(sent())->toMatchArray([
            'url' => 'https://api.test/v1/api/students',
            'method' => 'POST',
            'body' => '{"name":"Rahul","class":"10th"}',
        ]);

    $this->bridge->assertCallOrder(['OfflineSync.Configure', 'OfflineSync.Enqueue']);
});

it('keeps unicode and floats intact', function () {
    OfflineSync::enqueue(['url' => '/x', 'data' => ['name' => 'राहुल', 'amount' => 10.0]]);

    expect(sent()['body'])->toBe('{"name":"राहुल","amount":10.0}');
});

it('puts GET data in the query and sends no body for a plain DELETE', function () {
    OfflineSync::enqueue(['url' => '/x?a=1', 'method' => 'get', 'data' => ['b' => 2]]);
    expect(sent()['url'])->toBe('https://api.test/v1/x?a=1&b=2')->and(sent())->not->toHaveKey('body');

    OfflineSync::enqueue(['url' => '/x#top', 'method' => 'GET', 'data' => ['b' => 2]]);
    expect(sent()['url'])->toBe('https://api.test/v1/x?b=2');

    OfflineSync::enqueue(['url' => '/x', 'method' => 'DELETE']);
    expect(sent())->not->toHaveKey('body');
});

it('accepts operations and ids as dependencies', function () {
    $parent = OfflineSync::enqueue(['url' => '/x']);
    OfflineSync::enqueue(['url' => '/x', 'depends_on' => [$parent, 'other', 'other']]);
    expect(sent()['depends_on'])->toBe([$parent->id, 'other']);

    OfflineSync::enqueue(['url' => '/x', 'depends_on' => $parent]);
    expect(sent()['depends_on'])->toBe([$parent->id]);
});

it('normalizes files and flattens their fields', function () {
    OfflineSync::enqueue([
        'url' => '/x',
        'data' => ['student' => ['name' => 'Rahul', 'active' => true], 'note' => null],
        'files' => ['photo' => 'file:///data/a.jpg', 'doc' => ['path' => '/data/b', 'filename' => 'b.pdf', 'mime' => 'application/pdf', 'copy' => false]],
    ]);

    expect(sent()['fields'])->toBe(['student[name]' => 'Rahul', 'student[active]' => '1', 'note' => ''])
        ->and(sent()['files'][0])->toMatchArray(['name' => 'photo', 'path' => '/data/a.jpg', 'filename' => 'a.jpg', 'copy' => true, 'protocol' => 'multipart'])
        ->and(sent()['files'][1])->toMatchArray(['filename' => 'b.pdf', 'copy' => false]);

    OfflineSync::enqueue(['url' => '/x', 'files' => ['v' => ['path' => '/v.mp4', 'resumable' => true]]]);
    expect(sent()['files'][0]['protocol'])->toBe('tus');
});

it('rejects invalid operations before anything is stored', function (array $operation) {
    expect(fn () => OfflineSync::enqueue($operation))->toThrow(InvalidOperationException::class);
    $this->bridge->assertNothingEnqueued();
})->with([
    'no url' => [[]],
    'typo in a key' => [['url' => '/x', 'methd' => 'POST']],
    'unknown method' => [['url' => '/x', 'method' => 'TRACE']],
    'plain http' => [['url' => 'http://api.test/x']],
    'other scheme' => [['url' => 'file:///etc/passwd']],
    'javascript' => [['url' => 'javascript:alert(1)']],
    'credentials in url' => [['url' => 'https://u:p@api.test/x']],
    'data is not an array' => [['url' => '/x', 'data' => 'a=1']],
    'invalid utf-8' => [['url' => '/x', 'data' => ['a' => "\xB1\x31"]]],
    'header injection' => [['url' => '/x', 'headers' => ['X-A' => "1\r\nX-B: 2"]]],
    'header name' => [['url' => '/x', 'headers' => ['X A' => '1']]],
    'reserved header' => [['url' => '/x', 'headers' => ['Content-Length' => '1']]],
    'filename injection' => [['url' => '/x', 'files' => ['f' => ['path' => '/a', 'filename' => "a\"\r\nX: 1"]]]],
    'files with DELETE' => [['url' => '/x', 'method' => 'DELETE', 'files' => ['f' => '/a']]],
    'two resumable files' => [['url' => '/x', 'files' => ['a' => ['path' => '/a', 'resumable' => true], 'b' => '/b']]],
    'a resumable file after another' => [['url' => '/x', 'files' => ['a' => '/a', 'b' => ['path' => '/b', 'resumable' => true]]]],
    'idempotency key with line break' => [['url' => '/x', 'idempotency_key' => "a\nb"]],
]);

it('needs a base url for relative urls', function () {
    config(['offline-sync.base_url' => null]);

    expect(fn () => OfflineSync::enqueue(['url' => '/x']))->toThrow(InvalidOperationException::class, 'base_url');
});
