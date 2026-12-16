# steam — Valve's Steamworks API (macOS)

The vendored `libsteam_api.dylib` — the Steamworks runtime that the game bridge
(`runtime/steam.c`), the cloud helper (`tools/steam_sync.c`) and the Steam sync
wrapper all dlopen. Vendored so Steam support is **complete with no download
step** (docs/IDEAS-AND-PITCHES.md P1.1; the wizard's Steam step now confirms
this copy instead of asking for a download).

## What / where it comes from

- File: `libsteam_api.dylib` — Valve's Steamworks API, macOS universal
  (x86_64 + arm64, `lipo -archs` verified).
- Source: the rlabrecque/SteamworksSDK mirror —
  `https://raw.githubusercontent.com/rlabrecque/SteamworksSDK/main/redistributable_bin/osx/libsteam_api.dylib`
  (the same "public SDK mirror" the wizard's Steam step cites,
  tools/wizard.swift).
- Mirror commit: `df2baabf` "v1.65 (a)" (2026-08-07) — the newest commit
  touching this path on main.
- SDK version: Steamworks SDK **v1.65**.
- Size: 428,960 bytes.
- sha256: `a37faf19675b943a3c9717d25d9a881f5addb7f0ee728e03de7aac143ba759d2`

## Why redistribution is allowed

Steamworks SDK Access Agreement (partner.steamgames.com/documentation/sdk_access_agreement):

> reproduce and distribute the part of the SDK provided inside the folder
> named redistributable_bin (the "SDK Redistributable")

The dylib lives under `redistributable_bin/osx` — the folder name is the
grant. (The rest of the SDK is not redistributable; this folder is the
exception. Precedent: the rlabrecque mirror itself publishes it, and NSGo
ships it in `Contents/Frameworks`.)

## Acceptance test (the validation contract)

Whatever lands here must pass the wizard's contract (tools/wizard.swift,
`installSteam`): `lipo -archs` includes arm64; `nm -gU` shows
`SteamAPI_Init` (or `SteamAPI_InitSafe`) **and**
`SteamInternal_FindOrCreateUserInterface` **and**
`SteamAPI_ManualDispatch_GetNextCallback`. The staging steps copy it when
missing or different; the wizard treats a failing copy as absent (manual
repair path).

## Who consumes it

- `runtime/steam.c` — the game's steam_api bridge (9/9 imports + vtables,
  ENGINE-SURVEY.md); dlopens `$NOITAFORGE_STEAM/libsteam_api.dylib`, or
  `<exe-dir>/steam_api/` when the env var is unset (source runs:
  `build/steam_api/` beside `build/noitaforge`).
- `tools/steam_sync.c` — the standalone cloud helper (same env var).
- `tools/steam_sync.swift` — the wrapper; falls back to `<root>/build/steam_api`
  and to the app bundle's `Contents/Frameworks`.
- `tools/build.swift` — stages it into `build/steam_api/` (engine + gui verbs).
- `tools/package.swift` — stages it into the bundle: `Contents/Frameworks/`
  (game bundle, signed) and `Resources/pipeline/build/steam_api/` (setup
  bundle pipeline).
- `tools/launcher.swift` — sets `NOITAFORGE_STEAM` from the bundle copy
  (Frameworks first, then the pipeline copy).

## Refreshing

Re-download from the source URL, update size/sha256/version here; the staging
steps pick the new copy up on the next build. Keep the validation contract
passing.
