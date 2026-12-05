# Clasp

[![tests](https://github.com/Carpe-Futurum/clasp/actions/workflows/tests.yml/badge.svg)](https://github.com/Carpe-Futurum/clasp/actions/workflows/tests.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**A private, encrypted AI that listens, and remembers you between sessions.**

[![Download for Mac](https://img.shields.io/github/v/release/Carpe-Futurum/clasp?label=Download%20for%20Mac&logo=apple&style=for-the-badge&color=6b3a5b)](https://github.com/Carpe-Futurum/clasp/releases/latest)

macOS 14 or later, signed and notarized, no Python needed ([more on the Mac app](#the-mac-app)). On Linux or Windows, [run it from source](#getting-started).

![A Clasp session: Clasp looks up an earlier session, then answers](docs/demo.gif)

Clasp is a small self-hosted web app for ongoing, reflective conversations with a language model, drawing on what talk therapy has learned. Each session is dated. When a session ends, Clasp writes a session note and adds what it learned to a case file, and it reads both at the start of the next session. Everything is kept in one file on your own computer, encrypted in your browser with your password. The server stores only ciphertext.

Bring your own model: Anthropic Claude, any OpenAI-compatible API (OpenAI, OpenRouter, Mistral, Groq, DeepSeek, Gemini, LM Studio, vLLM and others), or a local model through [Ollama](https://ollama.com). With a local Ollama model, nothing leaves your computer at all.

> [!IMPORTANT]
> Clasp is a journal app, not a therapist and not a medical device. It lets an AI model of your choice talk things through with you; that model is not a person or a licensed professional, it can be wrong, and it is told never to present itself as a therapist. If you are in crisis, contact a local crisis line or emergency services.

The conversations in the screenshots are made up.

## Features

- **Memory that builds up.** Key facts, session notes, a case file and the previous session's transcript give each new session real continuity.
- **Key facts it never loses.** The few things that matter most (someone central in your life, a loss, a big decision, something you ask it to remember) go on a short list that is in front of Clasp in every session. Clasp adds to it as they come up, with a line in the chat and an Undo button, and after each session; no model ever rewrites it. You can add, change and delete them under Notes.
- **It talks the way you ask.** Say "shorter replies", "tell me what you think instead of asking" or "answer in Dutch" and Clasp saves it under **How Clasp talks with you** (a line in the chat, with Undo) and follows it in every session after. These come straight after Clasp's own instructions and override its default style, never its safety instructions. The notes after a session pick up any it missed; you can add, change and delete them under Notes.
- **A journal too.** Write an entry on your own, typed or spoken, without a conversation: Clasp does not answer it. Entries written since the last session are in front of it, word for word, in the next session, and what they tell it goes into its case file afterwards; it finds any older entry when it searches, and **Talk about this** (under Notes) starts a session from one. Sessions and entries are listed together under Notes; a draft is kept in the vault while you write.
- **It prepares for each session.** Before it greets you, Clasp rereads the case file, its notes and the last transcript, may reread an older session, and writes a short private preparation: where things stood, open threads, what to check in on. That is one extra model call per session; each message after that carries only the short preparation, which stays the same all session so Claude's prompt cache covers it. You can read it under **Notes**.
- **Honest about its memory.** Clasp gets a log of the look-ups it actually ran in this session and is told to claim nothing else. If a reply still says it checked or reread something when no look-up ran, Clasp sends it back once to be rewritten.
- **Nothing is forgotten.** Every session is kept word for word, and Clasp has three tools to reach it: `search_sessions` (where was this said, by meaning as well as by the exact words, with short passages), `read_session` (a whole session) and `read_notes` (its notes from any session). The tools run in your browser on the decrypted vault; only their results go to the model, name-filtered. A line in the chat shows each look-up. You can also do it yourself: under **Notes → Sessions**, **Bring into this session** gives Clasp the full transcript of any earlier session for the rest of the current one.
- **Encrypted at rest.** AES-256-GCM, with the key derived from your password using PBKDF2-SHA256 at 600,000 rounds. A fresh IV is used on every save.
- **The server stores only ciphertext.** Encryption happens in the browser with WebCrypto. The key is non-extractable and is never sent anywhere.
- **Works with any model.** Switch between Anthropic, an OpenAI-compatible API and local Ollama models from a menu. API keys are entered in the app and stored inside the encrypted vault.
- **Name filtering.** Before anything goes to an external API, the names you list are replaced with role words such as "partner" or "daughter".
- **A case file in fixed sections.** People; Background; What they want; Patterns and themes; What helps and what does not; Risk and safety; Open threads and agreements. After each session Clasp rewrites only the sections that changed, at most 500 words each with an external model (120 with a local one), and a model can never empty a section. Every earlier version is kept, with a Restore button, and you can correct any section. A case file from an older version of Clasp is organised into the sections once, at the end of the next session.
- **Search by meaning, locally.** With Ollama running, past sessions are cut into passages and indexed with the `nomic-embed-text` embedding model (`ollama pull nomic-embed-text`), so a search for "my dad" also finds "my father". The index is built on your computer and stored inside the encrypted vault, about 1 KB per passage. Without Ollama, search works on exact words.
- **Your own crisis contacts.** You enter the crisis line and emergency number for where you live, and Clasp gives exactly those when it is worried about your safety.
- **Talk instead of type.** Click the microphone, speak, click again: your speech is turned into text on your own computer by a local Whisper model. While you talk, a ring around the button follows your voice, a timer runs, and your words appear in the message box every couple of seconds; when you stop, the last words are filled in and you can correct the text before sending. The audio is not stored and goes nowhere else. English, Dutch and the other languages Whisper knows are recognised automatically.
- **Locks itself.** It locks after 20 minutes idle or when you click Lock. Locking reloads the page, which drops the decrypted data and the key held by the tab.
- **Two files, no build step.** `server.py` uses the Python standard library plus the optional Anthropic SDK. `index.html` is plain HTML, CSS and JavaScript with no dependencies.

![The Notes panel: the case file and past session notes](docs/notes.png)

## How it works

```mermaid
flowchart LR
    subgraph Browser["Browser (index.html)"]
        UI[Chat, notes, settings]
        WC[WebCrypto<br/>AES-256-GCM]
        NF[Name filter]
    end
    subgraph Server["server.py on 127.0.0.1"]
        V["/vault"]
        P["/api/chat"]
    end
    UI --> WC -- ciphertext only --> V --> F[("Application Support/Clasp/clasp.vault")]
    UI --> NF -- names replaced --> P
    P --> A[Anthropic API]
    P --> O[OpenAI-compatible API]
    UI -. local models, unfiltered .-> L[Ollama<br/>localhost:11434]
```

1. **Unlock.** The browser derives the AES key from your password and the vault's salt. The server hands over the encrypted file; it never receives your password or the key.
2. **Prepare.** When you start a session, Clasp reads the case file, the key facts, the newest notes that fit (about 30,000 tokens with an external model, 4,000 with a local one), the last transcript (12,000 or 4,000 tokens, middle shortened if longer) and up to two sessions it chooses to reread, and writes a preparation of at most 300 words (120 with a local model).
3. **Talk.** Every turn builds a system prompt from Clasp's instructions, your crisis contacts, the key facts, your case file, Clasp's preparation for this session, every session note that fits in 15% of the model's context (the last three with a local model), a one-line summary of every past session, the previous session's transcript (if it fits), the transcripts of any earlier sessions you or Clasp brought back, the log of look-ups in this session and today's date, in that order so the parts that stay the same come first for prompt caching. The memory tools are offered as real tool calls to Claude, OpenAI-compatible APIs and Ollama; at most four rounds of look-ups per reply. A model or provider that turns tools down is remembered, and from then on uses a plain-text marker instead (`[look up: session 3]` or `[look up: "weekend plan"]`). What you said in the current session always comes first; sessions you brought back share the room that is left, and one that is too long loses its middle (a chip above the input then says "shortened to fit"). For an external model, the page replaces the listed names first, and `server.py` passes the request on to the provider and streams the reply back. For Ollama, the browser talks to Ollama directly.
4. **Save.** After every message the whole state is encrypted again with a new IV and written atomically. The server keeps the previous save and one copy per day for 14 days.
5. **End session.** The model writes a session note, the new text of each case file section that changed, and any new key facts; the other sections stay as they were, and the version before is kept. A session you leave open is not lost: when you unlock Clasp after it locked itself or you were away, it first brings the part of the open session since its last notes into the case file and key facts, without ending it. The session is then added to the search index in the background.

## Security and privacy

### What protects you

- **Encryption.** The vault on disk is useless without your password. This also covers the API keys stored in it. See [How the vault is encrypted, and why](#how-the-vault-is-encrypted-and-why).
- **Local only.** `server.py` listens on `127.0.0.1` and keeps no access log.
- **Access token.** Everything except the page itself needs a token that the server generates on first start and stores beside the vault with owner-only permissions. It reaches your browser once, through the link the server prints, and stays in that browser. Other programs and other user accounts on the machine cannot read or overwrite the vault through the server without it.
- **Browser attacks.** The server checks the `Host` header (which blocks DNS rebinding) and requires a same-origin `Origin` plus custom headers, which other websites cannot send. The page's Content Security Policy allows connections only to itself and to local Ollama, and runs no script but the page's own, named by its SHA-256 hash, so even injected markup could not run code.
- **No silent overwrites.** Every save names the version it replaces. If you have Clasp open in two tabs, the second one to save is refused and told to reload, instead of overwriting the first.
- **Key hygiene.** A fallback key in `.env` is only ever sent to its own base URL. Plain `http://` is accepted only for this computer and the local network. Redirects from a provider are not followed. A base URL may not contain credentials, `?` or `#`, and may not point to a link-local address such as a cloud metadata service.

### How the vault is encrypted, and why

Everything Clasp keeps (sessions, journal, case file, notes, API keys, the search index) is one JSON document, encrypted as a whole on every save before it leaves the page.

| | What | Why |
|---|---|---|
| Cipher | AES-256-GCM | The standard authenticated cipher, built into WebCrypto in every browser and into WebKit in the Mac app. GCM also authenticates: a changed or damaged byte makes decryption fail instead of yielding altered text. |
| Key | PBKDF2-SHA256, 600,000 rounds, random 16-byte salt per vault | Makes each password guess expensive for someone holding a copy of the file, at the level [OWASP recommends](https://cheatsheetseries.owasp.org/cheatsheets/Password_Storage_Cheat_Sheet.html) for PBKDF2-SHA256. The salt makes the work per vault, so precomputed tables do not help. The round count is stored in the file, so raising `KDF_ITER` later does not lock out existing vaults. |
| IV | 12 random bytes, new on every save | GCM is only safe when an IV is never reused with the same key. |
| Where | In the page, with WebCrypto; the key is non-extractable | The password and key never reach `server.py` or the disk; the server and the Mac app store only `{v, kdf, iter, salt, iv, ct}`. Locking reloads the page, which drops the key and the decrypted state. |

**Why encrypt a file that never leaves your computer?** Because copies do leave it: Time Machine, iCloud Drive or Dropbox, a repair, a theft, another account on the same machine. Disk encryption such as FileVault protects only until you log in; the vault stays encrypted in every copy, whenever Clasp is locked.

**Why PBKDF2 rather than Argon2 or scrypt?** They resist guessing on GPUs better, but WebCrypto does not offer them, so Clasp would have to ship its own implementation of the most security-critical step. A long passphrase does more for you than the choice of KDF.

### What an external provider sees

With an external model, each turn sends the system prompt described above and the current session's messages. That text passes through `server.py` in memory on its way out and is not stored there. The provider's own data policy applies from that point. A badge in the header shows which provider is active and whether a name filter is set.

The name filter replaces only the exact names you list. It does not catch nicknames, misspellings, places, employers or anything else that could identify you, and the content of what you say can be identifying by itself. Text the model writes (replies, notes, the case file) uses the role words, so those stay in your vault in that form. Choose a local Ollama model if nothing should leave your computer.

### What Clasp does not protect against

- **Malware or anyone with access to your user account.** They can read the access token, and capture your password as you type it.
- **Browser extensions that can read pages.** They see the decrypted session. Use a browser profile without such extensions.
- **A weak password.** The encrypted vault is an ordinary file, and anyone who copies it can try passwords offline. PBKDF2 slows that down but does not stop it. Use a long passphrase.
- **Old copies.** Changing the password deletes the server's own backups, which still open with the old password. Copies made by Time Machine, cloud sync or other backup tools are outside Clasp's reach.
- **Memory forensics.** Locking drops the key and the decrypted data, but the browser gives no guarantee that memory is wiped.

There is no password recovery. If you lose the password, nobody can open the vault, including you.

## Getting started

You need Python 3.10 or newer and a modern browser.

```bash
git clone https://github.com/Carpe-Futurum/clasp.git && cd clasp
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
.venv/bin/python server.py --open
```

On Windows, use `.venv\Scripts\pip` and `.venv\Scripts\python`. Windows does not apply the owner-only file permissions, so there the vault folder is protected only by your user profile.

`--open` opens the access link in your browser. Without it, open the link the server prints. That browser remembers the token, so afterwards http://127.0.0.1:8085/ works directly. To get the link again, for another browser for example, run `server.py --print-url`.

Choose a password, read the notice, and enter your local crisis contacts. Then open **Notes → Models and API keys** and set up the provider you want:

| Provider | Base URL | Model id (example) |
|---|---|---|
| Anthropic | (built in) | `claude-opus-5-5` |
| OpenAI | `https://api.openai.com/v1` | the model you have access to |
| OpenRouter | `https://openrouter.ai/api/v1` | `vendor/model` |
| Mistral | `https://api.mistral.ai/v1` | `mistral-large-latest` |
| Groq | `https://api.groq.com/openai/v1` | any hosted model |
| Google Gemini | `https://generativelanguage.googleapis.com/v1beta/openai` | `gemini-…` |
| LM Studio | `http://localhost:1234/v1` | the loaded model |
| Ollama (local) | none needed | listed automatically; Ollama's cloud models (`-cloud`) are left out, since they run on ollama.com |

The Anthropic SDK is used only for Anthropic models. Every other provider goes over plain HTTP, so `requirements.txt` is optional if you don't use Claude.

### The Mac app

On macOS 14 or later there is also a native app: download the DMG from [Releases](https://github.com/Carpe-Futurum/clasp/releases/latest), open it and drag Clasp to Applications. It is signed and notarized, about 6 MB, and needs no Python.

The app shows the same page as the web version and does what `server.py` does inside itself, without opening a network port: it keeps the encrypted vault (same file format, the same previous save and 14 daily copies), passes chat turns to Anthropic or an OpenAI-compatible API, and reaches Ollama on `localhost:11434` for you. The microphone uses [WhisperKit](https://github.com/argmaxinc/WhisperKit) on the Mac's Neural Engine; the speech model (Whisper large-v3-turbo, about 630 MB) is downloaded the first time you use the microphone and kept in the app's caches.

The app runs in the macOS App Sandbox, so it can open only folders you choose. A new vault lives in the app's own container, `~/Library/Containers/nl.carpefuturum.clasp/Data/Library/Application Support/Clasp`; point `server.py --vault-dir` there to open it in the web version too. A vault you already have, such as the web version's `~/Library/Application Support/Clasp` with its `.env`, `names.local.txt` and `settings.local.json`, stays where it is: Clasp asks you once to choose its folder and remembers it. Before the first message to a cloud provider, the app asks whether it may send your sessions there; withdraw that under Settings → Models & Keys. **Clasp → Settings…** adds more vaults (each a folder, like `server.py --vault-dir`), switches between them, and edits the fallback keys in `.env`; keys entered under Notes → Models and API keys stay in the encrypted vault and take precedence. Once a vault has read in its `names.local.txt` and `settings.local.json`, Settings → Vaults offers to move those plain-text copies to the Trash. If both are open at once, every save still names the version it replaces: the second one to save is told to reload instead of overwriting the first. **File → Import Vault…** copies in a vault file from elsewhere, such as a `vault/` folder next to an older `server.py`. Building it yourself: see [`mac/README.md`](mac/README.md).

### Talking instead of typing

The microphone button needs [faster-whisper](https://github.com/SYSTRAN/faster-whisper), which runs Whisper on your own computer:

```bash
.venv/bin/pip install -r requirements-voice.txt
```

The first time you use the microphone, the model (`large-v3-turbo`, about 1.6 GB) is downloaded once. On Apple Silicon it runs on the GPU and turns a sentence into text in about a second; elsewhere it runs on the CPU, more slowly. A smaller model is faster: start the server with `--speech-model small`. The browser asks once for permission to use the microphone.

The **Think** checkbox asks the model to reason before it answers: higher effort on Claude, `reasoning_effort: high` on OpenAI-compatible APIs (dropped automatically for models that reject it), and thinking mode on Ollama.

### Server options

| Option | Default | Meaning |
|---|---|---|
| `--port` | `8085` | Port on `127.0.0.1` |
| `--vault-dir` | see below | Where the encrypted vault, its backups and the access token are stored |
| `--open` | off | Open the access link in the default browser |
| `--print-url` | | Print the access link and exit |
| `--speech-model` | `large-v3-turbo` | Whisper model for the microphone (`small`, `medium`, …), or `off` |

The server re-launches itself inside `.venv` when you start it with another Python.

Your data is kept apart from the code, so you can update or move the code folder freely: `~/Library/Application Support/Clasp` on macOS, `%APPDATA%\Clasp` on Windows, and `~/.local/share/clasp` on Linux. A `vault/` folder next to `server.py`, where earlier versions kept it, is still used while no folder exists in the new place; to move it, stop Clasp, move the folder's contents there, and start Clasp again.

### Optional local defaults

These go in your data folder (on macOS `~/Library/Application Support/Clasp`), next to the vault, so the code folder holds only code. A copy next to `server.py`, where earlier versions kept them, is still read when the data folder has none. Each has an example file to copy.

| File | Purpose |
|---|---|
| `.env` | Fallback API keys, used when no key is set in the app. `OPENAI_API_KEY` is only sent to `OPENAI_BASE_URL`. |
| `names.local.txt` | Name-filter rules added to your vault once, on unlock |
| `settings.local.json` | Your crisis contacts, pre-filled in the first-use notice |

### Names to filter

Add rules under **Notes → Filtered names**, one per line, as `Name = replacement`. Matching is whole-word and case-insensitive, and it works in any alphabet. Where names overlap, the longest wins, so `Anna de Vries` is replaced whole even with a rule for `Anna`. Accented names match however they were typed, and text shortened to fit is never cut through a listed name. Filtering applies to every external provider. Local Ollama models get the real text.

## Customising

Behaviour lives in constants at the top of the script in `index.html`:

| Constant | What it controls |
|---|---|
| `CLASP_PROMPT` | Clasp's role, style and safety rules |
| `NOTES_PROMPT` | How session notes and case file updates are written |
| `CASE_SECTIONS` | The case file's sections |
| `CONSOLIDATE_PROMPT` | How Tidy up (and the one-time conversion) rewrites the case file into its sections |
| `RECENT_NOTES` | How many past session notes go in verbatim (default 3) |
| `IDLE_LOCK_MS` | Time until the app locks itself (default 20 minutes) |
| `NUM_CTX` | Context window requested from Ollama (default 32,768) |
| `KDF_ITER` | PBKDF2 rounds for new vaults and after a password change. Existing vaults keep the count they were created with. |

The context budget for an OpenAI-compatible provider is set in the app.

## Development

```bash
python -m unittest discover -s tests -v   # server: access control, vault storage, model proxy
node tests/test_page.mjs                  # page: name filter, token estimate, HTML escaping, brought-back sessions
node scripts/update-csp.mjs               # after changing the page's script: updates its hash in the security policy
```

Both suites use only the standard library and run in CI on Linux, macOS and Windows.

| File | Purpose |
|---|---|
| `index.html` | The whole app: UI, encryption, memory, name filter, settings |
| `server.py` | Static file server, encrypted vault storage, model proxy |
| `tests/` | Server and page tests |
| `requirements.txt` | The Anthropic SDK (only needed for Claude) |
| `requirements-voice.txt` | faster-whisper (only needed for the microphone) |
| `mac/` | The Mac app: a Swift package that serves `index.html` in a web view and replaces `server.py` |

## Contributing and security

Contributions are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md) and the [code of conduct](CODE_OF_CONDUCT.md). Please report security problems privately, as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
