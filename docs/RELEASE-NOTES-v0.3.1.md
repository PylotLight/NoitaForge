# Release notes — v0.3.1: the Gatekeeper fix

A patch release for one bug: on a Homebrew-installed v0.3.0, first-time setup
could stop at a `"engine" Not Opened` Gatekeeper prompt during the
build-and-install step.

## The fix

The guided setup stages the pipeline out of the app bundle into
`~/Library/Application Support/noitaforge/nsh-setup` before building. The
copy carried the download's `com.apple.quarantine` attribute with it, and
Gatekeeper blocked the bare `engine` binary on first run. The wizard now
clears every extended attribute from the staged workspace after the copy
(and makes it owner-writable first, since `ditto` preserves read-only
permissions on vendored files), so the staged engine runs without a prompt.

Verified locally by stamping a quarantine attribute onto a fresh build of
the app and running the real wizard against a scratch home directory: the
staged engine comes out with zero attributes.

## Update

```sh
brew upgrade --cask noitaforge
```

Or download `NoitaForge-setup.dmg` from Releases and drag it to
Applications; right-click → Open the first time.

Full changes: v0.3.0..v0.3.1
