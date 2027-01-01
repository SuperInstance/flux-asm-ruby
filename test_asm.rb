# frozen_string_literal: true

# Test suite for the flux-asm gem.
#
# Since 0.2.0 the gem is profile-aware:
#   :system_b   CANONICAL (default) — flux-runtime unified ISA (PR #28)
#   :system_a   legacy — flux-runtime System A, preserved byte-for-byte
#   :v3_legacy  the non-canonical flux-asm 0.1.0 table (see README CORRECTION)
#
# The original 0.1.0 suite is preserved below pinned to :v3_legacy (V3*
# classes); new classes cover the canonical profiles, cross-profile
# divergence, table KATs, and generated-table integrity.
#
# CI runs this file directly: ruby -Ilib test_asm.rb

require 'minitest/autorun'
require 'digest'
require 'json'
require 'flux-asm'

DATA_DIR = File.expand_path('data', __dir__)

# ══════════════════════════════════════════════════════════════════
# Profile plumbing
# ══════════════════════════════════════════════════════════════════

class ProfileDefaultsTest < Minitest::Test
  def test_default_isa_is_canonical_system_b
    assert_equal :system_b, Flux::DEFAULT_ISA
    assert_equal :system_b, Flux::Assembler.new.isa
    assert_equal :system_b, Flux::Disassembler.new.isa
    assert_equal :system_b, Flux::VM.new.isa
  end

  def test_canonicality_flags
    assert Flux::ISA_PROFILES[:system_b][:canonical], 'system_b must be canonical'
    refute Flux::ISA_PROFILES[:system_a][:canonical]
    refute Flux::ISA_PROFILES[:v3_legacy][:canonical]
    assert_includes Flux::ISA_PROFILES[:v3_legacy][:note], 'NON-CANONICAL'
  end

  def test_unknown_profile_raises
    assert_raises(ArgumentError) { Flux::Assembler.new(isa: :isa_v9) }
    assert_raises(ArgumentError) { Flux::VM.new(isa: :nope) }
  end
end

class SystemBTableKATest < Minitest::Test
  def b(name)
    Flux.opcode_for(name, isa: :system_b)
  end

  def test_canonical_values_from_build_unified_isa
    # Verified against flux-runtime src/flux/bytecode/isa_unified.py
    # build_unified_isa() (data/system_b.json provenance).
    assert_equal 0x00, b('HALT')
    assert_equal 0x01, b('NOP')
    assert_equal 0x02, b('RET')
    assert_equal 0x18, b('MOVI')
    assert_equal 0x20, b('ADD')
    assert_equal 0x21, b('SUB')
    assert_equal 0x2C, b('CMP_EQ')
    assert_equal 0x3A, b('MOV')
    assert_equal 0x3C, b('JZ')
    assert_equal 0x40, b('MOVI16')
    assert_equal 0x43, b('JMP')
    assert_equal 0x45, b('CALL')
    assert_equal 0x46, b('LOOP')
    assert_equal 0x50, b('TELL')
    assert_equal 0xD0, b('DMA_CPY')
    assert_equal 0xDE, b('GPU_SYNC')
    assert_equal 0xFF, b('ILLEGAL')
  end

  def test_table_covers_full_byte_space_exactly_once
    ops = Flux.ops_for(:system_b)
    assert_equal 256, ops.size
    assert_equal (0..255).to_a, ops.keys.sort
  end

  def test_d_range_is_extended_memory_block
    ops = Flux.ops_for(:system_b)
    assert_equal 'DMA_CPY', ops[0xD0][0]
    assert_equal 'G', ops[0xD0][2]
    assert_equal 'MMIO_R', ops[0xD2][0]
    assert ops[0xDF][0].start_with?('RESERVED')
  end
end

class SystemATableKATest < Minitest::Test
  def a(name)
    Flux.opcode_for(name, isa: :system_a)
  end

  def test_legacy_values_from_opcodes_py
    assert_equal 0x00, a('NOP')
    assert_equal 0x01, a('MOV')
    assert_equal 0x04, a('JMP')
    assert_equal 0x08, a('IADD')
    assert_equal 0x2B, a('MOVI')
    assert_equal 0x80, a('HALT')
    assert_equal 0xB0, a('PHY_ABSORB')
  end

  def test_entry_count_matches_dump
    assert_equal 131, Flux.ops_for(:system_a).size
  end

  def test_d0_df_range_undefined_in_system_a
    # 0xD0-0xDF ruling: System A defines nothing there (top of table is
    # 0xB8); canonical System B owns the range as DMA/MMIO/GPU.
    (0xD0..0xDF).each { |c| assert_nil Flux.ops_for(:system_a)[c], format('0x%02X must be undefined in system_a', c) }
  end
