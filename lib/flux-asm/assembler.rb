# frozen_string_literal: true

require_relative 'opcodes'

module Flux
  ##
  # Assembler: text FLUX assembly → binary bytecode.
  #
  # Profile-aware since 0.2.0:
  #
  #   Flux::Assembler.new                    # isa: :system_b — CANONICAL default
  #   Flux::Assembler.new(isa: :system_a)    # legacy flux-runtime System A
  #   Flux::Assembler.new(isa: :v3_legacy)   # the flux-asm 0.1.0 table
  #                                          # (NON-CANONICAL, fixed 4-byte words)
  #
  # :system_b and :system_a emit the variable-length encodings executed by
  # flux-runtime's Interpreter(isa="unified" | "system_a") — operand layouts
  # transcribed from the interpreter's own dispatch (see
  # scripts/generate_opcodes.rb for citations). :v3_legacy is preserved
  # byte-for-byte from flux-asm 0.1.0 and only executes on this gem's own
  # reference VM.
  #
  # @example canonical System B (default)
  #   asm = Flux::Assembler.new
  #   bytecode, errs = asm.assemble <<~ASM
  #     MOVI R1, 3
  #     MOVI R2, 4
  #     ADD  R3, R1, R2
  #     HALT
  #   ASM
  class Assembler
    attr_reader :errors, :isa

    # System B FormatType byte widths — flux-runtime src/flux/bytecode/formats.py
    B_WIDTHS = { 'A' => 1, 'B' => 2, 'C' => 2, 'D' => 3, 'E' => 4, 'F' => 4, 'G' => 5 }.freeze
    # System A widths verified against flux-runtime src/flux/vm/interpreter.py
    A_WIDTHS = { 'A' => 1, 'B' => 2, 'C' => 3, 'D' => 4, 'E' => 4,
                 'MOVI' => 4, 'ICMP' => 4, 'SETCC' => 3 }.freeze

    # System B Format-F ops whose imm16 is a relative byte offset from the
    # end of the instruction (interpreter: self.pc += imm16 after fetching).
    # LOOP: imm16 is subtracted (pc -= imm16) — a backward distance.
    # CALL: imm16 is absolute (pc = gp[rd] + imm16; keep rd = R0 = 0).

    def initialize(isa: Flux::DEFAULT_ISA)
      @isa = isa
      Flux.profile(isa) # raises ArgumentError on unknown profile
      @errors = []
      @labels = {}
    end

    ##
    # Assemble a program from source string.
    # Returns [bytecode, errors] — bytecode is "".b when errors is non-empty.
    def assemble(source)
      @errors = []
      @labels = {}
      @isa == :v3_legacy ? assemble_v3(source) : assemble_varlen(source)
    end

    private

    # ═══════════════════════════════════════════════════════════════
    # Variable-length profiles (:system_b canonical, :system_a legacy)
    # ═══════════════════════════════════════════════════════════════

    def assemble_varlen(source)
      frags = [] # { bytes: [...], fix: nil | {pos:, label:, mode:} }
      pos = 0

      source.lines.each_with_index do |raw, lineno|
        n = lineno + 1
        line = raw.strip
        next if line.empty? || line.start_with?('#')
        line = line.sub(/\s+;.*\z/, '').strip
        next if line.empty?
        if line =~ /\A([A-Za-z_]\w*):\z/
          @labels[Regexp.last_match(1)] = pos # byte offset
          next
        end
        tokens = line.gsub(/\s+/, ' ').split(' ')
        mnemonic = tokens[0]
        args = tokens[1..].map { |a| a.delete(',').strip }.reject(&:empty?)

        opcode = lookup_varlen(mnemonic)
        unless opcode
          @errors << "Line #{n}: unknown opcode #{mnemonic} in #{@isa} profile"
          next
        end
        entry = Flux.ops_for(@isa)[opcode]
        if entry[0].start_with?('RESERVED')
          @errors << "Line #{n}: #{entry[0]} (0x#{opcode.to_s(16).upcase}) is reserved and not encodable"
          next
        end
        fmt = entry[2]
        if fmt.nil?
          @errors << "Line #{n}: no verified encoding for #{entry[0]} in #{@isa} profile (table-only entry)"
          next
        end
        frag = encode_varlen(opcode, entry[0], fmt, args, n)
        next unless frag
        frags << frag
        pos += frag[:bytes].length
      end
      return [''.b, @errors] unless @errors.empty?

      fix_labels!(frags)
      return [''.b, @errors] unless @errors.empty?
      [frags.flat_map { |f| f[:bytes] }.pack('C*'), []]
    end

    def lookup_varlen(mnemonic)
      Flux.opcode_for(mnemonic, isa: @isa) || Flux.opcode_for(mnemonic.upcase, isa: @isa)
    end

    def fix_labels!(frags)
      offs = []
      acc = 0
      frags.each { |f| offs << acc; acc += f[:bytes].length }
      frags.each_with_index do |f, i|
        fix = f[:fix]
        next unless fix
        label_pc = @labels[fix[:label]]
        if label_pc.nil?
          @errors << "unknown label #{fix[:label].inspect}"
          next
        end
        insn_end = offs[i] + f[:bytes].length
        val = case fix[:mode]
              when :rel  then label_pc - insn_end          # pc += imm16
              when :back then insn_end - label_pc           # pc -= imm16 (LOOP)
              when :abs  then label_pc                      # pc = gp[rd] + imm16
              end
        if !val.between?(-32_768, 32_767) || (fix[:mode] == :abs && val.negative?)
          @errors << "label #{fix[:label].inspect}: offset #{val} out of signed imm16 range"
          next
        end
        write_i16(f[:bytes], fix[:pos], val)
      end
    end

    # imm16 is big-endian in System B (corrected 2026-08-21), little-endian
    # in System A — flux-runtime docs/RECONCILIATION.md.
    def write_i16(bytes, pos, val)
      v = val & 0xFFFF
      if @isa == :system_b
        bytes[pos] = (v >> 8) & 0xFF
        bytes[pos + 1] = v & 0xFF
      else
        bytes[pos] = v & 0xFF
        bytes[pos + 1] = (v >> 8) & 0xFF
      end
    end

    def encode_varlen(opcode, mnem, fmt, args, lineno)
      if @isa == :system_b
        encode_b(opcode, mnem, fmt, args, lineno)
      else
        encode_a(opcode, mnem, fmt, args, lineno)
      end
    end

    # System B formats (flux-runtime formats.py + interpreter ground truth):
    #   A [op]  B [op rd]  C [op imm8]  D [op rd imm8]  E [op rd rs1 rs2]
    #   F [op rd imm16-BE]  G [op rd rs1 imm16-BE]
    #   JZ/JNZ/JLT/JGT are Format F (not E) per docs/RECONCILIATION.md §4.1.
    def encode_b(opcode, mnem, fmt, args, lineno)
      bytes = [opcode]
      fix = nil
      case fmt
      when 'A'
        need(args, 0, mnem, lineno) or return nil
      when 'B'
        need(args, 1, mnem, lineno) or return nil
        bytes << reg_varlen(args[0], lineno)
      when 'C'
        need(args, 1, mnem, lineno) or return nil
        v = imm_varlen(args[0], lineno)
        return nil if v.nil?
        unless v.between?(-128, 255)
          err("Line #{lineno}: #{mnem} immediate #{v} out of imm8 range")
          return nil
        end
        bytes << (v & 0xFF)
      when 'D'
        need(args, 2, mnem, lineno) or return nil
        bytes << reg_varlen(args[0], lineno)
        v = imm_varlen(args[1], lineno)
        return nil if v.nil? || !v.between?(-128, 127) && err("Line #{lineno}: #{mnem} immediate #{v} out of signed imm8 range")
        bytes << (v & 0xFF)
      when 'E'
        unless args.length.between?(2, 3)
          err("Line #{lineno}: #{mnem} expects 2-3 args, got #{args.length}")
          return nil
        end
        bytes << reg_varlen(args[0], lineno) << reg_varlen(args[1], lineno)
        bytes << (args[2] ? reg_varlen(args[2], lineno) : 0)
      when 'F'
        # JMP's rd byte is fetched-and-ignored by the interpreter, so
        # "JMP target" is accepted (rd defaults to R0). JZ/JNZ/JLT/JGT test
        # rd; CALL/JAL/LOOP use it — those require both args.
        if mnem == 'JMP' && args.length == 1
          bytes << 0 << 0 << 0
          t = target_varlen(args[0], lineno)
        else
          need(args, 2, mnem, lineno) or return nil
          bytes << reg_varlen(args[0], lineno) << 0 << 0
          t = target_varlen(args[1], lineno)
        end
        return nil unless t
        if t.is_a?(Integer)
          unless t.between?(-32_768, 32_767)
            err("Line #{lineno}: #{mnem} offset #{t} out of imm16 range")
            return nil
          end
          write_i16(bytes, 2, t)
        else
          mode = if mnem == 'LOOP' then :back
                 elsif mnem == 'CALL' then :abs
                 else :rel
                 end
          fix = { pos: 2, label: t, mode: mode }
        end
      when 'G'
        need(args, 3, mnem, lineno) or return nil
        bytes << reg_varlen(args[0], lineno) << reg_varlen(args[1], lineno)
        v = imm_varlen(args[2], lineno)
        return nil if v.nil? || !v.between?(-32_768, 32_767) && err("Line #{lineno}: #{mnem} offset #{v} out of imm16 range")
        write_i16(bytes, 3, v)
      else
        err("Line #{lineno}: cannot encode #{mnem} format #{fmt}")
        return nil
      end
      { bytes: bytes, fix: fix }
    end

    # System A layouts (interpreter-verified; see scripts/generate_opcodes.rb):
    #   A [op]  B [op reg]  C [op rd rs1]  E [op rd rs1 rs2]
    #   D [op rs1 off-i16-LE] (offset relative to end of insn; rs1 ignored
    #     by JMP/JE/JNE/JL/JGE/JG/JLE/CALL, tested by JZ/JNZ)
    #   MOVI [op reg imm-i16-LE]  ICMP [op cond rd rs]  SETCC [op rd cond]
    def encode_a(opcode, mnem, fmt, args, lineno)
      bytes = [opcode]
      fix = nil
      case fmt
      when 'A'
        need(args, 0, mnem, lineno) or return nil
      when 'B'
        need(args, 1, mnem, lineno) or return nil
        bytes << reg_varlen(args[0], lineno)
      when 'C'
        need(args, 2, mnem, lineno) or return nil
        bytes << reg_varlen(args[0], lineno) << reg_varlen(args[1], lineno)
      when 'E'
        need(args, 3, mnem, lineno) or return nil
        bytes << reg_varlen(args[0], lineno) << reg_varlen(args[1], lineno) << reg_varlen(args[2], lineno)
      when 'MOVI'
        need(args, 2, mnem, lineno) or return nil
        bytes << reg_varlen(args[0], lineno)
        v = imm_varlen(args[1], lineno)
        return nil if v.nil? || !v.between?(-32_768, 32_767) && err("Line #{lineno}: #{mnem} immediate #{v} out of imm16 range")
        write_i16(bytes, 2, v)
      when 'D'
        # JZ/JNZ: "JZ Rs, target". JMP/JE/JNE/JL/JGE/JG/JLE/CALL: "JMP target"
        # or "JMP Rs, target" (Rs byte is written but ignored by the VM).
        if args.length >= 1 && args[0] =~ /\A[RrFf]\d+\z/
          bytes << reg_varlen(args[0], lineno)
          unless args.length == 2
            err("Line #{lineno}: #{mnem} expects a target after the register")
            return nil
          end
          t = target_varlen(args[1], lineno)
        else
          unless args.length == 1
            err("Line #{lineno}: #{mnem} expects 1-2 args, got #{args.length}")
            return nil
          end
          bytes << 0
          t = target_varlen(args[0], lineno)
        end
        return nil unless t
        bytes << 0 << 0
        if t.is_a?(Integer)
          unless t.between?(-32_768, 32_767)
            err("Line #{lineno}: #{mnem} offset #{t} out of imm16 range")
            return nil
          end
          write_i16(bytes, 2, t)
        else
          fix = { pos: 2, label: t, mode: :rel } # System A jumps are pc-relative
        end
      when 'ICMP'
        need(args, 3, mnem, lineno) or return nil
        cond = imm_varlen(args[0], lineno)
        return nil if cond.nil? || !cond.between?(0, 9) && err("Line #{lineno}: ICMP condition must be 0..9")
        bytes << cond << reg_varlen(args[1], lineno) << reg_varlen(args[2], lineno)
      when 'SETCC'
        need(args, 2, mnem, lineno) or return nil
        bytes << reg_varlen(args[0], lineno)
        cond = imm_varlen(args[1], lineno)
        return nil if cond.nil? || !cond.between?(0, 5) && err("Line #{lineno}: SETCC condition must be 0..5")
        bytes << cond
      else
        err("Line #{lineno}: cannot encode #{mnem} layout #{fmt}")
        return nil
      end
      { bytes: bytes, fix: fix }
    end

    def reg_varlen(tok, lineno)
      t = tok.to_s
      if t =~ /\A[RrFf](\d{1,3})\z/
        idx = Regexp.last_match(1).to_i
        return idx if idx <= 15
        err("Line #{lineno}: register index #{idx} out of range (R0-R15)")
        0
      else
        err("Line #{lineno}: invalid register #{t}")
        0
      end
    end

    def imm_varlen(tok, lineno)
      v = tok.to_s.strip
      if v =~ /\A-?0x[0-9A-Fa-f]+\z/
        v.to_i(16)
      elsif v =~ /\A-?\d+\z/
        v.to_i
      else
        err("Line #{lineno}: can't parse immediate #{v}")
        nil
      end
    end

    # Label (String) or numeric literal (Integer) for branch/target fields.
    def target_varlen(tok, lineno)
      v = tok.to_s.strip
      return imm_varlen(v, lineno) if v =~ /\A(-?0x[0-9A-Fa-f]+|-?\d+)\z/
      return v.sub(/\A\./, '') if v =~ /\A\.?[A-Za-z_]\w*\z/
      err("Line #{lineno}: can't parse branch target #{v.inspect}")
      nil
    end

    def need(args, count, mnem, lineno)
      return true if args.length == count
      err("Line #{lineno}: #{mnem} expects #{count} args, got #{args.length}")
      false
    end

    def err(msg)
      @errors << msg
      true
    end

    # ═══════════════════════════════════════════════════════════════
    # :v3_legacy — flux-asm 0.1.0 assembler, preserved byte-for-byte
    # (fixed 4-byte words; NON-CANONICAL table; runs only on this
    # gem's reference VM)
    # ═══════════════════════════════════════════════════════════════

    def assemble_v3(source)
      instructions = []

      source.lines.each_with_index do |line, lineno|
        next if line.strip.empty? || line.strip.start_with?('#')
        lineno_base = lineno + 1

        line = line.strip.sub(/\s+;.*/, '')  # strip comments
        if line =~ /\A[A-Za-z_][\w.]*:\z/
          @labels[line[0..-2]] = instructions.length
          next
        end
        tokens = line.gsub(/\s+/, ' ').split(' ')
        mnemonic = tokens[0]
        args = tokens[1..].map { |a| a.tr(',', '').strip }.compact
        opcode = Flux.opcode_for(mnemonic, isa: :v3_legacy)
        unless opcode
          @errors << "Line #{lineno_base}: unknown opcode #{mnemonic}"
          next
        end

        enc = encode_v3(opcode, args, lineno_base)
        if enc
          instructions << enc
        else
          @errors << "Line #{lineno_base}: can't encode #{mnemonic} with args #{args.inspect}"
        end
      end

      return [''.b, @errors] unless @errors.empty?

      # Second pass: resolve label references in branch/CALL slots
      fix_branches_v3!(instructions)
      return [''.b, @errors] unless @errors.empty?

      bytecode = instructions.map { |ins| ins.pack('C*') }.join
      [bytecode, []]
    end

    def encode_v3(opcode, args, lineno)
      fmt = Flux.ops_for(:v3_legacy)[opcode][2]
      ins = [opcode]

      case fmt
      when 'RRR'
        raise_if_wrong_count(args, 3, lineno)
        3.times { |i| ins << parse_reg(args[i], lineno) }
      when 'RR'
        raise_if_wrong_count(args, 2, lineno)
        ins << parse_reg(args[0], lineno)
        ins << parse_reg(args[1], lineno)
        ins << 0
      when 'R'
        ins << parse_reg(args[0], lineno)
        ins << 0
        ins << 0
      when 'RI'
        raise_if_wrong_count(args, 2, lineno)
        ins << parse_reg(args[0], lineno)
        ins << parse_imm(args[1], lineno)
        ins << 0
      when 'RFI'
        ins << parse_reg(args[0], lineno)
        ins << parse_imm(args[1], lineno)
        ins << 0
      when 'RRA'
        raise_if_wrong_count(args, 3, lineno)
        ins << parse_reg(args[0], lineno)
        ins << parse_reg(args[1], lineno)
        ins << parse_imm(args[2], lineno)
      when 'BR'   # Jmp: VM jumps to ins[2] * 4
        ins << 0
        ins << parse_target(args[0], lineno)
        ins << 0
      when 'BRR'  # Jnz/Jz: VM tests ins[2], jumps to ins[3] * 4
        raise_if_wrong_count(args, 2, lineno)
        ins << 0
        ins << parse_reg(args[0], lineno)
        ins << parse_target(args[1], lineno)
      when 'CALL'  # VM jumps to ins[2] * 4
        ins << 0
        ins << parse_target(args[0], lineno)
        ins << 0
      when '.'  # no args
        ins << 0
        ins << 0
        ins << 0
      else
        raise "Unknown format #{fmt}"
      end

      ins
    end

    def raise_if_wrong_count(args, expected, lineno)
      return if args.length == expected
      @errors << "Line #{lineno}: expected #{expected} args, got #{args.length}"
    end

    def parse_reg(r, lineno)
      r = r.to_s.upcase
      case r
      when /\A(R\d{1,2}|A[0-3]|R[0-3]|S[0-5]|RP|PM)\z/
        $1[0] == 'R' ? $1[1..].to_i : register_index($1)
      else
        @errors << "Line #{lineno}: invalid register #{r}"
        0
      end
    end

    REGISTER_MAP = {
      'A0' => 0, 'A1' => 1, 'A2' => 2, 'A3' => 3,
      'R0' => 4, 'R1' => 5, 'R2' => 6, 'R3' => 7,
      'S0' => 8, 'S1' => 9, 'S2' => 10, 'S3' => 11,
      'S4' => 12, 'S5' => 13, 'RP' => 14, 'PM' => 15
    }.freeze

    def register_index(name)
      REGISTER_MAP.fetch(name) { raise ArgumentError, "Unknown register #{name}" }
    end

    def parse_imm(val, lineno)
      val = val.to_s.strip
      if val.start_with?('0x')
        val.to_i(16)
      elsif val =~ /\A-?\d+\z/
        val.to_i
      else
        @errors << "Line #{lineno}: can't parse immediate #{val}"
        0
      end
    end

    # Operand for a branch/slot field: a word count or a label name
    # (resolved in the second pass). Returns the label String unchanged.
    def parse_target(val, lineno)
      val = val.to_s.strip
      return parse_imm(val, lineno) if val =~ /\A(0x[0-9A-Fa-f]+|\d+)\z/
      return val.sub(/\A\./, '') if val =~ /\A\.?[A-Za-z_][\w]*\z/
      @errors << "Line #{lineno}: can't parse branch target #{val.inspect}"
      0
    end

    def fix_branches_v3!(instructions)
      instructions.each do |ins|
        case ins[0]
        when 0x25, 0x50 then slot = 2   # Jmp / CALL: target in ins[2]
        when 0x26, 0x27 then slot = 3   # Jnz / Jz: target in ins[3]
        else next
        end
        next unless ins[slot].is_a?(String)
        target_pc = @labels[ins[slot]]
        if target_pc.nil?
          @errors << "unknown label #{ins[slot].inspect}"
        else
          ins[slot] = target_pc
        end
      end
    end
  end
end
