# Clasp for Mac

A native macOS app (14 Sonoma or later) around Clasp's own `index.html`. It is a plain Swift package with
no Xcode project, built the same way as [AutoWindow](https://github.com/Carpe-Futurum/autowindow).

- `Sources/Clasp`: the window, a `WKWebView` that loads the page from `clasp://app/` through a URL scheme
  handler (no network port), the microphone via WhisperKit, and vault import. It reads and writes the
  same data folder as `server.py` (`~/Library/Application Support/Clasp`).
- `Sources/ClaspCore`: what `server.py` does, in Swift: the vault store (`If-Match` versions, `.bak`, 14
  daily copies, rekey), the model proxy for Anthropic (raw HTTPS, adaptive thinking, effort, prompt
  cache, server-side fallback, tool use with thinking blocks passed back) and OpenAI-compatible APIs
  (base-URL checks, no redirects, the no-tools fallback), and in-memory audio decoding.

**Your files and vaults.** A vault is a folder, as with `server.py --vault-dir <folder>`: the vault
file (`clasp.vault`, or `couch.vault` if that is the one there), its `.bak` and daily copies, and that
vault's own `.env`, `names.local.txt` and `settings.local.json`. The first vault is
`~/Library/Application Support/Clasp`, the folder `server.py` also uses by default. **Clasp → Settings…**
(⌘,) lists the vaults: add a folder, open, rename, change its folder, show it in Finder, or remove it from
the list (its files are never deleted). With more than one vault, a menu in the title bar and **File →
Open Vault** switch between them; switching lets saves finish, then locks the open vault. The list is
kept in the app's preferences, not in a vault.

API keys belong inside the encrypted vault (**Notes → Models and API keys**), and keys there take
precedence. The **Models** pane of Settings shows whether Ollama runs on this Mac (its local models, not
its cloud ones) and whether `nomic-embed-text` is installed for search by meaning. Below that, one group per
provider edits the fallback `.env` of the open vault's folder (`ANTHROPIC_API_KEY`, and `OPENAI_BASE_URL`
with `OPENAI_API_KEY`): it shows only whether a key is set and its last four characters, writes the file
with owner-only permissions, and removes the OpenAI-compatible key when its address changes. `server.py`
reads the same file.

The page notices the app through `window.CLASP_APP` and then reaches Ollama through `/ollama/…` and
records the microphone as MP4. Nothing else in it differs from the web version.

**App Sandbox.** Both builds, the Developer ID DMG and the Mac App Store app, run in the App Sandbox
with the same bundle id, so they behave alike: outgoing connections only (the provider you pick, Ollama
on this Mac, the speech model download), the microphone, and folders you choose. In the sandbox the
default folder is the app's container,
`~/Library/Containers/nl.carpefuturum.clasp/Data/Library/Application Support/Clasp`; point `server.py
--vault-dir` there to share it with the web version. A vault folder elsewhere, such as
`~/Library/Application Support/Clasp` from before the sandbox, stays where it is: choose it once in an
Open panel and Clasp keeps a bookmark to it.

```bash
swift test                          # vault, base URLs, chat requests, audio decoding
scripts/build-app.sh --run          # build/Clasp.app, signed with your Developer ID if there is one
scripts/smoke.sh                    # end to end with a throwaway vault: Claude, Ollama, speech, reopen
scripts/release.sh                  # dist/Clasp-<version>.dmg: signed, notarized, stapled
swift scripts/mas-profile.swift     # the Mac App Store provisioning profile (--check changes nothing)
scripts/release-mas.sh              # dist-mas/Clasp-<version>-<build>.pkg, validated; --upload sends it
swift scripts/make-icon.swift       # Resources/AppIcon.icns
```

`smoke.sh` runs a debug build (without the sandbox, unless `build-app.sh --sandbox`) with `CLASP_DATA_DIR` pointing at a new temporary folder, so it never
sees a real vault. It copies only the `.env` key file from your data folder (or `CLASP_SMOKE_ENV`), for
the Anthropic key, and needs Ollama with a small model (`scripts/smoke.sh <model>`, default `ling:8b`).
