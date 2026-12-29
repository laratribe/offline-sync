<?php

/**
 * A deliberately difficult API for the sample app. Development only.
 *
 *     PHP_CLI_SERVER_WORKERS=4 php -S 127.0.0.1:8099 server.php
 */
$directory = sys_get_temp_dir().'/offline-sync-server';
@mkdir($directory);
$path = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
$key = preg_replace('/[^\w-]/', '', $_SERVER['HTTP_IDEMPOTENCY_KEY'] ?? '');
error_log("{$_SERVER['REQUEST_METHOD']} {$path} key={$key} auth=".(isset($_SERVER['HTTP_AUTHORIZATION']) ? 'yes' : 'no'));

function answer(int $status, array $data = [], array $headers = []): never
{
    http_response_code($status);
    foreach ($headers as $name => $value) {
        header("{$name}: {$value}");
    }
    header('Content-Type: application/json');
    exit($status === 204 ? '' : json_encode($data));
}

/** How often this key was seen before. */
$seen = function () use ($directory, $key): int {
    $file = "{$directory}/{$key}";
    $count = is_file($file) ? (int) file_get_contents($file) : 0;
    file_put_contents($file, $count + 1);

    return $count;
};

if (preg_match('#^/api/tus/(\w+)$#', $path, $match)) {
    $file = "{$directory}/tus-{$match[1]}";
    $meta = json_decode(file_get_contents("{$file}.json"), true);
    $offset = is_file($file) ? filesize($file) : 0;

    if ($_SERVER['REQUEST_METHOD'] === 'HEAD') {
        answer(200, [], ['Upload-Offset' => $offset]);
    }
    if ((int) $_SERVER['HTTP_UPLOAD_OFFSET'] !== $offset) {
        answer(409);
    }
    file_put_contents($file, file_get_contents('php://input'), FILE_APPEND);
    clearstatcache();
    $done = filesize($file) >= $meta['length'];
    answer($done && hash_file('sha256', $file) !== $meta['sha'] ? 422 : 204, [], ['Upload-Offset' => filesize($file)]);
}

match ($path) {
    '/api/lost-answer' => $seen() === 0
        // Processed, but the client has given up before it hears about it.
        ? sleep(6)
        : answer(200, ['stored' => 1]),
    '/api/flaky' => $seen() === 0 ? answer(429, [], ['Retry-After' => 2]) : answer(200, ['ok' => true]),
    '/api/invalid' => answer(422, ['errors' => ['name' => ['Required.']]]),
    '/api/conflict' => json_decode(file_get_contents('php://input'), true)['v'] < 3
        ? answer(409, ['version' => 2])
        : answer(200, ['ok' => true]),
    '/api/photos' => answer(201, ['ok' => hash_file('sha256', $_FILES['photo']['tmp_name']) === $_POST['sha']]),
    '/api/tus' => (function () use ($directory) {
        $meta = [];
        foreach (explode(',', $_SERVER['HTTP_UPLOAD_METADATA']) as $pair) {
            [$name, $value] = explode(' ', $pair);
            $meta[$name] = base64_decode($value);
        }
        $id = bin2hex(random_bytes(8));
        file_put_contents("{$directory}/tus-{$id}.json", json_encode(['length' => (int) $_SERVER['HTTP_UPLOAD_LENGTH'], 'sha' => $meta['sha']]));
        answer(201, [], ['Location' => "/api/tus/{$id}"]);
    })(),
    default => answer(isset($_SERVER['HTTP_AUTHORIZATION']) ? 201 : 401, ['ok' => true]),
};
