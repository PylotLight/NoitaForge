# Metal POC: status and defect ledger

The durable pickup doc for the Metal rendering backend (runtime/glmetal.m, runtime/gltrans.c,
engine/genGl.swift guard). Written 2026-12-11, extended with the tc-state pass outcomes; primary
sources: ember.md (main review + addenda 1-13 + the tcstate addendum at the tail), subq.md,
flint.md in build/glmeasure/review-team/, docs/GL-SURFACE.md, docs/QUEUE.md.
This work sits on the poc/metal branch stack on top of WIP commit 5a4ba27 (see Branch plan).

## Where things stand

The blend-on menu renders correctly on the real drawable. In-world rendering reaches the FBO
post-chain (seed set, FBO-target draws at 431x242 and in-world viewports, post-chain programs
180/192/204/156, 0 errors), and the post-chain white defect is fixed (addendum 10: a truncated
vec4 uniform copy). World captures are recognisable and upright for terrain/HUD/player, and the
prog204 render-target flip is fixed (addendum 12: flip-at-write for FBO targets, dump-verified
parity); wand VFX sparks are visible in the world retest. Open: hard rectangular chunk seams
trace to the still-zero fg target fbo287; the tcstate ring trace localized it to FF texture-unit
selection (fix in progress by a fresh Ember pass), and menu stars are absent from the scene
texture even though their source textures are correct in Metal memory (fault is downstream in
prog24 layer sampling/blend/UV, addenda 11-12 + tcstate Stage 2). The default path
(NOITAFORGE_GL unset or =gl) is unchanged by the guard.

## Verified working (evidence per row)

| What | Evidence (ember.md unless noted) |
| --- | --- |
| Blend-on menu correct on the drawable | Addendum 6 Stage A, full-res crops (ember-normal/crop_logo/menu/footer.png): gradient sky (near-black zenith to mauve horizon), layered mountain silhouettes, faint stars, transparent logo (no black box, no white border), upright stack Continue/New Game/Options/Mods/Release Notes/Credits/Quit, upright footer; 0 differing px on static elements over 75 s |
| H1 matrix offsets, corpus 88/88 | Addendum 3 + subq-corpus harness: after `off_mv = off_proj + 64`, 88/88 program pairs compile as MSL and satisfy off_mv == off_proj+64; 176/176 stage sources accepted |
| H2 viewport restore | Addendum 1: pop loop order fixed, push guard sp<=60; 1,629 sampled draws at vp=0,0,1280,720, 0 reversed, 0 zero-area |
| H3 staging lifetime (arena ring + CB-completion fence) | Addendum 2: SELFV flood 217 to 906,840 nonzero (98.40%), 0 errors, pacing unchanged |
| Normal (non-SELFV) rendering | Addendum 3 acceptance probe: 906,840 nonzero, 0 errors, recognisable menu geometry and palette (128 colours, structured occupancy) |
| Orientation: translated-flip + tex-upload flip removed | Addenda 4-5: GLRT probe upright (flip confined to logo/buttons/footer content, placement byte-identical); Stage 2 drawable capture: upright menu on the live window, 2560x1504, colour counts mirror the PPM at Retina 4x |
| glScissor + state/query/Delete family | Addendum 7: glScissor real (state + per-encoder setScissorRect, Y-converted, clamped; the world-transition path that crashed now survives minutes into world gen); glGetIntegerv extended; glGetBooleanv/Floatv/Doublev, glIsEnabled, glIs{Texture,Buffer,Framebuffer,Program,Shader}, glGetError, glGetPointerv; scissor in the Push/Pop frame-mask; glDelete{Buffers,Framebuffers} real; state-family log-once stubs with GL-mode forwarding (41 forwards) |
| Generator guard (crash-proof tail) | Addendum 8: all 575 generated thunks guarded; ~125 probe through to glmetal impls, ~450 unimplemented entries log once + return instead of calling libGL; menu regression 0 guard hits; ~165 s world/transition run 0 hits, 0 errors. The first probe variant (RTLD_DEFAULT dlsym) black-screened the menu; address comparison against the framework symbol is the authoritative form |
| Blend-equation + BufferSubData impls | Addendum 8: glBlendEquation(Separate) in the PSO key + MTLBlendOperation, glBlendColor state + setBlendColor, glBufferSubData bounds-clamped; defaults preserve prior behaviour exactly |
| In-world HUD (prog-0 direct draws) correct | Addendum 9 Phase A capture (auto-resumed world): hotbar slots, wand/potion icons, status bars, footer all upright and correct over the white void |
| Generator parity (Python mirror) | tools/gen_gl.py emits the identical guard; scratch-generated output byte-identical to engine-generated build/gen_all/gl_gen.c (575/575 entries, Qwen pass 2026-12-11) |
| Post-chain white fix (vec4 uniform copy) | Addendum 10: glUniform4fv now copies 16 bytes per vec4; world captures pass (white 98.40% to 0.01%, no smear), menu regression intact |
| Target-aware clears | Addendum 11: per-target pending clears with colour snapshots; intended-vs-consumed census matches (287 no longer lands on 284); GLRT census matches |
| prog204 render-target flip (flip-at-write) | Addendum 12: proj row-1 flipped only when the draw target is an FBO (convention A), so RT memory is GL-ordered and RT sampling with unchanged GL UVs is correct at every hop; dump-verified: 284 and 308 now share one storage orientation (pre-fix opposite); uploaded textures and drawable draws untouched, menu regression intact |
| World retest: upright world + wand VFX sparks | Addendum 12 Stage 1: cavern terrain with moss edges, player firing wand (flame-jet VFX, sparks visible), dog, HUD upright, "Equipped Wand" text, health 100→32 between frames (live damage); pure-white ~0%, 0 errors |
| Star texture contents + pixel store | Addendum 12 Stage 2: tex5-9 correct in Metal memory (grey starfield mean 178, alpha masks measured per texture); zero glPixelStorei calls in the menu phase, all uploads ran at GL defaults; pixel-store exonerated, fault moved downstream to prog24 sampling/blend/UV |

