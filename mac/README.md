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

**Your files.** The app reads and writes `~/Library/Application Support/Clasp` (**File → Show Data
Folder in Finder**), the same folder as `server.py`: the vault (`clasp.vault`, or `couch.vault` if that
is the one there), its `.bak` and daily copies, and `.env`, `names.local.txt` and `settings.local.json`.
API keys belong inside the encrypted vault (**Notes → Models and API keys**); `ANTHROPIC_API_KEY`,
`OPENAI_API_KEY` and `OPENAI_BASE_URL` in `.env` there are only a fallback when the vault has none.

The page notices the app through `window.CLASP_APP` and then reaches Ollama through `/ollama/…` and
records the microphone as MP4. Nothing else in it differs from the web version.

```bash
swift test                          # vault, base URLs, chat requests, audio decoding
scripts/build-app.sh --run          # build/Clasp.app, signed with your Developer ID if there is one
scripts/smoke.sh                    # end to end with a throwaway vault: Claude, Ollama, speech, reopen
scripts/release.sh                  # dist/Clasp-<version>.dmg: signed, notarized, stapled
swift scripts/make-icon.swift       # Resources/AppIcon.icns
```

`smoke.sh` runs a debug build with `CLASP_DATA_DIR` pointing at a new temporary folder, so it never
sees a real vault. It copies only the `.env` key file from your data folder (or `CLASP_SMOKE_ENV`), for
the Anthropic key, and needs Ollama with a small model (`scripts/smoke.sh <model>`, default `ling:8b`).
