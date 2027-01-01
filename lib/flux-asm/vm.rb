# frozen_string_literal: true

require_relative 'opcodes'
require_relative 'assembler'
require_relative 'disassembler'

module Flux
  # Raised on VM faults (invalid/unimplemented opcode, pc out of range,
  # stack overflow/underflow, division by zero in canonical profiles).
  class VMError < StandardError; end

  # Unknown or not-yet-implemented opcode for the active profile.
  # Mirrors flux-runtime's VMInvalidOpcodeError (interpreter raises for
  # table-defined-but-unimplemented ops, e.g. the 0xD0-0xDF DMA/MMIO block).
  class InvalidOpcodeError < VMError
    attr_reader :opcode, :pc

    def initialize(msg, opcode: nil, pc: nil)
      super(msg)
      @opcode = opcode
      @pc = pc
    end
  end

  class DivisionByZeroError < VMError; end

  ##
  # Reference FLUX virtual machine (pure Ruby), profile-aware since 0.2.0.
  #
  #   Flux::VM.new                    # isa: :system_b — CANONICAL. Semantics
  #                                   # mirror flux-runtime Interpreter(isa=
  #                                   # "unified") for the implemented subset.
  #   Flux::VM.new(isa: :system_a)    # legacy; mirrors Interpreter(isa="system_a")
  #   Flux::VM.new(isa: :v3_legacy)   # flux-asm 0.1.0 reference VM, preserved
  #                                   # byte-for-byte (NON-CANONICAL dialect)
  #
  # System B/A machine model (matches flux-runtime src/flux/vm/):
  #   * 16 general registers R0-R15; R11 is the stack pointer (SP alias),
  #     R14 FP, R15 LR (registers.py).
  #   * 32 float registers.
  #   * Memory-backed stack: 64KiB region, grows downward from 65536,
  #     32-bit LE words (memory.py stack_push/stack_pop).
  #   * LOAD/STORE address the same memory region.
  #   * Integer division truncates toward zero; MOD takes the sign of the
  #     dividend (interpreter.py DIV/MOD). SHL/SHR mask the shift by 0x1F.
  #   * HALT (B: 0x00, A: 0x80) stops with exit 0; RET with an empty call
  #     stack also halts (interpreter parity).
  #   * Opcodes that are table-defined but not implemented here raise
  #     InvalidOpcodeError — exactly like the oracle interpreter raising
  #     VMInvalidOpcodeError for them (e.g. DMA_CPY 0xD0, A2A 0x50-0x5F,
  #     confidence, tensor, GPU blocks).
  #
  # @example canonical System B
  #   code, = Flux::Assembler.new.assemble("MOVI R1, 3\nMOVI R2, 4\nADD R3, R1, R2\nHALT\n")
  #   vm = Flux::VM.new.load(code).run
  #   vm.gp[3]  # => 7
  class VM
    GP_SIZE = 16
    FP_SIZE = 32          # canonical profiles (flux-runtime FP_COUNT)
    V3_FP_SIZE = 16       # 0.1.0 float bank size, preserved
    MEMORY_SIZE = 65_536  # canonical stack region size (interpreter default)
    SP = 11               # stack pointer register index (registers.py)

    attr_reader :gp, :fp, :pc, :isa, :flag_zero, :flag_sign

    def initialize(isa: Flux::DEFAULT_ISA)
      @isa = isa
      Flux.profile(isa)
      @flag_zero = false
      @flag_sign = false
      if isa == :v3_legacy
        @gp = [0] * GP_SIZE
        @fp = [0.0] * V3_FP_SIZE
        @memory = {}
      else
        @gp = [0] * GP_SIZE
        @fp = [0.0] * FP_SIZE
        @mem = {}
        @gp[SP] = MEMORY_SIZE
        @initial_sp = MEMORY_SIZE
        @flag_zero = false
        @flag_sign = false
      end
      @pc = 0
      @halted = false
      @exit_code = 0
    end

    def load(bytecode)
      @bytecode = bytecode.bytes
      @pc = 0
      @halted = false
      self
    end

    def halted?
      @halted
    end

    def exit_code
      @halted ? @exit_code : nil
    end

    def run
      @halted = false
      while !@halted && @pc < @bytecode.length
        step
      end
      self
    end

    def step
      case @isa
      when :v3_legacy then step_v3
      when :system_b  then step_b
      else step_a
      end
    end

    private

    # ── canonical-profile helpers ────────────────────────────────────

    def fetch_u8
      b = @bytecode[@pc]
      raise VMError, "pc #{@pc} out of range (#{@bytecode.length} bytes; missing HALT?)" if b.nil?
      @pc += 1
      b
    end

    def fetch_i8
      b = fetch_u8
      b < 128 ? b : b - 256
    end

    def fetch_i16_be # System B Formats F/G (corrected 2026-08-21)
      hi = fetch_u8
      lo = fetch_u8
      v = (hi << 8) | lo
      v < 0x8000 ? v : v - 0x10_000
    end

    def fetch_i16_le # System A immediates/offsets
      lo = fetch_u8
      hi = fetch_u8
      v = lo | (hi << 8)
      v < 0x8000 ? v : v - 0x10_000
    end

    def read_gp(idx)
      raise VMError, "GP register index #{idx} out of range" unless (0...GP_SIZE).cover?(idx)
      @gp[idx]
    end

    def write_gp(idx, val)
      raise VMError, "GP register index #{idx} out of range" unless (0...GP_SIZE).cover?(idx)
      @gp[idx] = val
    end

    def set_flags(result)
      @flag_zero = result.zero?
      @flag_sign = result.negative?
    end

    def stack_push(val)
      sp = @gp[SP] - 4
      raise VMError, 'Stack overflow' if sp < 0
      mem_write_i32(sp, val)
      @gp[SP] = sp
    end

    def stack_pop
      raise VMError, 'Stack underflow' if @gp[SP] >= MEMORY_SIZE
      v = mem_read_i32(@gp[SP])
      @gp[SP] += 4
      v
    end

    def mem_write_i32(addr, val)
      v = val & 0xFFFF_FFFF # reference VM masks to 32 bits (oracle packs <i)
      4.times { |k| @mem[addr + k] = (v >> (8 * k)) & 0xFF }
    end

    def mem_read_i32(addr)
      v = 0
      4.times { |k| v |= (@mem[addr + k] || 0) << (8 * k) }
      v >= 0x8000_0000 ? v - 0x1_0000_0000 : v
    end

    def trunc_div(a, b)
      raise DivisionByZeroError, 'Integer division by zero' if b.zero?
      q = a.abs / b.abs
      (a.negative? ^ b.negative?) ? -q : q
    end

    def trunc_mod(a, b)
      raise DivisionByZeroError, 'Integer modulo by zero' if b.zero?
      a - trunc_div(a, b) * b
    end

    def invalid!(opcode, start_pc)
      name = Flux.mnemonic_for(opcode, isa: @isa) || format('UNKNOWN_%02X', opcode)
      raise InvalidOpcodeError.new(
        "Unknown or unimplemented #{@isa} opcode: 0x#{opcode.to_s(16).upcase} (#{name})",
        opcode: opcode, pc: start_pc
      )
    end

    # ── System B (unified, CANONICAL) ────────────────────────────────
    # Mirrors flux-runtime _step_unified() for the implemented subset.

    def step_b
      start_pc = @pc
      op = fetch_u8
      case op
      when 0x00 then halt!(0)                                   # HALT
      when 0x01 then nil                                        # NOP
      when 0x02 then                                            # RET
        if @gp[SP] >= @initial_sp
          halt!(0)
        else
          @pc = stack_pop
        end
      when 0x08 then r = fetch_u8; v = read_gp(r) + 1; write_gp(r, v); set_flags(v)   # INC
      when 0x09 then r = fetch_u8; v = read_gp(r) - 1; write_gp(r, v); set_flags(v)   # DEC
      when 0x0A then r = fetch_u8; v = ~read_gp(r); write_gp(r, v); set_flags(v)      # NOT
      when 0x0B then r = fetch_u8; v = -read_gp(r); write_gp(r, v); set_flags(v)      # NEG
      when 0x0C then stack_push(read_gp(fetch_u8))                                    # PUSH
      when 0x0D then write_gp(fetch_u8, stack_pop)                                    # POP
      when 0x18 then                                            # MOVI (D: rd, i8)
        rd = fetch_u8; imm = fetch_i8
        write_gp(rd, imm); set_flags(imm)
      when 0x40 then                                            # MOVI16 (F: rd, i16 BE)
        rd = fetch_u8; imm = fetch_i16_be
        write_gp(rd, imm); set_flags(imm)
      when 0x20..0x2B then step_b_arith(op)                     # ADD..MAX (E)
      when 0x2C..0x2F then step_b_cmp(op)                       # CMP_* (E)
      when 0x30..0x37 then step_b_float(op)                     # FADD..ITOF (E)
      when 0x38 then                                            # LOAD
        rd, rs1, rs2 = decode_e
        write_gp(rd, mem_read_i32(read_gp(rs1) + read_gp(rs2)))
      when 0x39 then                                            # STORE
        rd, rs1, rs2 = decode_e
        mem_write_i32(read_gp(rs1) + read_gp(rs2), read_gp(rd))
      when 0x3A then rd, rs1, = decode_e; write_gp(rd, read_gp(rs1))       # MOV
      when 0x3B then                                            # SWP
        rd, rs1, = decode_e
        a = read_gp(rd); b = read_gp(rs1)
        write_gp(rd, b); write_gp(rs1, a)
      when 0x3C then step_b_branch { |v| v.zero? }              # JZ  (F)
      when 0x3D then step_b_branch { |v| !v.zero? }             # JNZ
      when 0x3E then step_b_branch { |v| v.negative? }          # JLT
      when 0x3F then step_b_branch { |v| v.positive? }          # JGT
      when 0x43 then                                            # JMP (F, rd ignored)
        fetch_u8; @pc += fetch_i16_be
      when 0x45 then                                            # CALL (F, absolute)
        rd = fetch_u8; imm = fetch_i16_be
        stack_push(@pc)
        @pc = read_gp(rd) + imm
      when 0x46 then                                            # LOOP (F, backward)
        rd = fetch_u8; imm = fetch_i16_be
        v = read_gp(rd) - 1
        write_gp(rd, v)
        @pc -= imm if v > 0
      when 0x69 then fetch_u8; fetch_u8                         # C_THRESH (stub, oracle no-op)
      else invalid!(op, start_pc)
      end
    end

    def decode_e
      [fetch_u8, fetch_u8, fetch_u8]
    end

    def step_b_arith(op)
      rd, rs1, rs2 = decode_e
      a = read_gp(rs1); b = read_gp(rs2)
      v = case op
          when 0x20 then a + b
          when 0x21 then a - b
          when 0x22 then a * b
          when 0x23 then trunc_div(a, b)
          when 0x24 then trunc_mod(a, b)
          when 0x25 then a & b
          when 0x26 then a | b
          when 0x27 then a ^ b
          when 0x28 then a << (b & 0x1F)
          when 0x29 then a >> (b & 0x1F)
          when 0x2A then [a, b].min
          when 0x2B then [a, b].max
          end
      write_gp(rd, v)
      set_flags(v) if (0x20..0x29).cover?(op) # MIN/MAX don't set flags (oracle)
    end

    def step_b_cmp(op)
      rd, rs1, rs2 = decode_e
      a = read_gp(rs1); b = read_gp(rs2)
      v = case op
          when 0x2C then a == b
          when 0x2D then a < b
          when 0x2E then a > b
          when 0x2F then a != b
          end
      write_gp(rd, v ? 1 : 0)
      @flag_zero = a == b
      @flag_sign = a < b
    end

    def step_b_float(op)
      rd, rs1, rs2 = decode_e
      case op
      when 0x30 then @fp[rd] = @fp[rs1] + @fp[rs2]
      when 0x31 then @fp[rd] = @fp[rs1] - @fp[rs2]
      when 0x32 then @fp[rd] = @fp[rs1] * @fp[rs2]
      when 0x33 then @fp[rd] = @fp[rs1] / @fp[rs2]
      when 0x34 then @fp[rd] = [@fp[rs1], @fp[rs2]].min
      when 0x35 then @fp[rd] = [@fp[rs1], @fp[rs2]].max
      when 0x36 then write_gp(rd, @fp[rs1].to_i)   # FTOI truncates toward zero
      when 0x37 then @fp[rd] = read_gp(rs1).to_f   # ITOF
      end
    end

    def step_b_branch(&cond)
      rd = fetch_u8
      imm = fetch_i16_be
      @pc += imm if cond.call(read_gp(rd))
    end

    # ── System A (legacy) ───────────────────────────────────────────
    # Mirrors flux-runtime _step() for the interpreter-verified subset.

    def step_a
      start_pc = @pc
      op = fetch_u8
      case op
      when 0x00 then nil                                        # NOP
      when 0x80 then halt!(0)                                   # HALT
      when 0x28 then                                            # RET
        if @gp[SP] >= @initial_sp
          halt!(0)
        else
          @pc = stack_pop
        end
      when 0x01 then rd, rs1 = fetch_u8, fetch_u8; write_gp(rd, read_gp(rs1))  # MOV
      when 0x02 then rd, rs1 = fetch_u8, fetch_u8               # LOAD
                 write_gp(rd, mem_read_i32(read_gp(rs1)))
      when 0x03 then rd, rs1 = fetch_u8, fetch_u8               # STORE
                 mem_write_i32(read_gp(rs1), read_gp(rd))
      when 0x08..0x0C, 0x2C then step_a_arith(op)               # IADD..IMOD, IREM
      when 0x0D then rd, rs1 = fetch_u8, fetch_u8               # INEG
                 v = -read_gp(rs1); write_gp(rd, v); set_flags(v)
      when 0x0E then r = fetch_u8; v = read_gp(r) + 1; write_gp(r, v); set_flags(v)  # INC
      when 0x0F then r = fetch_u8; v = read_gp(r) - 1; write_gp(r, v); set_flags(v)  # DEC
      when 0x20 then stack_push(read_gp(fetch_u8))              # PUSH
      when 0x21 then write_gp(fetch_u8, stack_pop)              # POP
      when 0x2B then r = fetch_u8; write_gp(r, fetch_i16_le)    # MOVI
      when 0x04 then fetch_u8; @pc += fetch_i16_le              # JMP (rs1 ignored)
      when 0x05 then rs = fetch_u8; off = fetch_i16_le; @pc += off if read_gp(rs).zero?      # JZ
      when 0x06 then rs = fetch_u8; off = fetch_i16_le; @pc += off unless read_gp(rs).zero?  # JNZ
      when 0x2E then fetch_u8; off = fetch_i16_le; @pc += off if @flag_zero                    # JE
      when 0x2F then fetch_u8; off = fetch_i16_le; @pc += off unless @flag_zero                # JNE
      when 0x36 then fetch_u8; off = fetch_i16_le; @pc += off if @flag_sign                    # JL
      when 0x37 then fetch_u8; off = fetch_i16_le; @pc += off unless @flag_sign                # JGE
      when 0x07 then fetch_u8; off = fetch_i16_le               # CALL (relative)
                 stack_push(@pc); @pc += off
      when 0x18 then                                            # ICMP [cond][rd][rs]
        cond = fetch_u8; rd = fetch_u8; rs = fetch_u8
        a = read_gp(rd); b = read_gp(rs)
        m = a & 0xFFFF_FFFF; n = b & 0xFFFF_FFFF
        v = case cond
            when 0 then a == b   when 1 then a != b
            when 2 then a < b    when 3 then a <= b
            when 4 then a > b    when 5 then a >= b
            when 6 then m < n    when 7 then m <= n
            when 8 then m > n    when 9 then m >= n
            else false
            end
        write_gp(rd, v ? 1 : 0)
        set_flags(v ? 1 : 0)
      when 0x19..0x1D then step_a_icmp_family(op)               # IEQ..IGE
      when 0x1E then rd, rs1 = fetch_u8, fetch_u8               # TEST
                 set_flags(read_gp(rd) & read_gp(rs1))
      else invalid!(op, start_pc)
      end
    end

    def step_a_arith(op)
      rd, rs1, rs2 = fetch_u8, fetch_u8, fetch_u8
      a = read_gp(rs1); b = read_gp(rs2)
      v = case op
          when 0x08 then a + b      # IADD
          when 0x09 then a - b      # ISUB
          when 0x0A then a * b      # IMUL
          when 0x0B then trunc_div(a, b)  # IDIV
          when 0x0C, 0x2C then trunc_mod(a, b) # IMOD / IREM
          end
      write_gp(rd, v)
      set_flags(v)
    end

    def step_a_icmp_family(op)
      rd, rs1 = fetch_u8, fetch_u8
      a = read_gp(rd); b = read_gp(rs1)
      v = case op
          when 0x19 then a == b  # IEQ
          when 0x1A then a < b   # ILT
          when 0x1B then a <= b  # ILE
          when 0x1C then a > b   # IGT
          when 0x1D then a >= b  # IGE
          end
      write_gp(rd, v ? 1 : 0)
      set_flags(v ? 1 : 0)
    end

    # ── :v3_legacy — flux-asm 0.1.0 reference VM, preserved ─────────

    def step_v3
      ins = @bytecode[@pc, 4]
      return halt!(1) unless ins&.length == 4

      opcode = ins[0]
      a = ins[1]
      b = ins[2]
      c = ins[3]

      case opcode
      # Arithmetic
      when 0x00 then @pc += 4  # NOP
      when 0x01 then @gp[a] = @gp[b] + @gp[c];  @pc += 4
      when 0x02 then @gp[a] = @gp[b] - @gp[c];  @pc += 4
      when 0x03 then @gp[a] = @gp[b] * @gp[c];  @pc += 4
      when 0x04 then @gp[a] = @gp[b] / @gp[c];  @pc += 4
      when 0x05 then @gp[a] = @gp[b] % @gp[c];  @pc += 4
      when 0x06 then @gp[a] = -@gp[b];           @pc += 4
      when 0x07 then @gp[a] = @gp[b].abs;         @pc += 4

      # Logical
      when 0x10 then @gp[a] = @gp[b] & @gp[c];  @pc += 4
      when 0x11 then @gp[a] = @gp[b] | @gp[c];  @pc += 4
      when 0x12 then @gp[a] = @gp[b] ^ @gp[c];  @pc += 4
      when 0x13 then @gp[a] = ~@gp[b];           @pc += 4
      when 0x14 then @gp[a] = @gp[b] << @gp[c]; @pc += 4
      when 0x15 then @gp[a] = @gp[b] >> @gp[c]; @pc += 4
      when 0x16 then @gp[a] = @gp[b] >> @gp[c]; @pc += 4  # SAR

      # Compare
      when 0x20 then @gp[a] = (@gp[b] <=> @gp[c]); @pc += 4
      when 0x21 then @gp[a] = (@gp[b] >  @gp[c] ? 1 : 0); @pc += 4
      when 0x22 then @gp[a] = (@gp[b] >= @gp[c] ? 1 : 0); @pc += 4
      when 0x23 then @gp[a] = (@gp[b] == @gp[c] ? 1 : 0); @pc += 4
      when 0x24 then @gp[a] = (@gp[b] != @gp[c] ? 1 : 0); @pc += 4
      when 0x25 then @pc = b * 4                             # Jmp
      when 0x26 then @pc = (@gp[b] != 0) ? (c * 4) : (@pc + 4)  # Jnz
      when 0x27 then @pc = (@gp[b] == 0) ? (c * 4) : (@pc + 4)  # Jz

      # Move
      when 0x30 then @gp[a] = @gp[b];           @pc += 4
      when 0x31 then @gp[a] = b;                @pc += 4
      when 0x32 then @fp[a] = Float(b);         @pc += 4

      # Memory
      when 0x40 then @gp[a] = @memory[@gp[b] + c] || 0; @pc += 4
      when 0x41 then @memory[@gp[b] + c] = @gp[a];      @pc += 4
      when 0x42 then @memory[@gp[a] = @gp[b]] = @gp[c]; @pc += 4

      # Control
      when 0x50 then @pc = b * 4  # CALL (simpler: direct PC jump)
      when 0x51 then halt!(0)     # RET
      when 0x52 then @pc += 4     # SYNC.fork (no-op in reference VM)
      when 0x53 then @pc += 4     # SYNC.yield (no-op)

      # I/O
      when 0x60 then @pc += 4  # IO.pulse (stub)
      when 0x61 then @gp[a] = 0; @pc += 4  # IO.poll (stub)
      when 0x62 then @pc += 4  # HANDSAKE (stub)

      else
        @pc += 4
      end
    end

    def halt!(code)
      @halted = true
      @exit_code = code
    end
  end
end
