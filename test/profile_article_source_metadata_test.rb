# frozen_string_literal: true

# Behaviour specification for requiring Article metadata in the article tree.
#
# Bridged to: features/article-source-metadata.feature. Each test method is named
# after the sanitized scenario title, with Given/When/Then comment anchors inside
# it. Each test builds an isolated temporary profile tree.

require 'minitest/autorun'
require 'tmpdir'
require 'pathname'
require 'yaml'

require_relative '../scripts/validate-profile-metamodel'

class ProfileArticleSourceMetadataTest < Minitest::Test
  def with_tree(files)
    Dir.mktmpdir('profile-source-metadata-test') do |dir|
      root = Pathname.new(dir)
      files.each do |relative, body|
        path = root + relative
        path.dirname.mkpath
        path.write(body)
      end
      validator = ProfileArtifactValidator.new(root: root, profile_dir: root)
      validator.validate
      yield(validator.errors.select { |error| error.include?('no Article metadata names it') })
    end
  end

  def metadata(id, source, front_matter: false)
    yaml = {
      'id' => id,
      'type' => 'Article',
      'title' => id,
      'status' => 'published',
      'owner' => 'Test Owner',
      'created' => '2026-01-01',
      'reviewed' => false,
      'generated' => false,
      'language' => 'de',
      'audience' => ['employers'],
      'channels' => ['website'],
      'source' => (front_matter ? nil : source),
      'tags' => ['test'],
      'skills' => ['Test'],
      'metadata_version' => ProfileArtifactValidator.supported_metadata_versions.first
    }.compact.to_yaml
    front_matter ? "#{yaml}---\n= #{id}\n" : yaml
  end

  def test_an_article_source_without_metadata_fails_validation
    # Given: an adoc file in the article tree with neither sidecar nor front matter
    files = { 'site/articles/topic/forgotten.adoc' => "= Forgotten\n" }

    with_tree(files) do |errors|
      # When: the profile metadata is validated
      # Then: validation fails naming that file
      assert_equal 1, errors.length
      assert_includes errors.first, 'site/articles/topic/forgotten.adoc'
    end
  end

  def test_an_article_source_with_a_sidecar_passes
    # Given: an article in the article tree with a profile.yaml sidecar
    files = {
      'site/articles/topic/real.adoc' => "= Real\n",
      'site/articles/topic/real.profile.yaml' => metadata('ART-901-real', 'site/articles/topic/real.adoc')
    }

    with_tree(files) do |errors|
      # When: the profile metadata is validated
      # Then: no error names that article
      assert_empty errors
    end
  end

  def test_an_article_source_with_front_matter_passes
    # Given: an article in the article tree whose metadata is front matter
    files = { 'site/articles/topic/inline.adoc' => "#{metadata('ART-902-inline', nil, front_matter: true)}" }

    with_tree(files) do |errors|
      # When: the profile metadata is validated
      # Then: no error names that article
      assert_empty errors
    end
  end

  def test_the_named_exceptions_do_not_fail
    # Given: the landing page, listing pages, an asciidoctorconfig, and a generated include in the article tree
    files = {
      'site/articles/articles.adoc' => "= Artikel\n",
      'site/articles/lists/all.adoc' => "= Alle\n",
      'site/articles/.asciidoctorconfig.adoc' => ":x: y\n",
      'site/articles/topic/.asciidoctorconfig.adoc' => ":x: y\n",
      'site/articles/generated/lists/recent.adoc' => "* recent\n",
      'site/articles/topic/generated/a-navigation.adoc' => "nav\n"
    }

    with_tree(files) do |errors|
      # When: the profile metadata is validated
      # Then: none of them is reported
      assert_empty errors
    end
  end

  def test_an_article_tree_of_another_language_is_checked_too
    # Given: an adoc file without metadata in the English article tree
    files = { 'site/en/articles/topic/forgotten.adoc' => "= Forgotten\n" }

    with_tree(files) do |errors|
      # When: the profile metadata is validated
      # Then: validation fails naming that file
      assert_equal 1, errors.length
      assert_includes errors.first, 'site/en/articles/topic/forgotten.adoc'
    end
  end

  def test_a_file_inside_an_article_asset_directory_belongs_to_its_article
    # Given: an adoc fragment inside the asset directory of an article
    files = {
      'site/articles/topic/real.adoc' => "= Real\n",
      'site/articles/topic/real.profile.yaml' => metadata('ART-903-real', 'site/articles/topic/real.adoc'),
      'site/articles/topic/ART-903-real/diagram-legend.adoc' => "legend\n"
    }

    with_tree(files) do |errors|
      # When: the profile metadata is validated
      # Then: it is not reported as a source without metadata
      assert_empty errors
    end
  end

  def test_a_fragment_in_an_asset_directory_is_rendered_by_no_target
    # Given: an adoc fragment inside the asset directory of a published and of a preview article
    files = {
      'site/articles/topic/live.adoc' => "= Live\n",
      'site/articles/topic/live.profile.yaml' => metadata('ART-904-live', 'site/articles/topic/live.adoc'),
      'site/articles/topic/ART-904-live/part.adoc' => "part\n",
      'site/articles/topic/draft.adoc' => "= Draft\n",
      'site/articles/topic/draft.profile.yaml' =>
        metadata('ART-905-draft', 'site/articles/topic/draft.adoc').sub('status: published', 'status: preview'),
      'site/articles/topic/ART-905-draft/part.adoc' => "part\n"
    }

    Dir.mktmpdir('profile-fragment-test') do |dir|
      root = Pathname.new(dir)
      files.each do |relative, body|
        (root + relative).dirname.mkpath
        (root + relative).write(body)
      end
      validator = ProfileArtifactValidator.new(root: root, profile_dir: root)
      artifacts = validator.scan_artifacts

      ProfileArtifactValidator::TARGET_STATUSES.each_key do |target|
        # When: the source selection of every target is computed
        excluded = validator.excluded_article_sources(artifacts, target: target)

        # Then: both fragments are excluded from every target, and the published article is not
        assert_includes excluded, 'site/articles/topic/ART-904-live/part.adoc', target
        assert_includes excluded, 'site/articles/topic/ART-905-draft/part.adoc', target
        refute_includes excluded, 'site/articles/topic/live.adoc', target
      end
    end
  end
end
