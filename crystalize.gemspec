# frozen_string_literal: true

require_relative "lib/crystalize/version"

Gem::Specification.new do |spec|
  spec.name = "crystalize"
  spec.version = Crystalize::VERSION
  spec.authors = ["Oleg Orlov"]
  spec.email = ["orelcokolov@gmail.com"]

  spec.summary = "Ruby to Crystal source-to-source converter"
  spec.description = "Converts Ruby source files into equivalent Crystal source, working from the Ruby AST."
  spec.homepage = "https://github.com/OrelSokolov/crystalize"
  spec.license = "MIT"

  spec.files = Dir["lib/**/*.rb"] + ["bin/crystalize", "README.md"]
  spec.bindir = "bin"
  spec.executables = ["crystalize"]
  spec.require_paths = ["lib"]
  spec.required_ruby_version = ">= 2.6"

  # parser 3.2.2.0: the newest release without the racc runtime dependency
  # (racc needs a native build that fails on system Ruby 2.6 + new Xcode SDK).
  spec.add_dependency "parser", "= 3.2.2.0"

  spec.add_development_dependency "minitest", "~> 5.11"
  spec.add_development_dependency "rake", "~> 12.0"
end
