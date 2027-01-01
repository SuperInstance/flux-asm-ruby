# Flux ASM

Assembler, disassembler, and reference VM for FLUX bytecode in pure Ruby — with **canonical System B** (default), legacy **System A**, and **v3_legacy** ISA profiles.

## ⚠️ CORRECTION (0.2.0) — flux-asm 0.1.0 shipped a non-canonical ISA

**What 0.1.0 claimed:** a "FLUX ISA v3.0" toolchain (NOP `0x00`, IAdd `0x01`, Jmp `0x25`, MOVI `0x31`, …).

**What is true:** that table is a **third dialect**. It matches neither flux-runtime's legacy **System A** (NOP `0x00`, MOV `0x01`, HALT `0x80`) nor its canonical **System B** (HALT `0x00`, NOP `0x01`, MOVI `0x18`, ADD `0x20`). The canonical FLUX ISA is **System B (unified)**, per [flux-runtime](https://github.com/SuperInstance/flux-runtime) [`docs/RECONCILIATION.md`](https://github.com/SuperInstance/flux-runtime/blob/main/docs/RECONCILIATION.md) (PR #28, COMPLETE): *"System B (unified) is now the default; System A preserved"* — `build_unified_isa()` in `src/flux/bytecode/isa_unified.py` is the source of truth, executed by `Interpreter(isa="unified")`.

**Consequence:** bytes assembled with 0.1.0 do **not** execute correctly on the canonical FLUX VM. They can **silently misexecute**: e.g. `MOVI R0, 5 / IAdd R0, R0, R0 / RET` (`31 00 05 00 01 00 00 00 51 00 00 00`) computes 10 on 0.1.0's own VM, but the canonical VM decodes it as `FSUB / NOP / HALT` and halts with all registers zero — no error raised. Receipt: [`scripts/conformance/receipt.json`](scripts/conformance/receipt.json) → `v3_harm_receipt`.

**What changed in 0.2.0:**

- The default profile is now canonical **`:system_b`**, with its opcode table **generated** from flux-runtime's own `build_unified_isa()` via committed deterministic dumps ([`data/system_b.json`](data/system_b.json), see [Deterministic oracle bridge](#deterministic-oracle-bridge)).
- Legacy **`:system_a`** is available byte-for-byte per RECONCILIATION.md.
- The 0.1.0 table is retained as **`:v3_legacy`**, labeled NON-CANONICAL.
- A **Python conformance gate** executes gem-assembled bytes on flux-runtime's `Interpreter` and compares full VM state ([Conformance gate](#conformance-gate)).

**Migration if you assembled bytes with 0.1.0:** your artifacts are `:v3_legacy`-profile bytes. They only ever executed on this gem's own reference VM. To keep reading/running them:

```ruby
Flux::Assembler.new(isa: :v3_legacy)     # was the 0.1.0 default
Flux::Disassembler.new(isa: :v3_legacy)
Flux::VM.new(isa: :v3_legacy)
Flux.opcode_for('IAdd', isa: :v3_legacy)
```

To target the canonical VM, re-assemble your sources under the default `:system_b` profile — note mnemonic and operand conventions differ (e.g. v3 `IAdd Rd, Ra, Rb` → System B `ADD rd, rs1, rs2`; v3 `MOVI R0, 42` 4-byte word → System B `MOVI R0, 42` 3-byte Format D; v3 `RET`-as-halt → System B `HALT`, with `RET` now a real call-stack return).

