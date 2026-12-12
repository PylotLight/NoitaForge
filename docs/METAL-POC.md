# Metal POC: status and defect ledger

The durable pickup doc for the Metal rendering backend (runtime/glmetal.m, runtime/gltrans.c,
engine/genGl.swift guard). Written 2026-12-11, extended with the FF-unit fix pass outcomes; primary
sources: ember.md (main review + addenda 1-14), subq.md,
flint.md in build/glmeasure/review-team/, docs/GL-SURFACE.md, docs/QUEUE.md.
This work sits on the poc/metal branch stack on top of WIP commit 5a4ba27 (see Branch plan).

## Where things stand

The blend-on menu now matches the GL reference full-res: stable stars, left slope streaks,
centre rounded hills, right peaks, no band or slab edges (addendum 14). In-world rendering
reaches the FBO post-chain with 0 errors; the post-chain white defect, the prog204 flip, and the
fg287 zero behind the chunk seams are fixed, and the lights target fbo296 now holds content.
Open: perf items 2-3 landed (staging -37% menu / -59% world, STGVERIFY byte-identical) with item
4 deferred on measurement; carryovers closed on census (prog-branch never samples unbound, multi-
unit never exercised, H5 zero exposure, draw_elements documented as a trap with a tripwire);
fbo290/293 retired as content-side and no-writer. The remaining translator work is the SubQ
latents and the tex_upload subimage latent. The default path (NOITAFORGE_GL unset or =gl) is
unchanged by the guard.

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
| FF texture-unit binding + white identity | Addendum 14: per-unit GL_TEXTURE_2D enable tracking with per-unit GL_TEXTURE_BIT push/pop masks; exactly-one-enabled binds that unit's texture+sampler+tc array, multiple falls back to unit0, none-enabled binds a white identity (vertex-colour terrain); enabled-but-unbound also white identity. fg287 meanR 24.2-32.7, nz 0.38-0.59, meanA 96-150 (was all-zero in 12 dumps); fbo296 lights RGB meanR 8-25.7, nz 0.50-0.67 (was all-zero); chunk seams gone; 0 errors |
| Star toggle flicker (377-frame mask flip) | Addendum 14: visible stars are a prog0 batch n=12000 (3000 white quads, uv≡0) whose enable mask flips 0↔0x1 at 377-frame intervals; enabled+unbound unit0 bound the black dummy, giving ~6 s star-off blocks; GL control census stable 2132-2264 with no toggle; post-fix metal census stable 2049-2164 ≈ GL |
| Per-texture sampler params | Addendum 14: game sets tex5-9 wrap=REPEAT+LINEAR finally on unit0 while sampling happened from unit2 whose per-unit state stayed init CLAMP/NEAREST, flattening negative-U regions (slate band, black slab); sampler params now live on Tex with per-unit fallback; menu matches GL reference (left slope streaks, centre rounded hills, right peaks, no band/slab) |
| Encoder batching across same-target draws | Addendum 16: consecutive same-target draws reuse one encoder when no pending clear; NOITAFORGE_NOBATCH A/B switch; menu fps 31.9 to 59.0, passes/frame 782 to 1, enc_ms median 17.1 to 14.3; world passes -93%, enc_ms 1.5 vs the 8.33 ms budget; census family and dumps identical, both menu arms 34/34 + 24/24 full |
| Zero used uniform blob + hoisted attribute setup | Addendum 17: zero_blob clears the used prefix (invariant from gltrans.c:1147-1165); attr_setup hoists draw-invariant per-attribute setup out of the staging loop; STGVERIFY 15,360 draws byte-identical incl. VBO-offset batches; menu enc tail -39% max, staging -37% menu / -59% mean world; NOUNI0/NOHOIST A/B switches; dumps byte-identical |
| Uncapped bench A/B (flood, 1800 frames) | 2026-12-11, vsync off: Metal 116.6 fps (work 8.34, cpu 4.75, swap 0.03); GL 117.4 fps (work 7.30, cpu 3.99, swap 0.86); both plateau ~120; parity within noise on this scene, Metal swap ~free vs GL ~0.9 ms |
| Metal GPU busy per frame (flood, uncapped) | NOITAFORGE_GPUTIME=1, 2,596 presents: median 0.99 ms, mean 1.40, p90 3.92, max 9.87 vs guest cpu median 4.85 and frame ~8.7 ms — the backend is ~12% of the frame; the lifted emulation dominates, which is why both backends plateau at the same ~120 fps here. CORRECTION 2026-12-11: the 0.99 ms median does not reproduce; a same-session re-measure gives 4.41 ms at internal 1280 and 5.28 ms at 2560, so the backend is a larger share of the frame than this row implied, though the CPU-bound conclusion holds because 4x pixels changes fps not at all (see Supersampling section) |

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

