# frozen_string_literal: true

# Behaviour specification for the rendered-target build-state check.
#
# Bridged to: features/target-build-state.feature. Each test method is named
# after the sanitized scenario title, with Given/When/Then comment anchors inside
# it.

require 'minitest/autorun'
require 'tmpdir'
require 'pathname'

require_relative '../scripts/verify-target-has-no-build-state'

class TargetBuildStateTest < Minitest::Test
  def with_target(files)
    Dir.mktmpdir('target-build-state-test') do |dir|
      root = Pathname.new(dir)
      files.each do |relative|
        path = root + relative
        path.dirname.mkpath
        path.write('content')
      end
      yield(TargetBuildState.offending_dirs(root))
    end
  end

  def test_a_target_with_pages_and_htaccess_is_accepted
    # Given: a target holding pages, assets, and a .htaccess
    files = ['.htaccess', 'index.html', 'articles/ai/a.html', 'assets/images/x.webp']

    with_target(files) do |offending|
      # When: the target is checked
      # Then: nothing is reported
      assert_empty offending
    end
  end

  def test_a_diagram_cache_in_the_target_is_reported
    # Given: a target holding a .asciidoctor directory below a page
    files = ['articles/ai/a.html', 'articles/ai/.asciidoctor/diagram/flow.svg.cache']

    with_target(files) do |offending|
      # When: the target is checked
      # Then: that directory is reported by its path in the target
      assert_equal ['articles/ai/.asciidoctor'], offending
    end
  end

  def test_a_cache_directory_is_reported_once
    # Given: a target holding a .asciidoctor directory with nested directories
    files = ['docs/.asciidoctor/diagram/a.svg.cache', 'docs/.asciidoctor/other/.asciidoctor/b']

    with_target(files) do |offending|
      # When: the target is checked
      # Then: only the outermost .asciidoctor directory is reported
      assert_equal ['docs/.asciidoctor'], offending
    end
  end
end
