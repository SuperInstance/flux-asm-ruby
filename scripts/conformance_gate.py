#!/usr/bin/env python3
"""flux-asm conformance gate — the Ruby gem vs the canonical Python oracle.

Assembles programs with the gem's profiles (via scripts/conformance/emit.rb),
executes the SAME bytes on flux-runtime's Interpreter(isa="unified") /
Interpreter(isa="system_a"), and compares register / stack-pointer / flag /
halt state against the gem's own reference VM. Plus:

  * a 256-opcode name sweep: synthesized streams must disassemble (Ruby) to
    exactly the oracle table's mnemonics;
  * edge-opcode receipts for the 0xD0-0xDF block (table-defined but
    interpreter-unimplemented): both VMs must refuse cleanly, naming the
    table entry;
  * a v3_legacy harm receipt: flux-asm 0.1.0 bytes executed on the
    canonical VM (documents the silent-misexecution that 0.2.0 corrects).

Usage:
    python3 scripts/conformance_gate.py [FLUXRT_PATH] [--out receipt.json]

FLUXRT_PATH defaults to ../oracle/flux-runtime (repo-relative). No network,
no pip installs: the oracle runs from its source tree via sys.path.

Exit codes: 0 = gate FULL pass; 1 = conformance failure; 2 = PARTIAL (oracle
could not run on this box — blocker recorded in the receipt).
"""
import json
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
EMIT = REPO / "scripts" / "conformance" / "emit.rb"
DATA = REPO / "data"

B_WIDTHS = {"A": 1, "B": 2, "C": 2, "D": 3, "E": 4, "F": 4, "G": 5}
# Mirrors scripts/generate_opcodes.rb SYSTEM_A_LAYOUTS (interpreter-verified).
A_LAYOUTS = {
    "NOP": "A", "HALT": "A", "RET": "A", "DUP": "A",
    "INC": "B", "DEC": "B", "PUSH": "B", "POP": "B",
    "MOV": "C", "LOAD": "C", "STORE": "C", "INEG": "C", "IEQ": "C",
    "ILT": "C", "ILE": "C", "IGT": "C", "IGE": "C", "TEST": "C",
    "IADD": "E", "ISUB": "E", "IMUL": "E", "IDIV": "E", "IMOD": "E",
    "IREM": "E", "IAND": "E", "IOR": "E", "IXOR": "E", "ISHL": "E",
    "ISHR": "E",
    "JMP": "D", "JZ": "D", "JNZ": "D", "JE": "D", "JNE": "D",
    "JL": "D", "JGE": "D", "CALL": "D",
    "MOVI": "MOVI", "ICMP": "ICMP", "SETCC": "SETCC",
}
A_WIDTHS = {"A": 1, "B": 2, "C": 3, "D": 4, "E": 4, "MOVI": 4, "ICMP": 4, "SETCC": 3}

# ── Programs ────────────────────────────────────────────────────────────
# Each: (name, isa, source). Classes covered: core arithmetic, move +
# immediates, branch/loop, call/stack, memory, float/compare (system_b);
# arithmetic, loop, call/stack, memory/cmp (system_a).

