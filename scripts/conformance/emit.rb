#!/usr/bin/env ruby
# frozen_string_literal: true

# Conformance emitter — the Ruby side of scripts/conformance_gate.py.
#
# Reads a JSON request on stdin, writes a JSON response on stdout.
# This file is part of the conformance gate; it is NOT packaged in the gem.
#
# Request (mode "run"):
#   {"mode":"run","isa":"system_b","programs":[{"name":"p1","source":"..."}]}
# Response per program:
#   {"hex":"180...","assemble_errors":[],"gp":[...16],"fp":[...32],
#    "halted":true,"exit_code":0,"flag_zero":false,"flag_sign":false,
#    "vm_error":null}
#
# Request (mode "names"):
#   {"mode":"names","isa":"system_b","streams":[{"id":"0x20","hex":"20030102"}]}
# Response per stream:
#   {"id":"0x20","names":["ADD",...]}   # first token of each disassembly line

require 'json'
require 'flux-asm'

req = JSON.parse($stdin.read)
mode = req.fetch('mode')
isa = req.fetch('isa', 'system_b').to_sym
out = { 'mode' => mode, 'isa' => isa.to_s }

case mode
when 'run'
  out['programs'] = {}
  req.fetch('programs').each do |prog|
    res = { 'name' => prog['name'] }
    bc, errors = Flux::Assembler.new(isa: isa).assemble(prog['source'])
    res['assemble_errors'] = errors
    res['hex'] = bc.unpack1('H*')
    if errors.empty?
      vm = Flux::VM.new(isa: isa).load(bc)
      begin
        vm.run
        res['vm_error'] = nil
      rescue Flux::VMError => e
        res['vm_error'] = e.message
      end
      res['gp'] = vm.gp
      res['fp'] = vm.fp
      res['halted'] = vm.halted?
      res['exit_code'] = vm.exit_code
      res['flag_zero'] = vm.flag_zero
      res['flag_sign'] = vm.flag_sign
      res['pc'] = vm.pc
    end
    out['programs'][prog['name']] = res
  end
when 'names'
  out['streams'] = {}
  req.fetch('streams').each do |s|
    bytes = [s.fetch('hex')].pack('H*')
    text = Flux::Disassembler.new(isa: isa).disassemble(bytes)
    out['streams'][s['id']] = text.lines.map { |l| l.strip.split(' ').first }
  end
else
  abort "unknown mode #{mode}"
end

puts JSON.generate(out)
