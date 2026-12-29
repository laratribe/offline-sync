<?php

namespace LaraTribe\OfflineSync;

use Illuminate\Support\Facades\Event;
use Illuminate\Support\ServiceProvider;
use LaraTribe\OfflineSync\Events\SyncFinished;
use LaraTribe\OfflineSync\Testing\OfflineSyncMacros;
use Native\Mobile\Testing\FakeBridge;

class OfflineSyncServiceProvider extends ServiceProvider
{
    public function register(): void
    {
        $this->mergeConfigFrom(__DIR__.'/../config/offline-sync.php', 'offline-sync');

        $this->app->singleton(OfflineSync::class);
    }

    public function boot(): void
    {
        if ($this->app->runningInConsole()) {
            $this->publishes([__DIR__.'/../config/offline-sync.php' => config_path('offline-sync.php')], 'offline-sync-config');
        }

        // Native code cannot run PHP resolvers, so conflicts found while the
        // app was closed are resolved after the first run with PHP alive.
        Event::listen(function (SyncFinished $event) {
            if ($event->conflicts > 0) {
                $this->app->make(OfflineSync::class)->resolveConflicts();
            }
        });

        if ($this->app->runningUnitTests() && class_exists(FakeBridge::class)) {
            OfflineSyncMacros::register();
        }
    }
}