PROGRAMS = [
    ("sb1_core_arith", "system_b", """
        MOVI R1, 3
        MOVI R2, 4
        ADD R3, R1, R2
        SUB R4, R2, R1
        MUL R5, R1, R2
        HALT
    """),
    ("sb2_move_imm", "system_b", """
        MOVI R1, -5
        MOVI16 R2, 4096
        MOVI16 R3, 30000
        MOV R4, R2
        SWP R1, R4
        INC R4
        DEC R3
        NOT R2
        NEG R1
        HALT
    """),
    ("sb3_branch_loop", "system_b", """
        MOVI R1, 3
        MOVI R2, 0
        MOVI R3, 1
        top:
        ADD R2, R2, R3
        LOOP R1, top
        MOVI R4, 0
        JZ R4, skip
        MOVI R5, 1
        skip:
        NOP
        HALT
    """),
    ("sb4_call_stack", "system_b", """
        MOVI R1, 9
        PUSH R1
        POP R2
        CALL R0, sub
        MOVI R6, 1
        HALT
        sub:
        MOVI R3, 7
        PUSH R3
        POP R4
        RET
    """),
    ("sb5_memory", "system_b", """
        MOVI16 R1, 100
        MOVI R2, 42
        STORE R2, R1, R0
        MOVI R2, 0
        LOAD R2, R1, R0
        MOVI16 R3, 200
        MOVI R4, -7
        STORE R4, R3, R0
        LOAD R5, R3, R0
        HALT
    """),
    ("sb6_float_cmp", "system_b", """
        MOVI R1, 7
        ITOF F1, R1
        MOVI R2, 2
        ITOF F2, R2
        FADD F3, F1, F2
        FMUL F4, F3, F2
        CMP_LT R5, R2, R1
        CMP_EQ R6, R1, R1
        FTOI R7, F4
        HALT
    """),
    ("sa1_arith", "system_a", """
        MOVI R1, 300
        MOVI R2, 12
        IADD R3, R1, R2
        ISUB R4, R1, R2
        IMUL R5, R2, R2
        HALT
    """),
    ("sa2_loop", "system_a", """
        MOVI R1, 3
        MOVI R2, 0
        MOVI R3, 1
        top:
        IADD R2, R2, R3
        ISUB R1, R1, R3
        JNZ R1, top
        HALT
    """),
    ("sa3_call_stack", "system_a", """
        MOVI R1, 5
        PUSH R1
        POP R2
        CALL sub
        HALT
        sub:
        MOVI R3, 11
        RET
    """),
    ("sa4_memory_cmp", "system_a", """
        MOVI R1, 64
        MOVI R2, 77
        STORE R2, R1
        MOVI R2, 0
        LOAD R2, R1
        MOVI R4, 3
        MOVI R5, 3
        ICMP 0, R4, R5
        MOV R6, R4
        HALT
    """),
]

EDGE_OPS_B = [  # 0xD0-0xDF class: table-defined, interpreter-unimplemented
    ("DMA_CPY", "DMA_CPY R1, R2, 8", [0xD0, 1, 2, 0x00, 0x08]),
    ("MMIO_W", "MMIO_W R3, R4, 16", [0xD3, 3, 4, 0x00, 0x10]),
    ("GPU_SYNC", "GPU_SYNC R5, R6, 0", [0xDE, 5, 6, 0x00, 0x00]),
]


def emit(req):
    proc = subprocess.run(
        ["ruby", "-I", str(REPO / "lib"), str(EMIT)],
        input=json.dumps(req), capture_output=True, text=True, timeout=120,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"emit.rb failed: {proc.stderr[:2000]}")
    return json.loads(proc.stdout)


def run_oracle(bytecode, isa):
    """Execute bytes on flux-runtime's Interpreter. Returns a result dict."""
    from flux.vm.interpreter import Interpreter
    interp = Interpreter(bytecode=bytecode, isa=isa)
    try:
        cycles = interp.execute()
        state = interp.dump_state()
        return {
            "ok": True, "cycles": cycles, "halted": state["halted"],
            "gp": state["registers"]["gp"], "fp": state["registers"]["fp"],
            "flag_zero": state["flag_zero"], "flag_sign": state["flag_sign"],
        }
    except Exception as exc:  # noqa: BLE001 — receipt records the class
        return {"ok": False, "error_type": type(exc).__name__, "error": str(exc)[:300]}


def near(a, b, tol=1e-9):
    return all(abs(x - y) <= tol for x, y in zip(a, b)) and len(a) == len(b)


