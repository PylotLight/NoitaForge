#!/usr/bin/env python3
"""Pass 28 paired audio-stream comparison (docs/AUDIO-PASS-27.md rows 1-2).

Inputs are JSONL paired captures from the bridge boundary in
runtime/fmod.c (NOITAFORGE_AUDIO_PAIR): the same hooks fire for the
native backend and for stock FMOD (NOITAFORGE_AUDIO=fmod), so the two
streams join on (event path, start order), never on raw handles
(handles are renumbered freely between runs; the self-test proves a
renumbered clean pair reports zero discrepancies).

    python3 poc/fmod-engine/scenediff.py compare STOCK.jsonl NATIVE.jsonl \
        [--bank-table group.bank.tsv] [--native-log native.stderr.log] \
        [--out report.tsv]
    python3 poc/fmod-engine/scenediff.py --self-test

compare emits a severity-ranked TSV: one primary (first-divergence)
row per discrepant event path, plus instance-level gain/route rows.
Classes: NO_REQUEST LOOKUP REJECTED NO_CHILD NO_PCM STOLEN BURIED
ROUTE LOW_SOLO GAIN_HOT LOOP_TRUNCATED MISSING_CALLBACK LATE EXTRA
STUCK UNKNOWN.  The optional native admission log (stderr lines
"[pair-native] op=... ..." from runtime/fmod_native.c) supplies
reasons the bridge cannot see (gate block, voice failure, 3D att).
--self-test injects the seven defect types from the Pass 27 brief
(dropped start, wrong gain, wrong bus, truncated loop, missing
callback, buried under mix, extra spurious event) into synthetic
paired streams and requires exact automatic classification of all
seven, plus a clean renumbered control with zero discrepancies.
"""
import json
import math
import sys
from collections import Counter, defaultdict

SEVERITY = {
    "NO_REQUEST": 100, "LOOKUP": 90, "EXTRA": 88, "REJECTED": 85,
    "NO_CHILD": 82, "NO_PCM": 80, "STOLEN": 78, "BURIED": 75,
    "ROUTE": 72, "LOW_SOLO": 68, "GAIN_HOT": 66, "LOOP_TRUNCATED": 62,
    "MISSING_CALLBACK": 58, "PARAM": 64, "LATE": 45, "STUCK": 50,
    "UNKNOWN": 40, "CALLBACK_COUNT": 55,
}
GAIN_DB_LIMIT = 3.0        # Pass 27: >3 dB level deviation flags
BURIED_CONTRAST_DB = -6.0  # lost contrast vs stock
LATE_UPD = 30              # ~0.5 s at 60 updates/s


def load_jsonl(path):
    recs = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line:
                recs.append(json.loads(line))
    return recs


def load_native_log(path):
    """Parse '[pair-native] op=.. key=value ..' stderr lines."""
    out = []
    if not path:
        return out
    with open(path, errors="replace") as f:
        for line in f:
            if "[pair-native]" not in line:
                continue
            body = line.split("[pair-native]", 1)[1].strip()
            rec = {}
            for tok in body.split():
                if "=" in tok:
                    k, v = tok.split("=", 1)
                    try:
                        rec[k] = float(v) if any(c in v for c in ".e") else int(v)
                    except ValueError:
                        rec[k] = v
            if rec.get("op"):
                out.append(rec)
    return out


def load_bank_table(path):
    """EVENT -> (min_dist, max_dist, rolloff), EVENT -> bus, from an emitted TSV."""
    dist, bus = {}, {}
    if not path:
        return dist, bus
    with open(path) as f:
        for line in f:
            r = line.rstrip("\n").split("\t")
            if r[0] == "EVENT" and len(r) >= 6:
                roll = int(r[11]) if len(r) >= 12 else 1
                dist[r[2]] = (float(r[4]), float(r[5]), roll)
            elif r[0] == "BUS" and len(r) >= 3:
                bus[r[1]] = r[2]
    return dist, bus