end

class V3TableKATest < Minitest::Test
  def test_v3_values_match_published_0_1_0
    assert_equal 0x00, Flux.opcode_for('NOP', isa: :v3_legacy)
    assert_equal 0x01, Flux.opcode_for('IAdd', isa: :v3_legacy)
    assert_equal 0x25, Flux.opcode_for('Jmp', isa: :v3_legacy)
    assert_equal 0x31, Flux.opcode_for('MOVI', isa: :v3_legacy)
    assert_equal 0x62, Flux.opcode_for('HANDSAKE', isa: :v3_legacy)
    assert_equal 36, Flux.ops_for(:v3_legacy).size
  end

  def test_v3_dialect_diverges_from_both_canonical_tables
    # The exact collision that broke 0.1.0: its IAdd byte is System B's NOP.
    assert_equal 'IAdd', Flux.mnemonic_for(0x01, isa: :v3_legacy)
    assert_equal 'NOP', Flux.mnemonic_for(0x01) # default = system_b
    assert_equal 'MOV', Flux.mnemonic_for(0x01, isa: :system_a)
    # ...and its Jmp byte is System B's AND.
    assert_equal 'Jmp', Flux.mnemonic_for(0x25, isa: :v3_legacy)
    assert_equal 'AND', Flux.mnemonic_for(0x25)
  end
end

class GeneratedTableIntegrityTest < Minitest::Test
  def test_generated_file_pins_dump_hashes
    skip 'data/ dumps not present (installed-gem context)' unless File.directory?(DATA_DIR)
    src = File.read(File.expand_path('lib/flux-asm/opcodes.rb', __dir__))
    %w[system_b system_a v3_legacy].each do |name|
      sha = Digest::SHA256.file(File.join(DATA_DIR, "#{name}.json")).hexdigest
      assert_includes src, sha, "opcodes.rb must embed the committed #{name}.json sha256"
    end
  end

  def test_table_sizes_match_dumps
    skip 'data/ dumps not present' unless File.directory?(DATA_DIR)
    {
      'system_b' => Flux.ops_for(:system_b),
      'system_a' => Flux.ops_for(:system_a),
      'v3_legacy' => Flux.ops_for(:v3_legacy)
    }.each do |name, table|
      dump = JSON.parse(File.read(File.join(DATA_DIR, "#{name}.json")))
      assert_equal dump['entry_count'], table.size, "#{name} size drift vs dump"
    end
  end
end

# ══════════════════════════════════════════════════════════════════
# System B (canonical): encoding, VM, round-trip
# ══════════════════════════════════════════════════════════════════

