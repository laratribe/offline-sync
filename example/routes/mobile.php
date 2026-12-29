<?php

use App\NativeComponents\Diagnostics;
use App\NativeComponents\Home;
use App\NativeComponents\Lifecycle;
use Illuminate\Support\Facades\Route;

Route::native('/', Home::class);
Route::native('/diagnostics', Diagnostics::class);
Route::native('/lifecycle', Lifecycle::class);
