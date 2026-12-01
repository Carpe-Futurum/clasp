# Contributing

Thanks for wanting to help. Everyone taking part is expected to follow the [code of conduct](CODE_OF_CONDUCT.md).

Clasp is deliberately small: two files, no build step, and no dependencies in the page. Changes that keep it that way are the easiest to accept.

## Before you start

- For a bug, open an issue with the steps to reproduce it.
- For a feature, open an issue first so we can agree on the direction before you write code.
- For a security problem, do not open an issue. Follow [SECURITY.md](SECURITY.md).

Never paste real session text, a real vault file, a password or an API key into an issue or pull request. Reproduce the problem with made-up content.

## Running it

```bash
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
.venv/bin/python server.py --open --vault-dir /tmp/clasp-dev
```

Use a separate `--vault-dir` for development, so you never test against your own sessions.

## Tests

```bash
python -m unittest discover -s tests -v
node tests/test_page.mjs
```

Both must pass. They use only the standard library, and CI runs them on Linux, macOS and Windows. Add a test for any change to `server.py`, the name filter, the token estimate or the markdown rendering.

## Ground rules

- **The server never stores plaintext**, and the password and the encryption key never leave the browser. Changes that break either are not accepted.
- **Everything shown in the page is escaped.** Model output and vault content must go through `escapeHtml` or `formatMarkdown` before they reach `innerHTML`.
- **Anything sent to an external provider goes through the name filter** in `chatStream`.
- **No new dependencies in `index.html`,** and none in `server.py` beyond the optional Anthropic SDK.
- **Existing vaults must keep opening.** If you change the vault format or a setting, migrate old vaults in `enterApp` and say so in the pull request.
- Keep interface text and comments in English, and keep comments about why, not what.

## Pull requests

Keep each pull request to one change, describe how you tested it, and note anything a user would see differently.
