# The measured GL surface (2026-12-10)

What Noita actually asks of an OpenGL implementation, measured from real sessions on this
machine and from the install's static artifacts, as the input to the Metal-backend decision.
An earlier reviewer's guess ("~20 GL functions, 15-20 shaders") and an early measurement of
ours that only reached the main menu (43 functions) are both wrong; the numbers below replace
them. Everything here is reproducible with the env switches named in each section.

## Method

Three instrumented runs and one static pass:

- `NOITAFORGE_COUNT_IMPORTS=<file>` (runtime/rt.c): per-import call counts for every thunk the
  game's loader creates, including names it only looked up (count 0 = looked up, never called).
- `NOITAFORGE_GLSURVEY=<file>` (runtime/rt.c): every opengl32.dll call's first 8 raw stack
  slots, deduplicated with counts — the state census, full argument visibility.
- `NOITAFORGE_SHADER_DIR=<dir>` (runtime/opengl32.c glShaderSource): every shader source the
  game compiles, dumped as compiled. The dump is gated on a current GL context (the thunk
  returns early without one), so it only records while the game is rendering.
- Sessions: a scripted play session (menu, new game, world, movement, wand fire, UI keys) and
  three perfbench scenes (`SCENE=heavy`, `jungle`, `snow_fire` via tools/perfbench.sh, which
  start a loaded world directly with `-no_logo_splashes -gamemode 0`; the scenes need
  `tools/perfbench.sh install` first, the benchmark mod is not in a fresh game dir):
  lava/oil/acid floods
  with fire, steam and explosions; jungle mobs with damage and fire; snow cave fires. 1800+
  measured frames each.
- Static: noita.exe's PE import table, its loader name table (the null-terminated `gl*` strings
  its GL loader resolves), and data.wak's shader files (tools/glsurvey.py extraction).

An earlier menu-only run is recorded here only as the caution it is: it undercounted the called
set and missed glPushAttrib/glPopAttrib, glUniform4fv/4f, glBlendFuncSeparate-heavy paths and
the program delete/relink churn entirely.

## The called surface: 53 functions

Merged call counts over the four sessions (build/glmeasure/merged_calls.tsv; the raw per-run
files sit beside it). `wglGetProcAddress` is the game's loader resolving names at startup, not
rendering.

| calls | function | | calls | function |
| --- | --- | --- | --- | --- |
| 19,306,295 | glDisable | | 127,012 | glViewport |
| 17,373,662 | glActiveTexture | | 127,008 | glPushAttrib |
| 16,860,366 | glUseProgram | | 127,008 | glPopAttrib |
| 13,432,482 | glBindTexture | | 126,341 | glUniform4fv |
| 13,430,210 | glEnable | | 88,136 | glTexSubImage2D |
| 8,686,831 | glUniform1i | | 71,952 | glClearColor |
| 8,524,731 | glUniform2f | | 71,952 | glClear |
| 6,968,148 | glEnableClientState | | 49,750 | glBufferData |
| 6,968,148 | glDisableClientState | | 45,860 | glUniform4f |
| 2,329,569 | glVertexPointer | | 28,236 | glOrtho |
| 2,329,569 | glDrawArrays | | 28,236 | glMatrixMode |
| 2,329,569 | glColorPointer | | 28,236 | glLoadIdentity |
| 2,309,010 | glTexCoordPointer | | 28,224 | glClientActiveTexture |
| 1,228,110 | glBlendFuncSeparate | | 6,127 | glTexImage2D |
| 1,101,459 | glBlendFunc | | 6,127 | glGenTextures |
| 3,688 | wglGetProcAddress | | 1,232 | glShaderSource / glCreateShader / glCompileShader / glAttachShader / glGetShaderiv |
| 254,096 | glBindFramebuffer | | 616 | glCreateProgram / glLinkProgram / glGetProgramiv |
| 207,080 | glTexParameteri | | 528 / 264 | glDeleteShader / glDeleteProgram |
| 197,568 | glUniform1f | | 275 | glGetUniformLocation |
| 167,708 | glBindBuffer | | 81 | glDeleteTextures |
| | | | 48 / 40 / 40 / 40 | glGenBuffers / glGenFramebuffers / glFramebufferTexture2D / glCheckFramebufferStatus |
| | | | 16 / 4 | glGetString / glScalef |

