/*
 * banktest.c - poc/fmod-engine harness for runtime/fmodbank.c.
 *
 *     banktest BANKDIR OUTFILE
 *
 * Parses every bank in BANKDIR with the C bank parser, writes the
 * resolver TSV stream to OUTFILE (scratch path; derived from game
 * banks, never commit it) and prints per-chunk exact-consumption
 * counts plus record stats for diffing against
 * poc/fmod-engine/chunks.py check and gen_native_table.py output.
 */
#include <stdio.h>
#include <stdlib.h>

#include "../../runtime/fmodbank.h"

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: banktest BANKDIR OUTFILE\n");
        return 2;
    }
    NfParseCounts counts;
    char err[256] = {0};
    NfBankDb *db = nf_banks_load(argv[1], &counts, err, sizeof err);
    if (!db) {
        fprintf(stderr, "load failed: %s\n", err);
        return 1;
    }
    FILE *out = fopen(argv[2], "w");
    if (!out) {
        fprintf(stderr, "cannot open out file\n");
        return 1;
    }
    NfTableStats stats;
    nf_banks_emit_tsv(db, out, &stats);
    fclose(out);
    printf("INST-wait  ok=%-6ld\n", counts.inst_wait);
    printf("INST-muit  ok=%-6ld\n", counts.inst_muit);
    printf("INST-spit  ok=%-6ld\n", counts.inst_spit);
    printf("INST-evis  ok=%-6ld\n", counts.inst_evis);
    printf("EVIB       ok=%-6ld\n", counts.evib);
    printf("TLNB       ok=%-6ld\n", counts.tlnb);
    printf("PMLB       ok=%-6ld\n", counts.pmlb);
    printf("CTRO       ok=%-6ld\n", counts.ctro);
    printf("BEFB       ok=%-6ld\n", counts.befb);
    printf("PMEF       ok=%-6ld\n", counts.pmef);
    printf("PRMB       ok=%-6ld\n", counts.prmb);
    printf("TRNB       ok=%-6ld\n", counts.trnb);
    printf("TRTL       ok=%-6ld\n", counts.trtl);
    printf("CTRL       ok=%-6ld\n", counts.ctrl);
    printf("CURV       ok=%-6ld\n", counts.curv);
    printf("EVTB       ok=%-6ld\n", counts.evtb);
    printf("*SB        ok=%-6ld\n", counts.sb);
    printf("BUS        ok=%-6ld\n", counts.bus);
    printf("PROP       ok=%-6ld\n", counts.prop);
    printf("MODB       ok=%-6ld\n", counts.modb);
    printf("SPIB       ok=%-6ld\n", counts.spib);
    printf("PLST       ok=%-6ld\n", counts.plst);
    printf("SEFB       ok=%-6ld\n", counts.sefb);
    printf("SNAB       ok=%-6ld\n", counts.snab);
    printf("SCEF       ok=%-6ld\n", counts.scef);
    printf("MAP        ok=%-6ld\n", counts.map);
    printf("errors     err=%ld\n", counts.errors);
    printf("paramid    ok=%d/%d\n", stats.paramid_ok, stats.paramid_checked);
    printf("events=%d params=%d buses=%d segs=%d markers=%d clips=%d clips_cond=%d "
           "playlist_clips=%d "
           "nestedclips=%d nsegs=%d props_f=%d props_s=%d unresolved=%d "
           "nested_dropped=%d gated_drop=%d\n",
           stats.events, stats.params, stats.buses, stats.segs, stats.markers, stats.clips,
           stats.clips_cond, stats.playlist_clips, stats.nestedclips, stats.nsegs, stats.props_f,
           stats.props_s, stats.clip_unresolved, stats.nested_dropped,
           stats.clip_gated_drop);
    printf("eventmbus=%d modbs=%d props=%d ctrls=%d curvs=%d maps=%d sefbs=%d snabs=%d ctros=%d strguids=%d befbs=%d gbusnests=%d\n",
           stats.eventmbus, stats.modbs, stats.props, stats.ctrls, stats.curvs,
           stats.maps, stats.sefbs, stats.snabs, stats.ctros, stats.strguids, stats.befbs,
           stats.gbusnests);
    printf("sheet_clips=%d sheetsnaps=%d sheet_unresolved=%d scatters=%d\n",
           stats.sheet_clips, stats.sheetsnaps, stats.sheet_unresolved, stats.scatters);
    nf_banks_free(db);
    return counts.errors ? 1 : 0;
}
