# frozen_string_literal: true

# Test suite for the flux-asm gem: opcode table, assembler encoding,
# VM semantics, disassembler output, and assembler error reporting.
# CI runs this file directly: ruby -Ilib test_asm.rb

require 'minitest/autorun'
require 'flux-asm'

class OpcodeTableTest < Minitest::Test
  def test_lookup_round_trip
    assert_equal 0x01, Flux.opcode_for('IAdd')
    assert_equal 'IAdd', Flux.mnemonic_for(0x01)
    assert_equal 'core', Flux.category_for(0x01)
  end

  def test_unknown_lookups_return_nil
    assert_nil Flux.opcode_for('NOPE')
    assert_nil Flux.mnemonic_for(0xFF)
    assert_nil Flux.category_for(0xFF)
  end
end

class AssemblerTest < Minitest::Test
  def asm(src)
    Flux::Assembler.new.assemble(src)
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
    assert_equal "".b, bc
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

class BranchTest < Minitest::Test
  def run_asm(src)
    bc, errors = Flux::Assembler.new.assemble(src)
    assert_empty errors, "unexpected assemble errors: #{errors.inspect}"
    Flux::VM.new.load(bc).run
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

class VMArithmeticTest < Minitest::Test
  def compute(src, reg)
    bc, errors = Flux::Assembler.new.assemble(src)
    assert_empty errors
    vm = Flux::VM.new.load(bc).run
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
    # The gemspec README example: 42 + 8 lands in R2
    assert_equal 50, compute("MOVI R0, 42\nMOVI R1, 8\nIAdd R2, R0, R1\nRET\n", 2)
  end
end

class VMLogicTest < Minitest::Test
  def compute(src, reg)
    bc, errors = Flux::Assembler.new.assemble(src)
    assert_empty errors
    Flux::VM.new.load(bc).run.gp[reg]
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

class VMMoveMemoryTest < Minitest::Test
  def assemble(src)
    bc, errors = Flux::Assembler.new.assemble(src)
    assert_empty errors
    bc
  end

  def test_mov_between_registers
    vm = Flux::VM.new.load(assemble("MOVI R0, 44\nMov R1, R0, R0\nRET\n")).run
    assert_equal 44, vm.gp[1]
  end

  def test_movf_lands_in_fp_not_gp
    vm = Flux::VM.new.load(assemble("MOVF R0, 3\nRET\n")).run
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
    vm = Flux::VM.new.load(assemble(src)).run
    assert_equal 77, vm.gp[2]
    assert_equal 0, vm.gp[0], 'load came from memory, not the live register'
  end

  def test_load_zero_for_unwritten_memory
    vm = Flux::VM.new.load(assemble("MOVI R1, 4\nMEM.load R2, R1, 0\nRET\n")).run
    assert_equal 0, vm.gp[2]
  end
end

class VMControlTest < Minitest::Test
  def assemble(src)
    bc, errors = Flux::Assembler.new.assemble(src)
    assert_empty errors
    bc
  end

  def test_ret_halts_with_exit_zero
    vm = Flux::VM.new.load(assemble("MOVI R0, 1\nRET\nMOVI R1, 2\n")).run
    assert vm.halted?
    assert_equal 0, vm.exit_code
    assert_equal 0, vm.gp[1], 'RET must stop execution'
  end

  def test_exit_code_nil_before_halt
    vm = Flux::VM.new.load(assemble("NOP\n"))
    assert_nil vm.exit_code
  end

  def test_nop_advances_pc
    vm = Flux::VM.new.load(assemble("NOP\nNOP\nRET\n")).run
    assert_equal 8, vm.pc
  end

  def test_truncated_instruction_halts_with_error_code
    vm = Flux::VM.new.load("AB".b).run
    assert vm.halted?
    assert_equal 1, vm.exit_code
  end

  def test_sync_fork_and_yield_are_noops
    vm = Flux::VM.new.load(assemble("SYNC.fork\nSYNC.yield\nMOVI R0, 9\nRET\n")).run
    assert_equal 9, vm.gp[0]
    assert vm.halted?
  end

  def test_io_stubs
    vm = Flux::VM.new.load(assemble("IO.pulse R0, R1\nIO.poll R1, R0\nRET\n")).run
    assert_equal 0, vm.gp[1]
    assert vm.halted?
  end
end

class DisassemblerTest < Minitest::Test
  def test_disassembles_known_instructions
    bc, errors = Flux::Assembler.new.assemble("MOVI R0, 42\nIAdd R2, R0, R1\nRET\n")
    assert_empty errors
    text = Flux::Disassembler.new.disassemble(bc)
    assert_includes text, 'MOVI         R0, 42'
    assert_includes text, 'IAdd         R2, R0, R1'
    assert_includes text, 'RET'
  end

  def test_unknown_opcode_becomes_db
    text = Flux::Disassembler.new.disassemble([0xEE, 0, 0, 0].pack('C*').b)
    assert_includes text, 'DB  0xEE'
  end
end
