# frozen_string_literal: true

require_relative "crystalize/version"

begin
  require "parser/current"
rescue LoadError => e
  raise LoadError, "crystalize needs the 'parser' gem (bundle install): #{e.message}"
end

require_relative "crystalize/analyzer"
require_relative "crystalize/inference"
require_relative "crystalize/emitter"
require_relative "crystalize/converter"
require_relative "crystalize/project_converter"
require_relative "crystalize/cli"