def att_at(dist, mind, maxd, rolloff=1):
    """Stock PAN rolloff gain (pass 28 probe-measured laws; the guest's
    System_Set3DSettings distancefactor does not affect Studio events,
    so no factor is applied on either side)."""
    if maxd <= 0 or dist <= mind:
        return 1.0
    if rolloff == 2:  # inverse, distance clamped at max
        return mind / min(dist, maxd) if mind > 0 else 1.0
    if dist >= maxd:
        return 0.0
    x = (dist - mind) / (maxd - mind)
    if rolloff == 0:  # linear-squared
        return (1.0 - x) ** 2
    if rolloff == 3 and mind > 0:  # inverse-tapered (fitted onset/power)
        taper = 1.0 if x <= 0.75 else ((1.0 - x) / 0.25) ** 2
        return (mind / dist) * taper
    return 1.0 - x


def summarize(recs):
    """Per-handle instance aggregation in stream (seq) order."""
    insts = {}
    order = []
    bus_by_handle = {}
    bus_state = {}  # bus path -> [volume, paused]
    listener = None
    set3d = (1.0, 1.0, 1.0)
    lookups = Counter()

    def get_inst(h, path=None):
        if h not in insts:
            rec = {"handle": h, "path": path, "params": {}, "volumes": [],
                   "pos3d": None, "start": None, "callbacks": Counter(),
                   "first_played_upd": None, "stop_upd": None,
                   "release_upd": None, "destroyed_upd": None,
                   "bus": None, "att": None, "contrast_db": None,
                   "gain": None, "listener": None, "set3d_b": None,
                   "raw_dist": None, "upd0": None}
            insts[h] = rec
            order.append(rec)
        if path and not insts[h]["path"]:
            insts[h]["path"] = path
        return insts[h]

    for r in recs:
        op = r.get("op")
        if op == "getBus" and r.get("handle"):
            bus_by_handle[r["handle"]] = r.get("path")
            bus_state.setdefault(r.get("path"), [1.0, 0])
        elif op == "bus_setVolume" and r.get("handle") in bus_by_handle:
            bus_state.setdefault(bus_by_handle[r["handle"]], [1.0, 0])[0] = r.get("val", 1.0)
        elif op == "bus_setPaused" and r.get("handle") in bus_by_handle:
            bus_state.setdefault(bus_by_handle[r["handle"]], [1.0, 0])[1] = r.get("val", 0)
        elif op == "setListenerAttributes":
            listener = (r.get("x"), r.get("y"), r.get("z"))
        elif op == "set3DSettings":
            set3d = (r.get("a"), r.get("b"), r.get("c"))
        elif op == "getEvent" and r.get("ret"):
            lookups[r.get("path")] += 1
        elif op in ("createInstance", "start", "stop", "release",
                    "setParameterByName", "setParameterByID", "setVolume",
                    "setPaused", "set3DAttributes", "setTimelinePosition",
                    "setCallback", "callback"):
            h = r.get("handle")
            if h is None:
                continue
            inst = get_inst(h, r.get("path"))
            if inst["upd0"] is None:
                inst["upd0"] = r.get("upd")
            if op == "createInstance":
                if r.get("bus"):
                    inst["bus"] = r["bus"]
            elif op == "setParameterByName":
                inst["params"][r.get("name")] = r.get("val")
            elif op == "setParameterByID":
                inst["params"]["id:%s/%s" % (r.get("id1"), r.get("id2"))] = r.get("val")
            elif op == "setVolume":
                inst["volumes"].append(r.get("val"))
            elif op == "set3DAttributes":
                inst["pos3d"] = (r.get("x"), r.get("y"), r.get("z"))
            elif op == "start":
                inst["start"] = r
                inst["listener"] = listener
                inst["set3d_b"] = set3d[1]
                if r.get("bus"):
                    inst["bus"] = r["bus"]
                inst["att"] = r.get("att")
                inst["contrast_db"] = r.get("contrast_db")
                inst["gain"] = r.get("gain")
                if inst["pos3d"] and listener and None not in inst["pos3d"] and None not in listener:
                    inst["raw_dist"] = math.sqrt(sum((a - b) ** 2 for a, b in zip(inst["pos3d"], listener)))
                # snapshot the bus state at Start for routing checks
                bp = inst["bus"]
                inst["bus_state_at_start"] = list(bus_state.get(bp, [1.0, 0])) if bp else None
            elif op == "stop" and inst["stop_upd"] is None:
                inst["stop_upd"] = r.get("upd")
            elif op == "release" and inst["release_upd"] is None:
                inst["release_upd"] = r.get("upd")
            elif op == "callback":
                cb = r.get("cb", "?")
                inst["callbacks"][cb] += 1
                if cb == "SOUND_PLAYED" and inst["first_played_upd"] is None:
                    inst["first_played_upd"] = r.get("upd")
                if cb == "DESTROYED":
                    inst["destroyed_upd"] = r.get("upd")
    return {"instances": [i for i in order if i["start"]], "all": order,
            "lookups": lookups, "bus_state": bus_state}


