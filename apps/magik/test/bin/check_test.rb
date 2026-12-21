# frozen_string_literal: true

require_relative "../test_helper"

require "json"
require "open3"
require "rbconfig"
require "tmpdir"

# The gate's contract, pinned from OUTSIDE bin/check.
#
# bin/check is the script CI runs (one step per job) and the script a
# contributor runs (the whole list), so a step name ci.yml invokes and a step
# the gate lacks is a job that silently checks nothing — the exact drift
# ci.yml's header promises cannot happen (`.github/workflows/ci.yml` lines
# 17-20). These tests read the script the way both audiences invoke it, as a
# subprocess, and read the workflow the way only a test can: mechanically.
#
# The third test runs the `install` step for real — it builds the gem, installs
# it into an empty temp GEM_HOME and runs the installed binary — which is why
# it takes seconds where the rest of this suite takes milliseconds.
class BinCheckGateTest < Minitest::Test
  ROOT = File.expand_path("../../../..", __dir__)
  CHECK = File.join(ROOT, "bin", "check")
  CI = File.join(ROOT, ".github", "workflows", "ci.yml")

  # The ordered steps the gate must print. Renaming one or moving one is a
  # change to this contract, not a free move: ci.yml names steps in its `run:`
  # lines, and the parity test below is what holds the two sides together.
  EXPECTED_STEPS = %w[rubocop test yard build install cli docs checks public-tree].freeze

  def test_list_prints_the_gate_steps_in_contract_order
    assert_path CHECK, "the gate script itself"

    out, err, status = run_check("--list")

    assert_predicate status, :success?, "bin/check --list exited #{status.exitstatus}\n#{err}"
    assert_equal EXPECTED_STEPS, out.lines.map(&:strip).reject(&:empty?)
  end

  def test_every_step_ci_invokes_is_a_step_the_gate_defines
    assert_path CI, "the workflow the parity guard reads"

    ci = File.read(CI)
    invoked = ci.lines.select { |line| line.include?("bin/check --only") }
                .flat_map { |line| line.scan(/--only\s+([\w-]+)/) }
                .map(&:first).uniq.sort

    refute_empty invoked,
                 "no `bin/check --only <step>` found in ci.yml — the parity regex went stale " \
                 "and this test can no longer see what CI runs"

    listed = run_check("--list").first.lines.map(&:strip).reject(&:empty?)
    unknown = invoked - listed

    assert_empty unknown,
                 "ci.yml invokes bin/check --only #{unknown.join(", ")}, which bin/check --list " \
                 "does not define (it prints: #{listed.join(" ")})"
  end

  def test_install_step_installs_the_built_gem_into_an_empty_gem_home_and_runs_it
    out, err, status = run_check("--only", "install", "--json")

    assert_predicate status, :success?,
                     "bin/check --only install exited #{status.exitstatus}\n#{err}#{out}"
    data = JSON.parse(out)

    assert data["ok"], "the install step did not pass: #{data["first_failure"].inspect}"
    assert_equal %w[install], data["selected"]
    assert_equal 1, data["steps"].size, "expected exactly one step to run"
    assert_equal "install", data["steps"].first["name"]
    assert_equal "pass", data["steps"].first["status"]
  end

  def test_install_step_fails_legibly_when_it_cannot_even_read_the_version
    # The test above pins that `install` PASSES; this one pins that it FAILS
    # the way the gate promises to fail. The step's refusal branches
    # (bin/check 267-378) are contracts like any other, and a branch that can
    # stop firing unnoticed is untested code. An empty PATH makes the FIRST
    # one fire deterministically: the version read (`ruby -Ilib -e ...`,
    # bin/check 278) cannot resolve `ruby` at all, `sh` rescues the
    # Errno::ENOENT (bin/check 78-80), and the step must report
    # version_unreadable — before any gem is built or installed, so this case
    # stays fast and writes nothing. Deleting that branch changes the reason
    # this asserts (the run would fall through to gem_build_failed), which is
    # exactly the drift this test exists to catch.
    #
    # The bundler variables are unset because this suite normally runs under
    # `bundle exec rake test`, and the child inherits that boot: RUBYOPT and
    # BUNDLER_SETUP make the child ruby re-evaluate magik.gemspec before
    # bin/check runs a single line (Gemfile `gemspec` -> magik.gemspec's
    # `git ls-files`), which with an empty PATH dies outside bin/check with
    # Bundler::GemspecError and an empty stdout — a boot failure, not the
    # legible verdict this test pins. Unsetting them (nil = unset, under
    # Process.spawn env semantics) boots the child on plain RubyGems — the
    # same scoping bin/check's install step applies to its own gem
    # subprocesses (bin/check 314-318).
    child_env = {
      "PATH" => "",
      "RUBYOPT" => nil, "BUNDLER_SETUP" => nil, "BUNDLE_GEMFILE" => nil,
      "BUNDLE_BIN_PATH" => nil, "BUNDLER_VERSION" => nil
    }
    out, err, status =
      Open3.capture3(child_env, RbConfig.ruby, CHECK, "--only", "install", "--json")

    refute_predicate status, :success?,
                     "an install step that cannot read the version must fail the gate " \
                     "(exit #{status.exitstatus})\n#{err}#{out}"
    assert_equal 1, status.exitstatus,
                 "a failing gate exits EXIT_FAILED (1), got #{status.exitstatus}"
    data = JSON.parse(out)

    refute data["ok"],
           "the install step failed, so the gate cannot report ok: #{data["first_failure"].inspect}"
    assert_equal %w[install], data["selected"]
    assert_equal 1, data["steps"].size, "expected exactly one step to run"
    step = data["steps"].first

    assert_equal "install", step["name"]
    assert_equal "fail", step["status"]
    assert_equal "version_unreadable", step["reason"],
                 "with `ruby` unresolvable, the version read is the failure the step must name"
    assert_includes step["got"], "Errno::ENOENT",
                    "the excerpt must carry the cause: the version read never ran"
    refute_nil step["fix"], "a failing step without a fix: line is an incomplete step (bin/check 21)"
  end

  # The real-gem test above cannot tell whether the step's verdicts fire: a body that returned
  # pass right after the version read would satisfy it. These run the whole body against a stub
  # `gem` on PATH, so the install is observed and the installed binary's output is controlled.
  def test_install_step_installs_the_built_artifact_into_the_empty_gem_home
    step, log = run_install_with_stub(valid_version_json)

    assert_equal "pass", step["status"], step.inspect
    build, install = log.lines.map(&:strip)

    assert_match(/\Abuild .*magik-#{Regexp.escape(Magik::VERSION)}\.gem\z/o, build)
    artifact = build.split.last

    assert_match(/\Ainstall home=.*magik-gem-home.* target=#{Regexp.escape(artifact)}\z/, install)
  end

  def test_install_step_parses_only_stdout_when_the_binary_warns_on_stderr
    step, = run_install_with_stub(valid_version_json, stderr: "warning: a healthy binary may warn")

    assert_equal "pass", step["status"], step.inspect
  end

  # The docs step scans test fixtures too (they are Markdown under the checkout
  # root, not packaged pages), so a fixture is the smallest real input that
  # exercises the fragment rule through the same subprocess CI invokes.
  def test_docs_step_resolves_fragments_against_the_target_headings
    with_docs_fixture("[layout](../../wiki/Project-Layout.md#when-to-move)") do |step, out, err|
      assert_docs_step_passed(step, err, out)
    end

    with_docs_fixture("[layout](../../wiki/Project-Layout.md#definitely-missing-heading)") do |step, out, err|
      refute_docs_step_passed(step, err, out)
      assert_equal "broken_markdown_links", step["reason"], step.inspect
      assert_includes step["got"], "apps/magik/test/fixtures/docs_fragment.md"
      assert_includes step["got"], "definitely-missing-heading"
      assert_includes step["got"], "../../wiki/Project-Layout.md#definitely-missing-heading"
    end
  end

  def test_docs_step_accepts_linked_heading_after_indented_code
    target = "    ```\n## [Setup](Project-Layout.md)\n```\n# Hidden\n    ```\n# Still hidden\n```\n"

    with_docs_fixture("[setup](../../wiki/Project-Layout.md#setup)", target: target) do |step, out, err|
      assert_docs_step_passed(step, err, out)
    end
  end

  def test_install_step_rejects_a_wrong_name
    step, = run_install_with_stub(JSON.generate(name: "other", version: Magik::VERSION, status: "ok"))

    assert_equal "install_json_wrong_name", step["reason"], step.inspect
  end

  def test_install_step_rejects_a_mismatched_version
    step, = run_install_with_stub(JSON.generate(name: "magik", version: "0.0.0-other", status: "ok"))

    assert_equal "install_json_version_mismatch", step["reason"], step.inspect
  end

  def test_install_step_rejects_missing_keys
    step, = run_install_with_stub(JSON.generate(name: "magik", version: Magik::VERSION))

    assert_equal "install_json_missing_keys", step["reason"], step.inspect
    assert_includes step["got"], "status"
  end

  private

  # @return [String] what a correct installed binary prints
  def valid_version_json
    JSON.generate(name: "magik", version: Magik::VERSION, status: "ok")
  end

  # Run the install step with a stub `gem` first on PATH: `build` records and creates the
  # artifact, `install` records GEM_HOME and writes a `magik` printing the given output.
  #
  # @param stdout [String] what the installed binary prints on stdout
  # @param stderr [String, nil] what it prints on stderr
  # @return [Array(Hash, String)] the step's JSON verdict and the stub's call log
  def run_install_with_stub(stdout, stderr: nil)
    Dir.mktmpdir("magik-gem-stub") do |dir|
      log = File.join(dir, "calls.log")
      stub = File.join(dir, "gem")
      File.write(stub, <<~SH)
        #!/bin/sh
        case "$1" in
          build)
            target="$4"
            echo "build $target" >> "#{log}"
            : > "$target"
            ;;
          install)
            for last; do :; done
            echo "install home=$GEM_HOME target=$last" >> "#{log}"
            mkdir -p "$GEM_HOME/bin"
            printf '#!/bin/sh\ncat "%s"\ncat "%s" >&2\n' "#{dir}/out" "#{dir}/err" > "$GEM_HOME/bin/magik"
            chmod +x "$GEM_HOME/bin/magik"
            ;;
        esac
      SH
      File.chmod(0o755, stub)
      File.write(File.join(dir, "out"), stdout)
      File.write(File.join(dir, "err"), stderr.to_s)

      child_env = {
        "PATH" => "#{dir}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH")}",
        "RUBYOPT" => nil, "BUNDLER_SETUP" => nil, "BUNDLE_GEMFILE" => nil,
        "BUNDLE_BIN_PATH" => nil, "BUNDLER_VERSION" => nil
      }
      out, = Open3.capture3(child_env, RbConfig.ruby, CHECK, "--only", "install", "--json")

      [JSON.parse(out)["steps"].first, File.exist?(log) ? File.read(log) : ""]
    end
  end

  # A file this test reads must exist, so a moved path fails as itself instead
  # of as a mysteriously empty match or a stale contract.
  #
  # Run each fixture in an isolated checkout so concurrent docs scans cannot see it.
  #
  # @param body [String] the fixture's Markdown
  # @yieldparam step [Hash] the step's JSON verdict
  # @yieldparam out [String] the child's stdout
  # @yieldparam err [String] the child's stderr
  # @return [void]
  def with_docs_fixture(body, target: "# Project layout\n\n## When to move\n")
    Dir.mktmpdir("magik-check-docs") do |root|
      %w[bin/check apps/magik/scripts/lib/markdown.rb].each do |path|
        copy = File.join(root, path)
        FileUtils.mkdir_p(File.dirname(copy))
        FileUtils.cp(File.join(ROOT, path), copy)
      end
      target_path = File.join(root, "apps/magik/wiki/Project-Layout.md")
      FileUtils.mkdir_p(File.dirname(target_path))
      File.write(target_path, target)
      fixture = File.join(root, "apps", "magik", "test", "fixtures", "docs_fragment.md")
      FileUtils.mkdir_p(File.dirname(fixture))
      File.write(fixture, "# Fragment fixture\n\n#{body}\n")
      out, err, _status = Open3.capture3(RbConfig.ruby, File.join(root, "bin/check"), "--only", "docs", "--json")
      step = JSON.parse(out).fetch("steps").first

      assert_equal "docs", step["name"], "wrong step: #{out}"
      yield step, out, err
    end
  end

  # @param step [Hash] the docs step verdict
  # @param err [String] stderr for the failure message
  # @param out [String] stdout for the failure message
  # @return [void]
  def assert_docs_step_passed(step, err, out)
    assert_equal "pass", step["status"], step.inspect + err + out
  end

  # @param step [Hash] the docs step verdict
  # @param err [String] stderr for the failure message
  # @param out [String] stdout for the failure message
  # @return [void]
  def refute_docs_step_passed(step, err, out)
    refute_equal "pass", step["status"], step.inspect + err + out
  end

  # @param path [String] absolute path
  # @param what [String] what the path is, for the failure message
  # @return [void]
  def assert_path(path, what)
    assert_path_exists path, "#{what} is missing at #{path} — the test is reading the wrong checkout"
  end

  # Run bin/check as its own process, the way CI and a contributor do — never
  # by loading it, which would run the gate in this test process.
  #
  # @param argv [Array<String>]
  # @return [Array(String, String, Process::Status)] stdout, stderr, status
  def run_check(*argv)
    Open3.capture3(RbConfig.ruby, CHECK, *argv)
  end
end
