# frozen_string_literal: true

require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs = %w[lib test]
  t.test_files = FileList["test/**/*_test.rb"]
end

desc "Convert every example in examples/ and verify Crystal output"
task :ladder do
  sh "bundle exec ruby bin/test-ladder"
end

desc "Convert examples_project/ as a whole and verify Crystal output"
task :project do
  sh "bundle exec ruby bin/test-project"
end

task default: :test