All four sessions called exactly this set (heavy ⊇ jungle ⊇ snow_fire ⊇ play session). The
hand-written bridge entries glMapBuffer/glUnmapBuffer/glGetBufferPointerv/
glMultiDrawElements(BaseVertex) and the sync family (glFenceSync/glClientWaitSync/glIsSync)
were never called in any session, and neither was glReadPixels or any drawElements variant.

Scope caveat: that set is what the menu and perfbench scenes reach. glScissor, outside it,
shows up on the world-transition path and is implemented in the Metal backend (it tracks the
scissor rect in Metal mode and forwards to libGL otherwise).

## Static reconciliation: what the game *can* call

- noita.exe imports nothing from opengl32.dll directly (its import table: KERNEL32 52, USER32 1,
  lua51 171, SDL2 66, SHELL32 3, COMDLG32 1, ole32 1, MSVCP120 141, MSVCR120 131, WS2_32 12,
  fmod 7, fmodstudio 35, steam_api 9, WININET 6, SHLWAPI 1, WINMM 1). Every GL entry goes
  through the game's own loader.
- The loader's name table holds 1,044 `gl*` names; it resolves them at startup (wglGetProcAddress
  / GetProcAddress). 583 of them are names the macOS legacy headers declare, so today's bridge
  provides those and returns NULL for the other 461 — a configuration the game already survives
  in daily play, which is direct evidence its renderer never calls what the loader cannot hand
  it.
- Of the 583 provided, the sessions call 53. The remaining 530 are legacy fixed-function and
  rarely-reached entry points (glColor3b, glFogf, glAccum, display lists, ...): the loader
  queries them like boilerplate, but no session path calls them, and the renderer's draw path
  for every biome and effect is the same 53-function pipeline with different textures/shaders.
