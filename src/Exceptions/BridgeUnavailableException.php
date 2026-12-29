<?php

namespace LaraTribe\OfflineSync\Exceptions;

/**
 * The native half of the plugin cannot be reached: not running on a device, plugin not registered, or app not rebuilt.
 */
class BridgeUnavailableException extends OfflineSyncException {}
