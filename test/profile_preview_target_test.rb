# frozen_string_literal: true

# Behaviour specification bridge for the preview target, build/site-preview.
#
# Minitest is a classic (non-BDD) runner, so each test method name is a
# sanitized translation of a scenario title in features/preview-site-target.feature,
# with Given/When/Then comment anchors separating Arrange, Act, and Assert. The
# scenarios about indexing metadata are bridged in
# test/site_metadata_injector_test.rb, next to the injector they exercise.
#
# Each test builds an isolated temporary profile tree so the real repository is
# never touched.

require 'minitest/autorun'
require 'digest'
require 'fileutils'
require 'tmpdir'
require 'pathname'
require 'yaml'

require_relative '../scripts/validate-profile-metamodel'

class ProfilePreviewTargetTest < Minitest::Test
  UI_TERMS = ":ui_article_list_all: Alle Artikel\n" \
             ":ui_article_list_tag_prefix: Artikel mit dem Tag:\n" \
             ":ui_article_list_skill_prefix: Artikel zum Thema:\n"

  # Writes an isolated profile tree into `root` from lightweight artifact
  # descriptions.
  def write_tree(root, artifacts_spec)
    (root + 'includes/i18n').mkpath
    (root + 'includes/i18n/ui-de.adoc').write(UI_TERMS)

    artifacts_spec.each do |spec|
      slug = spec.fetch(:slug)
      (root + 'articles').mkpath
      source_rel = "articles/#{slug}.adoc"
      (root + source_rel).write("= #{spec.fetch(:title, slug)}\n" \
                                "include::{docfile}/../generated/{docname}-status.adoc[opts=optional]\n")
      (root + "articles/#{slug}.profile.yaml").write(metadata_yaml(spec, source_rel))
    end
  end

  def with_tree(artifacts_spec, target: 'preview')
    Dir.mktmpdir('profile-preview-test') do |dir|
      root = Pathname.new(dir)
      write_tree(root, artifacts_spec)
      validator = ProfileArtifactValidator.new(root: root, profile_dir: root, target: target)
      yield(validator, validator.scan_artifacts, root)
    end
  end

  def metadata_yaml(spec, source_rel)
    metadata = {
      'id' => spec.fetch(:id),
      'type' => 'Article',
      'title' => spec.fetch(:title, spec.fetch(:slug)),
      'status' => spec.fetch(:status),
      'owner' => 'Test Owner',
      'created' => '2026-01-01',
      'metadata_version' => ProfileArtifactValidator.supported_metadata_versions.first,
      'source' => source_rel
    }
    %i[tags previous next].each { |key| metadata[key.to_s] = spec[key] if spec.key?(key) }
    metadata.to_yaml
  end

  # The temporary tree has no src-content/profile/site, so the render root of
  # the preview target is named here instead of using the repository's own.
  def preview_render_roots
    [{ source_dir: 'articles', output_dir: 'out/site-preview', extension: '.html' }]
  end

  def write_output(root, relative_path)
    path = root + relative_path
    path.dirname.mkpath
    path.write("rendered\n")
  end

  def generated_text(root)
    Dir.glob((root + 'articles/**/*.adoc').to_s)
       .select { |path| path.include?('/generated/') || path.include?('/lists/') }
       .sort
       .map { |path| File.read(path) }
       .join("\n")
  end

  def digests(root)
    Dir.glob((root + '**/*').to_s, File::FNM_DOTMATCH)
       .select { |path| File.file?(path) }
       .sort
       .to_h { |path| [Pathname.new(path).relative_path_from(root).to_s, Digest::SHA256.file(path).hexdigest] }
  end

  def test_the_preview_target_renders_preview_and_published_articles
    # Given: a preview article and a published article
    spec = [
      { id: 'ART-7801-soon', slug: 'soon', status: 'preview' },
      { id: 'ART-7802-live', slug: 'live', status: 'published' }
    ]

    with_tree(spec) do |validator, artifacts, _root|
      # When: the preview article selection is computed
      result = validator.excluded_article_sources(artifacts, target: 'preview')

      # Then: neither of their sources is excluded from the preview target
      assert_empty result
    end
  end

  def test_an_article_of_any_other_status_is_kept_out_of_the_preview_target
    # Given: articles with the statuses draft, proposed, reviewed, private, archived, and deprecated
    statuses = ProfileArtifactValidator::STATUSES - %w[preview published]
    spec = statuses.each_with_index.map do |status, index|
      { id: "ART-#{7810 + index}-#{status}", slug: status, status: status }
    end

    with_tree(spec) do |validator, artifacts, _root|
      # When: the preview article selection is computed
      result = validator.excluded_article_sources(artifacts, target: 'preview')

      # Then: every one of their sources is excluded from the preview target
      assert_equal statuses.map { |status| "articles/#{status}.adoc" }.sort, result
    end
  end

  def test_listings_and_navigation_of_the_preview_target_offer_preview_articles
    # Given: a published article and a preview article sharing a tag
    spec = [
      { id: 'ART-7821-live', slug: 'live', title: 'Live', status: 'published', tags: %w[shared] },
      { id: 'ART-7822-soon', slug: 'soon', title: 'Soon', status: 'preview', tags: %w[shared] }
    ]

    with_tree(spec) do |validator, artifacts, root|
      # When: the article listings and navigation are generated for the preview target
      validator.generate_article_lists(artifacts)
      validator.generate_article_navigation(artifacts)

      # Then: the preview article appears in the listings, on its tag page, and among the related articles
      assert_includes (root + 'articles/generated/lists/recent.adoc').read, 'soon.html'
      assert_includes (root + 'articles/lists/all.adoc').read, 'soon.html'
      assert_includes (root + 'articles/lists/tag-shared.adoc').read, 'soon.html'
      assert_includes (root + 'articles/generated/live-navigation.adoc').read, 'soon.html'
    end
  end

  def test_a_series_link_to_a_part_the_preview_target_does_not_render_is_left_out
    # Given: a preview article whose previous part is published and whose next part is still a draft
    spec = [
      { id: 'ART-7871-first', slug: 'first', title: 'First', status: 'published' },
      { id: 'ART-7872-second', slug: 'second', title: 'Second', status: 'preview',
        previous: 'ART-7871-first', next: 'ART-7873-third' },
      { id: 'ART-7873-third', slug: 'third', title: 'Third', status: 'draft' }
    ]

    with_tree(spec) do |validator, artifacts, root|
      # When: the article navigation is generated for the preview target
      validator.generate_article_navigation(artifacts)
      navigation = (root + 'articles/generated/second-navigation.adoc').read

      # Then: it links the published part and not the draft
      assert_includes navigation, 'href="first.html" rel="prev"'
      refute_includes navigation, 'third.html'
      refute_includes navigation, 'rel="next"'
    end
  end

  def test_generating_for_the_preview_target_leaves_the_public_tree_untouched
    # Given: a public tree whose listings were generated for the public target and a staged copy of it
    spec = [
      { id: 'ART-7831-live', slug: 'live', title: 'Live', status: 'published', tags: %w[shared] },
      { id: 'ART-7832-soon', slug: 'soon', title: 'Soon', status: 'preview', tags: %w[shared] }
    ]

    Dir.mktmpdir('profile-preview-test') do |dir|
      public_root = Pathname.new(dir) + 'public'
      staged_root = Pathname.new(dir) + 'staged'
      write_tree(public_root, spec)
      public_validator = ProfileArtifactValidator.new(root: public_root, profile_dir: public_root)
      public_artifacts = public_validator.scan_artifacts
      public_validator.generate_article_lists(public_artifacts)
      public_validator.generate_article_navigation(public_artifacts)
      before = digests(public_root)
      FileUtils.cp_r(public_root, staged_root)

      # When: the listings and navigation are generated for the preview target in the staged copy
      preview_validator = ProfileArtifactValidator.new(root: staged_root, profile_dir: staged_root, target: 'preview')
      preview_artifacts = preview_validator.scan_artifacts
      preview_validator.generate_article_lists(preview_artifacts)
      preview_validator.generate_article_navigation(preview_artifacts)

      # Then: the public tree is unchanged and still lists the published article only
      assert_equal before, digests(public_root)
      refute_includes generated_text(public_root), 'soon.html'
      assert_includes generated_text(public_root), 'live.html'
      assert_includes generated_text(staged_root), 'soon.html'
    end
  end

  def test_output_of_an_article_the_preview_target_must_not_carry_is_reported
    # Given: a rendered preview target holding the page of a draft
    spec = [
      { id: 'ART-7841-soon', slug: 'soon', status: 'preview' },
      { id: 'ART-7842-draft', slug: 'draft', status: 'draft' }
    ]

    with_tree(spec) do |validator, artifacts, root|
      write_output(root, 'out/site-preview/soon.html')
      write_output(root, 'out/site-preview/draft.html')

      # When: the rendered preview target is checked
      result = validator.unexpected_target_outputs(artifacts, target: 'preview', render_roots: preview_render_roots)

      # Then: the draft's page is reported
      assert_equal ['out/site-preview/draft.html'], result
    end
  end

  def test_a_preview_target_that_lacks_an_article_it_must_carry_is_reported
    # Given: a rendered preview target holding the published article but not the preview article
    spec = [
      { id: 'ART-7851-live', slug: 'live', status: 'published' },
      { id: 'ART-7852-soon', slug: 'soon', status: 'preview' },
      { id: 'ART-7853-draft', slug: 'draft', status: 'draft' }
    ]

    with_tree(spec) do |validator, artifacts, root|
      write_output(root, 'out/site-preview/live.html')

      # When: the rendered preview target is checked for completeness
      result = validator.missing_target_outputs(artifacts, target: 'preview', render_roots: preview_render_roots)

      # Then: the missing page of the preview article is reported
      assert_equal ['out/site-preview/soon.html'], result
    end
  end

  def test_a_complete_preview_target_is_accepted
    # Given: a rendered preview target holding the pages of its preview and published articles
    spec = [
      { id: 'ART-7861-live', slug: 'live', status: 'published' },
      { id: 'ART-7862-soon', slug: 'soon', status: 'preview' },
      { id: 'ART-7863-draft', slug: 'draft', status: 'draft' }
    ]

    with_tree(spec) do |validator, artifacts, root|
      write_output(root, 'out/site-preview/live.html')
      write_output(root, 'out/site-preview/soon.html')

      # When: the rendered preview target is checked for completeness
      result = validator.missing_target_outputs(artifacts, target: 'preview', render_roots: preview_render_roots)

      # Then: nothing is reported
      assert_empty result
    end
  end
end
