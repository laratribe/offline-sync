<?php

namespace App\Providers;

use Illuminate\Support\ServiceProvider;
use LaraTribe\OfflineSync\OfflineSyncServiceProvider;
use Native\Mobile\UI\NativeUIServiceProvider;

class NativeServiceProvider extends ServiceProvider
{
    /**
     * Plugins compiled into the app.
     *
     * @return array<int, class-string<ServiceProvider>>
     */
    public function plugins(): array
    {
        return [
            NativeUIServiceProvider::class,
            OfflineSyncServiceProvider::class,
        ];
    }
}
