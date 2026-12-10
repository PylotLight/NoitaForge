# Commit Style

Every commit gets an emoji + type prefix, a title-case subject under 72
characters, and at most one logical change. This guide is the full standard
behind the interim rule in docs/QUEUE.md (item 8). If a message does not fit
here, it does not get committed.

## Why

The history grew paragraph-shaped. Fresh counts from `git log`, 2026-12-10:

| Stat | Count |
| --- | --- |
| Total commits | 255 |
| Subjects over 72 chars | 185 |
| Subjects over 100 chars | 126 |
| Longest subject | 1,023 chars |

A 1,023-character subject is not a subject. It is a changelog crammed into a
one-line field, and it makes `git log` unreadable. The model is LibreChat's
history (github.com/LibreChat-AI/LibreChat): short, consistent subjects like
`🪺 feat: Start Agent Sessions With Owner Approval`. We borrow the shape, not
the PR numbers at the end of theirs: we have no PR workflow.

## Format

    <emoji> <type>: <Title Case subject, under 72 chars>

    <optional body; blank line above it; wrapped at 72 chars>

One emoji per type, fixed mapping:

| Type | Emoji | Use it for |
| --- | --- | --- |
| feat | ✨ | New user-visible capability |
| fix | 🐛 | Bug fixes |
| test | 🧪 | Test additions or fixes |
| docs | 📝 | Docs, README, comments |
| chore | 🧹 | Housekeeping: tooling, tags, queues, cleanups |
| refactor | ♻️ | Restructuring with no behavior change |
| perf | ⚡ | Performance work, measured intent |
| build | 📦 | Build system, dependencies, packaging |

Subject layout: emoji, space, type, colon, space, subject. No scopes, no
issue or PR numbers, no trailing period.

## Subject Rules

1. Title Case, capitalized like LibreChat's: "Add a Composer for External
   React Hosts". Small words (a, the, and, of, for) stay lowercase unless
   they lead.
2. Imperative mood: "Drop", "Fix", "Add". Not "Dropped", not "Fixes".
3. Hard cap: 72 characters. If you cannot say it in 72, it is two commits.
4. Say it plainly: name what changed. No "various improvements", no
   marketing voice, no hedging.
5. One logical change per commit. If the subject needs "and also", split
   the commit.

## Body Guidance

- Blank line between subject and body, always.
- Wrap body lines at 72 chars.
- Bullets with "-" for lists of more than two items.
- Say why and what is non-obvious. The diff already shows what.
- Point at files, commands, and tests when they help a future reader.
- If the body wants headings or tables, the detail belongs in a doc under
  docs/ and the commit points at it.

## Good Examples

    🧹 chore: queue commit style guide + gated history cleanup (item 8)
    🧹 chore: drop unused tags, record relaxed tagging policy
    ✨ feat: Add Per-Game Profiling Overlays to the Engine HUD
    🐛 fix: Hold the Steam Callback List Lock Before Guest Unregister

The first two are real commits from this repo and predate the title-case
rule; study their length and single-purpose shape. The last two are the
target form: emoji, type, title case, plainly stated, under 72.

## Bad Examples

    ✗ steam bridge hardening from mina4mac#8 (5d7db4f): guest worker threads
      could register and unregister callbacks while the main thread was
      dispatching them (the list had no lock), a late call after Shutdown...
      (truncated; the real subject is 1,023 chars)

    ✗ fix: vsync pacing review: MINA4MAC_VSYNC keeps only late (default) and
      sdl (sdllate and native, the A/B-only modes, are gone with the CGL
      swap-interval code); an unknown value warns and uses late...
      (truncated from a real subject)

Both are real failure modes from this repo's history, shown truncated. The
subject is a paragraph because the commit stacks several decisions together.
The fix is to split into one commit per decision and move the detail into a
doc if it is worth keeping.

## Self-Check

Any subject over 72 chars in the last 50 commits:

    git log -50 --format='%s' | awk 'length($0) > 72 { print length($0)": "$0 }'

Check the message you are about to commit:

    git log -1 --format='%s' | awk '{ if (length($0) > 72) { print "subject is "length($0)" chars, cap is 72"; exit 1 } }'

If either prints anything, rewrite before pushing. (awk here counts
characters, emoji included, so the number is the one that matters.)

## Enforcement

- Applies to every commit from now on, including every dispatched agent.
- Interim rule until this guide lands (already live in docs/QUEUE.md,
  item 8): subjects under 72 chars, one logical change per commit.
- Line to paste into agent brief templates:

      Commit messages follow docs/COMMIT_STYLE.md: emoji + type prefix,
      title-case subject under 72 chars, one logical change per commit.

- A message that does not fit gets rewritten before it is pushed. Do not
  paper over a long subject by pushing detail into a paragraph body.

## History Cleanup Is a Separate Step

This guide governs new commits only. Rewriting existing history is a later
step (docs/QUEUE.md, item 8, deliverable 3) with its own backup-first
protocol: push a history-backup branch, dry-run the rewrite on a mirror
clone, default to message-only rewrites, re-point the two release tags,
force-push, then verify the release pages, DMG assets, and cask. Nothing in
this guide authorizes any rewrite.
