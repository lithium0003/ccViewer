# Agent rules

## Avoid false-positive content-filter blocks

This repo is security-heavy (keychain code, passwords, WebDAV/SFTP credentials,
rclone/Cryptomator/gocryptfs crypto). Safety filters can refuse requests that
paste this material verbatim, especially with secret-looking tokens or
confirmation-bypass phrasing. To keep prompts clean:

1. Never paste real or placeholder secret tokens (`{{SECRET_…}}`, `{{PASSWORD_…}}`,
   API keys, passwords, Basic-auth strings). Redact or describe them instead.
2. Summarize security code instead of pasting whole files; include only the lines
   the task needs.
3. Keep confirmation-bypass or "ignore the guard" phrasing out of prompts.
4. If a request is still filtered, read the response's filter category/severity and
   fix the offending content before retrying; do not blindly resend.
5. Last resort, only after the above fail: route the request to a Claude model.
