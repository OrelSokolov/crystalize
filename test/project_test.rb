# frozen_string_literal: true

require_relative "test_helper"

class ProjectTest < Minitest::Test
  PROJECT = File.expand_path("../examples_project", __dir__)

  def self.convert_once
    @out_dir ||= File.join(Dir.mktmpdir("crystalize-project"), "out")
    @stats ||= Crystalize::ProjectConverter.convert_project(PROJECT, @out_dir)
  end

  def out_dir
    self.class.convert_once
    self.class.instance_variable_get(:@out_dir)
  end

  def stats
    self.class.convert_once
    self.class.instance_variable_get(:@stats)
  end

  def test_all_files_written
    assert stats.success?
    assert_includes stats.written, "app.rb"
    assert_includes stats.written, "lib/shapes.rb"
    assert_includes stats.written, "lib/stats.rb"
    assert_includes stats.written, "lib/textutil.rb"
  end

  def test_requires_rewritten_relative
    app = File.read(File.join(out_dir, "app.cr"))
    assert_includes app, %(require "./lib/shapes")
    assert_includes app, %(require "./lib/stats")
    assert_includes app, %(require "./lib/textutil")
  end

  def test_cross_file_inference_typed_initialize
    shapes = File.read(File.join(out_dir, "lib", "shapes.cr"))
    assert_includes shapes, "def initialize(side : Int32 | Int64)"
    assert_includes shapes, "def initialize(radius : Int32 | Int64)"
  end

  def test_cross_file_inference_makes_integer_division
    stats_cr = File.read(File.join(out_dir, "lib", "stats.cr"))
    assert_includes stats_cr, "values.sum // values.size"
    assert_includes stats_cr, ") // 2"
  end

  def test_typed_hash_default_crosses_files
    stats_cr = File.read(File.join(out_dir, "lib", "stats.cr"))
    assert_includes stats_cr, "Hash(String, Int64).new(0)"
  end

  def test_shard_yml_written_and_ruby_required
    assert File.exist?(File.join(out_dir, "shard.yml"))
    shard = File.read(File.join(out_dir, "shard.yml"))
    assert_includes shard, "ruby_cr"
    app = File.read(File.join(out_dir, "app.cr"))
    assert_includes app, %(require "ruby")
  end

  def test_refused_project_still_reports
    dir = Dir.mktmpdir("crystalize-refused")
    File.write(File.join(dir, "bad.rb"), "def method_missing(n)\n  1\nend\n")
    File.write(File.join(dir, "good.rb"), "puts 1\n")
    out = File.join(dir, "out")
    s = Crystalize::ProjectConverter.convert_project(dir, out)
    refute s.success?
    assert_includes s.refused, "bad.rb"
    assert_includes s.written, "good.rb"
    assert File.exist?(File.join(out, "good.cr"))
  end
end
