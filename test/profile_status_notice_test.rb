# frozen_string_literal: true

# Behaviour specification bridge for the article status notice.
#
# Minitest is a classic (non-BDD) runner, so each test method name is a
# sanitized translation of a scenario title in
# features/article-status-notice.feature, with Given/When/Then comment anchors
# separating Arrange, Act, and Assert. Each test builds an isolated temporary
# profile tree so the real repository is never touched, except the scenario
# about this repository's own interface terms, which only reads them.

require 'minitest/autorun'
require 'tmpdir'
require 'pathname'
require 'yaml'
require 'open3'

require_relative '../scripts/validate-profile-metamodel'

class ProfileStatusNoticeTest < Minitest::Test
  SCRIPT = File.expand_path('../scripts/validate-profile-metamodel.rb', __dir__)
  REPO_I18N = Pathname.new(File.expand_path('../src-content/profile/includes/i18n', __dir__))
  STATUS_INCLUDE = "include::{docfile}/../generated/{docname}-status.adoc[opts=optional]\n"
  NOTICE_TERMS = ":ui_status_notice_preview_label: Vorabfassung.\n" \
                 ":ui_status_notice_preview_text: Noch nicht veröffentlicht.\n" \
                 ":ui_status_notice_private_label: Privater Entwurf.\n" \
                 ":ui_status_notice_private_text: Nicht öffentlich.\n"

  # One article per status, in a tree shaped like this repository's profile
  # directory. `terms` and `include` let a scenario take one of them away.
  def with_articles(statuses, terms: NOTICE_TERMS, include: true)
    Dir.mktmpdir('profile-status-notice-test') do |dir|
      root = Pathname.new(dir)
      (root + 'includes/i18n').mkpath
      (root + 'includes/i18n/ui-de.adoc').write(":ui_nav_home: Home\n#{terms}")

      (root + 'site/articles').mkpath
      statuses.each do |status|
        (root + "site/articles/#{status}.adoc").write("= #{status}\n#{include ? STATUS_INCLUDE : ''}\nText.\n")
        (root + "site/articles/#{status}.profile.yaml").write(metadata("ART-900-#{status}", status, "site/articles/#{status}.adoc"))
      end

      validator = ProfileArtifactValidator.new(root: root, profile_dir: root)
      artifacts = validator.validate
      yield(validator, artifacts, root)
    end
  end

  def metadata(id, status, source)
    {
      'id' => id, 'type' => 'Article', 'title' => id, 'status' => status,
      'owner' => 'Test Owner', 'created' => '2026-01-01', 'language' => 'de', 'source' => source,
      'metadata_version' => ProfileArtifactValidator.supported_metadata_versions.first
    }.to_yaml
  end

  def notice(root, status)
    path = root + "site/articles/generated/#{status}-status.adoc"
    assert path.file?, "expected a status notice file for the #{status} article"
    path.read
  end

  def ui_keys(path)
    path.read(encoding: 'UTF-8').scan(/^:(ui_[a-z0-9_]+):/).flatten
  end

  def test_preview_article_shows_the_preview_notice
    # Given: an article with status preview
    with_articles(%w[preview]) do |validator, artifacts, root|
      assert_empty validator.errors

      # When: the status notices are generated
      validator.generate_status_notices(artifacts)

      # Then: its notice uses the preview wording from the interface terms
      generated = notice(root, 'preview')
      assert_includes generated, '{ui_status_notice_preview_label}'
      assert_includes generated, '{ui_status_notice_preview_text}'
      assert_includes generated, 'class="status-notice status-notice-preview"'
      assert_includes generated, '[subs="attributes"]'
    end
  end

  def test_private_article_shows_the_private_notice
    # Given: an article with status private
    with_articles(%w[private]) do |validator, artifacts, root|
      # When: the status notices are generated
      validator.generate_status_notices(artifacts)

      # Then: its notice uses the private wording, which differs from the preview wording
      generated = notice(root, 'private')
      assert_includes generated, '{ui_status_notice_private_label}'
      assert_includes generated, '{ui_status_notice_private_text}'
      refute_includes generated, 'ui_status_notice_preview'
    end
  end

  def test_published_article_shows_no_notice
    # Given: an article with status published
    with_articles(%w[published]) do |validator, artifacts, root|
      # When: the status notices are generated
      validator.generate_status_notices(artifacts)

      # Then: its status notice file is empty
      assert_equal '', notice(root, 'published')
    end
  end

  def test_notice_wording_exists_in_every_site_language
    # Given: the interface terms of this repository
    expected = ProfileArtifactValidator::NOTICE_STATUSES.flat_map do |status|
      %W[ui_status_notice_#{status}_label ui_status_notice_#{status}_text]
    end
    refute_empty expected

    ProfileArtifactValidator::LANGUAGES.each do |language|
      # When: they are read per language
      keys = ui_keys(REPO_I18N + "ui-#{language}.adoc")

      # Then: each language defines a label and a text for every status a target renders before publication
      assert_empty expected - keys, "ui-#{language}.adoc lacks status notice terms"
    end
  end

  def test_unfinished_article_without_the_notice_include_fails_validation
    # Given: an article with status preview whose source does not include its status notice
    with_articles(%w[preview], include: false) do |validator, _artifacts, _root|
      # When: the profile metadata is validated (done while the tree is built)

      # Then: validation fails naming the article and the include line it needs
      assert(validator.errors.any? do |error|
        error.include?('site/articles/preview.adoc') && error.include?('generated/{docname}-status.adoc')
      end, validator.errors.inspect)
    end
  end

  def test_missing_notice_wording_fails_validation
    # Given: an article with status private and interface terms without the private notice
    preview_only = NOTICE_TERMS.lines.grep(/preview/).join
    with_articles(%w[private], terms: preview_only) do |validator, _artifacts, _root|
      # When: the profile metadata is validated (done while the tree is built)

      # Then: validation fails naming the missing interface terms
      assert(validator.errors.any? do |error|
        error.include?('ui_status_notice_private_label') && error.include?('ui_status_notice_private_text')
      end, validator.errors.inspect)
    end
  end

  def test_notice_is_generated_for_the_private_tree_without_public_generators
    # Given: a private content root that uses this repository's includes
    Dir.mktmpdir('profile-private-content') do |content|
      Dir.mktmpdir('profile-private-includes') do |includes|
        root = Pathname.new(content)
        includes_root = Pathname.new(includes)
        (includes_root + 'i18n').mkpath
        (includes_root + 'i18n/ui-de.adoc').write(":ui_nav_home: Home\n#{NOTICE_TERMS}")
        articles = root + 'src-content/profile/site/articles'
        articles.mkpath
        %w[private preview].each do |status|
          (articles + "#{status}.adoc").write("= #{status}\n#{STATUS_INCLUDE}")
          (articles + "#{status}.profile.yaml").write(
            metadata("ART-900-#{status}", status, "src-content/profile/site/articles/#{status}.adoc")
          )
        end

        # When: only the status notices are generated for it
        _out, err, status = Open3.capture3(
          'ruby', SCRIPT, '--root', root.to_s, '--profile-dir', (root + 'src-content/profile').to_s,
          '--includes-dir', includes_root.to_s, '--generate-status-notices'
        )
        assert status.success?, "#{_out}\n#{err}"

        # Then: each of its articles gets a status notice
        assert_includes (articles + 'generated/private-status.adoc').read, '{ui_status_notice_private_label}'
        assert_includes (articles + 'generated/preview-status.adoc').read, '{ui_status_notice_preview_label}'

        # And: no generated file is written into the public includes tree
        refute (includes_root + 'generated').exist?, 'the private run wrote into the includes tree'
        assert_equal [], Dir.glob((articles + 'generated/*').to_s).map { |p| File.basename(p) }
                            .reject { |name| name.end_with?('-status.adoc') }
      end
    end
  end
end
