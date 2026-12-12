/*
 * fmodbank.h - native C FMOD bank parser for the native backend
 * (poc/audio pass 6).
 *
 * Parses Noita's FEV (.bank) files into the resolver graph the native
 * backend consumes (STDT strings, EVTB events, TLNB timelines, TRNB
 * track ends, PMLB/PRMB parameter sheets, INST/EVIB instruments, BUS
 * chains and BEFB/PMEF effects for 3D min/max and named-bus routing,
 * WAIT/MUIT/SPIT playlist clip resolution to FSB5 samples), and emits
 * the same TSV record stream as poc/fmod-engine/gen_native_table.py.
 * With this loaded the TSV becomes a cache: NOITAFORGE_NATIVE_BANKS
 * alone suffices for runtime/fmod_native.c.
 *
 * Every chunk parser asserts exact byte consumption at bank format
 * 135 (all DLL version gates pass, see docs/AUDIO-POC.md passes 1-4);
 * per-kind ok/err counts are reported in NfParseCounts. Nothing
 * derived from game banks is written anywhere except a caller-chosen
 * TSV output stream (scratch paths only).
 */
#pragma once

#include <stdio.h>

typedef struct NfBankDb NfBankDb;

typedef struct {
    long inst_wait, inst_muit, inst_evis, inst_spit, evib, tlnb, pmlb, ctro;
    long befb, pmef, prmb, trnb, trtl, ctrl, curv, evtb, sb, bus, prop;
    long modb, spib, plst, sefb, snab, scef, map;
    long errors;
} NfParseCounts;

typedef struct {
    int events, params, segs, markers, clips, nestedclips, nsegs;
    int props_f, props_s, clips_cond, buses, playlist_clips;
    int clip_unresolved, nested_dropped, clip_gated_drop;
    int paramid_checked, paramid_ok;
    /* pass 7 modulator-graph records */
    int eventmbus, modbs, props, ctrls, curvs, maps, sefbs, snabs, ctros;
    int strguids, befbs;
    int mchain; /* pass 19: static master-bus chain records */
    int gbusnests; /* pass 8: GBUS own -> nested MBUS guid */
    int sheet_clips, sheetsnaps, sheet_unresolved; /* pass 11 PMLB layers */
    int scatters; /* pass 11 SPIB scatterers */
} NfTableStats;

/*
 * Load every *.bank file in dir (sorted by basename, first-wins
 * deduplication exactly like poc/fmod-engine/resolver.py), including
 * "Master Bank.strings.bank" STDT strings when present. counts (when
 * non-NULL) receives exact-consumption parse totals. Returns NULL on
 * fatal error (message in err).
 */
NfBankDb *nf_banks_load(const char *dir, NfParseCounts *counts,
                        char *err, size_t errcap);
void nf_banks_free(NfBankDb *db);

/*
 * Emit the resolver TSV stream (the gen_native_table.py format) to
 * out. Returns 0 on success. Stats (when non-NULL) receive record
 * counts identical in meaning to the generator's printed dict.
 */
int nf_banks_emit_tsv(NfBankDb *db, FILE *out, NfTableStats *stats);

/* FMOD_STUDIO_PARAMETER_ID for a parameter GUID (DLL 0x100b7c40). */
void nf_guid_to_param_id(const unsigned char guid[16],
                         unsigned int *id1, unsigned int *id2);
