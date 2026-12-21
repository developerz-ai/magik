#!/usr/bin/env ruby
# frozen_string_literal: true

# @check   shipped-links
# @summary Every link a packaged page carries resolves inside the gem.
# @order   45
#
# `wiki/`, `llms.txt` and the generated build-spec mirror ship inside the gem.
# A relative link inside them is resolved by the reader's filesystem — and in
# an installed gem there is no repository above the gem root, so a link that
# climbs out with `../`, or one that lands on a file the gemspec does not
# package, dangles. The checkout-level link scan (`bin/check --only docs`)
# cannot see this: from a checkout every such link resolves, because the
# repository is right there. This check reads the links the way an installed
# gem's reader would, against the same glob list `magik.gemspec` packages
# (`Magik::Docs::PACKAGED_GLOBS`, minus the checkout-only `../` spellings).
#
# A link passes when it is absolute (`http://`, `https://`, `mailto:`, `<…>`),
# a pure `#fragment`, a template placeholder, or a relative path that stays
# inside the gem root AND names a packaged file. Two absolute shapes are judged
# rather than skipped. A filesystem-absolute target (`/docs/…`) resolves
# against the reader's filesystem root, never the gem root, so it dangles in an
# installed gem even though it resolves from the checkout — it is reported as
# escaping. And a repository URL that points at a page the gem packages, on a
# moving ref (`…/blob/main/…`, `…/raw/main/…`), is the version-blindness
# failure docs/architecture/09-shipped-docs.md exists to prevent: the gem
# carries that page, so an installed gem's reader must be linked to their
# copy, not to whatever `main` carries that day. Links to repository-only
# pages are absolute repository URLs — the same mechanism llms.txt uses for
# what it does not package — and this check deliberately does not verify
# those: it is a filesystem test, not a web crawler.
#
#   MAGIK_DEV_SHIPPED_LINK_ESCAPES       the link climbs out of the gem root —
#                                        including a filesystem-absolute `/…` target
#   MAGIK_DEV_SHIPPED_LINK_UNPACKAGED    the link stays inside but names an unpackaged file
#   MAGIK_DEV_SHIPPED_LINK_MUTABLE_MAIN  the link is a repository URL to a packaged page, on
#                                        a ref that moves
#   MAGIK_DEV_SHIPPED_LINK_MISSING_HEADING  the packaged .md target exists, but no heading in
#                                        it has the slug the link's #fragment names

require "shellwords"
require "uri"
require_relative "../lib/scripts"
require_relative "../lib/library"