class SystemBEncodingTest < Minitest::Test
  def asm(src)
    Flux::Assembler.new.assemble(src)
  end

  def assert_asm(expected_bytes, src)
    bc, errors = asm(src)
    assert_empty errors
    assert_equal expected_bytes, bc.bytes
  end

  def test_format_a_b_c_d_e
    assert_asm [0x00], "HALT\n"
    assert_asm [0x01], "NOP\n"
    assert_asm [0x08, 3], "INC R3\n"
    assert_asm [0x10, 7], "SYS 7\n"
    assert_asm [0x18, 1, 42], "MOVI R1, 42\n"
    assert_asm [0x18, 1, 0xFB], "MOVI R1, -5\n"      # signed imm8
    assert_asm [0x20, 3, 1, 2], "ADD R3, R1, R2\n"
  end

  def test_movi16_conformance_vector_big_endian
    # flux-runtime docs/RECONCILIATION.md: conformance MOVI16 vector
    # [0x40, rd, 0x10, 0x00] = 4096 (imm16 big-endian, corrected 2026-08-21).
    assert_asm [0x40, 2, 0x10, 0x00], "MOVI16 R2, 4096\n"
    assert_asm [0x40, 2, 0xFF, 0xFE], "MOVI16 R2, -2\n"
  end

  def test_format_g_d_range
    assert_asm [0xD0, 1, 2, 0x00, 0x08], "DMA_CPY R1, R2, 8\n"
    assert_asm [0xD2, 3, 4, 0x01, 0x00], "MMIO_R R3, R4, 256\n"
  end

  def test_mov_accepts_two_or_three_args
    assert_asm [0x3A, 1, 2, 0], "MOV R1, R2\n"
    assert_asm [0x3A, 1, 2, 0], "MOV R1, R2, R0\n"
  end

  def test_labels_resolve_to_relative_be_offsets
    #   JZ R1, skip   ; 4 bytes at 0
    #   NOP           ; 1 byte at 4
    # skip:           ; 5
    #   HALT
    bc, errors = asm("JZ R1, skip\nNOP\nskip:\nHALT\n")
    assert_empty errors
    # JZ at 0 ends at 4; skip = 5 → offset +1 (BE)
    assert_equal [0x3C, 1, 0x00, 0x01, 0x01, 0x00], bc.bytes
  end

  def test_loop_label_encodes_backward_distance
    #   top:            ; 0
    #   INC R1          ; 2 bytes
    #   LOOP R1, top    ; at 2, ends at 6; back = 6 - 0 = 6
    #   HALT
    bc, errors = asm("top:\nINC R1\nLOOP R1, top\nHALT\n")
    assert_empty errors
    assert_equal [0x08, 1, 0x46, 1, 0x00, 0x06, 0x00], bc.bytes
  end

  def test_call_label_is_absolute_address
    #   CALL R0, sub    ; 4 bytes at 0 → sub = 5? no: MOVI is 3 bytes
    #   HALT            ; at 4
    # sub:              ; 5
    #   RET
    bc, errors = asm("CALL R0, sub\nHALT\nsub:\nRET\n")
    assert_empty errors
    # CALL ends at 4; sub at 5 → imm16 = 5 absolute BE (requires R0 == 0)
    assert_equal [0x45, 0, 0x00, 0x05, 0x00, 0x02], bc.bytes
  end

  def test_reserved_opcode_not_encodable
    _bc, errors = asm("RESERVED_DF\n")
    assert errors.any? { |e| e.include?('reserved') }
  end

  def test_unknown_opcode_and_bad_register
    _bc, errors = asm("FAKE R0\n")
    assert errors.any? { |e| e.include?('unknown opcode FAKE') }
    _bc, errors = asm("INC Q9\n")
    assert errors.any? { |e| e.include?('invalid register Q9') }
    _bc, errors = asm("INC R99\n")
    assert errors.any? { |e| e.include?('out of range') }
  end

  def test_lowercase_mnemonic_accepted
    assert_asm [0x20, 3, 1, 2], "add R3, R1, R2\n"
  end
end

class SystemBRoundTripTest < Minitest::Test
  PROGRAM = <<~ASM
    # every encodable format class
    MOVI R1, 3          ; D
    MOVI16 R2, 4096     ; F
    ADD R3, R1, R2      ; E
    INC R3              ; B
    SYS 1               ; C
    MOV R4, R3          ; E (2-arg)
    JZ R4, skip         ; F label
    DMA_CPY R1, R2, 8   ; G (table-encodable; VM-unimplemented)
    skip:
    HALT                ; A
  ASM

  def test_round_trip_bytes_identical
    bc, errors = Flux::Assembler.new.assemble(PROGRAM)
    assert_empty errors
    text = Flux::Disassembler.new.disassemble(bc)
    bc2, errors2 = Flux::Assembler.new.assemble(text)
    assert_empty errors2
    assert_equal bc.bytes, bc2.bytes
  end

  def test_disassembly_names_match_table
    bc, = Flux::Assembler.new.assemble(PROGRAM)
    text = Flux::Disassembler.new.disassemble(bc)
    %w[MOVI MOVI16 ADD INC SYS MOV JZ DMA_CPY HALT].each do |m|
      assert_includes text, m
    end
  end

  def test_branch_program_round_trip
    src = "start:\nNOP\nJMP start\n"
    bc, errors = Flux::Assembler.new.assemble(src)
    assert_empty errors
    # NOP at 0; JMP at 1 ends at 5; start = 0 → offset -5 → 0xFF 0xFB
    assert_equal [0x01, 0x43, 0, 0xFF, 0xFB], bc.bytes
    text = Flux::Disassembler.new.disassemble(bc)
    bc2, = Flux::Assembler.new.assemble(text)
    assert_equal bc.bytes, bc2.bytes
  end
