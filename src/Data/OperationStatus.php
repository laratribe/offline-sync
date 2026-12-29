<?php

namespace LaraTribe\OfflineSync\Data;

enum OperationStatus: string
{
    /** Waiting for a connection, a dependency, or its next retry. */
    case Pending = 'pending';

    /** Being sent right now. */
    case Syncing = 'syncing';

    case Completed = 'completed';

    /** Rejected by the server or out of attempts. Needs retry(). */
    case Failed = 'failed';

    /** The server answered 409 or 412. Needs resolve(). */
    case Conflict = 'conflict';

    case Cancelled = 'cancelled';
}
