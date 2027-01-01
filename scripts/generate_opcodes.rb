#!/usr/bin/env ruby
# frozen_string_literal: true

# Regenerates lib/flux-asm/opcodes.rb from the committed deterministic dumps
# in data/ (produced by scripts/dump_system_b.py, scripts/dump_system_a.py,
# scripts/dump_v3_legacy.rb — which run flux-runtime's own table builders and
# flux-asm 0.1.0's git object, respectively).
#
#   ruby scripts/generate_opcodes.rb   # from the repo root
#
# NEVER hand-edit lib/flux-asm/opcodes.rb. To change a table, change the
# oracle (flux-runtime) or the dump script, re-dump, re-generate, commit all
# three. The generated file embeds the sha256 of each dump input so drift is
# detectable in review.
#
# The only curated knowledge in this file is SYSTEM_A_LAYOUTS: operand
# byte-layouts for the System A subset the assembler can encode. These are
# NOT from the table (opcodes.py carries no widths); they are transcribed
# from the executable ground truth — flux-runtime src/flux/vm/interpreter.py
# _step() dispatch at commit pinned in data/system_a.json:
#   A    (1 byte  [op])                  NOP, HALT, RET, DUP
#   B    (2 bytes [op][reg])             INC, DEC, PUSH, POP
#   SETCC(3 bytes [op][rd][cond])        SETCC
#   C    (3 bytes [op][rd][rs1])         MOV, LOAD, STORE, INEG, IEQ, ILT,
#                                        ILE, IGT, IGE, TEST
#   E    (4 bytes [op][rd][rs1][rs2])    IADD, ISUB, IMUL, IDIV, IMOD, IREM,
#                                        IAND, IOR, IXOR, ISHL, ISHR
#   D    (4 bytes [op][rs1][off:i16 LE]) JMP, JZ, JNZ, JE, JNE, JL, JGE, CALL
#                                        (offset relative to end of insn)
#   MOVI (4 bytes [op][reg][imm:i16 LE]) MOVI
#   ICMP (4 bytes [op][cond][rd][rs])    ICMP
# Opcodes outside this subset get layout nil: table-only (named in
# disassembly, not encodable/width-known by this gem). System A is a
# variable-length ISA; unverified widths must not be guessed.

require 'digest'
require 'json'

DATA = File.expand_path('../data', __dir__)
OUT  = File.expand_path('../lib/flux-asm/opcodes.rb', __dir__)

SYSTEM_A_LAYOUTS = {
  'NOP' => 'A', 'HALT' => 'A', 'RET' => 'A', 'DUP' => 'A',
  'INC' => 'B', 'DEC' => 'B', 'PUSH' => 'B', 'POP' => 'B',
  'SETCC' => 'SETCC', # 3 bytes [op][rd][cond] — interpreter fetches rd (B) then cond
  'MOV' => 'C', 'LOAD' => 'C', 'STORE' => 'C', 'INEG' => 'C', 'IEQ' => 'C',
  'ILT' => 'C', 'ILE' => 'C', 'IGT' => 'C', 'IGE' => 'C', 'TEST' => 'C',
  'IADD' => 'E', 'ISUB' => 'E', 'IMUL' => 'E', 'IDIV' => 'E', 'IMOD' => 'E',
  'IREM' => 'E', 'IAND' => 'E', 'IOR' => 'E', 'IXOR' => 'E', 'ISHL' => 'E',
  'ISHR' => 'E',
  'JMP' => 'D', 'JZ' => 'D', 'JNZ' => 'D', 'JE' => 'D', 'JNE' => 'D',
  'JL' => 'D', 'JGE' => 'D', 'CALL' => 'D',
  'MOVI' => 'MOVI', 'ICMP' => 'ICMP'
}.freeze

def load_dump(name)
  path = File.join(DATA, "#{name}.json")
  [JSON.parse(File.read(path)), Digest::SHA256.file(path).hexdigest]
end

sb, sb_sha = load_dump('system_b')
sa, sa_sha = load_dump('system_a')
v3, v3_sha = load_dump('v3_legacy')

def q(s)
  s.inspect
end

def emit_table(ops, key_fmt)
  lines = ops.sort_by { |o| o['code'] }.map do |o|
    third = key_fmt.call(o)
    format('    0x%02X => [%s, %s, %s],', o['code'], q(o['mnemonic']), q(o['category'] || 'legacy'), third)
  end
  lines.join("\n")
end

