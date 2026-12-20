# frozen_string_literal: true

# Behaviour specification bridge for the article AI assistance badge.
#
# Minitest is a classic (non-BDD) runner, so each test method name is a
# sanitized translation of a scenario title in
# features/article-ai-assistance.feature, with Given/When/Then comment anchors
# separating Arrange, Act, and Assert. Each test builds an isolated temporary
# tree so the real repository is never touched. The rendering scenarios copy
# this repository's includes, header template and interface terms into that
# tree and generate the link registry there, so the badge is resolved through
# the same header, cascade and registry the site uses. A Scenario Outline maps
# to one test method that runs every row of its Examples table.

require 'minitest/autorun'
require 'tmpdir'
require 'pathname'
require 'fileutils'
require 'yaml'
require 'digest'
require 'asciidoctor'

require_relative '../scripts/validate-profile-metamodel'

class ProfileAiAssistanceTest < Minitest::Test
  REPO = Pathname.new(File.expand_path('..', __dir__))
  REPO_CONTENT = REPO + 'src-content'
  REPO_INCLUDES = REPO_CONTENT + 'profile/includes'
  ANCHOR = ProfileArtifactValidator::AI_ASSISTANCE_ANCHOR
  WORDING = {
    'de' => 'Mit KI ausformuliert und überarbeitet',
    'en' => 'Drafted and revised with AI assistance'
  }.freeze

  def metadata(id, source, language: 'de', type: 'Article', **extra)
    {
      'id' => id, 'type' => type, 'title' => id, 'status' => 'published',
      'owner' => 'Test Owner', 'created' => '2026-01-01', 'language' => language, 'source' => source,
      'metadata_version' => ProfileArtifactValidator.supported_metadata_versions.first
    }.merge(extra.transform_keys(&:to_s)).to_yaml
  end

  # A content root shaped like this repository: src-content/profile with the
  # real includes (without generated output and images), the real header
  # template, and a legal page per language that carries the AI section.
  def with_site
    Dir.mktmpdir('profile-ai-assistance-test') do |dir|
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

      (profile + 'site/en').mkpath
      (profile + 'site/legal.adoc').write("= Rechtliches\n\n[##{ANCHOR}]\n== KI\n\nText.\n")
      (profile + 'site/en/legal.adoc').write("= Legal\n:lang: en\n\n[##{ANCHOR}]\n== AI\n\nText.\n")

      yield root, profile
    end
  end

  # Writes an article in `language`, generates the per-article includes and the
  # link registry the way generateProfileArtifacts does, and renders the page as
  # the site build would. Returns the HTML and the article's source directory.
  def render_article(language, ai_assistance)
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
        include::{includesdir}/docheader.adoc[]

        Body text.
      ADOC
      extra = ai_assistance ? { ai_assistance: ai_assistance } : {}
      (articles + 'example.profile.yaml').write(
        metadata("ART-901-example-#{language}", "src-content/profile/#{relative}/example.adoc", language: language, **extra)
      )

      validator = ProfileArtifactValidator.new(root: root, profile_dir: profile)
      artifacts = validator.scan_artifacts
      validator.generate_link_registries(artifacts)
      validator.generate_ai_assistance_includes(artifacts)

      html = Asciidoctor.convert_file(
        source.to_s, safe: :unsafe, to_file: false, standalone: true,
        attributes: { 'includesdir' => (profile + 'includes').to_s, 'buildsite' => '', 'linkcss' => '' }
      )
      yield html, articles, profile
    end
  end

  def badge(html)
    badges = html.scan(ProfileArtifactValidator::AI_ASSISTANCE_BADGE)
    assert_equal 1, badges.length, 'expected exactly one AI assistance badge'
    badges.first
  end

  def test_rendered_article_shows_its_own_wording_linked_to_the_legal_page_of_its_language
    WORDING.each do |language, wording|
      # Given: a <language> article whose metadata declares how AI took part in writing it
      # When: the AI assistance includes are generated and the page is rendered with this repository's includes
      render_article(language, wording) do |html, articles, profile|
        href, text = badge(html)

        # Then: the page shows that wording next to the author line
        assert_equal wording, text, language
        details = html[%r{<div class="details">.*?</div>\s*</header>}m]
        refute_nil details, language
        assert_includes details, 'class="author"', language
        assert_includes details, 'class="ai-assistance"', language

        # And: the badge links to the AI section of the <language> legal page
        target, fragment = href.split('#', 2)
        assert_equal ANCHOR, fragment, language
        legal = language == 'de' ? 'site/legal.adoc' : "site/#{language}/legal.adoc"
        assert_equal (profile + legal).sub_ext('.html').to_s, (articles + target).expand_path.to_s, language
      end
    end
  end

  def test_article_without_a_declaration_shows_no_badge
    # Given: an article whose metadata declares no AI assistance
    # When: the AI assistance includes are generated and the page is rendered with this repository's includes
    render_article('de', nil) do |html, _articles, _profile|
      # Then: the page contains no AI assistance badge
      refute_includes html, 'ai-assistance'
      assert_includes html, 'Body text.'
    end
  end

  def test_declaring_ai_assistance_leaves_the_article_source_untouched
    with_site do |root, profile|
      # Given: a translation whose recorded digest matches its original
      (profile + 'site/articles').mkpath
      (profile + 'site/en/articles').mkpath
      original = profile + 'site/articles/example.adoc'
      original.write("= Beispiel\n\nText.\n")
      (profile + 'site/en/articles/example.adoc').write("= Example\n:lang: en\n\nText.\n")
      (profile + 'site/en/articles/example.profile.yaml').write(
        metadata('ART-902-example-en', 'src-content/profile/site/en/articles/example.adoc', language: 'en',
                                                                                             translation_of: 'ART-902-example',
                                                                                             translation_source_digest: Digest::SHA256.hexdigest(original.read))
      )

      # When: AI assistance is declared on the original
      (profile + 'site/articles/example.profile.yaml').write(
        metadata('ART-902-example', 'src-content/profile/site/articles/example.adoc', ai_assistance: WORDING['de'])
      )
      validator = ProfileArtifactValidator.new(root: root, profile_dir: profile)
      artifacts = validator.scan_artifacts
      validator.generate_ai_assistance_includes(artifacts)

      # Then: the translation is not reported as outdated
      by_id = artifacts.to_h { |artifact| [artifact.metadata['id'], artifact] }
      state = validator.translation_state(by_id['ART-902-example-en'], by_id)
      refute state[:outdated]
      assert_equal "= Beispiel\n\nText.\n", original.read
    end
  end

  # One artifact whose metadata the scenario chooses, validated on its own.
  def validate_single(type:, ai_assistance:)
    Dir.mktmpdir('profile-ai-assistance-validation') do |dir|
      root = Pathname.new(dir)
      (root + 'includes/i18n').mkpath
      (root + 'includes/i18n/ui-de.adoc').write(":ui_nav_home: Home\n")
      (root + 'site/articles').mkpath
      (root + 'site/articles/page.adoc').write("= Page\n")
      (root + 'site/articles/page.profile.yaml').write(
        metadata('ART-903-page', 'site/articles/page.adoc', type: type, ai_assistance: ai_assistance)
      )
      validator = ProfileArtifactValidator.new(root: root, profile_dir: root)
      validator.validate
      validator.errors
    end
  end

  def test_ai_assistance_outside_an_article_fails_validation
    # Given: a profile page whose metadata declares AI assistance
    # When: the profile metadata is validated
    errors = validate_single(type: 'ProfilePage', ai_assistance: WORDING['de'])

    # Then: validation fails naming the page and the field
    assert(errors.any? { |error| error.include?('page.profile.yaml') && error.include?("'ai_assistance'") }, errors.inspect)
  end

  def test_ai_assistance_over_several_lines_fails_validation
    # Given: an article whose AI assistance wording spans two lines
    # When: the profile metadata is validated
    errors = validate_single(type: 'Article', ai_assistance: "Mit KI ausformuliert\nund überarbeitet")

    # Then: validation fails naming the article and the field
    assert(errors.any? { |error| error.include?('page.profile.yaml') && error.include?("'ai_assistance'") }, errors.inspect)
  end

  def test_legal_page_of_every_site_language_carries_the_ai_section
    # Given: the legal pages of this repository
    ProfileArtifactValidator::LANGUAGES.each do |language|
      path = REPO_CONTENT + (language == ProfileArtifactValidator::DEFAULT_LANGUAGE ? 'profile/site/legal.adoc' : "profile/site/#{language}/legal.adoc")
      assert path.file?, "no legal page for #{language}"

      # When: they are read per language
      text = path.read(encoding: 'UTF-8')

      # Then: each one has a section with the anchor the badge links to
      assert_match(/^\[##{Regexp.escape(ANCHOR)}\]\n==? \S/, text, path.to_s)
    end
  end

  # A rendered target with one German article and both legal pages. `page`
  # is the article's rendered HTML; `declared` its sidecar wording.
  def check_target(page:, declared: WORDING['de'], legal_de: %(<html lang="de"><h2 id="#{ANCHOR}">KI</h2></html>))
    Dir.mktmpdir('profile-ai-assistance-target') do |dir|
      root = Pathname.new(dir)
      profile = root + 'src-content/profile'
      (profile + 'site/articles').mkpath
      (profile + 'site/articles/example.adoc').write("= Example\n")
      extra = declared ? { ai_assistance: declared } : {}
      (profile + 'site/articles/example.profile.yaml').write(
        metadata('ART-904-example', 'src-content/profile/site/articles/example.adoc', **extra)
      )

      output = root + 'build/site'
      (output + 'articles').mkpath
      (output + 'en').mkpath
      (output + 'articles/example.html').write(page)
      (output + 'legal.html').write(legal_de)
      (output + 'en/legal.html').write(%(<html lang="en"><h2 id="#{ANCHOR}">AI</h2></html>))

      validator = ProfileArtifactValidator.new(root: root, profile_dir: profile)
      validator.ai_assistance_badge_findings(validator.scan_artifacts, output_root: output)
    end
  end

  def badge_html(href, text)
    %(<html lang="de"><header><a class="ai-assistance" href="#{href}">#{text}</a></header></html>)
  end

  def test_rendered_target_with_a_wrong_badge_fails_the_check
    faults = {
      'is missing although the article declares one' =>
        [{ page: '<html lang="de"><header></header></html>' }, /shows no AI assistance badge/],
      'shows other wording than the article declares' =>
        [{ page: badge_html("../legal.html##{ANCHOR}", 'KI-gestütztes Lektorat') }, /instead of 'Mit KI ausformuliert/],
      'links to the legal page of another language' =>
        [{ page: badge_html("../en/legal.html##{ANCHOR}", WORDING['de']) }, /a page in 'en' rather than the article's language 'de'/],
      'links to a section the legal page does not have' =>
        [{ page: badge_html("../legal.html##{ANCHOR}", WORDING['de']), legal_de: '<html lang="de"></html>' },
         /legal\.html has no section '##{ANCHOR}'/],
      'appears although the article declares none' =>
        [{ page: badge_html("../legal.html##{ANCHOR}", WORDING['de']), declared: nil }, /its article declares none/]
    }

    faults.each do |fault, (arguments, expected)|
      # Given: a rendered article whose badge <fault>
      # When: the rendered target is checked
      findings = check_target(**arguments)

      # Then: the check names the page and what is wrong
      assert(findings.any? { |finding| finding.start_with?('articles/example.html') || finding.include?('articles/example.html') },
             "#{fault}: #{findings.inspect}")
      assert(findings.any? { |finding| finding.match?(expected) }, "#{fault}: #{findings.inspect}")
    end
  end

  def test_rendered_target_with_matching_badges_passes_the_check
    # Given: a rendered article whose badge shows its wording and links to the AI section of its language
    # When: the rendered target is checked
    findings = check_target(page: badge_html("../legal.html##{ANCHOR}", WORDING['de']))

    # Then: the check reports nothing
    assert_empty findings
  end
end