end

class SystemBVMTest < Minitest::Test
  def run_b(src)
    bc, errors = Flux::Assembler.new.assemble(src)
    assert_empty errors, "assemble errors: #{errors.inspect}"
    Flux::VM.new.load(bc).run
  end

  def test_core_arithmetic
    vm = run_b(<<~ASM)
      MOVI R1, 3
      MOVI R2, 4
      ADD R3, R1, R2
      SUB R4, R2, R1
      MUL R5, R1, R2
      HALT
    ASM
    assert_equal 7, vm.gp[3]
    assert_equal 1, vm.gp[4]
    assert_equal 12, vm.gp[5]
    assert vm.halted?
    assert_equal 0, vm.exit_code
  end

  def test_division_truncates_toward_zero_like_oracle
    vm = run_b(<<~ASM)
      MOVI R1, -7
      MOVI R2, 2
      DIV R3, R1, R2
      MOD R4, R1, R2
      HALT
    ASM
    assert_equal(-3, vm.gp[3]) # oracle: int(-7/2) == -3
    assert_equal(-1, vm.gp[4]) # oracle: -7 - (-3*2) == -1
  end

  def test_division_by_zero_raises
    bc, = Flux::Assembler.new.assemble("MOVI R1, 1\nMOVI R2, 0\nDIV R3, R1, R2\nHALT\n")
    assert_raises(Flux::DivisionByZeroError) { Flux::VM.new.load(bc).run }
  end

  def test_movi16_and_move_class
    vm = run_b(<<~ASM)
      MOVI16 R1, 30000
      MOVI R2, -5
      MOV R3, R1
      SWP R2, R3
      HALT
    ASM
    assert_equal 30_000, vm.gp[1]
    assert_equal(-5, vm.gp[3])
    assert_equal 30_000, vm.gp[2]
  end

  def test_loop_counts_down
    vm = run_b(<<~ASM)
      MOVI R1, 3
      MOVI R2, 0
      MOVI R3, 1
      top:
      ADD R2, R2, R3
      LOOP R1, top
      HALT
    ASM
    assert_equal 3, vm.gp[2], 'ADD must run exactly 3 times'
    assert_equal 0, vm.gp[1]
  end

  def test_call_ret_push_pop_and_sp_parity
    vm = run_b(<<~ASM)
      MOVI R1, 9
      PUSH R1
      POP R2
      CALL R0, sub
      HALT
      sub:
      MOVI R3, 7
      RET
    ASM
    assert_equal 9, vm.gp[2]
    assert_equal 7, vm.gp[3]
    assert_equal Flux::VM::MEMORY_SIZE, vm.gp[11], 'SP (R11) must return to initial after balanced push/pop/call/ret'
  end

  def test_store_load_memory
    vm = run_b(<<~ASM)
      MOVI16 R1, 100
      MOVI R2, 42
      STORE R2, R1, R0
      MOVI R2, 0
      LOAD R2, R1, R0
      HALT
    ASM
    assert_equal 42, vm.gp[2]
  end

  def test_branch_class_jz_jnz
    vm = run_b(<<~ASM)
      MOVI R1, 0
      MOVI R2, 0
      JZ R1, hit
      MOVI R2, 1
      hit:
      JNZ R1, nope
      HALT
      nope:
      MOVI R2, 9
      HALT
    ASM
    assert_equal 0, vm.gp[2]
  end

  def test_compare_and_float_class
    vm = run_b(<<~ASM)
      MOVI R1, 5
      MOVI R2, 9
      CMP_LT R3, R1, R2
      CMP_GT R4, R1, R2
      ITOF F1, R1
      ITOF F2, R2
      FADD F3, F1, F2
      HALT
    ASM
    assert_equal 1, vm.gp[3]
    assert_equal 0, vm.gp[4]
    assert_in_delta 14.0, vm.fp[3]
  end

  def test_unimplemented_opcode_raises_naming_the_table_entry
    bc, = Flux::Assembler.new.assemble("DMA_CPY R1, R2, 8\nHALT\n")
    err = assert_raises(Flux::InvalidOpcodeError) { Flux::VM.new.load(bc).run }
    assert_includes err.message, 'DMA_CPY'
    assert_includes err.message, '0xD0'
  end

  def test_ret_with_empty_stack_halts
    vm = run_b("RET\n")
    assert vm.halted?
    assert_equal 0, vm.exit_code
  end