## Open defects (graded by evidence state)

### 1. Closed: post-chain white output in-world (addendum 10)

Evidence state: was reproducible under controlled capture (98.40% pure white, HUD correct). Same-frame
FBO dumps localized it in one pass: scene and mid targets held content, fbo308 (prog204 output) was
pure white because glUniform4fv copied only 4 of 16 bytes per vec4, collapsing the colour grade to
white. One-line fix in glmetal.m; retest world captures pass (white fraction 0.01%, no smear), menu
regression intact. Target-aware clears were cross-consumed but benign at the observed clear colours;
they are fixed separately in addendum 11 (per-target pending clears, census matches).

### 1b. Closed: prog204 render-target sampling flip (addenda 11-12)

Same-frame dumps: fbo284 (scene) is upright and correct, fbo308 (prog204 post_final output) was
vertically flipped in the dump itself, so the flip was introduced when prog204 sampled render-target
textures (Metal RT row 0 is top vs GL UV convention). The FF composite flips again, so terrain that
is sampled twice ends upright while single-sampled layers (statue/pillar glyphs, evidenced in the
user's 2026-12-11 world screenshot: duplicated, flipped, ghost rectangles) stayed upside-down. Ghost
rectangles persist after the clears fix, clearing clears as their cause. Fixed in addendum 12 by
flip-at-write for FBO targets (convention A): proj row-1 is flipped only when the draw target is an
FBO, so RT memory is GL-ordered and every hop samples with unchanged GL UVs. Dump-verified: 284 and
308 now share one storage orientation; uploaded textures and drawable draws untouched, menu intact.

### 1c. Open: chunk seams / fg target fbo287 all-zero (addenda 10-12 + tcstate; FF-unit fix in progress)

fbo287 (tex_fg) dumps all-zero including alpha (meanA=0.0, nzfracA=0.0, all 12 dumps), despite
sampled draws targeting it (prog24 small quads, prog48, prog60 fullscreen, prog0 QUADS batches up
to 63,084 vertices). The alpha-only-content hypothesis is refuted. The tcstate ring trace (every
client-state call recorded with tracked state, dumped around the big fg287 batches) delivers the
verdict: H5 per-array buffer capture is refuted for these batches (staged positions coherent at
first/middle/last quads, world coords throughout; arr_buf=1698 at draw matches the VBO offsets
0/8, stride 12), and scissor is exonerated (sc_on=0 at all 100 sampled big-batch draws). FF unit
selection is indicted: at those draws both texcoord arrays read OFF in tracking (100/100), yet the
FF (prog 0) fragment samples unit0tex=1693, a 431x242 post-chain texture rather than the tile
atlas (prog156 samples it on unit2 in postsamp), with cur_bind=0. GL fixed-function texturing
samples the texture bound to the enabled texture unit, and the game convention for world sprites
is unit2 (postsamp prog24 unit=2 throughout), but our FF path unconditionally binds tex_bind[0].
Texel(0,0) of 1693/279 is transparent-black, so premultiplied writes add nothing and fg287 stays
all-zero. The earlier "FF unit exonerated" reading (ffsamp never triggers for 287 draws) covered
the active-client-unit UV selection only; the binding-unit selection is the defect. The hard
rectangular chunk seams in the final composite are consistent with fg chunks missing from the
zero target (bg showing through in chunk rects). Fix in progress (fresh Ember pass, not closed):
track per-unit GL_TEXTURE_2D enable; the FF branch binds tex_bind[enabled_unit] with a unit0
fallback and stages UVs from that unit's texcoord array when enabled.

### 2. User-reported visual symptoms: partially reproduced, localized in part

User-reported 2026-12-11: (a) flashy, half-visible dialogs/popups/text, "quick render instead of
solid"; (b) menu background missing effects versus the intended GL menu; (c) world duplicated and
flipped; (d) blocky shadows; (e) the new-game particle cinematic absent; (f) UI/text flashing that
evades screenshots. Status per symptom: (c) reproduced, localized, and its flip half closed
(section 1b; the remaining world-side piece is the chunk seams, section 1c). (b) reproduced and
localized: stars are absent from the scene texture, but tex5-9 contents are correct in Metal memory,
so the fault is downstream in prog24 layer sampling/blend/UV; the final sky-strip bright census is
0 px (addenda 11-12). The tcstate pass exonerated every prog24 layer-draw element individually
(tc0 on, sane scrolling UV windows, vertex alpha 1.0, premultiplied SRC_ALPHA blend, REPEAT/NEAREST
samplers at unit2, draw order after the sky quad), so the ranked suspects are now PSO
creation-time blend state, sampled-subrect transparency, and v-mapping orientation; no bounded fix
yet. (d) classified (addendum 13): the dominant piece is the fg chunk seams (section 1c, bg
showing through chunk rects); the lights/shadow target (fbo296/tex295) dumps all-zero, so the
lights layer is absent rather than blocky, and the visible glow is soft from the 431 mids; the
symptom is seams plus missing light falloff, not pixelation of a present lights texture. (f)/(a)
bounded-not-reproduced at the menu: a 30-frame burst at menu idle shows the menu-stack
bright-pixel count identical (6176) in all 30 frames, and controlled captures show the first-run
Release Notes dialog solid and readable (addenda 10, 12). The in-world HUD burst and the (e)
cinematic burst are still owed on a surviving run; the cinematic shares the fg287 prog0 batch
family by the available traces (no DrawElements/Points batches in any phase) but is unproven
specifically. If flicker reproduces under a proper burst, the addendum 13 present/clear audit
suspects stand ranked; treat it as unreproduced, not perception-dismissed.

### 3. Honest discrepancy on the menu (do not relitigate from thumbnails)

Ember's full-res blend-on crops (addendum 6) show the gradient and mountains present and the stars
faint; the user at normal viewing distance reports missing effects and a missing left peak. Both
observations can be true at once: thumbnail-scale reads and display scaling hide low-contrast
content. The next visual pass must compare side-by-side against a GL reference frame captured at
the same save and time of day, full res, blend on, not argue from thumbnails.

## Deferred list (known, not defects-in-waiting, ranked by plausibility)

- Target-aware clears: closed in addendum 11 (per-target pending table with colour snapshots;
  intended-vs-consumed census matches; depth/stencil bits remain no-ops by design).
- H5 per-array buffer capture: `Arr` stores no buffer id, draw-time `ST.arr_buf` is used for all
  arrays; VBO-offset draws (~3%) break if the binding changes between pointer-spec and draw; stride
  0 is handled as tightly packed in read_attr (the game never passes it; the tcstate pass
  confirmed the one-line handling, no behaviour change). Was the prime suspect for the fbo287
  zero; refuted for the big fg287 batches by the tcstate ring trace (section 1c). Remains a
  latent risk for VBO-offset draws elsewhere.
- draw_elements vertex staging: wired via glDrawElements but stages no vertex buffer and sets no
  uniforms/samplers (never called per the measured surface; a trap).
- tex_upload subimage dims: `t->w/t->h` overwritten with the subimage size; exonerated for the post
  chain (rec == actual on every dumped texture, addenda 10-12); latent for partial updates elsewhere.
- Encoder-per-draw perf: one encoder per draw inside one command buffer; revisit for perf, not
  correctness.
- SubQ translator latents (subq.md): `continue` emitted as `break`; uniform size/alignment table
  wrong for vec3/int/bool/mat (no such uniforms in shipped shaders); locals/parameters resolve
  after uniforms/varyings (shadowing); gl_ModelViewProjectionMatrix promised in gltrans.h but
  unmapped; 3-arg texture2D drops bias; vertex builtins zero-seeded instead of from inputs; empty
  UF struct / zero-length fragment buffer unverified.
- Guard-stubbed tail (~450 entries incl. glBlitFramebuffer, copy-tex family, draw-range/multi-draw
  variants, tex 1D/3D, fixed-function lighting/fog/eval/immediate-mode/display-lists): crash
  impossible, semantics absent; 0 hits in menu+world runs so far.
- Flint items (flint.md): glmetal constructor runs on every launch including the default GL path
  and exit(2)s if the OpenGL framework dlopen or any GLBIND name fails (decouple it); the
  gltrans.c:1079/1187 -Werror warnings are fixed (this pass, uncommitted; gltrans.c compiles clean
  with -Wall -Wextra -Werror), the glmetal.m:353 unused variable is still open (Ember's live
  pass); full gate run (tools/check.sh) still outstanding; the object-cache header dep-key has
  landed (engine/build.swift depKey, see Build notes).

## Branch plan (executed 2026-12-11)

- The full Metal stack (WIP commit 5a4ba27 plus the hardening commits on top) lives on branch
  poc/metal. All further Metal POC work commits there until the gate passes.
- Main is rolled back to the pre-WIP parent (595df68) with only the generic commits cherry-picked
  (style guide, tooling inventory, Windows transfer note, queue refresh, cache dep-key, screenshot
  hardening). The Metal-only commits stay on poc/metal.
- Release tags v0.1.0/v0.1.1 are unaffected: they point at ancestors below the WIP commit and no
  tag was moved.

## Test/runbook essentials

Env knobs (all opt-in; default path untouched):

| Knob | Effect |
| --- | --- |
| NOITAFORGE_GL=metal | sets gl_backend_metal (only the exact string "metal"); gl_metal_init failure resets to 0 and falls back to host GL |
| NOITAFORGE_GLRT=1 | draws go to the gl_dbg_rt readback target; the presented drawable is never drawn to, so the live window is BLACK BY CONSTRUCTION under GLRT (window screenshots in GLRT runs prove nothing) |
| NOITAFORGE_GLNOBLEND | alpha ignored: black/white texture boxes, flat slate background, "inverted glyphs" at thumbnail scale; visual-truth runs must have blend ON |
| NOITAFORGE_GLTRACE | sampled-draw trace (every 499th draw: v0/v1/v2/first/vp/arr/prog/mode/fbo/ndc) |
| NOITAFORGE_GLPPM=<file> | GLRT readback PPM dumps (gate: 85-115 s after first present, every 20th present) |
| NOITAFORGE_CLICKS="t:x,y;...;t:quit" | scripted clicks, t = seconds after first event poll; canonical fresh-save sequence 20:639,352;27:445,250 (a Continue entry shifts New Game one row: ~640,373) |
| NOITAFORGE_SAVE=<dir> | scratch save for auto-resume world reproduction: .../T/opencode/nf_gl_measure/Nolla_Games_Noita |

Capture method (hardened, addendum 9 + tools/screenshot.sh; tcstate runbook update): select the
window by target pid + largest area from `build/winlist <pid>` (never by title: macOS redacts
titles without Screen Recording permission), log raw winlist output per try, `screencapture -x -o
-l <id>`; make frontmost once at window birth and avoid periodic activation loops: three clean
exits (no .ips) correlated with clicks or manual window interaction during a periodic frontmost
loop, while the loop-free tcstate run survived 180 s+ through clicks into world rendering.
Late-run activation also flakes with -10006 and empty enumerations, which is environmental.

Build notes: world-gen under the lifted runtime takes ~70 s after the mode click; use the FBO
signature (vp 431x242 / 320x180 draws, post-chain programs) as the in-world trigger. Before the
object-cache dep-key fix landed, header-only or .m edits could hide behind stale objects:
`rm build/gen_all/glmetal.*.o gltrans.*.o gl_gen.*.o` before `./build/engine build` (the exact
commands are in flint.md section 5). TERM then KILL escalation on stop; `pgrep` clean before/after
every run; do not run the gate and a Metal run in parallel (shared game dir).
