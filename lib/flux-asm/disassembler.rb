# frozen_string_literal: true

require_relative 'opcodes'
require_relative 'assembler'

module Flux
  ##
  # Disassembler: binary FLUX bytecode → text assembly.
  #
  # Profile-aware since 0.2.0. The profile MUST match the ISA the bytes were
  # assembled for — the same byte stream decodes differently under each
  # table (that divergence is exactly what flux-asm 0.2.0 corrects; see the
  # README CORRECTION section).
  #
  #   Flux::Disassembler.new                     # isa: :system_b (canonical)
  #   Flux::Disassembler.new(isa: :system_a)     # legacy
  #   Flux::Disassembler.new(isa: :v3_legacy)    # flux-asm 0.1.0 bytes
  #
  # :system_b / :system_a are variable-length ISAs. Bytes whose opcode is
  # unknown, reserved, or has no verified width in this gem are emitted as
  # "DB 0xNN" and the stream advances one byte (alignment cannot be proven
  # for unverified entries). Round-trip property: for streams assembled by
  # this gem, disassemble → assemble yields identical bytes.
  class Disassembler
    def initialize(isa: Flux::DEFAULT_ISA)
      @isa = isa
      Flux.profile(isa)
    end

    attr_reader :isa

    def disassemble(bytecode)
      return disassemble_v3(bytecode) if @isa == :v3_legacy

      widths = @isa == :system_b ? Assembler::B_WIDTHS : Assembler::A_WIDTHS
      ops = Flux.ops_for(@isa)
      lines = []
      bytes = bytecode.bytes
      i = 0
      while i < bytes.length
        op = bytes[i]
        entry = ops[op]
        fmt = entry && entry[2]
        w = fmt && widths[fmt]
        if entry.nil? || w.nil? || entry[0].start_with?('RESERVED') || i + w > bytes.length
          lines << format('DB  0x%02X', op)
          i += 1
          next
        end
        lines << render(bytes, i, entry[0], fmt)
        i += w
      end
      lines.join("\n")
    end

    private

    def render(bytes, i, mnem, fmt)
      head = mnem.ljust(9)
      body =
        if @isa == :system_b
          render_b(bytes, i, fmt)
        else
          render_a(bytes, i, fmt)
        end
      body.empty? ? head.rstrip : "#{head} #{body}"
    end

    # System B operand rendering (imm16 big-endian, signed).
    def render_b(bytes, i, fmt)
      case fmt
      when 'A' then ''
      when 'B' then "R#{bytes[i + 1]}"
      when 'C' then bytes[i + 1].to_s
      when 'D' then "R#{bytes[i + 1]}, #{i8(bytes[i + 2])}"
      when 'E' then "R#{bytes[i + 1]}, R#{bytes[i + 2]}, R#{bytes[i + 3]}"
      when 'F' then "R#{bytes[i + 1]}, #{i16be(bytes, i + 2)}"
      when 'G' then "R#{bytes[i + 1]}, R#{bytes[i + 2]}, #{i16be(bytes, i + 3)}"
      else ''
      end
    end

    # System A operand rendering (imm16 little-endian, signed).
    def render_a(bytes, i, fmt)
      case fmt
      when 'A' then ''
      when 'B' then "R#{bytes[i + 1]}"
      when 'C' then "R#{bytes[i + 1]}, R#{bytes[i + 2]}"
      when 'E' then "R#{bytes[i + 1]}, R#{bytes[i + 2]}, R#{bytes[i + 3]}"
      when 'MOVI' then "R#{bytes[i + 1]}, #{i16le(bytes, i + 2)}"
      when 'D' then "R#{bytes[i + 1]}, #{i16le(bytes, i + 2)}"
      when 'ICMP' then "#{bytes[i + 1]}, R#{bytes[i + 2]}, R#{bytes[i + 3]}"
      when 'SETCC' then "R#{bytes[i + 1]}, #{bytes[i + 2]}"
      else ''
      end
    end

    def i8(b)
      b < 128 ? b : b - 256
    end

    def i16be(bytes, pos)
      v = (bytes[pos] << 8) | bytes[pos + 1]
      v < 0x8000 ? v : v - 0x10000
    end

    def i16le(bytes, pos)
      v = bytes[pos] | (bytes[pos + 1] << 8)
      v < 0x8000 ? v : v - 0x10000
    end

    # :v3_legacy — flux-asm 0.1.0 disassembler, preserved byte-for-byte
    # (fixed 4-byte words).
    def disassemble_v3(bytecode)
      lines = []
      bytecode.bytes.each_slice(4) do |ins|
        opcode = ins[0]
        meta = Flux.ops_for(:v3_legacy)[opcode]
        unless meta
          lines << "DB  0x#{opcode.to_s(16).upcase}"
          next
        end
        mnemonic = meta[0]
        fmt = meta[2]
        parts = [mnemonic.ljust(12)]

        case fmt
        when 'RRR'
          parts << "R#{ins[1]}, R#{ins[2]}, R#{ins[3]}"
        when 'RR'
          parts << "R#{ins[1]}, R#{ins[2]}"
        when 'R'
          parts << "R#{ins[1]}"
        when 'RI'
          parts << "R#{ins[1]}, #{ins[2]}"
        when 'RFI'
          parts << "R#{ins[1]}, #{ins[2]}"
        when 'RRA'
          parts << "R#{ins[1]}, R#{ins[2]}, #{ins[3]}"
        when 'BR'   # target lives in ins[2] (0.1.0 printed the ins[1] pad slot;
          parts << ins[2].to_s # fixed in 0.2.0 so output round-trips)
        when 'BRR'  # test-reg ins[2], target ins[3]
          parts << "R#{ins[2]}, #{ins[3]}"
        when 'CALL' # target lives in ins[2]
          parts << "0x#{ins[2].to_s(16).upcase}"
        end

        lines << parts.join(' ')
      end
      lines.join("\n")
    end
  end
end
