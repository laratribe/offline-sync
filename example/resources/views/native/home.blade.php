<native:top-bar title="Offline Sync" />

<native:column class="w-full h-full bg-theme-background">
    <native:text class="px-4 py-2">
        {{ $status->connected ? 'Online ('.$status->connectionType.')' : 'Offline' }}{{ $status->paused ? ', paused' : '' }}
        - {{ $status->pending + $status->syncing }} waiting, {{ $status->completed }} done, {{ $status->failed }} failed
    </native:text>

    <native:row class="w-full items-center gap-2 px-4 py-2">
        <native:outlined-text-input class="flex-1" placeholder="Student name" native:model.debounce.300ms="name" @submit="save" />
        <native:button @press="save">Add</native:button>
    </native:row>

    <native:row class="w-full gap-2 px-4 py-2">
        <native:button @press="sync">Sync</native:button>
        <native:button @press="togglePause">{{ $status->paused ? 'Resume' : 'Pause' }}</native:button>
        <native:button @press="retry">Retry failed</native:button>
        <native:button @navigate='/diagnostics'>Test</native:button>
    </native:row>

    <native:list class="w-full flex-1" separator>
        @foreach ($operations as $operation)
            <native:list-item native:key="op-{{ $operation->id }}"
                :headline="$operation->data()['name'] ?? $operation->method.' '.$operation->url"
                :supporting="$operation->status->value.($operation->errorCode ? ' ('.$operation->errorCode.')' : '')" />
        @endforeach
    </native:list>
</native:column>
