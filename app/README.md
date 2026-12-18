# NSH companion

Build the native helpers with `swift tools/build.swift gui` from the repository
root, and start the desktop host with `build/native` on `PATH`, for example:

```sh
PATH="$PWD/build/native:$PATH" NOITAFORGE_PIPELINE="$PWD" \
  NOITAFORGE_GUI_PROTOCOL=1 nsh run app
```

The desktop host must support NSH process execution. The headless test host does
not execute the helpers. `NOITAFORGE_GUI_PROTOCOL=1` enables detailed import
progress; NSH cannot set an environment variable for an individual child.

Filesystem permissions currently cover the normal NoitaForge and Steam folders
under the user's home directory. Overrides such as `NOITAFORGE_SAVE` and
`NOITAFORGE_BENCH_DIR` outside these folders require a matching `fs.read` grant
in `nsh.json`. FMOD probing uses `NOITAFORGE_FMOD` or the build directory under
`NOITAFORGE_PIPELINE`. Helpers must remain available on `PATH` in packaged
deployments too; the NSH package does not yet bundle them.

QR login and FMOD installer execution are not yet connected. Use the existing
CLI or Swift setup app for those flows.

## Standalone test build

`build/nsh/NoitaForge.app` is a self-contained app: the five native helpers
(`noitaforge-save`, `engines_write`, `fmodprobe`, `steam-sync-wrapper`,
`noitaforge-cloudfetch`) are bundled beside the runner, and its launcher puts
them — and, when the app sits inside the repo, `build/native` and
`NOITAFORGE_PIPELINE` — on PATH before exec'ing the NSH runner. Open it with
`open build/nsh/NoitaForge.app`.