module MagikScripts
  module Checks
    # Shipped pages' links versus what an installed gem actually contains.
    class ShippedLinks < Check
      # Target prefixes this check never judges: absolute URLs, pure fragments,
      # and autolinks written with angle brackets. A repository URL to a
      # PACKAGED page is judged first, in {MUTABLE_MAIN} — see {Mutable Main}.
      # @return [Array<String>]
      SKIPPED_PREFIXES = %w[http:// https:// mailto: # <].freeze

      # A repository URL pointing at a moving ref — `blob`/`tree`/`raw` on
      # `main` or `master` — in this repository. Group 1 is the path it
      # carries, group 2 any `#fragment`.
      # @return [Regexp]
      MUTABLE_MAIN = %r{
        \Ahttps?://
        (?:raw\.githubusercontent\.com/developerz-ai/magik/
          |github\.com/developerz-ai/magik/(?:blob|tree|raw)/)
        (?:main|master)/
        ([^)#\s]+)
        (?:\#([^\s)]*))?
        \z
      }x

      # Every packaged page, as app-root-relative paths, derived from the one
      # glob list the gemspec also packages by.
      # @return [Array<String>]
      def self.packaged_pages
        globs = Library.load!::Docs::PACKAGED_GLOBS.reject { |glob| glob.start_with?("../") }

        globs.flat_map { |glob| Repo.glob(glob) }.uniq.sort
      end

      # Every finding implied by a set of links. Pure.
      #
      # @param links [Array<MagikScripts::Markdown::Link>]
      # @param page [String] the page's app-root-relative path
      # @param packaged [Array<String>] app-root-relative paths an installed gem contains
      # @param headings [Hash{String => Array<String>}] slugs by app-root-relative .md path
      # @return [Array<MagikScripts::Finding>]
      def self.audit(links, page:, packaged:, headings: {})
        base = File.dirname(page)

        links.filter_map do |link|
          verdict(link, page: page, base: base, packaged: packaged, headings: headings)
        end
      end

      # Resolve a link target the way a POSIX filesystem would, but against the
      # app root as the root — pure string arithmetic, no cwd, and no clamping
      # at `/`: a link that climbs past the gem root comes back wearing the
      # `../` prefix, instead of silently landing back inside it (which is
      # exactly what `File.expand_path` against an absolute base would do).
      #
      # @param path [String] a relative link target, fragment stripped
      # @param base [String] the app-root-relative directory it resolves against
      # @return [String] app-root-relative, or `../`-prefixed when it escapes
      def self.resolve(path, base)
        parts = base.split("/").reject { |segment| segment.empty? || segment == "." }
        ups = 0
        path.split("/").each do |segment|
          case segment
          when "", "." then next
          when ".." then parts.empty? ? ups += 1 : parts.pop
          else parts << segment
          end
        end

        prefix = ups.positive? ? ("../" * ups) : ""
        "#{prefix}#{parts.join("/")}"
      end

      # @param link [MagikScripts::Markdown::Link]
      # @param page [String]
      # @param base [String] the app-root-relative directory the link resolves against
      # @param packaged [Array<String>]
      # @param headings [Hash{String => Array<String>}] slugs by app-root-relative .md path
      # @return [MagikScripts::Finding, nil]
      def self.verdict(link, page:, base:, packaged:, headings: {})
        target = link.target
        return nil if template_target?(target)

        if (main = MUTABLE_MAIN.match(target))
          return mutable_main(link, page: page, repo_path: main[1], fragment: main[2].to_s, packaged: packaged)
        end

        relative_verdict(link, target, page: page, base: base, packaged: packaged, headings: headings)
      end

      # A target carrying a template hole is not a link this check can resolve.
      #
      # @param target [String]
      # @return [Boolean]
      def self.template_target?(target)
        target.include?("{") || target.include?("$")
      end

      # Judge a target that is neither a template nor a repository URL.
      #
      # @param link [MagikScripts::Markdown::Link]
      # @param target [String] the link's raw target
      # @param page [String]
      # @param base [String] the app-root-relative directory the link resolves against
      # @param packaged [Array<String>]
      # @param headings [Hash{String => Array<String>}] slugs by app-root-relative .md path
      # @return [MagikScripts::Finding, nil]
      def self.relative_verdict(link, target, page:, base:, packaged:, headings:)
        return nil if SKIPPED_PREFIXES.any? { |prefix| target.start_with?(prefix) }

        path, anchor = target.split("#", 2)
        return nil if path.nil? || path.empty?

        fragment = anchor && URI::DEFAULT_PARSER.unescape(anchor)
        if path.start_with?("/")
          return escapes(link, page: page, resolved: path, packaged: packaged, root_absolute: true)
        end

        resolved = resolve(path, base)
        return escapes(link, page: page, resolved: resolved, packaged: packaged) if resolved.start_with?("../")
        return unpackaged(link, page: page, resolved: resolved) unless packaged.include?(resolved)
        return nil unless missing_heading?(resolved, fragment, headings)

        missing_heading(
          link,
          page: page, resolved: resolved, fragment: fragment,
          packaged: packaged, headings: headings
        )
      end

      # A fragment on a packaged Markdown target must name one of its headings.
      #
      # @param resolved [String] app-root-relative target path
      # @param fragment [String, nil] the link's fragment, when it has one
      # @param headings [Hash{String => Array<String>}] slugs by app-root-relative .md path
      # @return [Boolean]
      def self.missing_heading?(resolved, fragment, headings)
        fragment && !fragment.empty? && resolved.end_with?(".md") &&
          !headings.fetch(resolved, []).include?(fragment)
      end

      # A packaged target exists, but no heading in it has the slug the link's
      # fragment names. The fix names a real anchor from the target.
      #
      # @param link [MagikScripts::Markdown::Link]
      # @param page [String]
      # @param resolved [String] app-root-relative target path
      # @param fragment [String] the unresolved anchor
      # @param headings [Hash{String => Array<String>}] slugs by app-root-relative .md path
      # @param packaged [Array<String>] app-root-relative paths an installed gem contains
      #
      # @return [MagikScripts::Finding]
      def self.missing_heading(link, page:, resolved:, fragment:, headings:, packaged:)
        slugs = headings.fetch(resolved, [])
        candidate = slugs.first ? URI.encode_www_form_component(slugs.first).gsub("+", "%20") : ""
        where = "#{page}:#{link.line}"
        target = link.target.inspect
        fixed = replacement(page: page, candidate: resolved, fragment: candidate, packaged: packaged)

        Finding.new(
          code: "MAGIK_DEV_SHIPPED_LINK_MISSING_HEADING", at: where,
          cause: "#{where} links to #{target}, whose fragment #{fragment.inspect} is not a heading " \
                 "in the packaged page #{resolved.inspect}",
          fix: heading_fix(page, link, fixed)
        )
      end

      # @param page [String] app-relative linking page
      # @param link [MagikScripts::Markdown::Link] original link
      # @param fixed [String] replacement target
      # @return [String] executable, line-scoped edit
      def self.heading_fix(page, link, fixed)
        script = "p,n,old,new = ARGV; lines = File.readlines(p); i = Integer(n) - 1; " \
                 'abort "link not found" unless lines[i]&.include?(old); ' \
                 "lines[i] = lines[i].sub(old, new); File.write(p, lines.join)"
        args = ["ruby", "-e", script, "apps/magik/#{page}", link.line.to_s, link.target, fixed]
        Shellwords.join(args)
      end

      # @param link [MagikScripts::Markdown::Link]
      # @param page [String]
      # @param resolved [String] where the target lands: the literal `/…` target when
      #   `root_absolute`, else the app-root-relative (or escaping) path
      # @param packaged [Array<String>] app-root-relative paths an installed gem contains
      # @param root_absolute [Boolean] true for a filesystem-absolute `/…` target
      # @return [MagikScripts::Finding]
      def self.escapes(link, page:, resolved:, packaged:, root_absolute: false)
        shape = if root_absolute
                  "resolves against the reader's filesystem root, never the gem root"
                else
                  "climbs out of the gem root"
                end
        Finding.new(
          code: "MAGIK_DEV_SHIPPED_LINK_ESCAPES", at: "#{page}:#{link.line}",
          cause: "#{page}:#{link.line} links to #{link.target.inspect}, which #{shape} and so dangles in an " \
                 "installed gem, where neither the repository nor anything above the gem root exists",
          fix: "in apps/magik/#{page}:#{link.line}, replace #{link.target.inspect} with " \
               "#{replacement(page: page, candidate: candidate(resolved), link: link, packaged: packaged).inspect}"
        )
      end

      # @param link [MagikScripts::Markdown::Link]
      # @param page [String]
      # @param resolved [String] where the target lands, app-root-relative
      # @return [MagikScripts::Finding]
      def self.unpackaged(link, page:, resolved:)
        Finding.new(
          code: "MAGIK_DEV_SHIPPED_LINK_UNPACKAGED", at: "#{page}:#{link.line}",
          cause: "#{page}:#{link.line} links to #{link.target.inspect}, which stays inside the gem root but " \
                 "names #{resolved.inspect} — a file `magik.gemspec` does not package",
          fix: "in apps/magik/#{page}:#{link.line}, point #{link.target.inspect} at a page the gem packages, " \
               "or name #{resolved.inspect} in Magik::Docs::PACKAGED_GLOBS (apps/magik/lib/magik/docs.rb)"
        )
      end

      # @param link [MagikScripts::Markdown::Link]
      # @param page [String]
      # @param repo_path [String] the repository path the URL carries
      # @param fragment [String] the URL's `#fragment`, possibly empty
      # @param packaged [Array<String>] app-root-relative paths an installed gem contains
      # @return [MagikScripts::Finding, nil] nil when the target is not a packaged page — for
      #   content the gem does not carry, the repository URL is the only link there is
      def self.mutable_main(link, page:, repo_path:, fragment:, packaged:)
        app_rel = repo_path.delete_prefix("apps/magik/")
        return nil unless packaged.include?(app_rel)

        Finding.new(
          code: "MAGIK_DEV_SHIPPED_LINK_MUTABLE_MAIN", at: "#{page}:#{link.line}",
          cause: "#{page}:#{link.line} sends the reader to #{link.target.inspect} for a page this gem " \
                 "packages at #{app_rel.inspect} — whatever main carries when an installed gem's reader " \
                 "follows it, which is the version-blindness docs/architecture/09-shipped-docs.md " \
                 "exists to prevent",
          fix: "in apps/magik/#{page}:#{link.line}, replace #{link.target.inspect} with " \
               "#{replacement(page: page, candidate: app_rel, fragment: fragment, packaged: packaged).inspect}"
        )
      end

      # The packaged path a violating target should be repointed to, when the
      # gem carries one: an escaped `../../docs/…` target names the repo-root
      # original whose packaged copy sits at the same path inside the gem.
      # Pure.
      #
      # @param resolved [String] the finding's resolved target
      # @return [String] an app-root-relative candidate path
      def self.candidate(resolved)
        resolved.start_with?("/") ? resolved.delete_prefix("/") : resolved.gsub(%r{\A(\.\./)+}, "")
      end

      # The concrete replacement a finding's fix names: the page-relative
      # spelling of the packaged copy when the gem has it, the repository-URL
      # shape otherwise. Pure.
      #
      # @param page [String] the linking page, app-root-relative
      # @param candidate [String] the target, app-root-relative
      # @param packaged [Array<String>] packaged paths
      # @param link [MagikScripts::Markdown::Link, nil] the violating link, for its fragment
      # @param fragment [String] a fragment to carry through, when there is no link
      # @return [String]
      def self.replacement(page:, candidate:, packaged:, link: nil, fragment: "")
        bare =
          if fragment.empty? && link
            _target, separator, rest = link.target.partition("#")
            separator.empty? ? "" : rest
          else
            fragment
          end
        anchor = bare.empty? ? "" : "##{bare}"

        return "an absolute https:// repository URL for #{candidate}#{anchor}" unless packaged.include?(candidate)

        from = File.dirname(page)
        base = from == "." ? "/" : "/#{from}"
        rel = Pathname.new(File.expand_path("/#{candidate}")).relative_path_from(Pathname.new(base)).to_s

        "#{rel}#{anchor}"
      end

      # @return [MagikScripts::Result]
      def run
        packaged = self.class.packaged_pages
        pages = collect
        headings = headings_for(packaged)
        total = pages.sum { |entry| entry[:links].size }
        return nothing_scanned(corpus: corpus, expected: expectation, fix: fix_line) if total.zero?

        findings = audit_findings(pages, packaged, headings)
        return summary(packaged, pages, total, findings) if findings.empty?

        failure(reason: "dangling_shipped_link", expected: expectation, fix: fix_line, findings: findings,
                got: "#{findings.size} of #{total} links across #{pages.size} packaged pages do not " \
                     "resolve inside the gem")
      end

      private

      # @return [Array<Hash{Symbol => Object}>] one `{page:, links:}` per page that has links
      def collect
        self.class.packaged_pages.filter_map do |page|
          links = Markdown.new(Repo.read(page), path: page).links
          next if links.empty?

          { page: page, links: links }
        end
      end

      # @param packaged [Array<String>]
      # @return [Hash{String => Array<String>}] slugs by app-root-relative packaged .md page
      def headings_for(packaged)
        packaged.select { |page| page.end_with?(".md") }.to_h do |page|
          [page, Markdown.heading_slugs(Repo.read(page))]
        end
      end

      # @param pages [Array<Hash{Symbol => Object}>]
      # @param packaged [Array<String>]
      # @param headings [Hash{String => Array<String>}]
      # @return [Array<MagikScripts::Finding>]
      def audit_findings(pages, packaged, headings)
        pages.flat_map do |entry|
          self.class.audit(entry[:links], page: entry[:page], packaged: packaged, headings: headings)
        end
      end

      # @return [String]
      def corpus
        Library.load!::Docs::PACKAGED_GLOBS.reject { |glob| glob.start_with?("../") }.join(" ")
      end

      # @param packaged [Array<String>]
      # @param pages [Array<Hash{Symbol => Object}>]
      # @param total [Integer]
      # @param findings [Array<MagikScripts::Finding>]
      # @return [MagikScripts::Result]
      def summary(packaged, pages, total, findings)
        ok(expected: expectation,
           got: "#{total} links across #{pages.size} of #{packaged.size} packaged pages, " \
                "#{findings.size} that do not resolve inside the gem")
      end

      # @return [String]
      def expectation
        "every relative link in a packaged page (Magik::Docs::PACKAGED_GLOBS, minus the checkout-only " \
          "../ spellings) resolves to another packaged file inside the gem root, no packaged page links " \
          "a packaged page through the repository's mutable main, no target resolves against the " \
          "reader's filesystem root, and every #fragment names a heading in its packaged .md target"
      end

      # @return [String]
      def fix_line
        "ruby apps/magik/scripts/checks/shipped_links.rb   # each finding names the page and line to correct"
      end
    end
  end
end

# __FILE__ is relative to the launch directory; the registry resolves absolute paths from any cwd.
if $PROGRAM_NAME == __FILE__
  exit MagikScripts::Runner.main(File.expand_path(__FILE__), MagikScripts::Checks::ShippedLinks)
end