### 1c. Closed: chunk seams / fg target fbo287 all-zero (addenda 10-12, tcstate, fix addendum 14)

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
zero target (bg showing through in chunk rects). Fix (addendum 14): per-unit GL_TEXTURE_2D
enable tracking with per-unit GL_TEXTURE_BIT push/pop masks; the FF branch binds the
exactly-one-enabled unit's texture, sampler and tc array, falls back to unit0 on multiple, and
binds a white identity when none is enabled (the big fg287 batches run mask=0: vertex-colour
terrain); enabled-but-unbound also uses the white identity, matching host GL sampling of unbound
unit 0. Retest: fbo287 meanR 24.2-32.7, nz 0.38-0.59, meanA 96-150 across 11 dump sets (was 0.0
everywhere); fbo296 lights RGB meanR 8-25.7, nz 0.50-0.67; world frames continuous with no seam
patches or statue ghosts; menu and world captures pass, 0 errors.

### 2. User-reported visual symptoms: partially reproduced, localized in part

User-reported 2026-12-11: (a) flashy, half-visible dialogs/popups/text, "quick render instead of
solid"; (b) menu background missing effects versus the intended GL menu; (c) world duplicated and
flipped; (d) blocky shadows; (e) the new-game particle cinematic absent; (f) UI/text flashing that
evades screenshots. Status per symptom: (c) reproduced, localized, and closed (section 1b; the
chunk-seam piece closed in 1c). (b) closed (addendum 14): the visible stars are a prog0 white-quad
batch (n=12000, uv≡0) whose enable mask flips 0↔0x1 at 377-frame intervals; when enabled it
sampled unbound unit0 (our black dummy) while host GL samples unbound textures as white,
producing the ~6 s on/off star toggle the user reported; the slate band and black slab were
negative-U regions of the same fullscreen quads clamped by stale per-unit CLAMP/NEAREST sampler
state. White identity for enabled-but-unbound plus per-texture sampler params restore both, and
the post-fix menu matches the GL reference full-res with a stable star census (2049-2164 vs GL
2132-2264). (d) largely resolved: the fg chunk seams are gone with the 1c fix and the lights
target fbo296 now holds content (RGB nz 0.50-0.67); re-check any residual glow softness against a
GL reference before fully closing. (a)/(f) REOPENED (owner retraction 2026-12-11): the addendum-16 environmental verdict and the
Finder-occluder story were wrong - Finder had no relevance, and the user sees the flicker in
normal use; their 120fps recording and eyes are ground truth. The clean-desk nulls and the churn
correlation were misattribution. A per-present round ran (every-present dumps, star-flip template,
user session shape) and did not reproduce locally in either shape. Resolution: the owner reports
the flicker gone on the latest Metal build (user-confirmed 2026-12-11), so it is treated as
resolved-for-now, NOT root-caused; the per-present census protocol (NOITAFORGE_FLKCEN=1 paired
with a recording) is ready if it returns. The addendum-16 config audit stands as data but is not
a verdict. (e) closed game-side (addendum 16): a full-draw census (NOITAFORGE_DTRACE) over a
surviving fresh-new-game transition shows zero DrawElements and zero POINTS batches in the
transition window - the game issues no particle draws there, so nothing is droppable by the
backend.

### 3. Menu discrepancy method (closed by the addendum 14 fix)