end

# ══════════════════════════════════════════════════════════════════
# System A (legacy): encoding, VM, round-trip
# ══════════════════════════════════════════════════════════════════

class SystemAEncodingTest < Minitest::Test
  def asm(src)
    Flux::Assembler.new(isa: :system_a).assemble(src)
  end

  def assert_asm(expected, src)
    bc, errors = asm(src)
    assert_empty errors
    assert_equal expected, bc.bytes
  end

  def test_layouts_little_endian_imm16
    assert_asm [0x00], "NOP\n"
    assert_asm [0x80], "HALT\n"
    assert_asm [0x2B, 1, 0x2C, 0x01], "MOVI R1, 300\n"   # i16 LE
    assert_asm [0x2B, 1, 0xD4, 0xFE], "MOVI R1, -300\n"   # -300 = 0xFED4 LE
    assert_asm [0x08, 3, 1, 2], "IADD R3, R1, R2\n"
    assert_asm [0x01, 1, 2], "MOV R1, R2\n"              # C: 3 bytes
    assert_asm [0x20, 1], "PUSH R1\n"                    # B: 2 bytes
    assert_asm [0x18, 2, 1, 2], "ICMP 2, R1, R2\n"      # [op][cond][rd][rs]
    assert_asm [0x1F, 1, 0], "SETCC R1, 0\n"             # [op][rd][cond]
  end

  def test_d_layout_branches_relative_le
    bc, errors = asm("JZ R1, skip\nNOP\nskip:\nHALT\n")
    assert_empty errors
    # JZ at 0 ends at 4; skip at 5 → +1 LE
    assert_equal [0x05, 1, 0x01, 0x00, 0x00, 0x80], bc.bytes
  end

  def test_table_only_entry_refuses_to_encode
    _bc, errors = asm("TELL R1, R2, R3\n")
    assert errors.any? { |e| e.include?('no verified encoding') }
  end
end

class SystemARoundTripTest < Minitest::Test
  PROGRAM = <<~ASM
    MOVI R1, 300
    MOVI R2, 12
    IADD R3, R1, R2
    PUSH R3
    POP R4
    JZ R2, done
    NOP
    done:
    HALT
  ASM

  def test_round_trip
    bc, errors = Flux::Assembler.new(isa: :system_a).assemble(PROGRAM)
    assert_empty errors
    text = Flux::Disassembler.new(isa: :system_a).disassemble(bc)
    bc2, errors2 = Flux::Assembler.new(isa: :system_a).assemble(text)
    assert_empty errors2
    assert_equal bc.bytes, bc2.bytes
  end
end

class SystemAVMTest < Minitest::Test
  def run_a(src)
    bc, errors = Flux::Assembler.new(isa: :system_a).assemble(src)
    assert_empty errors, "assemble errors: #{errors.inspect}"
    Flux::VM.new(isa: :system_a).load(bc).run
  end

  def test_movi_iadd_halt
    vm = run_a("MOVI R1, 300\nMOVI R2, 12\nIADD R3, R1, R2\nHALT\n")
    assert_equal 312, vm.gp[3]
    assert vm.halted?
    assert_equal 0, vm.exit_code
  end

  def test_jz_loop_countdown
    vm = run_a(<<~ASM)
      MOVI R1, 3
      MOVI R2, 0
      MOVI R3, 1
      top:
      IADD R2, R2, R3
      ISUB R1, R1, R3
      JNZ R1, top
      HALT
    ASM
    assert_equal 3, vm.gp[2]
    assert_equal 0, vm.gp[1]
  end

  def test_call_ret_relative_and_stack
    vm = run_a(<<~ASM)
      MOVI R1, 5
      PUSH R1
      POP R2
      CALL sub
      HALT
      sub:
      MOVI R3, 11
      RET
    ASM
    assert_equal 5, vm.gp[2]
    assert_equal 11, vm.gp[3]
    assert_equal Flux::VM::MEMORY_SIZE, vm.gp[11]
  end

  def test_icmp_and_flags
    vm = run_a(<<~ASM)
      MOVI R1, 4
      MOVI R2, 4
      ICMP 0, R1, R2
      HALT
    ASM
    assert_equal 1, vm.gp[1], 'ICMP EQ writes 1 into rd'
  end

  def test_load_store
    vm = run_a(<<~ASM)
      MOVI R1, 64
      MOVI R2, 77
      STORE R2, R1
      MOVI R2, 0
      LOAD R2, R1
      HALT
    ASM
    assert_equal 77, vm.gp[2]
  end
