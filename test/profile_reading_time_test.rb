# frozen_string_literal: true

# Behaviour specification bridge for the article reading time.
#
# Minitest is a classic (non-BDD) runner, so each test method name is a
# sanitized translation of a scenario title in
# features/article-reading-time.feature, with Given/When/Then comment anchors
# separating Arrange, Act, and Assert. Each test builds an isolated temporary
# tree so the real repository is never touched. The rendering scenarios copy
# this repository's includes, header template and interface terms into that
# tree, so the reading time is resolved through the same header and cascade the
# site uses. A Scenario Outline maps to one test method that runs every row of
# its Examples table.

require 'minitest/autorun'
require 'tmpdir'
require 'pathname'
require 'fileutils'
require 'yaml'
require 'digest'
require 'asciidoctor'

require_relative '../scripts/validate-profile-metamodel'

class ProfileReadingTimeTest < Minitest::Test
  REPO = Pathname.new(File.expand_path('..', __dir__))
  REPO_CONTENT = REPO + 'src-content'
  REPO_INCLUDES = REPO_CONTENT + 'profile/includes'
  READING_TIME = %r{<div class="reading-time">(.*?)</div>}m.freeze

  def metadata(id, source, language: 'de', type: 'Article', **extra)
    {
      'id' => id, 'type' => type, 'title' => id, 'status' => 'published',
      'owner' => 'Test Owner', 'created' => '2026-01-01', 'language' => language, 'source' => source,
      'metadata_version' => ProfileArtifactValidator.supported_metadata_versions.first
    }.merge(extra.transform_keys(&:to_s)).to_yaml
  end

  # A content root shaped like this repository: src-content/profile with the
  # real includes (without generated output and images) and the real header
  # template.
  def with_site
    Dir.mktmpdir('profile-reading-time-test') do |dir|
      root = Pathname.new(dir)
      content = root + 'src-content'
      profile = content + 'profile'
      includes = profile + 'includes'
      includes.mkpath
      %w[docheader.adoc menue.adoc author.adoc profileLinks.adoc].each { |name| FileUtils.cp(REPO_INCLUDES + name, includes + name) }
      %w[i18n docinfo].each { |name| FileUtils.cp_r(REPO_INCLUDES + name, includes + name) }
      (content + 'theme').mkpath
      FileUtils.cp(REPO_CONTENT + 'theme/doctitle.adoc', content + 'theme/doctitle.adoc')
      FileUtils.cp(REPO_CONTENT + 'revinfo.adoc', content + 'revinfo.adoc')

      yield root, profile
    end
  end

  # Writes a page in `language` with `body`, generates the per-article includes
  # the way generateProfileArtifacts does, and renders the page as the site build
  # would. Returns the HTML.
  def render_page(language, body, type: 'Article')
    with_site do |root, profile|
      relative = language == 'de' ? 'site/articles' : "site/#{language}/articles"
      articles = profile + relative
      articles.mkpath
      basedir = language == 'de' ? '..' : '../..'
      source = articles + 'example.adoc'
      source.write(<<~ADOC)
        = Example
        :lang: #{language}
        ifdef::buildsite[]
        :basedir: #{basedir}
        endif::[]
        :author: Test Owner
        :author_page: index.html
        :revremark: Remark
        :revdate: 12/2026
        include::{includesdir}/docheader.adoc[]

        #{body}
      ADOC
      (articles + 'example.profile.yaml').write(
        metadata("ART-911-example-#{language}", "src-content/profile/#{relative}/example.adoc",
                 language: language, type: type)
      )

      validator = ProfileArtifactValidator.new(root: root, profile_dir: profile)
      artifacts = validator.scan_artifacts
      validator.generate_link_registries(artifacts)
      validator.generate_reading_time_includes(artifacts)

      yield Asciidoctor.convert_file(
        source.to_s, safe: :unsafe, to_file: false, standalone: true,
        attributes: { 'includesdir' => (profile + 'includes').to_s, 'buildsite' => '', 'linkcss' => '' }
      )
    end
  end

  def prose(words)
    Array.new(words) { |index| "wort#{index}" }.join(' ')
  end

  def test_rendered_article_shows_its_reading_time_in_the_author_line
    [['de', 1000, '5 Min. Lesezeit'], ['en', 1000, '4 min read'], ['de', 10, '1 Min. Lesezeit']].each do |language, words, shown|
      # Given: a <language> article of <words> words of prose
      # When: the reading time includes are generated and the page is rendered with this repository's includes
      render_page(language, prose(words)) do |html|
        # Then: the author line ends with "<shown>"
        versioninfo = html[%r{<div class="versioninfo">.*?</div>\s*</div>}m]
        refute_nil versioninfo, language
        assert_equal [[shown]], versioninfo.scan(READING_TIME), "#{language}, #{words} words"
        assert_operator versioninfo.index('class="revdate"'), :<, versioninfo.index('class="reading-time"'), language
      end
    end
  end

  def test_markup_and_verbatim_blocks_do_not_count_as_reading
    # Given: an article whose text holds comments, attribute entries, block attributes, a listing and a diagram source
    text = <<~ADOC
      = Ein Titel
      :author: Test Owner
      include::{includesdir}/docheader.adoc[]
      // a line comment of several words
      ////
      a comment block of several words
      ////

      [.intro]
      --
      Drei Wörter Prosa.
      --

      * Ein Punkt
      |===
      | Zelle eins | Zelle zwei
      |===

      [source,ruby]
      ----
      puts 'listing words'
      ----

      [plantuml]
      ....
      @startuml
      a -> b : diagram words
      @enduml
      ....

      image::bild.webp[Ein Bild]
      ifdef::buildsite[]
      ++++
      <aside>passthrough words</aside>
      ++++
      endif::[]
    ADOC

    # When: its words are counted for the reading time
    count = ProfileArtifactValidator.new(root: REPO, profile_dir: REPO_CONTENT + 'profile').reading_word_count(text)

    # Then: only the words of its prose are counted
    # "Ein Titel" (2), "Drei Wörter Prosa." (3), "Ein Punkt" (2), "Zelle eins", "Zelle zwei" (4)
    assert_equal 11, count
  end

  def test_the_reading_time_leaves_the_article_source_untouched
    with_site do |root, profile|
      # Given: a translation whose recorded digest matches its original
      (profile + 'site/articles').mkpath
      (profile + 'site/en/articles').mkpath
      original = profile + 'site/articles/example.adoc'
      original.write("= Beispiel\n\n#{prose(300)}\n")
      source_before = original.read
      (profile + 'site/articles/example.profile.yaml').write(
        metadata('ART-912-example', 'src-content/profile/site/articles/example.adoc')
      )
      (profile + 'site/en/articles/example.adoc').write("= Example\n:lang: en\n\n#{prose(300)}\n")
      (profile + 'site/en/articles/example.profile.yaml').write(
        metadata('ART-912-example-en', 'src-content/profile/site/en/articles/example.adoc',
                 language: 'en', translation_of: 'ART-912-example',
                 translation_source_digest: Digest::SHA256.hexdigest(source_before))
      )

      # When: the reading time includes are generated
      validator = ProfileArtifactValidator.new(root: root, profile_dir: profile)
      artifacts = validator.scan_artifacts
      paths = validator.generate_reading_time_includes(artifacts)

      # Then: the translation is not reported as outdated
      assert_equal 2, paths.length
      by_id = artifacts.to_h { |artifact| [artifact.metadata['id'], artifact] }
      refute validator.translation_state(by_id['ART-912-example-en'], by_id)[:outdated]
      assert_equal source_before, original.read
    end
  end

  def test_a_page_that_is_not_an_article_shows_no_reading_time
    # Given: a profile page
    # When: the reading time includes are generated and the page is rendered with this repository's includes
    render_page('de', prose(1000), type: 'ProfilePage') do |html|
      # Then: the page contains no reading time
      refute_includes html, 'reading-time'
      assert_includes html, 'wort999'
    end
  end
end
