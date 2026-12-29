/**
 * For apps with web views (Livewire, Inertia). PHP and native screens use the
 * OfflineSync facade instead. Every function resolves with the native data or
 * rejects with an Error that has a `code`.
 *
 * These calls skip the facade's validation and base_url: pass absolute URLs,
 * and `body` as a JSON string. The native engine validates again.
 */
async function call(name, params = {}) {
    const response = await fetch('/_native/api/call', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
        body: JSON.stringify({ method: `OfflineSync.${name}`, params }),
    });
    const result = await response.json().catch(() => ({}));
    const answer = result.ok === true ? result : result.data ?? result;

    if (answer.ok !== true) {
        throw Object.assign(new Error(answer.message ?? result.message ?? 'Offline sync failed.'), {
            code: answer.code ?? result.code ?? 'UNKNOWN_ERROR',
        });
    }

    return answer.data;
}

export const configure = (settings) => call('Configure', settings);
export const setAccount = (params) => call('SetAccount', params);
export const clearAccount = (params) => call('ClearAccount', params);
export const enqueue = (operation) => call('Enqueue', operation);
export const sync = () => call('Sync');
export const pause = () => call('Pause');
export const resume = () => call('Resume');
export const cancel = (id) => call('Cancel', { id });
export const retry = (id) => call('Retry', id ? { id } : {});
export const resolve = (params) => call('Resolve', params);
export const list = (params) => call('List', params);
export const find = (id) => call('Find', { id });
export const status = () => call('Status');
export const purge = () => call('Purge');

export default {
    configure, setAccount, clearAccount, enqueue, sync, pause, resume, cancel, retry, resolve, list, find, status, purge,
};