end

# ══════════════════════════════════════════════════════════════════
# v3_legacy: original 0.1.0 suite, pinned to the profile
# ══════════════════════════════════════════════════════════════════

class V3OpcodeTableTest < Minitest::Test
  def test_lookup_round_trip
    assert_equal 0x01, Flux.opcode_for('IAdd', isa: :v3_legacy)
    assert_equal 'IAdd', Flux.mnemonic_for(0x01, isa: :v3_legacy)
    assert_equal 'core', Flux.category_for(0x01, isa: :v3_legacy)
  end

  def test_unknown_lookups_return_nil
    assert_nil Flux.opcode_for('NOPE', isa: :v3_legacy)
    assert_nil Flux.mnemonic_for(0xFF, isa: :v3_legacy)
    assert_nil Flux.category_for(0xFF, isa: :v3_legacy)
  end
end

class V3AssemblerTest < Minitest::Test
  def asm(src)
    Flux::Assembler.new(isa: :v3_legacy).assemble(src)
  end

  def test_immediate_encoding_layout
    bc, errors = asm("MOVI R1, 7\n")
    assert_empty errors
    # RI: [opcode, 0-based field order] -> [0x31, reg, imm, pad]
    assert_equal [0x31, 1, 7, 0], bc.bytes
  end

  def test_hex_immediate
    bc, errors = asm("MOVI R2, 0x10\n")
    assert_empty errors
    assert_equal 16, bc.bytes[2]
  end

  def test_unknown_opcode_reports_error_and_yields_no_bytecode
    bc, errors = asm("FAKE R0, R1, R2\n")
    assert_equal ''.b, bc
    assert errors.any? { |e| e.include?('unknown opcode FAKE') }
  end

  def test_invalid_register_reports_error
    _bc, errors = asm("MOVI Q9, 1\n")
    assert errors.any? { |e| e.include?('invalid register Q9') }
  end

  def test_wrong_arg_count_reports_error
    _bc, errors = asm("IAdd R0, R1\n")
    assert errors.any? { |e| e.include?('expected 3 args, got 2') }
  end

  def test_comments_and_blank_lines_ignored
    bc, errors = asm("# comment\n\nMOVI R0, 1 ; trailing\n")
    assert_empty errors
    assert_equal 4, bc.bytes.length
  end

  def test_unknown_label_reports_error
    _bc, errors = asm("Jmp nowhere\nRET\n")
    assert errors.any? { |e| e.include?('unknown label') }
  end
end

class V3BranchTest < Minitest::Test
  def run_asm(src)
    bc, errors = Flux::Assembler.new(isa: :v3_legacy).assemble(src)
    assert_empty errors, "unexpected assemble errors: #{errors.inspect}"
    Flux::VM.new(isa: :v3_legacy).load(bc).run
  end

  def test_forward_jump_skips_instructions
    vm = run_asm(<<~ASM)
      MOVI R0, 5
      Jmp done
      MOVI R1, 1
      done:
      RET
    ASM
    assert_equal 5, vm.gp[0]
    assert_equal 0, vm.gp[1], 'skipped MOVI must not have run'
    assert vm.halted?
  end

  def test_countdown_loop_with_jnz
    vm = run_asm(<<~ASM)
      MOVI R0, 3
      MOVI R1, 0
      MOVI R2, 1
      loop:
      IAdd R1, R1, R2
      ISub R3, R0, R2
      Mov R0, R3, R0
      Jnz R0, loop
      RET
    ASM
    assert_equal 0, vm.gp[0]
    assert_equal 3, vm.gp[1]
    assert vm.halted?
    assert_equal 0, vm.exit_code
  end

  def test_jz_taken_when_zero
    vm = run_asm(<<~ASM)
      MOVI R0, 0
      MOVI R1, 9
      Jz R0, hit
      MOVI R1, 1
      hit:
      RET
    ASM
    assert_equal 9, vm.gp[1], 'Jz with zero test reg must jump to hit'
  end

  def test_numeric_word_target
    vm = run_asm(<<~ASM)
      MOVI R0, 2
      Jmp 3
      MOVI R1, 1
      RET
    ASM
    assert_equal 0, vm.gp[1], 'numeric Jmp target is a word index'
  end

  def test_call_jumps_to_slot
    vm = run_asm(<<~ASM)
      MOVI R0, 1
      CALL fn
      MOVI R1, 7
      fn:
      MOVI R2, 3
      RET
    ASM
    assert_equal 3, vm.gp[2]
    assert_equal 0, vm.gp[1], 'CALL must skip the fall-through line'
  end
