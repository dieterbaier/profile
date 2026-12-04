# frozen_string_literal: true

# Behaviour specification for the article promotion checks.
#
# Bridged to: features/article-promotion-checks.feature. Each test method is
# named after the sanitized scenario title, with Given/When/Then comment anchors
# inside it. Each test builds an isolated private and public tree.

require 'minitest/autorun'
require 'tmpdir'
require 'pathname'
require 'yaml'

require_relative '../scripts/article-promotion'

class ArticlePromotionChecksTest < Minitest::Test
  ARTICLE_DIR = 'src-content/profile/site/articles/topic'

  def sidecar(id, slug, status: 'private')
    {
      'id' => id, 'type' => 'Article', 'title' => slug, 'status' => status,
      'owner' => 'Test Owner', 'created' => '2026-01-01', 'reviewed' => false, 'generated' => false,
      'language' => 'de', 'audience' => ['employers'], 'channels' => ['website'],
      'source' => "#{ARTICLE_DIR}/#{slug}.adoc", 'tags' => ['test'], 'skills' => ['Test'],
      'metadata_version' => ProfileArtifactValidator.supported_metadata_versions.first
    }.to_yaml
  end

  def article(body, assetsdir: nil)
    header = "= Title\n"
    header += ":assetsdir: #{assetsdir}\n:imagesdir: {assetsdir}\n" if assetsdir
    "#{header}\n#{body}"
  end

  def write(root, files)
    files.each do |relative, content|
      path = Pathname.new(root).join(relative)
      path.dirname.mkpath
      path.write(content)
    end
  end

  # Yields [private_root, public_root].
  def with_trees(private_files, public_files: {}, terms: nil)
    Dir.mktmpdir('promotion-private') do |private_root|
      Dir.mktmpdir('promotion-public') do |public_root|
        write(public_root, {
          'src-content/profile/includes/i18n/ui-de.adoc' => ":ui_article_list_all: Alle Artikel\n",
          'src-content/profile/site/articles/articles.adoc' => "= Artikel\n"
        }.merge(public_files))
        write(private_root, private_files)
        write(private_root, ArticlePromotion::PRIVATE_TERMS_FILE => terms) if terms
        yield Pathname.new(private_root), Pathname.new(public_root)
      end
    end
  end

  def private_article(id, slug, body, status: 'private', assets: {}, assetsdir: nil)
    files = {
      "#{ARTICLE_DIR}/#{slug}.adoc" => article(body, assetsdir: assetsdir),
      "#{ARTICLE_DIR}/#{slug}.profile.yaml" => sidecar(id, slug, status: status)
    }
    assets.each { |name, content| files["#{ARTICLE_DIR}/#{id}/#{name}"] = content }
    files
  end

  def results_for(private_root, public_root, ids)
    results, candidates = ArticlePromotion.run_checks(private_root, public_root, ids)
    [results.to_h { |r| [r.name, r] }, candidates]
  end

  def test_comment_blocks_are_removed_from_the_promoted_source
    # Given: a private article with a comment block between two paragraphs
    body = "First.\n\n////\nBeleg: private source\n////\n\nSecond.\n"
    with_trees(private_article('ART-801-a', 'a', body)) do |private_root, _public_root|
      # When: the promotion candidate is built
      candidates, = ArticlePromotion.candidates_for(private_root, ['ART-801-a'])
      source = candidates.first.files.first.content

      # Then: the block is not in the candidate and is kept as private-only material
      refute_includes source, 'Beleg'
      refute_includes source, '////'
      assert_includes source, "First.\n\nSecond.\n"
      assert_equal ["Beleg: private source\n"], candidates.first.removed_blocks.map(&:text)
    end
  end

  def test_line_comments_travel_with_the_article
    # Given: a private article with a line comment
    body = "// Why this attribute is set.\nText.\n"
    with_trees(private_article('ART-802-b', 'b', body)) do |private_root, _public_root|
      # When: the promotion candidate is built
      candidates, = ArticlePromotion.candidates_for(private_root, ['ART-802-b'])

      # Then: the line comment is still in the candidate
      assert_includes candidates.first.files.first.content, '// Why this attribute is set.'
    end
  end

  def test_an_unclosed_comment_block_fails_the_private_only_check
    # Given: a private article whose comment block is never closed
    body = "Text.\n\n////\nnever closed\n"
    with_trees(private_article('ART-803-c', 'c', body)) do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-803-c'])

      # Then: private-only-material fails naming the line the block opens on
      check = results.fetch('private-only-material')
      assert check.failed?
      assert(check.details.any? { |d| d.include?('comment block opened on line 5 is never closed') })
    end
  end

  def test_a_private_term_outside_a_comment_block_fails_the_private_only_check
    # Given: a private term list and an article that uses one of its terms in prose
    body = "Taken from manuscript.adoc on the private branch.\n"
    with_trees(private_article('ART-804-d', 'd', body), terms: "# terms\nmanuscript.adoc\n") do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-804-d'])

      # Then: private-only-material fails naming the file, the line, and the term
      check = results.fetch('private-only-material')
      assert check.failed?
      assert_includes check.details, "#{ARTICLE_DIR}/d.adoc:3: private term 'manuscript.adoc'"
    end
  end

  def test_a_clean_article_passes_every_check
    # Given: a private article with a sidecar, an asset directory, and a comment block
    body = "image::picture.webp[]\n\n////\nprivate\n////\n"
    files = private_article('ART-805-e', 'e', body, assetsdir: 'ART-805-e', assets: { 'picture.webp' => 'binary' })
    with_trees(files) do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-805-e'])

      # Then: every automated check passes
      failed = results.values.select(&:failed?)
      assert_empty failed, failed.map { |r| "#{r.name}: #{r.details.join('; ')}" }.join("\n")
    end
  end

  def test_the_promoted_article_lands_as_preview_outside_the_public_target
    # Given: a private article whose status is private
    with_trees(private_article('ART-806-f', 'f', "Text.\n")) do |private_root, public_root|
      # When: the promotion checks run
      results, candidates = results_for(private_root, public_root, ['ART-806-f'])

      # Then: the candidate sidecar says preview and status-preview-not-public passes
      sidecar_file = candidates.first.files.find { |f| f.path.end_with?('.profile.yaml') }
      assert_equal 'preview', YAML.safe_load(sidecar_file.content, permitted_classes: [Date])['status']
      refute results.fetch('status-preview-not-public').failed?
    end
  end

  def test_an_image_that_only_resolves_privately_fails_the_reference_check
    # Given: a private article asking for an image that is not in its asset directory
    body = "image::missing.webp[]\n"
    files = private_article('ART-807-g', 'g', body, assetsdir: 'ART-807-g', assets: { 'other.webp' => 'binary' })
    with_trees(files) do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-807-g'])

      # Then: references-resolve fails naming the image
      check = results.fetch('references-resolve')
      assert check.failed?
      assert(check.details.any? { |d| d.include?('missing.webp does not resolve') })
    end
  end

  def test_an_id_the_public_repository_already_uses_fails_the_contract_check
    # Given: a public article with the same id as the private article
    public_files = {
      'src-content/profile/site/articles/other/h.adoc' => "= H\n",
      'src-content/profile/site/articles/other/h.profile.yaml' =>
        sidecar('ART-808-h', 'h', status: 'published').sub("#{ARTICLE_DIR}/h.adoc", 'src-content/profile/site/articles/other/h.adoc')
    }
    with_trees(private_article('ART-808-h', 'h', "Text.\n"), public_files: public_files) do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-808-h'])

      # Then: contract fails naming the id
      check = results.fetch('contract')
      assert check.failed?
      assert(check.details.any? { |d| d.include?('ART-808-h') })
    end
  end
end