def main():
    fluxrt = Path(sys.argv[1] if len(sys.argv) > 1 and not sys.argv[1].startswith("--")
                  else REPO.parent / "oracle" / "flux-runtime").resolve()
    out_path = REPO / "scripts" / "conformance" / "receipt.json"
    if "--out" in sys.argv:
        out_path = Path(sys.argv[sys.argv.index("--out") + 1])

    receipt = {
        "gate": "FULL",
        "generated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "oracle": {"path": str(fluxrt)},
        "checks": [], "programs": {}, "edge_ops": [], "name_sweep": {},
        "v3_harm_receipt": None, "failures": [],
    }

    # ── Oracle importability (PARTIAL fallback on failure) ─────────────
    sys.path.insert(0, str(fluxrt / "src"))
    try:
        import flux  # noqa: F401
        from flux.vm.interpreter import Interpreter  # noqa: F401
        from flux.bytecode.isa_unified import build_unified_isa
        from flux.bytecode.opcodes import Op
        commit = subprocess.run(["git", "rev-parse", "HEAD"], cwd=fluxrt,
                                capture_output=True, text=True, check=True).stdout.strip()
        receipt["oracle"]["commit"] = commit
        receipt["oracle"]["python"] = sys.version.split()[0]
        ruby_v = subprocess.run(["ruby", "--version"], capture_output=True, text=True).stdout.strip()
        receipt["oracle"]["ruby"] = ruby_v
        gem_v = subprocess.run(["ruby", "-I", str(REPO / "lib"), "-e",
                                "require 'flux-asm'; print Flux::VERSION"],
                               capture_output=True, text=True).stdout.strip()
        receipt["gem_version"] = gem_v
    except Exception as exc:  # noqa: BLE001
        receipt["gate"] = "PARTIAL"
        receipt["failures"].append(
            f"ORACLE UNAVAILABLE on this box: {type(exc).__name__}: {exc}. "
            "Gate falls back to table-value KATs + disassembly goldens (minitest).")
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
        print(json.dumps({"gate": "PARTIAL", "blocker": receipt["failures"][0]}))
        return 2

    failures = receipt["failures"]

    def check(name, ok, detail=""):
        receipt["checks"].append({"name": name, "pass": bool(ok), "detail": detail})
        if not ok:
            failures.append(f"{name}: {detail}")

    # ── Execution programs ─────────────────────────────────────────────
    by_isa = {"system_b": [], "system_a": []}
    for name, isa, src in PROGRAMS:
        by_isa[isa].append({"name": name, "source": src})

    ruby_results = {}
    for isa, progs in by_isa.items():
        ruby_results[isa] = emit({"mode": "run", "isa": isa, "programs": progs})["programs"]

    isa_oracle = {"system_b": "unified", "system_a": "system_a"}
    for name, isa, _src in PROGRAMS:
        r = ruby_results[isa][name]
        entry = {"isa": isa, "ruby": r}
        receipt["programs"][name] = entry
        if r["assemble_errors"]:
            check(f"{name}.assemble", False, str(r["assemble_errors"]))
            continue
        bytecode = bytes.fromhex(r["hex"])
        entry["bytes_hex"] = r["hex"]
        py = run_oracle(bytecode, isa_oracle[isa])
        entry["python"] = py
        check(f"{name}.oracle_executes", py["ok"], py.get("error", ""))
        if not py["ok"]:
            continue
        check(f"{name}.oracle_halts", py["halted"], "oracle did not halt")
        check(f"{name}.ruby_vm_no_error", r["vm_error"] is None, str(r["vm_error"]))
        check(f"{name}.gp_match", py["gp"] == r["gp"],
              f"python={py['gp']} ruby={r['gp']}")
        check(f"{name}.fp_match", near(py["fp"], r["fp"]),
              f"python={py['fp'][:8]} ruby={r['fp'][:8]}")
        check(f"{name}.flags_match",
              py["flag_zero"] == r["flag_zero"] and py["flag_sign"] == r["flag_sign"],
              f"python=({py['flag_zero']},{py['flag_sign']}) ruby=({r['flag_zero']},{r['flag_sign']})")
        check(f"{name}.halted_match", py["halted"] == r["halted"], "")
        check(f"{name}.sp_parity", py["gp"][11] == r["gp"][11],
              f"python sp={py['gp'][11]} ruby sp={r['gp'][11]}")

    # ── Edge ops: 0xD0-0xDF class ──────────────────────────────────────
    edge_resp = emit({"mode": "run", "isa": "system_b",
                      "programs": [{"name": m, "source": s} for m, s, _ in EDGE_OPS_B]})
    for mnem, _src, expected_bytes in EDGE_OPS_B:
        r = edge_resp["programs"][mnem]
        entry = {"mnemonic": mnem, "ruby": r}
        got = bytes.fromhex(r["hex"]) if not r["assemble_errors"] else b""
        entry["bytes_match_table"] = list(got) == expected_bytes
        check(f"edge.{mnem}.bytes", list(got) == expected_bytes, f"got {list(got)}")
        py = run_oracle(got + b"\x00", "unified")  # trailing HALT never reached
        entry["python"] = py
        refused = (not py["ok"]) and py.get("error_type") == "VMInvalidOpcodeError"
        check(f"edge.{mnem}.oracle_refuses_cleanly", refused,
              f"expected VMInvalidOpcodeError, got {py.get('error_type')} {py.get('error','')}")
        ruby_refused = r.get("vm_error") is not None and mnem in r["vm_error"]
        check(f"edge.{mnem}.ruby_refuses_naming_table_entry", ruby_refused,
              str(r.get("vm_error")))
        receipt["edge_ops"].append(entry)

    # ── Name sweeps ────────────────────────────────────────────────
    sb = json.loads((DATA / "system_b.json").read_text())
    streams = []
    expected = {}
    for o in sb["ops"]:
        w = B_WIDTHS[o["format"]]
        sid = f"0x{o['code']:02X}"
        streams.append({"id": sid, "hex": bytes([o["code"]] + [0] * (w - 1)).hex()})
        expected[sid] = "DB" if o["mnemonic"].startswith("RESERVED") else o["mnemonic"]
    names = emit({"mode": "names", "isa": "system_b", "streams": streams})["streams"]
    mismatches = []
    for sid, exp in expected.items():
        got = (names.get(sid) or ["<none>"])[0]
        if got != exp:
            mismatches.append({"id": sid, "expected": exp, "got": got})
    receipt["name_sweep"]["system_b"] = {
        "total": len(expected), "matched": len(expected) - len(mismatches),
        "mismatches": mismatches[:20]}
    check("name_sweep.system_b", not mismatches, f"{len(mismatches)} mismatches")

    sa = json.loads((DATA / "system_a.json").read_text())
    streams, expected = [], {}
    for o in sa["ops"]:
        lay = A_LAYOUTS.get(o["mnemonic"])
        sid = f"0x{o['code']:02X}"
        if lay:
            streams.append({"id": sid, "hex": bytes([o["code"]] + [0] * (A_WIDTHS[lay] - 1)).hex()})
            expected[sid] = o["mnemonic"]
        else:  # table-only: single byte must decode as DB (width unverifiable)
            streams.append({"id": sid, "hex": bytes([o["code"]]).hex()})
            expected[sid] = "DB"
    names = emit({"mode": "names", "isa": "system_a", "streams": streams})["streams"]
    mismatches = []
    for sid, exp in expected.items():
        got = (names.get(sid) or ["<none>"])[0]
        if got != exp:
            mismatches.append({"id": sid, "expected": exp, "got": got})
    receipt["name_sweep"]["system_a"] = {
        "total": len(expected), "matched": len(expected) - len(mismatches),
        "mismatches": mismatches[:20]}
    check("name_sweep.system_a", not mismatches, f"{len(mismatches)} mismatches")

    # ── v3_legacy harm receipt ──────────────────────────────────────
    v3_src = "MOVI R0, 5\nIAdd R0, R0, R0\nRET\n"
    v3 = emit({"mode": "run", "isa": "v3_legacy",
               "programs": [{"name": "v3", "source": v3_src}]})["programs"]["v3"]
    v3_bytes = bytes.fromhex(v3["hex"])
    canon = run_oracle(v3_bytes, "unified")
    legacy_a = run_oracle(v3_bytes, "system_a")
    receipt["v3_harm_receipt"] = {
        "source": v3_src,
        "bytes_hex": v3["hex"],
        "v3_reference_vm": {"gp0": v3["gp"][0], "halted": v3["halted"]},
        "on_canonical_system_b": canon,
        "on_legacy_system_a": legacy_a,
        "interpretation": (
            "flux-asm 0.1.0 bytes SILENTLY MISEXECUTE on the canonical VM: "
            "v3 IAdd (0x01) is System B NOP, v3 MOVI (0x31) is System B FSUB, "
            "v3 RET (0x51) is System B ASK (A2A). No decode error is "
            "guaranteed — the canonical VM halts with WRONG register state."),
    }

    # ── Summary ─────────────────────────────────────────────────────
    passed = sum(1 for c in receipt["checks"] if c["pass"])
    receipt["summary"] = {"checks": len(receipt["checks"]), "passed": passed,
                          "failed": len(receipt["checks"]) - passed,
                          "verdict": "PASS" if not failures else "FAIL"}
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
    print(f"GATE {receipt['summary']['verdict']}: {passed}/{len(receipt['checks'])} checks passed")
    for f in failures:
        print("FAIL:", f)
    print(f"receipt: {out_path}")
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