- Residual risk, stated plainly: reachability of those 530 was not proven statically (mapping
  indirect call sites through the loader's pointer table in the lifted code is open-ended RE);
  it is bounded by (a) four sessions covering menu, world, fluids, fire, explosions, mobs and
  snow, (b) the game's own NULL tolerance for 461 names, and (c) the fallback: the Metal
  backend logs the first call of any GL name it does not implement, and NOITAFORGE_GL=gl
  returns to today's host-GL path.

## Shaders: GLSL 1.10, fixed-function dialect, small and static

- data.wak ships 24 shader files (23 compiled + common.frag, a library that is never compiled
  alone). Sizes 210 B to 26,012 B (post_final.frag), 38,940 B total.
- Per session the game compiles 176 shader objects into 88 programs (default.vert paired with
  one fragment shader each); the heavy scene compiles 352 into 176 and then deletes 176 shaders
  and 88 programs — programs are hot-swapped on scene change, so the backend must support
  glDeleteShader/glDeleteProgram, not just create/link.
- 44 distinct runtime sources = the 23 files compiled under two define permutations each
  (PIXEL_ART_FILTER for sprites, HIQ for post effects; post_final.frag under four: DITHER x
  HIQ). Both permutations of a pair are compiled up front and selected by the graphics setting;
  nothing is compiled mid-play in vanilla. Mods can add shaders (the loader is generic), so the
  backend translates whatever source arrives, not a fixed table.
- Dialect: `#version 110` everywhere. Fixed-function built-ins: gl_Position, gl_FrontColor,
  gl_Color, gl_Vertex, gl_MultiTexCoord0/1, gl_TexCoord[0..1], gl_ProjectionMatrix,
  gl_ModelViewMatrix. Fragment side: gl_FragColor, texture2D, and a small math set (clamp, mix,
  max, min, floor, fract, step, sqrt, sin, pow, length, dot, smoothstep, mod). Control flow:
  if/else and simple for loops. Preprocessor: #define NAME, #ifdef/#ifndef, #else, #endif — no
  parameterized macros, no arithmetic #if. No structs, no arrays of uniforms, no shadow/cube/3D
  samplers, no transform feedback.
- Uniforms actually set at runtime: 13 (program, name) locations queried; updates are
  glUniform1i (sampler units, 19 location/value pairs), glUniform2f (per-frame vec2s: camera,
  viewport, deltas), glUniform1f, glUniform4f, glUniform4fv (count 1). No matrix uniforms: the
  matrices arrive through the fixed-function state (glOrtho/glScalef/glLoadIdentity/glMatrixMode
  only).

## State surface (the census)

- Textures: GL_TEXTURE_2D only. Uploads internalformat/format GL_RGBA, type GL_UNSIGNED_BYTE,
  8x8 up to 1024x1024 (452 distinct (format, size) tuples); glTexSubImage2D for streaming
  (incl. 431x242 and 1024x1024). Filters: MIN/MAG = LINEAR or NEAREST; WRAP_S/T =
  CLAMP_TO_EDGE, REPEAT, MIRRORED_REPEAT. Up to 13 texture units (GL_TEXTURE0..12),
  glClientActiveTexture for unit 0/1 on the texcoord path.
- Framebuffers: GL_FRAMEBUFFER with 10 named FBOs plus default; attachments are
  GL_COLOR_ATTACHMENT0 <- GL_TEXTURE_2D only (no depth/stencil renderbuffers anywhere);
  glCheckFramebufferStatus always queried (never fails in practice). Post-processing chain:
  viewport sizes 1280x720, 431x242, 320x180 (internal render targets).
- Buffers: GL_ARRAY_BUFFER (binds of 0/11/12; glBufferData GL_DYNAMIC_DRAW, sizes ~0.9-3.8 KB,
  re-uploaded ~50k times) and GL_PIXEL_PACK_BUFFER (0..10, offset readbacks prepared but no
  glMapBuffer/glReadPixels calls observed). Vertex data mostly comes from client-side arrays:
  interleaved strides 12/20/28/36 bytes (pos vec2 float, color 4x ubyte, uv vec2/vec4 float),
  also VBO-offset pointers.
- Draw calls: glDrawArrays with GL_TRIANGLES / GL_TRIANGLE_STRIP / GL_QUADS (mode 0x7, ~8% of
  heavy-scene draws; build/glmeasure/heavy/glsurvey.tsv).
- Blend: GL_BLEND on; glBlendFunc (SRC_ALPHA, ONE_MINUS_SRC_ALPHA), (SRC_ALPHA, ONE),
  (ONE, ONE); glBlendFuncSeparate (SRC_ALPHA, ONE_MINUS_SRC_ALPHA, SRC_ALPHA, ONE) premultiplied,
  (SRC_ALPHA, ONE, ZERO, ONE), (ZERO, ONE, ONE, ONE).
- Enabled caps: GL_TEXTURE_2D, GL_BLEND, GL_DEPTH_TEST never enabled in any session; client
  arrays VERTEX/COLOR/TEXTURE_COORD enabled+disabled per batch. glPushAttrib/glPopAttrib used
  only with GL_VIEWPORT_BIT.
- Clears: GL_COLOR_BUFFER_BIT (0,0,0,0) and GL_COLOR|GL_DEPTH (0,0,0,1). No stencil.
- Fixed-function matrices: glMatrixMode(GL_PROJECTION) + glLoadIdentity + glOrtho (3 distinct
  frusta) and glScalef(1,-1,1) once; that is the whole matrix story.
- Errors/objects: glGenTextures 1-per-call, glGenBuffers/FBOs 1-per-call; glGetString queried
  for VENDOR/RENDERER/VERSION/EXTENSIONS only.

## Decision

Targeted shim (option A). The measured surface is 53 functions of legacy 2.1 + the FBO/sync
extensions, the shader dialect is a 24-file fixed-function GLSL 1.10 subset with a four-line
preprocessor, and the state surface above is small enough to own outright. ANGLE would import a
shader translator and a GL implementation to reproduce exactly this subset, at a dependency
weight the measurement does not justify; SPIRV-Cross does not take GLSL 1.10 with
fixed-function built-ins anyway, so the translation has to be written either way. The shim
therefore implements the measured set natively on Metal, translates the arriving GLSL with a
small translator covering the measured dialect, and keeps host GL one env switch away
(NOITAFORGE_GL=gl). Names outside the measured set keep behaving as they do today for the 461
the loader already tolerates as NULL. The generated bridge guards the rest in Metal mode:
each thunk probes for a glmetal implementation (weak gl_host_fn address comparison) and, when
the backend has none, logs the name once and returns instead of calling libGL.
