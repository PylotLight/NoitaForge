# The .wak Container And Census

Verified 2026-12-11 (phase A gate, queue item 3, rank 3) against the user's own
install, read-only: `~/Library/Application Support/noitaforge/game/data/data.wak`
(Steam, appid 881100, `_version_hash.txt` `9dbd52ce…`, sha256
`c95a0c01a55ec29267afef6bbec8a0cae0ba2b350638e2203674ed4dfb9227c3`,
42,467,033 bytes). No game runs, no product builds, nothing written into the
game dir. Census tooling: throwaway Python readers under `build/wakcensus/`
(untracked scratch; `tools/glsurvey.py` is the in-repo precedent and the only
prior parser of this format).

## Container format (verified)

All integers little-endian u32.

```
offset 0:   header, 16 bytes: { u32 0, u32 count, u32 table_end, u32 0 }
offset 16:  entry table, count entries, each:
              u32 data offset (from start of file)
              u32 size
              u32 name length
              name bytes (ASCII, '/'-separated path, no terminator)
table_end:  offset of the first file's data; the table ends exactly here
after:      file data, uncompressed
```

This archive's values: `count = 14,745`, `table_end = 797,859` (no padding
inside the table region), header words 0 and 3 both `0`. Every name is under
`data/`; no absolute paths, no `..` components, no backslashes, no duplicates.

Two layout facts the glsurvey note did not record:

- Each entry's data is followed by exactly one NUL byte (14,744 inter-entry
  gaps, all `0x00`), and the file ends with one more trailing NUL. Data is
  therefore *not* contiguous; a parser must not assume `off[i] + size[i] ==
  off[i+1]`.
