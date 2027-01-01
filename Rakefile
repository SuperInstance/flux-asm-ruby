require "bundler/gem_tasks"
require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "lib"
  t.test_files = FileList["test_asm.rb"]
  t.warning = false
end

desc "Regenerate lib/flux-asm/opcodes.rb from the committed data/ dumps"
task :generate do
  sh "ruby scripts/generate_opcodes.rb"
end

desc "Run the Python conformance gate against flux-runtime (FLUXRT=path)"
task :conformance do
  fluxrt = ENV["FLUXRT"] || File.expand_path("../oracle/flux-runtime", __dir__)
  sh "python3 scripts/conformance_gate.py #{fluxrt}"
end

task default: :test
