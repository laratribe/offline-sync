# Contributing

The Kotlin and Swift engines are meant to behave identically. A change to one needs the same change, and the same test, in the other. Retry decisions are checked against `tests/Fixtures/policy-vectors.json` on both.

## Tests

```bash
composer install && composer test            # PHP API
cd tests/android && ./gradlew testDebugUnitTest          # Kotlin on Robolectric
cd tests/android && ./gradlew connectedDebugAndroidTest  # Kotlin on a device or emulator
cd tests/ios && swift test                   # Swift, on macOS
node --test tests/js/*.mjs                   # JavaScript helper
```

One device test needs mobile data only and is skipped otherwise. Run `adb shell svc wifi disable` first, and enable Wi-Fi again afterwards.

Gradle needs JDK 17 or 21. These suites cover the queue and engine, not `SyncEngine.swift` and `UploadSession.swift`, which only the example app builds.

## Example app

```bash
cd example
cp .env.example .env && composer install && php artisan key:generate && touch database/database.sqlite
php artisan native:install both
PHP_CLI_SERVER_WORKERS=4 php -S 127.0.0.1:8099 server.php   # in another terminal
```

iOS simulator:

```bash
php artisan native:run ios --start-url=/diagnostics
```

Android emulator or device (USB), which needs plain http allowed in the debug build:

```bash
mkdir -p nativephp/android/app/src/debug/res/xml
cp android-network-security-config.xml nativephp/android/app/src/debug/res/xml/network_security_config.xml
adb reverse tcp:8099 tcp:8099
php artisan native:run android --start-url=/diagnostics
```

`--start-url=/lifecycle` queues four operations under a fixed account. Use it to check what survives closing the app, airplane mode or a reboot: stop `server.php`, open the app, end it, start the server and compare the idempotency keys it logs. Record results in [docs/verification.md](docs/verification.md).

After changing the plugin, run `composer reinstall laratribe/offline-sync` in `example` before building again.

## Releasing

Change `version` in `composer.json`, the heading in `CHANGELOG.md`, and the version in `README.md` and `docs/verification.md`. The git tag must be the same version (`v1.0.0`), or Packagist skips it.

After a version change, delete `example/vendor/laratribe` and run `composer update laratribe/offline-sync` in `example`. Composer refuses to upgrade it in place, because the example sits inside the package.
