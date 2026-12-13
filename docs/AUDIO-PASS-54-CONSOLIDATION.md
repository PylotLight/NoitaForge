# Pass 54: consolidation execution (2026-12-13)

Owner decision: `consolidate_only` (Pass 53 review, `8463e6a`). Firelight
inquiry deferred by that choice; no correspondence sent. Metal/GL track
parked untouched. `AUDIO-POC.md` frozen through Pass 52 as history.

## Safeguards executed before any deletion

- Annotated tags `archive/pass53/*` created and pushed to origin (13):
  `system-improve`, `save-system`, `wt85-detached`, `feat-click-delivery`,
  `feat-engine-fixes`, `poc-audio2`, `poc-cloudfetch`, `poc-modkit`,
  `poc-audio3-frozen`, `poc-audio-quarantine`, `poc-lua-quarantine`,
  `poc-wak-quarantine`, `poc-metal-parked`.
- Independent bundle `archive-pass53/repo-pass53.bundle` (12 MB,
  sha256 `fde6deb54f1db7c37662f565068beef3739daaca532f00dcb2f7dcf5c233255b`),
  `git bundle verify` complete-history, restore-tested by cloning to a
  scratch dir (HEAD `8463e6a`, 13 tags present, retired tips contained).
- Evidence archives in `~/repos/Personal/noitaforge/archive-pass53/`
  (sha256sums.txt alongside): `evidence-pass24-pass27.tar.gz` (88 MB,
  1164 files: scripts, tables, matrices, probe sources, scene mod;
  bulk WAV/JSONL/logs/clones excluded),
  `evidence-ab-pairs.tar.gz` (2.8 MB), `evidence-ab-key-SEPARATE.tar.gz`
  (KEY.txt only, extract-tested), `worktree-noitaforge-systemimprove.tar.gz`,
  `worktree-noitaforge-cloudfetch.tar.gz`, `worktree-wt85.tar.gz`
  (build artifacts excluded). No public game assets, SDKs, or blind key
  in the main evidence tarball.
- Pre-checks: every candidate worktree clean (tracked and untracked);
  every retiring tip verified ancestor of `poc/integration` (`8463e6a`);
  no open PRs on PylotLight/NoitaForge.

## Removed

- Worktrees: `noitaforge-systemimprove` (1.9 GB), `noitaforge-cloudfetch`
  (poc/save-system), detached scratch `wt85`. Removed via
  `git worktree remove --force` after archiving (ignored build artifacts
  were the only forced content; reproducible).
- Local branches: `poc/system-improve`, `poc/save-system`.
- Remote branches: `feat/click-delivery`, `feat/engine-fixes`,
  `poc/audio2`, `poc/cloudfetch`, `poc/modkit`, `poc/system-improve`,
  `poc/save-system` (all contained in integration, all tips tagged).
- Scratch: tmp `pass24/` (449 MB) and `pass27/` (3.0 GB) deleted after
  archive verification. Net reclaim ≈ 5 GB; archives cost 201 MB.

## Kept

- `noitaforge-integration` / `poc/integration`: sole active line.
- `noitaforge-engine` / `main`: eventual mainline (no agent merge;
  owner review only).
- `NoitaForge/` / `poc/metal`: container owns the common `.git`, kept
  dormant with parked tip tagged. Never delete this directory casually.

## Frozen / quarantined (tagged, untouched, owner decision pending)

- `noitaforge-audio3` / `poc/audio3` (tip ancestral to integration):
  back-port duty explicitly unresolved. Retain frozen until owner
  retires it or requires back-ports. Tag: `poc-audio3-frozen`.
- `noitaforge-audio` / `poc/audio`, `noitaforge-lua` / `poc/lua`,
  `noitaforge-wak` / `poc/wak`: unique history outside integration.
  Quarantined for owner review (accept/port/archive) before any removal.

## Owner-gated remainder

1. Firelight inquiry send (draft in evidence archive as
   `pass27/firelight-draft.md`; also retained by coordinator record).
   Pass 53 rank 1; deferred by the consolidate-only choice.
2. Blind A/B listen, 0/4 (pairs + separately archived key).
3. Audio3 retirement decision; quarantine review for poc/audio+lua+wak.
4. Ship-route decision: native preview (current) vs authorized stock
   if Firelight clears. Main merge is owner-reviewed only.
