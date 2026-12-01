# Security policy

Clasp stores very personal conversations, so security reports are taken seriously and handled first.

## Reporting a vulnerability

Please report it privately, not in a public issue:

1. Open the repository's **Security** tab.
2. Choose **Report a vulnerability** and describe what you found.

Include the affected file or endpoint, the steps to reproduce it, and what an attacker gains. Never include real session text, a real vault file, a password or an API key. A vault made for the report with made-up content is fine.

You can expect a first reply within a week. Once a fix is released, the report is published as a security advisory, with credit to you unless you prefer otherwise.

## Supported versions

Only the latest release and the `main` branch receive security fixes.

## Scope

The README's section "Security and privacy" describes what Clasp protects and what it does not. Reports about the listed limits (malware on the same user account, browser extensions that read pages, weak passwords) are known and not treated as vulnerabilities. Anything that weakens the listed protections is in scope, for example:

- reading or changing the vault, the name list or the settings without the access token
- a website reaching the local server from the browser
- plaintext, a password or the encryption key being written to disk or sent to the server
- an API key being sent anywhere except its own provider
- model output or vault content executing as script in the page
