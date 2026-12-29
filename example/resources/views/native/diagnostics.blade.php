<native:top-bar title="Diagnostics" />

<native:column class="w-full h-full bg-theme-background">
    @if ($error !== '')
        <native:text class="px-4 py-2">{{ $error }}</native:text>
    @endif

    <native:list class="w-full flex-1" separator>
        @foreach ($checks as $name => $passed)
            <native:list-item native:key="check-{{ $name }}" :headline="$name"
                :supporting="$passed === null ? 'waiting' : ($passed ? 'PASS' : 'FAIL')" />
        @endforeach
    </native:list>
</native:column>