def db_of(native, stock):
    if native is None or stock is None or native <= 0 or stock <= 0:
        return None
    return 20.0 * math.log10(native / stock)


def analyze(stock_recs, native_recs, bank_dist=None, bank_bus=None, native_log=None):
    bank_dist = bank_dist or {}
    bank_bus = bank_bus or {}
    native_log = native_log or []
    s = summarize(stock_recs)
    n = summarize(native_recs)
    # routing fallback for instance bus: bank table EVENT->bus
    for stream in (s, n):
        for inst in stream["all"]:
            if not inst["bus"] and inst["path"] in bank_bus:
                inst["bus"] = bank_bus[inst["path"]]
            if inst["start"] and inst["bus"] and not inst.get("bus_state_at_start"):
                bp = inst["bus"]
                inst["bus_state_at_start"] = list(stream["bus_state"].get(bp, [1.0, 0]))
    by_path_s, by_path_n = defaultdict(list), defaultdict(list)
    for inst in s["instances"]:
        by_path_s[inst["path"]].append(inst)
    for inst in n["instances"]:
        by_path_n[inst["path"]].append(inst)
    # native admission reasons per path, first-seen order
    admit = defaultdict(list)
    for rec in native_log:
        if rec.get("path"):
            admit[rec["path"]].append(rec)
    rows = []

    def emit(cls, path, si, ni, detail):
        def cnt(lst, cb):
            return sum(i["callbacks"].get(cb, 0) for i in lst)
        rows.append({
            "severity": SEVERITY.get(cls, 40), "class": cls, "path": path,
            "stock_starts": len(si), "native_starts": len(ni),
            "stock_played": cnt(si, "SOUND_PLAYED"), "native_played": cnt(ni, "SOUND_PLAYED"),
            "stock_started": cnt(si, "STARTED"), "native_started": cnt(ni, "STARTED"),
            "first_stock_upd": si[0]["start"].get("upd") if si else "",
            "first_native_upd": ni[0]["start"].get("upd") if ni else "",
            "detail": detail})

    for path in sorted(set(by_path_s) | set(by_path_n), key=lambda p: (p or "")):
        si, ni = by_path_s.get(path, []), by_path_n.get(path, [])
        adm = admit.get(path, [])
        reasons = Counter(r.get("reason") for r in adm if r.get("op") == "voice_fail")
        blocked = any(r.get("op") == "start_blocked" for r in adm)
        no_child = any(r.get("op") == "start_no_child" for r in adm)
        s_play = sum(i["callbacks"].get("SOUND_PLAYED", 0) for i in si)
        n_play = sum(i["callbacks"].get("SOUND_PLAYED", 0) for i in ni)
        s_failed = sum(i["callbacks"].get("START_FAILED", 0) for i in si)
        n_failed = sum(i["callbacks"].get("START_FAILED", 0) for i in ni)
        # distance attenuation per matched pair (bank min/max if known)
        mind, maxd, rolloff = bank_dist.get(path, (0.0, 0.0, 1))
        dist_note = ""
        buried_dist = False
        for a, b in zip(si, ni):
            for tag, inst in (("stock", a), ("native", b)):
                if inst["att"] is None and inst["raw_dist"] is not None and maxd > 0:
                    inst["att"] = att_at(inst["raw_dist"], mind, maxd, rolloff)
            if ni and si:
                # native sys_set3d is ignored today: effective factor 1
                if b["att"] is not None and b["att"] == 0.0 and (a["att"] is None or a["att"] > 0.0):
                    buried_dist = True
                    dist_note = ("native 3D att=0 raw_dist=%s set3d_b stock=%s native=%s"
                                 % (b["raw_dist"], a["set3d_b"], b["set3d_b"]))
        contrast = [i["contrast_db"] for i in ni if i["contrast_db"] is not None]
        s_contrast = [i["contrast_db"] for i in si if i["contrast_db"] is not None]
        buried_contrast = bool(contrast and s_contrast and
                               min(contrast) - max(s_contrast) < BURIED_CONTRAST_DB)
        # --- first-divergence classification, in causal order ---
        if si and not ni:
            if n["lookups"].get(path):
                emit("LOOKUP", path, si, ni, "native getEvent failures=%d stock ok" % n["lookups"].get(path))
            else:
                emit("NO_REQUEST", path, si, ni,
                     "stock starts=%d played=%d, native starts=0 (no matching request)" % (len(si), s_play))
            continue
        if ni and not si:
            emit("EXTRA", path, si, ni, "native starts=%d played=%d, stock starts=0" % (len(ni), n_play))
            continue
        if blocked or (n_failed > s_failed and n_play == 0 and s_play > 0):
            emit("REJECTED", path, si, ni,
                 "native START_FAILED=%d stock=%d blocked=%s" % (n_failed, s_failed, blocked))
            continue
        if reasons.get("decode") or reasons.get("bank") or reasons.get("sample_info") or reasons.get("empty_sample") or reasons.get("source_range"):
            bad = {k: v for k, v in reasons.items() if v}
            emit("NO_PCM", path, si, ni, "native voice_fail reasons=%s played stock/native=%d/%d" % (bad, s_play, n_play))
            continue
        if reasons.get("cap_all_beds"):
            emit("STOLEN", path, si, ni, "native voice cap skipped clips (all beds), played=%d/%d" % (s_play, n_play))
            continue
        if buried_dist or buried_contrast:
            emit("BURIED", path, si, ni, dist_note or
                 "contrast native=%s stock=%s (lost >%g dB in mix)" % (contrast, s_contrast, -BURIED_CONTRAST_DB))
            continue
        if no_child and n_play == 0 and s_play > 0:
            emit("NO_CHILD", path, si, ni, "native starts voiced no clips (start_no_child), played=0 stock=%d" % s_play)
            continue
        # instance-level comparisons over order-matched pairs
        inst_rows = []
        for idx, (a, b) in enumerate(zip(si, ni)):
            # bus routing (explicit per-instance bus, else bus-state at start)
            if a["bus"] and b["bus"] and a["bus"] != b["bus"]:
                inst_rows.append(("ROUTE", "instance %d bus stock=%s native=%s" % (idx, a["bus"], b["bus"])))
            elif a.get("bus_state_at_start") and b.get("bus_state_at_start"):
                (sv, sp), (nv, np_) = a["bus_state_at_start"], b["bus_state_at_start"]
                d = db_of(nv, sv)
                if sp != np_ or (d is not None and abs(d) > GAIN_DB_LIMIT):
                    inst_rows.append(("ROUTE", "instance %d bus %s state stock v=%s p=%s native v=%s p=%s"
                                      % (idx, a["bus"], sv, sp, nv, np_)))
            # gain: explicit gain field, else last setVolume before/at start
            sg = a["gain"] if a["gain"] is not None else (a["volumes"][-1] if a["volumes"] else 1.0)
            ng = b["gain"] if b["gain"] is not None else (b["volumes"][-1] if b["volumes"] else 1.0)
            d = db_of(ng, sg)
            if d is not None and abs(d) > GAIN_DB_LIMIT:
                inst_rows.append(("LOW_SOLO" if d < 0 else "GAIN_HOT",
                                  "instance %d gain stock=%s native=%s (%+.1f dB)" % (idx, sg, ng, d)))
            # loop truncation: fewer played callbacks AND much shorter life
            sp_n = a["callbacks"].get("SOUND_PLAYED", 0)
            np_n = b["callbacks"].get("SOUND_PLAYED", 0)
            s_end = a["destroyed_upd"] or a["stop_upd"] or a["start"].get("upd")
            n_end = b["destroyed_upd"] or b["stop_upd"] or b["start"].get("upd")
            s_dur = (s_end or 0) - (a["start"].get("upd") or 0)
            n_dur = (n_end or 0) - (b["start"].get("upd") or 0)
            if np_n < sp_n and s_dur > 0 and n_dur < 0.5 * s_dur:
                inst_rows.append(("LOOP_TRUNCATED",
                                  "instance %d played stock=%d native=%d life upd stock=%d native=%d"
                                  % (idx, sp_n, np_n, s_dur, n_dur)))
            elif np_n != sp_n and np_n == 0 and sp_n > 0:
                inst_rows.append(("MISSING_CALLBACK",
                                  "instance %d played stock=%d native=0 (started both)" % (idx, sp_n)))
            elif np_n != sp_n:
                inst_rows.append(("CALLBACK_COUNT",
                                  "instance %d played stock=%d native=%d" % (idx, sp_n, np_n)))
            # late first attack, relative to this path's median offset
            # (boot/update pacing differs systematically between runs)
            if a["first_played_upd"] is not None and b["first_played_upd"] is not None:
                du = b["first_played_upd"] - a["first_played_upd"]
                offs = sorted(bb["first_played_upd"] - aa["first_played_upd"]
                              for aa, bb in zip(si, ni)
                              if aa["first_played_upd"] is not None and bb["first_played_upd"] is not None)
                med = offs[len(offs) // 2] if offs else 0
                if abs(du - med) > LATE_UPD:
                    inst_rows.append(("LATE", "instance %d first PLAYED upd delta=%d (path median %d)" % (idx, du, med)))
        # primary row = highest severity instance row, if any
        if inst_rows:
            inst_rows.sort(key=lambda kv: -SEVERITY.get(kv[0], 40))
            emit(inst_rows[0][0], path, si, ni, inst_rows[0][1])
            for cls, detail in inst_rows[1:]:
                emit(cls, path, si, ni, detail)
            continue
        if len(si) != len(ni):
            emit("EXTRA" if len(ni) > len(si) else "NO_REQUEST", path, si, ni,
                 "start counts stock=%d native=%d played=%d/%d" % (len(si), len(ni), s_play, n_play))
            continue
        if s_play != n_play:
            emit("CALLBACK_COUNT", path, si, ni, "played stock=%d native=%d, starts equal" % (s_play, n_play))
            continue
        # stuck: stock stopped, native instance never stopped/released
        for a, b in zip(si, ni):
            if a["stop_upd"] is not None and b["stop_upd"] is None and b["destroyed_upd"] is None:
                emit("STUCK", path, si, ni, "stock stopped at upd=%s, native still open at stream end" % a["stop_upd"])
                break
    rows.sort(key=lambda r: (-r["severity"], r["path"] or "", r["class"]))
    for i, r in enumerate(rows, 1):
        r["rank"] = i
    return rows


def write_report(rows, out_path):
    cols = ["rank", "severity", "class", "path", "stock_starts", "native_starts",
            "stock_played", "native_played", "stock_started", "native_started",
            "first_stock_upd", "first_native_upd", "detail"]
    with open(out_path, "w") as f:
        f.write("\t".join(cols) + "\n")
        for r in rows:
            f.write("\t".join(str(r.get(c, "")) for c in cols) + "\n")


# ---------------------------------------------------------------- self-test

def synth_stream(native=False, **kw):
    """One clean instance of event:/collision/rock plus a quiet bed."""
    h = kw.get("handle", 777)
    recs = [{"seq": 0, "t": 0.0, "upd": 0, "backend": "native" if native else "fmod",
             "op": "header", "pair_version": 1}]
    seq = 0

    def add(op, upd, **f):
        nonlocal seq
        seq += 1
        r = {"seq": seq, "t": upd / 60.0, "upd": upd,
             "backend": "native" if native else "fmod", "op": op}
        r.update(f)
        recs.append(r)

    add("getBus", 0, path="bus:/game_sfx", handle=h + 9000, ret=0)
    add("createInstance", 10, path="event:/collision/rock", handle=h, ret=0, bus=kw.get("bus", "bus:/game_sfx"))
    add("setVolume", 11, path="event:/collision/rock", handle=h,
        val=kw.get("vol", 1.0), ret=0)
    add("setParameterByName", 11, path="event:/collision/rock", handle=h,
        name="intensity", val=0.6, seek=0, ret=0)
    add("start", 12, path="event:/collision/rock", handle=h, ret=0,
        **({"att": kw["att"]} if "att" in kw else {}),
        **({"contrast_db": kw["contrast_db"]} if "contrast_db" in kw else {}),
        bus=kw.get("bus", "bus:/game_sfx"))
    for k in range(kw.get("played", 3)):
        add("callback", 13 + 60 * k, path="event:/collision/rock", handle=h,
            cb_type=0x2000, cb="SOUND_PLAYED")
    add("callback", 12, path="event:/collision/rock", handle=h, cb_type=8, cb="STARTED")
    if not kw.get("no_stop"):
        add("stop", kw.get("end_upd", 400), path="event:/collision/rock", handle=h, mode=1, ret=0)
        add("callback", kw.get("end_upd", 400), path="event:/collision/rock", handle=h,
            cb_type=0x20, cb="STOPPED")
        add("callback", kw.get("end_upd", 401), path="event:/collision/rock", handle=h,
            cb_type=2, cb="DESTROYED")
    return recs


def self_test():
    failures = []

    def check(name, rows, want_class, want_path="event:/collision/rock"):
        got = {(r["class"], r["path"]) for r in rows}
        ok = (want_class, want_path) in got
        print("self-test %-18s expect %-16s %s  rows=%s" % (name, want_class, "ok" if ok else "FAIL", sorted(got)))
        if not ok:
            failures.append(name)

    stock = synth_stream()
    # clean control, identical handles
    rows = analyze(stock, synth_stream(native=True))
    print("self-test clean-control   expect (none)          %s  rows=%s" % ("ok" if not rows else "FAIL", [(r["class"], r["path"]) for r in rows]))
    if rows:
        failures.append("clean-control")
    # clean control, renumbered native handles
    rows = analyze(stock, synth_stream(native=True, handle=424242))
    print("self-test renumbered      expect (none)          %s  rows=%s" % ("ok" if not rows else "FAIL", [(r["class"], r["path"]) for r in rows]))
    if rows:
        failures.append("renumbered")

    cases = [
        ("dropped-start", synth_stream(native=True, handle=5)[0:1], "NO_REQUEST"),
        ("wrong-gain", synth_stream(native=True, vol=0.1), "LOW_SOLO"),
        ("wrong-bus", synth_stream(native=True, bus="bus:/music"), "ROUTE"),
        ("truncated-loop", synth_stream(native=True, played=1, end_upd=100), "LOOP_TRUNCATED"),
        ("missing-callback", [r for r in synth_stream(native=True) if r.get("cb") != "SOUND_PLAYED"], "MISSING_CALLBACK"),
        ("buried", synth_stream(native=True, att=0.0, contrast_db=-12.0), "BURIED"),
    ]
    # buried variant also needs a stock contrast reference to compare
    for name, nat, want in cases:
        st = synth_stream(contrast_db=-1.0) if name == "buried" else stock
        check(name, analyze(st, nat), want)
    # extra spurious event: native-only second path
    nat = synth_stream(native=True)
    extra = [dict(r) for r in synth_stream(native=True, handle=31337)]
    for r in extra:
        if "path" in r:
            r["path"] = "event:/spurious/extra"
    check("extra-spurious", analyze(stock, nat + extra[1:]), "EXTRA", "event:/spurious/extra")
    print("self-test: %s" % ("ALL OK (7/7 faults, clean+renumbered controls)" if not failures else "FAILURES: %s" % failures))
    return 1 if failures else 0


def main(argv):
    if "--self-test" in argv:
        return self_test()
    if len(argv) < 3 or argv[0] != "compare":
        print(__doc__)
        return 2
    stock_p, native_p = argv[1], argv[2]
    out_p, bank_p, nlog_p = None, None, None
    i = 3
    while i < len(argv):
        if argv[i] == "--out" and i + 1 < len(argv):
            out_p = argv[i + 1]; i += 2
        elif argv[i] == "--bank-table" and i + 1 < len(argv):
            bank_p = argv[i + 1]; i += 2
        elif argv[i] == "--native-log" and i + 1 < len(argv):
            nlog_p = argv[i + 1]; i += 2
        else:
            i += 1
    dist, bus = load_bank_table(bank_p)
    rows = analyze(load_jsonl(stock_p), load_jsonl(native_p), dist, bus, load_native_log(nlog_p))
    if out_p:
        write_report(rows, out_p)
    else:
        out_p = "/dev/stdout"
        write_report(rows, out_p)
    classes = Counter(r["class"] for r in rows)
    print("scenediff: %d discrepant rows, classes=%s" % (len(rows), dict(classes)), file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
