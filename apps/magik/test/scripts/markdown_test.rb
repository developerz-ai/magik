# frozen_string_literal: true

require_relative "helper"

# The Markdown reader. Every check that reports `file:line` depends on
# `without_fences` keeping the line count intact, so that is tested directly
# rather than through a check.
class MagikScriptsMarkdownTest < Minitest::Test
  Markdown = MagikScripts::Markdown

  PAGE = <<~MD
    # Title

    A [link](one.md) in prose.

    ```bash
    bin/check
    ```

    ## Live today

    | Code | Means |
    |---|---|
    | `MAGIK_A` | a |

    ## Next

    | Code | Means |
    |---|---|
    | `MAGIK_B` | b |
  MD

  def test_fences_carry_their_language_body_and_opening_line
    fence = Markdown.new(PAGE).fences.first

    assert_equal "bash", fence.lang
    assert_equal "bin/check\n", fence.body
    assert_equal 5, fence.line
  end

  def test_without_fences_preserves_the_line_count
    document = Markdown.new(PAGE)

    assert_equal PAGE.lines.size, document.without_fences.lines.size
    refute_includes document.without_fences, "bin/check"
  end

  def test_links_are_read_from_prose_only
    links = Markdown.new("[a](a.md)\n\n```\n[b](b.md)\n```\n").links

    assert_equal ["a.md"], links.map(&:target)
    assert_equal 1, links.first.line
  end

  def test_a_section_stops_at_the_next_heading_of_the_same_level
    body = Markdown.new(PAGE).section("Live today")

    assert_includes body, "MAGIK_A"
    refute_includes body, "MAGIK_B"
  end

  def test_a_missing_section_is_nil_not_an_empty_string
    assert_nil Markdown.new(PAGE).section("Nowhere")
  end

  def test_table_rows_drop_the_header_and_separator
    rows = Markdown.table_rows(Markdown.new(PAGE).section("Live today"))

    assert_equal [["`MAGIK_A`", "a"]], rows
  end

  def test_heading_slugs_mixed_atx_levels_and_punctuation
    source = <<~MD
      # First Heading
      ## When to move
      ### R1 — One concept
      ###### Deep (but plain) heading
      ####### seven hashes is not an ATX heading
    MD

    assert_equal [
      "first-heading", "when-to-move", "r1--one-concept", "deep-but-plain-heading"
    ], Markdown.heading_slugs(source)
  end

  def test_heading_slugs_preserve_underscores_and_drop_other_punctuation
    source = "# audited — immutable_after — idempotent_by\n# C++ & C#: a/b.c\n"

    assert_equal ["audited--immutable_after--idempotent_by", "c--c-abc"],
                 Markdown.heading_slugs(source)
  end

  def test_heading_slugs_ignore_fenced_blocks_but_keep_later_headings
    source = <<~MD
      # Before

      ```ruby
      # not-a-heading
      ## neither-is-this
      ```

      ~~~
      ### nor-this
      ~~~

      ## After
    MD

    assert_equal %w[before after], Markdown.heading_slugs(source)
  end

  def test_heading_slugs_read_the_real_packaged_heading
    slugs = Markdown.heading_slugs(MagikScripts::Repo.read("wiki/Project-Layout.md"))

    assert_includes slugs, "when-to-move"
    assert_includes slugs, "the-migration-is-mechanical"
  end

  def test_heading_slugs_include_indented_and_setext_headings
    source = "  ## Indented\n    # code\nSetext heading\n---\nOther\n===\n# Last\n---\n"

    assert_equal %w[indented setext-heading other last], Markdown.heading_slugs(source)
  end

  def test_heading_slugs_disambiguate_duplicates_and_literal_suffixes
    source = "# Setup\n# Setup\n# Setup-1\n# Setup\n# Setup-1\n"

    assert_equal %w[setup setup-1 setup-1-1 setup-2 setup-1-2], Markdown.heading_slugs(source)
  end

  def test_longer_closing_fences_do_not_hide_following_headings_or_links
    source = "```ruby\n# hidden\n````\n# Visible\n[visible](ok.md)\n"
    document = Markdown.new(source)

    assert_equal ["visible"], Markdown.heading_slugs(source)
    assert_equal ["ok.md"], document.links.map(&:target)
    assert_equal "# hidden\n", document.fences.first.body
  end

  def test_indented_fence_markers_do_not_open_or_close_fences
    source = "    ```\n# Setup\n```\n# Hidden\n    ```\n# Still hidden\n```\n# After\n"

    assert_equal %w[setup after], Markdown.heading_slugs(source)
    assert_equal "# Hidden\n    ```\n# Still hidden\n", Markdown.new(source).fences.first.body
  end

  def test_heading_slugs_use_inline_link_labels
    source = "## [Setup](guide.md)\n[Other](other.md)\n---\n## [Setup](elsewhere.md)\n"

    assert_equal %w[setup other setup-1], Markdown.heading_slugs(source)
  end
end