- Consumption ends exactly at `table_end` after the last entry header+name
  (glsurvey's assert holds; delta 0).

## Invariant results

The census reader checked 13 invariants strictly; **all hold**, with the
offending entry reported on any break (none fired):

| # | Invariant | Result |
|---|-----------|--------|
| I1 | header word0 == 0 and word3 == 0 | ok |
| I2 | 0 < count <= 1,000,000 | ok (14,745) |
| I3 | 16 <= table_end <= file size | ok (797,859) |
| I4 | every 12-byte entry header fits before table_end | ok |
| I5 | 0 < name length <= 4,096 | ok (max observed 62) |
| I6 | names UTF-8, printable ASCII, no NUL/backslash | ok |
| I7 | no empty path components, no `..` | ok |
| I8 | data offset >= table_end (data never under the table) | ok |
| I9 | offset + size <= file size | ok |
| I10 | offsets monotonic non-decreasing | ok (strictly increasing) |
| I11 | no data-region overlaps | ok |
| I12 | no duplicate names | ok |
| I13 | consumption ends exactly at table_end | ok (delta 0) |

## Census

14,745 files, 41,654,429 data bytes, median entry 415 bytes, mean 2,824,
max 711,628. Two zero-size entries (`data/scripts/empty.lua`,
`data/scripts/biomes/_empty.lua`).

By extension: `.png` 9,030 · `.xml` 4,325 · `.lua` 1,077 · `.txt` 162 ·
`.plz` 97 · `.frag` 22 · `.bat` 12 · `.bmp` 6 · `.psd` 6 · no-extension 3 ·
`.csv` 2 · `.vert` 2 · `.png~` 1 (a shipped backup,
`data/projectiles_gfx/black_hole_giga.png~`).

Everything lives under `data/`. The big trees (second level):

| Tree | Files | | Tree | Files |
|------|------|-|------|------|
| entities/ | 3,432 | | vegetation/ | 229 |
| biome_impl/ | 2,232 | | weather_gfx/ | 213 |
| items_gfx/ | 1,435 | | biome/ | 173 |
| ui_gfx/ | 1,291 | | temp/ | 158 |
| ragdolls/ | 1,157 | | buildings_gfx/ | 86 |
| scripts/ | 1,032 | | procedural_gfx/ | 56 |
| particles/ | 898 | | debug/ | 43 |
| enemies_gfx/ | 665 | | wang_tiles/ | 33 |
| generated/ | 628 | | shaders/ | 27 |
| materials_gfx/ | 316 | | props_breakable_gfx/ | 17 |
| props_gfx/ | 315 | | global/ + 7 loose data/ files | 10 |
| projectiles_gfx/ | 299 | | | |

Largest entries: `biome_impl/spliced/tree_visual.png` 711,628 ·
`shaders/noise_triangular.png` 534,963 · `biome_impl/static_tile/temples.psd`
493,808 · `scripts/gun/gun_actions.lua` 421,762 · `materials.xml` 418,728.
No bomb-class sizes: the largest PNG is `biome_impl/spliced/lavalake2.png`
2,560×2,392 (6.1 Mpx).

**Sprite-relevant payload:** 9,030 PNGs = 25,058,602 bytes = 60.2% of all
data bytes (9,028 valid PNGs + 2 fakes, below). Of those, 1,225 are
sprite-definition XMLs (1,098,828 bytes) and 3,030 entity XMLs point at them.
All 9,028 valid PNGs are 8-bit: 5,688 RGBA, 3,321 RGB, 17 palette, 2 gray.
Sheet sizes cluster small (1,338 sheets are 16×16, 593 are 20×20); the big
ones are biome backgrounds.

## Schema verdict (the gate)

**Sprite/animation metadata is per-sprite, per-file data inside the wak. It
is not an entity-XML graph walk.** Animation preview therefore ships in v1;
the scope's defer condition (deep entity graph walk) does not apply.

The chain, verified end to end on `acidshooter` and across all trees:

1. An entity XML (`data/entities/animals/acidshooter.xml`) carries
   `<SpriteComponent image_file="data/enemies_gfx/acidshooter.xml">` — the
   reference points at a *sprite-definition XML*, not a PNG.
2. The sprite-definition XML (root `<Sprite>`, 1,225 in the archive) holds
   the sheet reference, the anchor, and **every animation's timing**:

   ```xml
   <Sprite filename="data/enemies_gfx/acidshooter.png"
           offset_x="8" offset_y="12" default_animation="stand">
     <RectAnimation name="stand" pos_x="0" pos_y="0"
                    frame_count="4" frame_width="16" frame_height="24"
                    frames_per_row="6" frame_wait="0.23" loop="1"/>
     <RectAnimation name="attack" pos_x="0" pos_y="24" ... loop="0">
       <Event frame="2" name="bite" probability="1" .../>
     </RectAnimation>
   </Sprite>
   ```

3. The sheet PNG is referenced by `filename=`; frames are indexed out of it.

There is no binary sprite sidecar and no per-sprite blob: the metadata is
plain XML next to the PNGs. Evidence:

- 1,225 sprite-definition XMLs (root `<Sprite>`), 3,286 `<RectAnimation>`
  children; 557 of them sit in the `*_gfx/` trees, 538 with a same-basename
  PNG sibling. Trees: particles/ 371, enemies_gfx/ 234, entities/ 222,
  projectiles_gfx/ 150, items_gfx/ 90, vegetation/ 57, props_gfx/ 42,
  buildings_gfx/ 36, temp/ 18, ui_gfx/ 5.
- Timing is data, not guesswork: `frame_wait` is seconds-per-frame (57
  distinct values, 0.02–1.0), `loop` is explicit 0/1 on 2,325 of 3,286
  (994 loop, 1,331 no-loop; the rest omit it — inferred default loop, see
  phase-C notes). `<Event>` children are frame-triggered gameplay hooks
  (1,168) — ignore for preview, keep for listing.
- Entity XMLs only *select*: `SpriteComponent` carries `rect_animation` /
  `next_rect_animation` (673/691 refs) and `default_animation` picks the
  sprite's initial clip. That selection is game state-machine logic; the
  previewer animates a sprite definition's own clips, which needs no entity
  walk.
- `image_file` targets split: 1,051 refs → sprite-def XML, 544 → PNG
  directly (static sprites). `PhysicsImageShapeComponent` → PNG (484) is
  collision, not rendering.
- Secondary mechanism (particles): `ParticleEmitterComponent` carries
  `image_animation_file="…png"` + `image_animation_speed` / `image_animation_loop`
  (178 refs) — the PNG itself is advanced as a frame strip at a fixed rate.
  Also per-file data; no walk needed.
- No sprite definition references another sprite definition (`filename=` →
  `.xml` chains: 0), so a previewer resolves at most one hop.

### Frame layout rule (verified empirically)

Frames advance **horizontally from (pos_x, pos_y) with stride frame_width**;
`frames_per_row` is *not* the layout rule — it matches the sheet's real
column count in only 58% of animations (3,269 checked against valid PNG
sheets). Single-row fit: 2,854 exact (87%), 349 overflow by 1 px, 2 by 2 px,
64 by more (worst: the `wizard_*` `attack_ranged` clips, +18 px — the engine
is visibly tolerant). The previewer must clamp frame rects to the sheet and
never hard-fail on these.

## Phase-B parser requirements this settles

1. **Strict parse, hard error with the offending entry** on any invariant
   break (the I1–I13 list above; FMOD-bank assert-exact-consumption style is
   the house standard). Caps: count, name length, `offset + size <= filesize`
   before any slice is handed onward.
2. **No contiguity assumption**: one NUL after each entry's data, one
   trailing NUL at EOF.
3. **Extensions lie; check magic before decoding.** Two `.png` entries are
   2-byte CRLF placeholders (`biome_impl/spliced/boss_arena/1.png`, `5.png`);
   two entries are zero bytes; one `.png~` backup ships. PNG signature check
   gates every decode (9,028 of 9,030 pass).
4. **Reference resolution must be forgiving**: 100 refs (59 distinct) dangle
   in the shipped archive — some case-mismatched (`eyeA.xml` vs the real
   `eyea.xml`), some genuinely dead (`items_gfx/barrel.png`,
   `temp/edge_sand_3.png`). Plus 199 refs use `$[a-b]` range syntax
   (`ceiling_vegetation_00$[2-8].png`). Resolve case-insensitively as
   fallback, expand or skip ranges, and **list missing refs instead of
   failing** (scope phase C already says this; the census proves it is
   required, not theoretical).
5. **Non-PNG image encodings exist and must be skipped with a reason**:
   `.plz` (97 files, 2.83 MB, magic `01 00 00 00 …`, referenced via
   `filename=`/`colors_filename=` in biome_impl sprite defs), `.psd` (6),
   `.bmp` (6). NSImage decodes the verified PNGs only.
6. **Decode cap**: largest sheet 2,560×2,392; nothing bomb-class, but cap
   dimensions anyway before allocation.
7. **Path safety on extract**: the archive is clean (no `..`, absolute, or
   backslash names), but name validation stays the traversal guard, per the
   mod-cli precedent. Extract defaults to scratch/app-support, refuses the
   repo and game dirs without `--force`, never writes back.
8. **Boundary note**: the 9 referenced FMOD banks (`data/audio/Desktop/*.bank`)
   are *not* in the wak — they are loose files in the install
   (`data/audio/`, plus `data/fonts/`, `data/schemas/`, `data/translations/`,
   `data/video/`, `mods/`). Audio is out of scope for the workbench;
   `data/schemas/` is a bonus reference — per-component `<Var>` schemas, the
   game's own authoritative attribute vocabulary for entity XMLs.

**Gap-anomaly policy (owner decision, 2026-12-11).** The census layout facts —
exactly one NUL after each entry's data and one trailing NUL at EOF — are not
invariants on the same footing as I1–I13: offsets, sizes, names and bounds are
load-bearing for correctness and still hard-fail, but a padding difference
(e.g. a GOG build) must not make an otherwise readable archive unusable,
since the tool only ever reads the owner's own licensed files. The phase-B
CLI therefore treats gap anomalies (I14/I15 above) as loud warnings: a stderr
line naming the offending entry at parse time, plus a count (and the lines) in
`stats` output. Format drift stays visible in the output; it just stops
blocking the read.

## Phase-C notes and open items

- **Animation preview ships in v1**: sheet PNG + per-clip frame geometry +
  `frame_wait` + `loop` is complete data for playback. Static-sprite-only is
  no longer the floor.
- Inferred, to confirm in phase C: default `loop` is 1 when the attribute is
  absent (player `walk`/`run` omit it and provably loop in game); clamp
  overflow rects (2% of clips); ignore `frames_per_row` for layout; ignore
  `<Event>`/`<Hotspot>` children for playback.
- Entity-side animation *selection* (which clip a game state plays,
  `next_rect_animation` chaining) stays game logic — out of scope for a
  read-only previewer; listing all clips of a sprite def sidesteps it.

## Steam vs GOG

Only one install is present (Steam, appid 881100, noitaforge-managed under
`~/Library/Application Support/noitaforge/game`); there is no second `.wak`
anywhere in the install tree, so byte-identity cannot be checked here. The
invariants above are verified against the Steam build only — a GOG wak must
pass the same census or the parser must say so loudly (scope risk item,
"format drift").