end

class V3VMArithmeticTest < Minitest::Test
  def compute(src, reg)
    bc, errors = Flux::Assembler.new(isa: :v3_legacy).assemble(src)
    assert_empty errors
    vm = Flux::VM.new(isa: :v3_legacy).load(bc).run
    vm.gp[reg]
  end

  def test_add_sub_mul
    assert_equal 50, compute("MOVI R0, 42\nMOVI R1, 8\nIAdd R2, R0, R1\nRET\n", 2)
    assert_equal 34, compute("MOVI R0, 42\nMOVI R1, 8\nISub R2, R0, R1\nRET\n", 2)
    assert_equal 336, compute("MOVI R0, 42\nMOVI R1, 8\nIMul R2, R0, R1\nRET\n", 2)
  end

  def test_div_rem
    assert_equal 5, compute("MOVI R0, 42\nMOVI R1, 8\nIDiv R2, R0, R1\nRET\n", 2)
    assert_equal 2, compute("MOVI R0, 42\nMOVI R1, 8\nIRem R2, R0, R1\nRET\n", 2)
  end

  def test_neg_abs
    assert_equal(-7, compute("MOVI R0, 7\nINeg R1, R0\nRET\n", 1))
    assert_equal 7, compute("MOVI R0, 7\nINeg R1, R0\nIAbs R2, R1\nRET\n", 2)
  end

  def test_readme_example
    assert_equal 50, compute("MOVI R0, 42\nMOVI R1, 8\nIAdd R2, R0, R1\nRET\n", 2)
  end
end

class V3VMLogicTest < Minitest::Test
  def compute(src, reg)
    bc, errors = Flux::Assembler.new(isa: :v3_legacy).assemble(src)
    assert_empty errors
    Flux::VM.new(isa: :v3_legacy).load(bc).run.gp[reg]
  end

  def test_bitwise
    setup = "MOVI R0, 12\nMOVI R1, 10\n"
    assert_equal 8, compute(setup + "IAnd R2, R0, R1\nRET\n", 2)
    assert_equal 14, compute(setup + "IOr R2, R0, R1\nRET\n", 2)
    assert_equal 6, compute(setup + "IXor R2, R0, R1\nRET\n", 2)
  end

  def test_shifts
    assert_equal 48, compute("MOVI R0, 12\nMOVI R1, 2\nISHL R2, R0, R1\nRET\n", 2)
    assert_equal 3, compute("MOVI R0, 12\nMOVI R1, 2\nISHR R2, R0, R1\nRET\n", 2)
    assert_equal(-4, compute("MOVI R0, 8\nINeg R1, R0\nMOVI R2, 1\nISAR R3, R1, R2\nRET\n", 3))
  end

  def test_compare_flags
    setup = "MOVI R0, 5\nMOVI R1, 9\n"
    assert_equal(-1, compute(setup + "ICmp R2, R0, R1\nRET\n", 2))
    assert_equal 0, compute(setup + "ICmpGT R2, R0, R1\nRET\n", 2)
    assert_equal 1, compute(setup + "ICmpGE R2, R1, R0\nRET\n", 2)
    assert_equal 1, compute(setup + "ICmpEQ R2, R0, R0\nRET\n", 2)
    assert_equal 1, compute(setup + "ICmpNE R2, R0, R1\nRET\n", 2)
  end
end

