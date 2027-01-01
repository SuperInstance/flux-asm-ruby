# Changelog

All notable changes to the flux-asm gem. Format follows Keep a Changelog.

## 0.2.0 — 2027-01-01

### CORRECTION (integrity fix)

- **0.1.0 shipped a non-canonical ISA.** Its opcode table ("FLUX ISA v3.0":
  NOP 0x00, IAdd 0x01, Jmp 0x25, MOVI 0x31, …) matches **neither**
  flux-runtime System A **nor** canonical System B. Bytes assembled by 0.1.0
  do not execute correctly on the canonical FLUX VM — they can silently
  misexecute (receipt: `scripts/conformance/receipt.json`,
  `v3_harm_receipt`). Canonical is System B (unified) per flux-runtime
  `docs/RECONCILIATION.md` (PR #28, COMPLETE): "System B (unified) is now
  the default; System A preserved."

### Added

- **ISA profiles**: `isa: :system_b` (**new default, canonical** — table
  generated from flux-runtime `build_unified_isa()`), `:system_a` (legacy,
  preserved byte-for-byte per RECONCILIATION.md), `:v3_legacy` (the 0.1.0
  table, retained and labeled NON-CANONICAL).
- **Deterministic oracle bridge**: `scripts/dump_system_b.py`,
  `scripts/dump_system_a.py`, `scripts/dump_v3_legacy.rb` produce committed
  JSON dumps (`data/*.json`, byte-stable across runs); `lib/flux-asm/opcodes.rb`
  is **generated** from them by `scripts/generate_opcodes.rb` and must never
  be hand-edited (input sha256s are pinned in the file header).
- **Conformance gate** (`scripts/conformance_gate.py`): assembles programs
  with the gem, executes the same bytes on flux-runtime
  `Interpreter(isa="unified"|"system_a")`, and compares gp/fp/flags/SP/halt
  state; 256-opcode System B and 131-entry System A name sweeps; 0xD0–0xDF
  edge-opcode receipts; committed receipt at `scripts/conformance/receipt.json`
  (91/91 checks, gate FULL).
- **CLI**: `flux-asm asm|dis|tables` with `--isa` profile selection
  (`exe/flux-asm`).
- System B/A variable-length encodings (Formats A–G; imm16 big-endian in
  System B per the 2026-08-21 correction, little-endian in System A), labels
  with relative/absolute/loop-back resolution, reference-VM semantics
  mirroring the oracle interpreter (truncating DIV/MOD, shift masking,
  memory-backed stack with SP = R11).

### Changed

- **BREAKING**: default profile is now canonical `:system_b` (0.1.0's table
  moved to `:v3_legacy`). `Flux::OPCODES` now exposes the System B table.
  Migration: pass `isa: :v3_legacy` to `Assembler`/`Disassembler`/`VM` (and
  `Flux.opcode_for`/`mnemonic_for`/`category_for`) to keep 0.1.0 behavior.
- `Flux::VM` raises `Flux::VMError` subclasses (`InvalidOpcodeError`,
  `DivisionByZeroError`) for canonical profiles, mirroring the oracle; the
  `:v3_legacy` VM path is unchanged from 0.1.0.
- Gemspec summary/description corrected; `exe/` + docs added to package.

### Fixed

- `:v3_legacy` disassembler printed the padding slot for `Jmp`/`Jnz`/`Jz`/
  `CALL` targets instead of the actual target slot; output now round-trips
  byte-identically.

## 0.1.0 — 2027-01-01

- Initial release: assembler, disassembler, reference VM.
- **Correction (recorded 0.2.0)**: the table it shipped as "FLUX ISA v3.0"
  is non-canonical — a third dialect matching neither flux-runtime System A
  nor System B. Artifacts assembled with 0.1.0 are `:v3_legacy`-profile
  bytes.
