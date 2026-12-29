// Run with: node --test tests/js/*.mjs
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const source = readFileSync(new URL('../../resources/js/offline-sync.js', import.meta.url), 'utf8');
const sync = await import(`data:text/javascript,${encodeURIComponent(source)}`);

/** Answers as NativePHP's NativeCallController does. */
function answer(status, body) {
    const calls = [];
    globalThis.fetch = async (url, options) => {
        calls.push({ url, ...JSON.parse(options.body) });
        return new Response(typeof body === 'string' ? body : JSON.stringify(body), { status });
    };
    return calls;
}

test('resolves with the native data', async () => {
    const calls = answer(200, { status: 'success', data: { ok: true, data: { id: 'a', status: 'pending' } } });
    assert.deepEqual(await sync.find('a'), { id: 'a', status: 'pending' });
    assert.deepEqual(calls, [{ url: '/_native/api/call', method: 'OfflineSync.Find', params: { id: 'a' } }]);
});

test('rejects with the native code and message', async () => {
    answer(400, { status: 'error', code: 'NOT_FOUND', message: 'Operation a does not exist.', data: [] });
    await assert.rejects(sync.find('a'), { code: 'NOT_FOUND', message: 'Operation a does not exist.' });
});

test('rejects when the answer is not from the bridge', async () => {
    answer(500, '<html>');
    await assert.rejects(sync.status(), { code: 'UNKNOWN_ERROR' });
});

test('every export calls a function that nativephp.json declares', async () => {
    const manifest = JSON.parse(readFileSync(new URL('../../nativephp.json', import.meta.url), 'utf8'));
    const calls = answer(200, { status: 'success', data: { ok: true, data: {} } });
    for (const run of Object.values(sync.default)) await run({});
    assert.deepEqual(calls.map((call) => call.method).sort(), manifest.bridge_functions.map((each) => each.name).sort());
});