out = +""
out << <<~HEADER
  # frozen_string_literal: true

  # ═════════════════════════════════════════════════════════════════════
  # GENERATED FILE — DO NOT HAND-EDIT.
  # Regenerate with:  ruby scripts/generate_opcodes.rb
  #
  # Inputs (committed deterministic dumps; see scripts/dump_*.py|.rb):
  #   data/system_b.json   sha256 #{sb_sha}
  #   data/system_a.json   sha256 #{sa_sha}
  #   data/v3_legacy.json  sha256 #{v3_sha}
  #
  # Profiles:
  #   :system_b   CANONICAL (DEFAULT). flux-runtime System B (unified):
  #               build_unified_isa(), src/flux/bytecode/isa_unified.py @
  #               #{sb['provenance']['commit'][0, 12]}. Executed by
  #               Interpreter(isa="unified") — the default since the
  #               2026-08-21 cutover (docs/RECONCILIATION.md, PR #28).
  #   :system_a   LEGACY. flux-runtime System A: Op IntEnum,
  #               src/flux/bytecode/opcodes.py @
  #               #{sa['provenance']['commit'][0, 12]}. Preserved
  #               byte-for-byte; Interpreter(isa="system_a").
  #   :v3_legacy  NON-CANONICAL. The table flux-asm 0.1.0 shipped as
  #               "FLUX ISA v3.0" (git #{v3['provenance']['commit'][0, 7]}). It is a third
  #               dialect matching neither System A nor System B; its
  #               bytes only execute on this gem's own reference VM.
  #               Kept for continuity with flux-asm 0.1.0 artifacts.
  #
  # Entry shape: opcode => [mnemonic, category, format]
  #   :system_b  format = canonical FormatType letter A-G (variable length
  #              1-5 bytes; imm16 in F/G is BIG-ENDIAN, corrected
  #              2026-08-21) — see flux-runtime src/flux/bytecode/formats.py.
  #   :system_a  format = interpreter-verified layout (A/B/C/D/E/MOVI/ICMP)
  #              or nil when this gem has not verified a width (table-only
  #              entry; System A is variable-length, widths are not in the
  #              oracle table).
  #   :v3_legacy format = 0.1.0's fixed 4-byte-word formats (RRR, RI, ...).
  # ═════════════════════════════════════════════════════════════════════

HEADER

out << "module Flux\n"
out << "  # Default profile. 0.1.0 shipped only the (non-canonical) v3 table;\n"
out << "  # 0.2.0 defaults to canonical System B. Pass isa: :v3_legacy for 0.1.0 bytes.\n"
out << "  DEFAULT_ISA = :system_b\n\n"

out << "  # System B (unified, CANONICAL) — #{sb['entry_count']} entries, 0x00-0xFF complete.\n"
out << "  SYSTEM_B_OPCODES = {\n"
out << emit_table(sb['ops'], ->(o) { q(o['format']) })
out << "\n  }.freeze\n\n"

out << "  # System A (legacy, preserved byte-for-byte) — #{sa['entry_count']} entries.\n"
out << "  SYSTEM_A_OPCODES = {\n"
out << emit_table(sa['ops'], ->(o) { SYSTEM_A_LAYOUTS[o['mnemonic']] ? q(SYSTEM_A_LAYOUTS[o['mnemonic']]) : 'nil' })
out << "\n  }.freeze\n\n"

out << "  # v3_legacy (NON-CANONICAL, flux-asm 0.1.0) — #{v3['entry_count']} entries.\n"
out << "  V3_LEGACY_OPCODES = {\n"
out << emit_table(v3['ops'], ->(o) { q(o['format']) })
out << "\n  }.freeze\n\n"

out << <<~'TAIL'
  ISA_PROFILES = {
    system_b: {
      canonical: true,
      ops: SYSTEM_B_OPCODES,
      note: 'System B (unified) — CANONICAL. flux-runtime docs/RECONCILIATION.md (PR #28, COMPLETE): "System B (unified) is now the default; System A preserved." Executed by Interpreter(isa="unified").'
    },
    system_a: {
      canonical: false,
      ops: SYSTEM_A_OPCODES,
      note: 'System A (legacy) — preserved byte-for-byte per docs/RECONCILIATION.md. Executed by Interpreter(isa="system_a").'
    },
    v3_legacy: {
      canonical: false,
      ops: V3_LEGACY_OPCODES,
      note: 'NON-CANONICAL: bytes only execute on this gem\'s own reference VM; kept for continuity with flux-asm 0.1.0 artifacts. Matches neither System A nor canonical System B.'
    }
  }.freeze

  # Default-profile view (canonical System B since 0.2.0).
  OPCODES = SYSTEM_B_OPCODES

  OPCODE_LOOKUP = ISA_PROFILES.transform_values { |p| p[:ops].transform_values { |v| v[0] }.invert }.freeze

  def self.profile(isa = DEFAULT_ISA)
    ISA_PROFILES.fetch(isa) { raise ArgumentError, "unknown ISA profile #{isa.inspect} (valid: #{ISA_PROFILES.keys.inspect})" }
  end

  def self.ops_for(isa = DEFAULT_ISA)
    profile(isa)[:ops]
  end

  def self.opcode_for(name, isa: DEFAULT_ISA)
    OPCODE_LOOKUP[isa][name]
  end

  def self.mnemonic_for(opcode, isa: DEFAULT_ISA)
    entry = ops_for(isa)[opcode]
    entry && entry[0]
  end

  def self.category_for(opcode, isa: DEFAULT_ISA)
    entry = ops_for(isa)[opcode]
    entry && entry[1]
  end

  def self.format_for(opcode, isa: DEFAULT_ISA)
    entry = ops_for(isa)[opcode]
    entry && entry[2]
  end
end
TAIL

File.write(OUT, out)
puts "wrote #{OUT} (#{out.bytesize} bytes)"
puts "  system_b:  #{sb['entry_count']} ops  dump sha256 #{sb_sha}"
puts "  system_a:  #{sa['entry_count']} ops  dump sha256 #{sa_sha}"
puts "  v3_legacy: #{v3['entry_count']} ops  dump sha256 #{v3_sha}"
