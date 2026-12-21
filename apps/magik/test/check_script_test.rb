# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "pathname"
require "rbconfig"
require "tmpdir"
require "test_helper"

# The gate script `bin/check`, exercised as a process where the property under
# test is the step's effect on the machine rather than a return value.
#
# The build step's artifact path is the subject of its own case. `gem build`
# writes wherever `--output` names, so that path must sit inside a PRIVATE
# directory — a fresh `Dir.mktmpdir` of this run, mode 0700 — and never at a
# fixed, predictable name in the shared system tmpdir, where another local
# user can plant a symlink between the gate's unlink and the write and have
# `gem build` redirected onto a file the developer can overwrite. A regression
# to the shared name fails the case below, not just a read of the source.
class CheckScriptTest < Minitest::Test
  # This suite lives under apps/magik/test/, three levels down, but bin/check
  # stayed at the checkout root and is run from there.
  CHECK = File.expand_path("../../../bin/check", __dir__).freeze

  # The same interpreter as the suite, so the stub's shebang resolves without
  # relying on the sandbox PATH — which carries nothing but the stub.
  RUBY = File.join(RbConfig::CONFIG["bindir"], RbConfig::CONFIG["ruby_install_name"]).freeze

  def test_the_build_step_writes_its_artifact_inside_a_private_tmpdir
    Dir.mktmpdir("magik-check-script") do |scratch|
      log = File.join(scratch, "gem.log")
      out, err, status = run_check("--only", "build", "--json", gem_log: log)

      assert_equal 0, status, "the build step passes on this tree:\n#{err}#{out}"

      # The stub recorded, at the moment `gem build` wrote: the argv it was
      # given, the --output target, and the mode of the directory holding the
      # target. That is the instant a symlink race would fire, so that is the
      # moment the assertion reads.
      argv, target, mode = File.readlines(log).map(&:strip)

      assert_equal "build", argv.split("\t").first, "the stub ran the build, not something else"

      staging = File.dirname(target)

      refute_equal Dir.tmpdir, staging,
                   "the artifact must never sit directly in the shared system tmpdir, where " \
                   "another local user can plant a symlink at a predictable name"
      assert staging.start_with?(Dir.tmpdir), "the artifact is still staged under the system tmpdir"
      assert File.basename(staging).start_with?("magik-gem-build-"),
             "the staging directory is a fresh Dir.mktmpdir of this run, not a fixed shared path"
      assert_equal "700", mode[-3, 3],
                   "the staging directory is private to this user at write time (0700), so no " \
                   "other local user can reach the path gem build writes to"

      data = JSON.parse(out)

      assert(data["ok"])
      assert_equal "pass", data.dig("steps", 0, "status")

      # Nothing survives the run: no artifact, no staging directory, and never
      # again the fixed shared-tmpdir name the step once used.
      refute_path_exists target, "the smoke artifact is cleaned up"
      refute_path_exists staging, "the private staging directory is cleaned up"
      refute_path_exists File.join(Dir.tmpdir, "magik-gem-build-smoke.gem"),
                         "the fixed shared-tmpdir name is gone for good"
    end
  end

  def test_docs_scans_hidden_markdown_and_reports_broken_links_until_restored
    %w[.claude .github .dz apps/magik/lib/magik/cli/templates/app/.claude docs/.hidden/nested].each do |directory|
      with_docs_checkout do |root|
        source = "#{directory}/guide.md"
        target = File.join(root, directory, "target.md")
        FileUtils.mkdir_p(File.dirname(target))
        File.write(File.join(root, source), "[target](target.md)\n")

        data, status = run_docs_check(root)

        assert_equal 1, status, "#{source}: #{data.inspect}"
        refute data["ok"]
        assert_equal "broken_markdown_links", data.dig("steps", 0, "reason")
        assert_includes data.dig("steps", 0, "got"), "#{source}  ->  target.md"

        File.write(target, "# Restored target\n")
        data, status = run_docs_check(root)

        assert_equal 0, status, data.inspect
        assert data["ok"]
        assert_equal "pass", data.dig("steps", 0, "status")
        assert_includes data.dig("steps", 0, "got"), "2 Markdown files scanned"
      end
    end
  end

  def test_docs_keeps_visible_and_hidden_links_and_existing_target_rules
    %w[README.md .claude/guide.md].each do |relative_source|
      with_docs_checkout do |root|
        source = File.join(root, relative_source)
        FileUtils.mkdir_p(File.dirname(source))
        File.write(File.join(File.dirname(source), "target.md"), "# Target\n\n## Heading\n")
        File.write(source, <<~MARKDOWN)
          [plain](target.md)
          [fragment](target.md#heading)
          [query](target.md?view=raw)
          [both](target.md?view=raw#heading)
          [titled](target.md "Target title")
          [local fragment](#missing-heading)
          [query only](?view=raw)
          [web](https://example.invalid/missing)
          [http](http://example.invalid/missing)
          [email](mailto:missing@example.invalid)
          [angle](<missing.md>)
          [braces]({missing}.md)
          [variable]($missing.md)
          ```markdown
          [example](missing-in-fence.md)
          ```
        MARKDOWN

        data, status = run_docs_check(root)

        assert_equal 0, status, "#{relative_source}: #{data.inspect}"
        assert data["ok"]
        assert_includes data.dig("steps", 0, "got"), "2 Markdown files scanned"

        # An existing target with an absent heading must fail the fragment
        # check even though the file itself resolves.
        File.open(source, "a") { |file| file.puts("[broken](target.md?view=raw#missing-heading)") }
        data, status = run_docs_check(root)

        assert_equal 1, status, "#{relative_source}: #{data.inspect}"
        assert_equal "broken_markdown_links", data.dig("steps", 0, "reason")
        assert_includes data.dig("steps", 0, "got"),
                        "#{relative_source}  ->  target.md?view=raw#missing-heading (missing heading # missing-heading)"
      end
    end
  end

  def test_docs_rejects_same_checkout_absolute_links_whose_path_is_missing
    # An absolute URL into THIS repository is a promise about a file in this
    # checkout. It must be judged offline, the same as a relative link, while
    # an absolute URL anywhere else stays advisory.
    missing = {
      "https://github.com/developerz-ai/magik/blob/main/docs/idea/absent.md" => "docs/idea/absent.md",
      "https://github.com/developerz-ai/magik/tree/master/apps/magik/absent_dir" => "apps/magik/absent_dir",
      "https://raw.githubusercontent.com/developerz-ai/magik/main/apps/magik/absent.rb" => "apps/magik/absent.rb",
      "https://github.com/developerz-ai/magik/raw/main/docs/raw-missing.md?raw=1" => "docs/raw-missing.md",
      "https://github.com/developerz-ai/magik/blob/main/docs/My%20Guide.md#intro" => "docs/My Guide.md",
      "https://github.com/developerz-ai/magik/blob/refs/heads/feature%2Ftopic/apps/magik/absent-ref.md#section" =>
        "apps/magik/absent-ref.md",
      "https://raw.githubusercontent.com/developerz-ai/magik/feature%2Ftopic/apps/magik/absent-ref.rb?raw=1" =>
        "apps/magik/absent-ref.rb"
    }
    advisory = [
      "https://example.invalid/absent",
      "https://github.com/developerz-ai/ultimate/blob/main/absent.md",
      "https://raw.githubusercontent.com/developerz-ai/ultimate/main/absent.rb"
    ]

    with_docs_checkout do |root|
      source = "README.md"
      links = missing.keys.map { |url| "[missing](#{url})" } + advisory.map { |url| "[elsewhere](#{url})" }
      # Present targets, including fragment/query suffixes and a non-main ref,
      # must resolve against the checkout and keep the step green.
      links << "[present](https://github.com/developerz-ai/magik/blob/main/README.md#heading)"
      links << "[present query](https://raw.githubusercontent.com/developerz-ai/magik/abc123/README.md?raw=1)"
      # A broken relative link must still be reported in the same scan.
      links << "[relative](missing-relative.md)"
      File.write(File.join(root, source), "#{links.join("\n")}\n")

      data, status = run_docs_check(root)

      assert_equal 1, status, data.inspect
      refute data["ok"]
      assert_equal "broken_markdown_links", data.dig("steps", 0, "reason")
      got = data.dig("steps", 0, "got")

      missing.each_key { |url| assert_includes got, "#{source}  ->  #{url}" }
      assert_includes got, "#{source}  ->  missing-relative.md"
      advisory.each { |url| refute_includes got, "#{source}  ->  #{url}" }

      # Remove the deliberately broken relative link, then create exactly the
      # same-checkout targets. The third-party URLs still point at paths that
      # do not exist here and must remain advisory.
      File.write(File.join(root, source), "#{links[0..-2].join("\n")}\n")
      missing.each_value do |path|
        target = File.join(root, path)
        FileUtils.mkdir_p(File.dirname(target))
        File.write(target, "# Restored\n")
      end

      data, status = run_docs_check(root)

      assert_equal 0, status, data.inspect
      assert data["ok"]
      assert_equal "pass", data.dig("steps", 0, "status")
      assert_includes data.dig("steps", 0, "got"), "Markdown files scanned"
    end
  end

  def test_docs_resolves_known_refs_before_examining_paths
    with_docs_checkout do |root|
      FileUtils.mkdir_p(File.join(root, "docs", "apps"))
      FileUtils.mkdir_p(File.join(root, "apps"))
      File.write(File.join(root, "docs", "apps", "guide.md"), "# Guide\n")
      missing = "https://github.com/developerz-ai/magik/blob/main/typo/README.md"
      present = "https://github.com/developerz-ai/magik/blob/main/docs/apps/guide.md"
      File.write(File.join(root, "README.md"), "[missing](#{missing})\n[present](#{present})\n")
      data, status = run_docs_check(root)

      assert_equal 1, status, data.inspect
      assert_includes data.dig("steps", 0, "got"), missing
      refute_includes data.dig("steps", 0, "got"), present
    end
  end

  def test_docs_resolves_a_locally_known_slash_ref
    with_docs_checkout do |root|
      FileUtils.mkdir_p(File.join(root, "docs", "apps"))
      FileUtils.mkdir_p(File.join(root, "apps"))
      File.write(File.join(root, "docs", "apps", "guide.md"), "# Guide\n")
      git = File.join(root, "bin", "git")
      File.write(git, "#!/bin/sh\nprintf 'feature/topic\\n'\n")
      FileUtils.chmod(0o755, git)
      url = "https://github.com/developerz-ai/magik/blob/feature/topic/docs/apps/guide.md"
      File.write(File.join(root, "README.md"), "[guide](#{url})\n")
      data, status = run_docs_check(root, path: File.join(root, "bin"))

      assert_equal 0, status, data.inspect
    end
  end

  def test_docs_resolves_qualified_and_slash_containing_refs
    with_docs_checkout do |root|
      FileUtils.mkdir_p(File.join(root, "docs"))
      File.write(File.join(root, "docs", "guide.md"), "# Guide\n")
      urls = [
        "https://raw.githubusercontent.com/developerz-ai/magik/refs/heads/main/README.md",
        "https://github.com/developerz-ai/magik/blob/refs/heads/main/docs/guide.md",
        "https://github.com/developerz-ai/magik/raw/feature%2Ftopic/docs/guide.md",
        "https://raw.githubusercontent.com/developerz-ai/magik/feature%2Ftopic/docs/guide.md"
      ]
      File.write(File.join(root, "README.md"), urls.map { |url| "[link](#{url})" }.join("\n"))
      data, status = run_docs_check(root)

      assert_equal 0, status, data.inspect
    end
  end

  def test_docs_checks_missing_targets_when_ref_component_matches_checkout_directory
    with_docs_checkout do |root|
      FileUtils.mkdir_p(File.join(root, "topic"))
      FileUtils.mkdir_p(File.join(root, "docs"))
      File.write(File.join(root, "docs", "guide.md"), "# Guide\n")
      urls = [
        "https://github.com/developerz-ai/magik/blob/feature/topic/docs/guide.md",
        "https://raw.githubusercontent.com/developerz-ai/magik/feature/topic/docs/guide.md"
      ]
      File.write(File.join(root, "README.md"), urls.map { |url| "[link](#{url})" }.join("\n"))
      data, status = run_docs_check(root)

      assert_equal 1, status, data.inspect
      assert_includes data.dig("steps", 0, "got"), "ambiguous ref and path"

      File.delete(File.join(root, "docs", "guide.md"))
      data, status = run_docs_check(root)

      assert_equal 1, status, data.inspect
      urls.each { |url| assert_includes data.dig("steps", 0, "got"), url }
    end
  end

  def test_docs_rejects_conflicting_existing_and_missing_candidate_paths
    with_docs_checkout do |root|
      FileUtils.mkdir_p(File.join(root, "topic"))
      FileUtils.mkdir_p(File.join(root, "docs"))
      File.write(File.join(root, "docs", "guide.md"), "# Guide\n")
      urls = [
        "https://github.com/developerz-ai/magik/blob/feature/topic/docs/guide.md",
        "https://raw.githubusercontent.com/developerz-ai/magik/feature/topic/docs/guide.md"
      ]
      File.write(File.join(root, "README.md"), urls.map { |url| "[link](#{url})" }.join("\n"))
      data, status = run_docs_check(root)

      assert_equal 1, status, data.inspect
      urls.each { |url| assert_includes data.dig("steps", 0, "got"), url }
    end
  end

  def test_docs_excludes_existing_ignored_directories_and_git_metadata
    with_docs_checkout do |root|
      %w[vendor doc node_modules tmp .git].each do |directory|
        nested = File.join(root, directory, ".hidden", "nested")
        FileUtils.mkdir_p(nested)
        File.write(File.join(root, directory, "ignored.md"), "[broken](missing.md)\n")
        File.write(File.join(nested, "ignored.md"), "[broken](missing.md)\n")
      end
      File.write(File.join(root, "README.md"), "# Visible\n")

      data, status = run_docs_check(root)

      assert_equal 0, status, data.inspect
      assert data["ok"]
      assert_equal "pass", data.dig("steps", 0, "status")
      assert_includes data.dig("steps", 0, "got"), "1 Markdown files scanned"
    end
  end

  def test_docs_decodes_fragments_and_does_not_read_outside_checkout
    with_docs_checkout do |root|
      File.write(File.join(root, "target.md"), "# Café\n# C++\n")
      File.write(File.join(root, "README.md"), "[cafe](target.md#caf%C3%A9)\n")
      data, status = run_docs_check(root)

      assert_equal 0, status, data.inspect
      File.write(File.join(root, "README.md"), "[plus](target.md#c++)\n")
      data, status = run_docs_check(root)

      assert_equal 1, status, data.inspect

      Dir.mktmpdir("magik-outside") do |outside|
        File.write(File.join(outside, "secret.md"), "# Secret\n")
        File.symlink(File.join(outside, "secret.md"), File.join(root, "outside.md"))
        File.write(File.join(root, "README.md"), "[outside](outside.md#secret)\n")
        data, status = run_docs_check(root)

        assert_equal 1, status, data.inspect
        assert_equal "broken_markdown_links", data.dig("steps", 0, "reason")
        relative = Pathname.new(File.join(outside, "secret.md")).relative_path_from(Pathname.new(root))
        File.write(File.join(root, "README.md"), "[outside](#{relative}#secret)\n")
        data, status = run_docs_check(root)

        assert_equal 1, status, data.inspect
        assert_includes data.dig("steps", 0, "got"), "outside checkout"
      end
    end
  end

  private

  # Copy the actual gate into a checkout-shaped sandbox so its ROOT and cwd
  # resolve here, without touching the real checkout or stubbing other steps.
  # The shared Markdown helper is copied too: the docs step resolves #fragments
  # against target headings with it, so the sandbox must run the same rule the
  # real checkout does rather than the fallback for a missing helper.
  def with_docs_checkout
    Dir.mktmpdir("magik-check-docs") do |root|
      FileUtils.mkdir_p(File.join(root, "bin"))
      FileUtils.cp(CHECK, File.join(root, "bin", "check"))
      helper = File.expand_path("../scripts/lib/markdown.rb", __dir__)
      target = File.join(root, "apps", "magik", "scripts", "lib", "markdown.rb")
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(helper, target)
      yield root
    end
  end

  def run_docs_check(root, path: ENV.fetch("PATH"))
    env = { "RUBYOPT" => nil, "RUBYLIB" => nil, "BUNDLE_GEMFILE" => nil }
    env["PATH"] = path
    out, _err, status = Open3.capture3(env, RUBY, File.join(root, "bin", "check"), "--only", "docs", "--json")
    data = JSON.parse(out)

    step_names = data.fetch("steps").map { |step| step.fetch("name") }

    assert_equal ["docs"], step_names
    [data, status.exitstatus]
  end

  # Runs bin/check with `gem` resolved to a stub that records its argv, the
  # --output target and the mode of the target's directory at write time, then
  # produces the artifact so the step's pass path completes. stdout and stderr
  # are captured separately: stdout carries the JSON the case parses. bin/check's
  # arguments are forwarded anonymously.
  #
  # @param gem_log [String] where the stub appends what it saw
  # @return [Array(String, String, Integer)] stdout, stderr, exit status
  def run_check(*, gem_log:)
    bin = File.dirname(gem_log)
    File.write(File.join(bin, "gem"), <<~RUBY)
      #!#{RUBY}
      require "fileutils"
      output = ARGV[ARGV.index("--output") + 1] if ARGV.index("--output")
      File.open(#{gem_log.inspect}, "a") do |log|
        log.puts(ARGV.join("\\t"))
        next unless output
        log.puts(output)
        log.puts(File.stat(File.dirname(output)).mode.to_s(8))
      end
      FileUtils.touch(output) if output
    RUBY
    FileUtils.chmod(0o755, File.join(bin, "gem"))

    # The suite runs under `bundle exec` — on CI and inside bin/check's own test
    # step alike — and Bundler injects itself into every child: RUBYOPT carries
    # `-rbundler/setup` and BUNDLE_GEMFILE names the root Gemfile. This child's
    # PATH holds nothing but the stub, so a bundler boot dies evaluating the
    # gemspec's `git ls-files` file list — Bundler::GemspecError, "No such file
    # or directory - git" — before bin/check runs a line. A nil value deletes a
    # variable from the child's environment, so the gate under test runs on
    # plain rubygems, exactly as it does for a developer outside the bundle;
    # everything else (HOME, TMPDIR) is inherited untouched.
    injected = /\A(?:BUNDLE|RUBYOPT|RUBYLIB|GEM_HOME|GEM_PATH)/
    env = ENV.to_h { |key, value| injected.match?(key) ? [key, nil] : [key, value] }
    env["PATH"] = bin

    out, err, status = Open3.capture3(env, RUBY, CHECK, *)
    [out, err, status.exitstatus]
  end
end
