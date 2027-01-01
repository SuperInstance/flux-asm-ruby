Gem::Specification.new do |s|
  s.name = 'flux-asm'
  s.version = '0.2.0'
  s.summary = 'FLUX bytecode assembler, disassembler, and reference VM with canonical System B, legacy System A, and 0.1.0 v3_legacy ISA profiles'
  s.description = <<~DESC
    Assembler, disassembler, and reference VM for FLUX bytecode in pure Ruby.

    Since 0.2.0 the default ISA profile is :system_b — the CANONICAL unified
    table executed by flux-runtime's Interpreter(isa="unified"), per
    flux-runtime docs/RECONCILIATION.md (PR #28, COMPLETE: "System B (unified)
    is now the default; System A preserved"). Legacy :system_a and the
    non-canonical :v3_legacy tables ship as profiles.

    CORRECTION: 0.1.0 claimed "FLUX ISA v3.0" but shipped a third dialect
    matching neither canonical System B nor legacy System A; its bytes only
    execute on this gem's own reference VM. 0.1.0 artifacts remain loadable
    via the :v3_legacy profile. See the CORRECTION section in the README.
  DESC
  s.authors = ['SuperInstance']
  s.email = 'engineering@superinstance.dev'
  s.license = 'MIT'
  s.homepage = 'https://github.com/SuperInstance/flux-asm-ruby'
  s.files = Dir['lib/**/*.rb'] + Dir['exe/*'] + ['README.md', 'CHANGELOG.md', 'LICENSE']
  s.executables = ['flux-asm']
  s.bindir = 'exe'
  s.required_ruby_version = '>= 3.0'
end
