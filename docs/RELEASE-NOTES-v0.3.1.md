# v0.3.1 — Gatekeeper fix

Fixes the `"engine" Not Opened` prompt on first setup of a Homebrew install.

The wizard stages the pipeline out of the app bundle, and the copy carried
the download's quarantine attribute — so Gatekeeper blocked the engine. The
staged workspace is now cleared of all attributes before the engine runs
(writable first, since `ditto` preserves read-only permissions). Verified
against a quarantined fresh build.

```sh
brew upgrade --cask noitaforge
```

Full changes: v0.3.0..v0.3.1
