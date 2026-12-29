# Security

Please report vulnerabilities privately through GitHub's "Report a vulnerability" on this repository, not in a public issue.

## What is protected

- URLs, headers, bodies, answers, upload addresses and tokens are encrypted with AES-256-GCM. Each value is bound to its row.
- The key is created in the Android Keystore, or stored in the iOS Keychain for this device only, readable after the first unlock.
- The queue is excluded from device backups.
- A token is stored with the origin of `base_url` and attached to requests for that origin only. Redirects are not followed, except by iOS background uploads (see [platform behaviour](docs/platform-behaviour.md)).
- Plain http is refused unless `allow_insecure` is on.
- Operations are only visible to, and sent for, the account that queued them.
- Release logs contain error codes, never URLs, data or tokens.

## What is not

- Method, server origin, status, error text, unique keys, idempotency keys, account ids and times are stored unencrypted. Do not put personal data in keys or account ids.
- Copies of files waiting to be uploaded are protected by the app sandbox and the device's own encryption only.
- In **debug** builds, NativePHP itself logs the parameters of every bridge call on iOS, including tokens passed to `useAccount()`.
- **Any page shown in the app's web view can call bridge functions**, including this plugin's. NativePHP offers no way to limit that per plugin. Do not show untrusted pages in the main web view.
- A rooted or jailbroken device can defeat all of this.
