"""engine_ref.py: dump the Python pipeline's discovery results in the engine's parity format, so
tools/engine_parity.sh can diff native against reference on the same module.

  uv run tools/engine_ref.py insns <module>    insns, calls, jump tables, unresolved, imports
  uv run tools/engine_ref.py lift <module>    every function's lifted C (one file's worth per addr)
  uv run tools/engine_ref.py regsum <module>  solved register-preservation summaries
"""
import pickle
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from pe import build_dir, MODULES  # noqa: E402


def insns(mod):
    d = pickle.load(open(build_dir(mod) / "discover.pkl", "rb"))
    for a, (s, m, o) in sorted(d["insns"].items()):
        print(f"{a} {s} {m} {o}")
    print("# calls")
    for a in sorted(d["calls"]):
        print(a)
    print("# jt")
    for a, (t, ts) in sorted(d["jump_tables"].items()):
        print(a, ",".join(str(x) for x in ts))
    print("# unres")
    for a in sorted(d["unresolved"]):
        print(a)
    print("# imp")
    for (dll, n), c in sorted(d["import_calls"].items()):
        print(f"{dll}!{n} {c}")


def lift(mod):
    from lift import Program, Unsupported, lift_one
    prog = Program(mod)
    starts = sorted(a for a in prog.all_starts | prog.direct_calls if prog.t_lo <= a < prog.t_hi)
    for a in starts:
        try:
            text = lift_one(prog, a)
        except Unsupported as e:
            text = f"UNSUPPORTED {e}"
        print(f"@ {a:08x}")
        print(text)


def regsum(mod):
    import regsum
    s = regsum.load(mod)
    if s is None:
        sys.exit("no fresh regsum cache for " + mod)
    extern = regsum.extern_summaries(mod)
    for k in sorted(extern, key=str):
        v = extern[k]
        if v == regsum.BOTTOM:
            print("E", k, "BOTTOM")
        else:
            print("E", k, ",".join(sorted(v[0])) if v[0] is not None else "", v[1])
    for a in sorted(x for x in s if isinstance(x, int)):
        v = s[a]
        if v == regsum.BOTTOM:
            print(a, "BOTTOM")
        else:
            print(a, ",".join(sorted(v[0])), v[1])


def memorder(mod):
    from lift import Program
    from memorder import ordered_insns
    prog = Program(mod)
    _, ordered = ordered_insns(prog)
    for a in sorted(ordered):
        print(a)


cmd = sys.argv[1]
mod = sys.argv[2] if len(sys.argv) > 2 else "noita"
{"insns": insns, "lift": lift, "regsum": regsum, "memorder": memorder}[cmd](mod)
