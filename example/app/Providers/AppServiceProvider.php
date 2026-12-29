<?php

namespace App\Providers;

use Illuminate\Support\ServiceProvider;

class AppServiceProvider extends ServiceProvider
{
    public function register(): void
    {
        // Lets iOS talk to the plain-http test server on this machine.
        // Development only: a real app uses https and needs none of this.
        config(['nativephp.permissions.NSAppTransportSecurity' => ['NSAllowsLocalNetworking' => true]]);
    }
}