class V3VMMoveMemoryTest < Minitest::Test
  def assemble(src)
    bc, errors = Flux::Assembler.new(isa: :v3_legacy).assemble(src)
    assert_empty errors
    bc
  end

  def test_mov_between_registers
    vm = Flux::VM.new(isa: :v3_legacy).load(assemble("MOVI R0, 44\nMov R1, R0, R0\nRET\n")).run
    assert_equal 44, vm.gp[1]
  end

  def test_movf_lands_in_fp_not_gp
    vm = Flux::VM.new(isa: :v3_legacy).load(assemble("MOVF R0, 3\nRET\n")).run
    assert_in_delta 3.0, vm.fp[0]
    assert_equal 0, vm.gp[0]
  end

  def test_store_load_round_trip
    src = <<~ASM
      MOVI R0, 77
      MOVI R1, 16
      MEM.store R0, R1, 0
      MOVI R0, 0
      MEM.load R2, R1, 0
      RET
    ASM
    vm = Flux::VM.new(isa: :v3_legacy).load(assemble(src)).run
    assert_equal 77, vm.gp[2]
    assert_equal 0, vm.gp[0], 'load came from memory, not the live register'
  end

  def test_load_zero_for_unwritten_memory
    vm = Flux::VM.new(isa: :v3_legacy).load(assemble("MOVI R1, 4\nMEM.load R2, R1, 0\nRET\n")).run
    assert_equal 0, vm.gp[2]
  end
end

class V3VMControlTest < Minitest::Test
  def assemble(src)
    bc, errors = Flux::Assembler.new(isa: :v3_legacy).assemble(src)
    assert_empty errors
    bc
  end

  def test_ret_halts_with_exit_zero
    vm = Flux::VM.new(isa: :v3_legacy).load(assemble("MOVI R0, 1\nRET\nMOVI R1, 2\n")).run
    assert vm.halted?
    assert_equal 0, vm.exit_code
    assert_equal 0, vm.gp[1], 'RET must stop execution'
  end

  def test_exit_code_nil_before_halt
    vm = Flux::VM.new(isa: :v3_legacy).load(assemble("NOP\n"))
    assert_nil vm.exit_code
  end

  def test_nop_advances_pc
    vm = Flux::VM.new(isa: :v3_legacy).load(assemble("NOP\nNOP\nRET\n")).run
    assert_equal 8, vm.pc
  end

  def test_truncated_instruction_halts_with_error_code
    vm = Flux::VM.new(isa: :v3_legacy).load('AB'.b).run
    assert vm.halted?
    assert_equal 1, vm.exit_code
  end

  def test_sync_fork_and_yield_are_noops
    vm = Flux::VM.new(isa: :v3_legacy).load(assemble("SYNC.fork\nSYNC.yield\nMOVI R0, 9\nRET\n")).run
    assert_equal 9, vm.gp[0]
    assert vm.halted?
  end

  def test_io_stubs
    vm = Flux::VM.new(isa: :v3_legacy).load(assemble("IO.pulse R0, R1\nIO.poll R1, R0\nRET\n")).run
    assert_equal 0, vm.gp[1]
    assert vm.halted?
  end
end

class V3DisassemblerTest < Minitest::Test
  def test_disassembles_known_instructions
    bc, errors = Flux::Assembler.new(isa: :v3_legacy).assemble("MOVI R0, 42\nIAdd R2, R0, R1\nRET\n")
    assert_empty errors
    text = Flux::Disassembler.new(isa: :v3_legacy).disassemble(bc)
    assert_includes text, 'MOVI         R0, 42'
    assert_includes text, 'IAdd         R2, R0, R1'
    assert_includes text, 'RET'
  end

  def test_unknown_opcode_becomes_db
    text = Flux::Disassembler.new(isa: :v3_legacy).disassemble([0xEE, 0, 0, 0].pack('C*').b)
    assert_includes text, 'DB  0xEE'
  end

  def test_branch_slots_print_real_targets_and_round_trip
    # 0.1.0 printed the padding slot for Jmp/Jnz/Jz/CALL; 0.2.0 prints the
    # actual target slot so v3 disassembly re-assembles byte-identically.
    bc, errors = Flux::Assembler.new(isa: :v3_legacy).assemble("Jmp 3\nRET\n")
    assert_empty errors
    text = Flux::Disassembler.new(isa: :v3_legacy).disassemble(bc)
    assert_includes text, 'Jmp          3'
    bc2, errors2 = Flux::Assembler.new(isa: :v3_legacy).assemble(text)
    assert_empty errors2
    assert_equal bc.bytes, bc2.bytes
  end
end
