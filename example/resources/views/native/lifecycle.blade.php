<native:top-bar title="Lifecycle" />

<native:column class="w-full h-full bg-theme-background">
    <native:text class="px-4 py-2">{{ $status->connected ? 'Online' : 'Offline' }}</native:text>
    <native:text class="px-4 py-2">Pending: {{ $status->pending }}, sending: {{ $status->syncing }}</native:text>
    <native:text class="px-4 py-2">Completed: {{ $status->completed }}, failed: {{ $status->failed }}</native:text>
</native:column>
