<?php

namespace App\NativeComponents;

use Illuminate\Support\Facades\Log;
use Illuminate\View\View;
use LaraTribe\OfflineSync\Conflict\Resolution;
use LaraTribe\OfflineSync\Data\Operation;
use LaraTribe\OfflineSync\Data\OperationStatus as Status;
use LaraTribe\OfflineSync\Events\SyncFinished;
use LaraTribe\OfflineSync\Exceptions\FileException;
use LaraTribe\OfflineSync\Exceptions\InvalidOperationException;
use LaraTribe\OfflineSync\Facades\OfflineSync;
use Native\Mobile\Attributes\On;
use Native\Mobile\Attributes\Poll;
use Native\Mobile\Edge\NativeComponent;
use Throwable;

/**
 * Drives the real engine against server.php and shows PASS or FAIL per check.
 * Results are also written to the log, for automated runs.
 */
class Diagnostics extends NativeComponent
{
    /** @var array<string, bool|null> null while waiting */
    public array $checks = [];

    /** @var array<string, string> */
    public array $ids = [];

    public string $error = '';

    public int $finished = 0;

    public int $ticks = 0;

    public function mount(): void
    {
        try {
            $this->start();
        } catch (Throwable $e) {
            $this->error = class_basename($e).': '.$e->getMessage();
            Log::info('OFFLINE-SYNC-DIAGNOSTICS ERROR '.$this->error);
        }
    }

    private function start(): void
    {
        $run = uniqid();
        OfflineSync::configure(['retry.base_delay_seconds' => 1, 'retry.jitter' => 0, 'timeout_seconds' => 3]);
        OfflineSync::useAccount('diagnostics-'.$run, 'token-'.$run);

        $this->check('native engine available', OfflineSync::available());

        $student = OfflineSync::enqueue(['url' => '/api/students', 'data' => ['name' => 'राहुल', 'class' => '10th'], 'unique_key' => "s-{$run}"]);
        $this->check('duplicate detected', OfflineSync::enqueue(['url' => '/api/students', 'unique_key' => "s-{$run}"])->id === $student->id);
        $this->check('unicode survives', $student->data()['name'] === 'राहुल');

        $file = storage_path("app/diagnostics-{$run}.bin");
        @mkdir(dirname($file), recursive: true);
        file_put_contents($file, random_bytes(300_000));

        $this->ids = [
            'request' => $student->id,
            'dependent' => OfflineSync::enqueue(['url' => '/api/grades', 'depends_on' => $student, 'data' => ['grade' => 'A']])->id,
            'lost answer' => OfflineSync::enqueue(['url' => '/api/lost-answer'])->id,
            'rate limit' => OfflineSync::enqueue(['url' => '/api/flaky'])->id,
            'rejected' => OfflineSync::enqueue(['url' => '/api/invalid'])->id,
            'conflict' => OfflineSync::enqueue(['url' => '/api/conflict', 'data' => ['v' => 1]])->id,
            'upload' => OfflineSync::enqueue(['url' => '/api/photos', 'data' => ['sha' => hash_file('sha256', $file)], 'files' => ['photo' => $file]])->id,
            'resumable upload' => OfflineSync::enqueue(['url' => '/api/tus', 'data' => ['sha' => hash_file('sha256', $file)], 'files' => ['photo' => ['path' => $file, 'resumable' => true]]])->id,
        ];
        unlink($file); // The queue keeps its own copy.

        $this->check('missing file refused', $this->throws(FileException::class, fn () => OfflineSync::enqueue(['url' => '/x', 'files' => ['f' => '/nope']])));
        $this->check('native validation', $this->throws(InvalidOperationException::class, fn () => OfflineSync::enqueue(['url' => '/x', 'depends_on' => 'nope'])));

        foreach (array_keys($this->ids) as $name) {
            $this->checks[$name] = null;
        }
        $this->checks['event reached PHP'] = null;
        OfflineSync::sync();
    }

    #[On(SyncFinished::class)]
    public function syncFinished(): void
    {
        $this->check('event reached PHP', true);
        $this->refresh();
    }

    #[Poll(1000)]
    public function refresh(): void
    {
        if ($this->error !== '' || ! in_array(null, $this->checks, true)) {
            return;
        }

        foreach ($this->ids as $name => $id) {
            if ($this->checks[$name] === null) {
                $this->evaluate($name, OfflineSync::find($id));
            }
        }

        if (++$this->ticks > 90) {
            $this->checks = array_map(fn (?bool $passed) => $passed ?? false, $this->checks);
        }

        if (! in_array(null, $this->checks, true)) {
            foreach ($this->checks as $name => $passed) {
                Log::info('OFFLINE-SYNC-DIAGNOSTICS '.($passed ? 'PASS ' : 'FAIL ').$name);
            }
            Log::info('OFFLINE-SYNC-DIAGNOSTICS DONE '.OfflineSync::status()->platform);
        }
    }

    private function evaluate(string $name, ?Operation $operation): void
    {
        if ($operation === null || $operation->status === Status::Pending || $operation->status === Status::Syncing) {
            return;
        }

        if ($name === 'conflict' && $operation->status === Status::Conflict) {
            OfflineSync::resolve($operation->id, Resolution::merge(['v' => $operation->response()['version'] + 1]));

            return;
        }

        $this->check($name, match ($name) {
            'rejected' => $operation->status === Status::Failed && $operation->errorCode === 'HTTP_422',
            // The server saw the request twice but stored it once.
            'lost answer' => $operation->status === Status::Completed && $operation->response()['stored'] === 1 && $operation->attempts === 2,
            default => $operation->status === Status::Completed && ($operation->response()['ok'] ?? true) === true,
        });
    }

    private function check(string $name, bool $passed): void
    {
        $this->checks[$name] = $passed;
    }

    private function throws(string $class, callable $call): bool
    {
        try {
            $call();
        } catch (Throwable $e) {
            return $e instanceof $class;
        }

        return false;
    }

    public function render(): View
    {
        return view('native.diagnostics');
    }
}