The pre-fix discrepancy was real on both sides: thumbnail-scale reads and display scaling hid
low-contrast content, while the Metal frame genuinely lacked layers. The standing method is
unchanged and now passing: compare full-res side-by-side against a GL reference frame at the same
save and time of day, blend on, not argue from thumbnails. The post-fix Metal menu matches that
reference (stable stars, left slope streaks, centre rounded hills, right peaks, no band/slab).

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
- fbo290 alpha still zero in idle captures: the wand-firing capture that would prove sparks is
  owed (addendum 14).
- prog-branch unbound sampler still binds the black dummy; the white identity fix is FF-only
  (addendum 14).
- Multi-unit FF enable falls back to unit0 by rule; no evidence yet that the game enables
  multiple units in Metal mode (addendum 14).
- fbo290 mechanism found (addendum 17): premultiplied SRC_ALPHA/ONE with vertex alpha <=0.039
  accumulates alpha as colA^2, quantizing to 0 in 8-bit; host GL with identical factors gives the
  identical result, so content-side, not a backend fault; retired as defect. fbo293 retired: no
  writer exists in any census.
- Click delivery gap closed (feat/click-delivery): the sscanf action class in scripted_input
  lacked digits, so coordinate clicks never parsed on main-based builds; poc/metal already
  carried the parse fix, which made the backend framing a red herring. The gate's launcher step
  now asserts the first scripted click was consumed.
- Flint items (flint.md): all closed. Constructor decoupled (returns immediately unless
  NOITAFORGE_GL=metal; fatal GLBIND/exit(2) replaced by lazy non-fatal forwarders with capped
  log-once drops; init failure resets to GL; verified unset and =gl both launch and render on
  host GL). gltrans.c:1079/1187 warnings fixed and committed; the glmetal.m dead slot variable
  removed; gltest link got the inert stubs; full gate green on f06ef09 (all suites, launcher
  exit 0). The object-cache header dep-key has landed (engine/build.swift depKey, see Build
  notes). Remaining: the bundle repack warning (shipped app lags build/ until repacked).

## Supersampling and resolution experiment (closed 2026-12-11, dead end)

Question: can supersampling or a higher internal render resolution leverage the Metal
backend and make the work pay off? Answer: no.

- The internal_size knob is a device-pixel render-resolution control, not a supersample
  control. On a Retina display the 1280x720-point window has a 2560x1440-pixel drawable,
  so internal 2560 is a native 1:1 render (sharper, but no AA downscale step) and the only
  true SSAA candidate, internal 5120, collapses the UI to illegibility. There is no
  render-high / present-low path. Evidence: build/supersample-validation.md, captures in
  build/ss/.
- Quality: GL and Metal render byte-identically at both resolutions. Native 2560 is sharper
  than the 1280 blocky 2x upscale, but that is resolution, not anti-aliasing.
- Perf: 4x pixels changes nothing. fps, work and cpu stay flat at the ~120 plateau in both
  backends (metal work 8.3 vs gl 7.2 ms, swap 0.03 vs ~1.0). The frame is CPU-bound on the
  lifted GL emulation, not GPU-bound, so there is no GPU headroom for supersampling to
  leverage. Metal GPU-busy rises only about 20% (4.41 to 5.28 ms median) and stays inside
  the frame.
- Metal's reproducible edge on this workload remains its ~free swap (0.03 vs ~1.0 ms) plus
  correctness and robustness, not raw fps.
- Decision: the Metal engine work stays on poc/metal, parked (not merged, not deleted). The
  next levers are the audio phase and CPU/emulation optimization, which speeds up both
  backends. A deliberately GPU-bound scene would be needed to showcase Metal GPU headroom.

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
| NOITAFORGE_CLICKS="t:x,y;...;t:quit" | scripted clicks, t = seconds after first event poll; canonical fresh-save sequence 20:639,352;27:445,250 (a Continue entry shifts New Game one row: ~640,373). A pristine scratch save shows the first-launch release-notes dialog ~20 s after boot, covering the menu: use a started-once scratch dir or click Ok near (80,667); DEBUG_SKIP_RELEASE_NOTES is inert |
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
