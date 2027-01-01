# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

class CLITest < Minitest::Test
  PROJECT = File.expand_path("../examples_project", __dir__)

  # capture_subprocess_io: the CLI writes diagnostics via the STDERR
  # constant, which capture_io ($stderr) does not intercept.
  def run_cli(argv)
    @code = nil
    out, err = capture_subprocess_io { @code = Crystalize::CLI.run(argv) }
    [@code, out, err]
  end

  def test_dry_run_good_file
    dir = Dir.mktmpdir("crystalize-dry")
    path = File.join(dir, "good.rb")
    File.write(path, "puts 1\n")

    code, out, = run_cli(["--is-convertible", path])
    assert_equal 0, code
    assert_includes out, "convertible"
    refute File.exist?(File.join(dir, "good.cr")), "dry run must not write output"
  end

  def test_dry_run_bad_file
    dir = Dir.mktmpdir("crystalize-dry")
    path = File.join(dir, "bad.rb")
    File.write(path, "def method_missing(n)\n  1\nend\n")

    code, out, = run_cli(["--is-convertible", path])
    assert_equal 1, code
    assert_includes out, "NOT convertible"
    refute File.exist?(File.join(dir, "bad.cr"))
  end

  def test_dry_run_project_tree_report
    code, out, = run_cli(["--is-convertible", PROJECT])
    assert_equal 0, code
    assert_includes out, "#{File.basename(PROJECT)}/"
    assert_includes out, "app.rb"
    assert_includes out, "lib/"
    assert_includes out, "✓"
    assert_includes out, "all"
    refute_includes out, "✗"
  end

  def test_dry_run_project_marks_refused_files
    dir = Dir.mktmpdir("crystalize-dry-project")
    File.write(File.join(dir, "bad.rb"), "def method_missing(n)\n  1\nend\n")
    File.write(File.join(dir, "good.rb"), "puts 1\n")

    code, out, = run_cli(["--is-convertible", dir])
    assert_equal 1, code
    assert_includes out, "✗"
    assert_includes out, "bad.rb"
    assert_includes out, "✓"
    assert_includes out, "good.rb"
  end

  def test_dry_run_refuses_keyword_splat
    dir = Dir.mktmpdir("crystalize-dry")
    path = File.join(dir, "kwsplat.rb")
    File.write(path, "def run(**opts)\n  inner(**opts)\nend\n")

    code, out, = run_cli(["--is-convertible", path])
    assert_equal 1, code
    # The refusal moved from the analyzer to the kwargs-forwarding
    # classification: an unresolvable target is refused by name.
    assert_includes out, "cannot forward **opts"
    assert_includes out, "inner"
  end

  def test_dry_run_refuses_modifier_if_in_interpolation
    dir = Dir.mktmpdir("crystalize-dry")
    path = File.join(dir, "interp.rb")
    File.write(path, "n = 2\nputs \"\#{n} step\#{'s' unless n == 1}\"\n")

    code, out, = run_cli(["--is-convertible", path])
    assert_equal 1, code
    assert_includes out, "modifier if/unless"
  end

  def test_dry_run_needs_a_path
    code, _, err = run_cli(["--is-convertible"])
    assert_equal 2, code
    assert_includes err, "Usage"
  end

  def test_dry_run_missing_file
    code, _, err = run_cli(["--is-convertible", "/nonexistent/nope.rb"])
    assert_equal 2, code
    assert_includes err, "no such file"
  end
end