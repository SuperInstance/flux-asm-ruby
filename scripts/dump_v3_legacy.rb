#!/usr/bin/env ruby
# frozen_string_literal: true

# Deterministic dump of the flux-asm 0.1.0 "FLUX ISA v3.0" opcode table.
#
# This table is NON-CANONICAL: it matches neither flux-runtime System A
# (opcodes.py) nor System B (isa_unified.py build_unified_isa()). It is
# retained verbatim as the :v3_legacy profile so artifacts assembled with
# flux-asm 0.1.0 remain loadable/disassemblable. Bytes from this table only
# execute (with 0.1.0 semantics) on this gem's own reference VM.
#
# Source of truth: git object of lib/flux-asm/opcodes.rb at the published
# 0.1.0 commit. Pinned commit below; no timestamps, sorted keys => two
# consecutive runs are byte-identical.
#
# Usage (from the repo root):  ruby scripts/dump_v3_legacy.rb > data/v3_legacy.json

require 'json'

PINNED_COMMIT = '93e6c8b' # merge commit of PR #1; the tree the 0.1.0 gem was built from
SRC_FILE = 'lib/flux-asm/opcodes.rb'

src = `git show #{PINNED_COMMIT}:#{SRC_FILE}`
abort "git show failed for #{PINNED_COMMIT}:#{SRC_FILE}" unless $?.success? && !src.empty?
blob = `git rev-parse #{PINNED_COMMIT}:#{SRC_FILE}`.strip
abort 'git rev-parse failed' unless $?.success?
commit = `git rev-parse #{PINNED_COMMIT}`.strip
url = `git config --get remote.origin.url`.strip

sandbox = Module.new
sandbox.module_eval(src, SRC_FILE, 1)
table = sandbox::Flux::OPCODES

ops = table.map do |code, (mnemonic, category, format)|
  { 'code' => code, 'mnemonic' => mnemonic, 'category' => category, 'format' => format }
end.sort_by { |o| o['code'] }

out = {
  'profile' => 'v3_legacy',
  'canonical' => false,
  'status' => 'NON-CANONICAL third dialect shipped as flux-asm 0.1.0 ("FLUX ISA v3.0"). ' \
              'Matches neither flux-runtime System A nor canonical System B. Bytes only ' \
              'execute on this gem\'s own reference VM; kept for continuity with flux-asm ' \
              '0.1.0 artifacts.',
  'provenance' => {
    'repo' => url,
    'commit' => commit,
    'file' => SRC_FILE,
    'file_blob_sha1' => blob,
    'symbol' => 'Flux::OPCODES (flux-asm 0.1.0)'
  },
  'entry_count' => ops.length,
  'ops' => ops
}
puts JSON.pretty_generate(out.sort.to_h)