> **Ecosystem truth (verified 2027-01-01):**
>
> - **`flux-asm`** (this gem) — assembler, disassembler, reference VM, and conformance profiles for FLUX bytecode. Default profile = canonical System B.
> - **[`superinstance-flux-runtime`](https://github.com/SuperInstance/superinstance-flux-runtime-ruby)** (published gem `superinstance-flux-runtime` 1.0.0) — a fuller Ruby VM package (loader, runtime opcode registration, agent shell). Note: its 1.0.0 opcode table (`Halt 0x00, Nop 0x01, IMov 0x20, IAdd 0x21, …`, per its `lib/.../opcode.rb`) is **also its own dialect** — it does not match canonical System B numbering either. For canonical-VM-targeted bytes, use this gem's `:system_b` profile and validate with the conformance gate.
> - **[flux-runtime](https://github.com/SuperInstance/flux-runtime)** (Python) — the canonical oracle: `Interpreter(isa="unified")` executes System B; it is what this gem's tables are generated from and conformed against.

## Install

```bash
gem install flux-asm
```

Or in your Gemfile:

```ruby
gem 'flux-asm'
```

## Quick Start (canonical System B)

```ruby
require 'flux-asm'

# Assemble a program (default profile: canonical System B)
asm = Flux::Assembler.new
bytecode, errs = asm.assemble <<~ASM
  MOVI R1, 3      # Format D: [0x18, 1, 3]
  MOVI R2, 4
  ADD  R3, R1, R2 # Format E: [0x20, 3, 1, 2]
  HALT            # 0x00
ASM
fail(errs.inspect) unless errs.empty?

# Run it on the reference VM (semantics mirror flux-runtime's Interpreter)
vm = Flux::VM.new
vm.load(bytecode).run
puts vm.gp[3]       # => 7
puts vm.exit_code   # => 0

# Inspect it
puts Flux::Disassembler.new.disassemble(bytecode)
# MOVI      R1, 3
# MOVI      R2, 4
# ADD       R3, R1, R2
# HALT
```

The same bytes execute on the canonical Python VM:

```python
from flux.vm.interpreter import Interpreter
Interpreter(bytecode=bytecode, isa="unified").execute()  # R3 == 7
```

## Profiles

| Profile | Status | Source of truth | Encoding |
|---|---|---|---|
| `:system_b` (**default**) | **CANONICAL** — executed by `Interpreter(isa="unified")` | flux-runtime `build_unified_isa()` (`isa_unified.py`), 256 entries | Variable-length Formats A–G (1–5 bytes); imm16 **big-endian** |
| `:system_a` | Legacy — preserved byte-for-byte (RECONCILIATION.md); executed by `Interpreter(isa="system_a")` | flux-runtime `Op` (`opcodes.py`), 131 entries | Variable-length; imm16 **little-endian**; interpreter-verified layouts for the encodable subset |
| `:v3_legacy` | **NON-CANONICAL** — bytes only execute on this gem's own reference VM; kept for continuity with flux-asm 0.1.0 artifacts | flux-asm 0.1.0 `lib/flux-asm/opcodes.rb` (git `93e6c8b`), 36 entries | Fixed 4-byte words (0.1.0 layout, unchanged) |

Select a profile everywhere:

```ruby
Flux::Assembler.new(isa: :system_a)
Flux::Disassembler.new(isa: :v3_legacy)
Flux::VM.new(isa: :system_b)   # default
```

Notes:

- **System B branches**: `JZ/JNZ/JLT/JGT/JMP/JAL` take relative byte offsets (labels resolved automatically; imm16 BE); `LOOP` takes a backward distance; `CALL rd, target` is **absolute** (`pc = gp[rd] + imm16` — keep `rd = R0 = 0`).
- **System A** is a variable-length ISA whose table carries no widths; this gem encodes only the layouts verified against the interpreter dispatch (`A/B/C/D/E/MOVI/ICMP/SETCC`). Other System A entries are table-only (named in disassembly, refused by the assembler with a clear error).
- Opcodes that are table-defined but not implemented by the reference VM (e.g. the System B `0xD0–0xDF` DMA/MMIO/GPU block, A2A, tensor) raise `Flux::InvalidOpcodeError` **naming the table entry** — exactly like the oracle interpreter raising `VMInvalidOpcodeError`.
- The `0xD0–0xDF` range: canonical System B defines it as Format G extended memory/mapped I/O (`DMA_CPY … GPU_SYNC`, `0xDF` reserved). The flux-runtime *draft* probabilistic-sampling spec's `0xD0–0xDF` entries are **trap codes** (an exception-code namespace) and its sampling opcodes are `0xFF`-prefixed escape sequences — they do not claim raw opcode slots.

## CLI

```bash
flux-asm asm prog.flux -o prog.bin          # assemble (default: system_b)
flux-asm asm --isa v3_legacy prog.flux --hex
flux-asm dis prog.bin                        # disassemble binary
flux-asm dis --hex prog.hex --isa system_a   # disassemble hex text
flux-asm tables                              # profile summary
```

## Deterministic oracle bridge

The opcode tables are **generated, never hand-edited**:

```bash
# 1. Dump the oracle tables (run flux-runtime's own code; byte-stable JSON)
PYTHONPATH=$FLUXRT/src python3 scripts/dump_system_b.py $FLUXRT > data/system_b.json
PYTHONPATH=$FLUXRT/src python3 scripts/dump_system_a.py $FLUXRT > data/system_a.json
ruby scripts/dump_v3_legacy.rb > data/v3_legacy.json

# 2. Regenerate the Ruby ISA layer (pins the dump sha256s in its header)
ruby scripts/generate_opcodes.rb   # or: rake generate
```

`lib/flux-asm/opcodes.rb` is generated from the committed `data/*.json`; its header pins each dump's sha256, and the test suite fails if the committed dumps drift from the generated file.

## Conformance gate

```bash
python3 scripts/conformance_gate.py /path/to/flux-runtime   # or: rake conformance FLUXRT=...
```

The gate assembles programs with the gem (core/branch/move/immediate/memory/float classes per profile), executes **the same bytes** on flux-runtime's `Interpreter(isa="unified")` and `Interpreter(isa="system_a")`, and asserts gp/fp/flags/SP/halt parity with the gem's reference VM. It also sweeps every opcode's disassembly name against the oracle tables (256 System B + 131 System A) and records edge-opcode and `v3_legacy`-harm receipts. Last run: **gate FULL, 91/91 checks** ([`scripts/conformance/receipt.json`](scripts/conformance/receipt.json)).

## Development

```bash
ruby -Ilib test_asm.rb    # full minitest suite (80 tests)
rake test
rake generate             # regenerate opcodes.rb
rake conformance FLUXRT=../oracle/flux-runtime
```

## License

MIT — see [LICENSE](LICENSE).
