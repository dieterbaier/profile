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
          'src-content/profile/includes/i18n/ui-de.adoc' => ":ui_article_list_all: Alle Artikel\n:ui_status_notice_preview_label: Vorabfassung.\n:ui_status_notice_preview_text: Noch nicht veröffentlicht.\n:ui_status_notice_private_label: Privater Entwurf.\n:ui_status_notice_private_text: Nicht öffentlich.\n",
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
    body = "include::{docfile}/../generated/{docname}-status.adoc[opts=optional]\n\n" \
           "image::picture.webp[]\n\n////\nprivate\n////\n"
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

  def public_article(id, slug, dir: 'src-content/profile/site/articles/other')
    {
      "#{dir}/#{slug}.adoc" => "= #{slug}\n",
      "#{dir}/#{slug}.profile.yaml" => sidecar(id, slug, status: 'published').sub("#{ARTICLE_DIR}/#{slug}.adoc", "#{dir}/#{slug}.adoc")
    }
  end

  def test_an_id_the_public_repository_already_uses_fails_before_the_overlay_is_written
    # Given: a public article with the same id as the private article
    with_trees(private_article('ART-808-h', 'h', "Text.\n"), public_files: public_article('ART-808-h', 'h')) do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-808-h'])

      # Then: targets-free fails naming the id and the public path, and the tree checks are skipped
      check = results.fetch('targets-free')
      assert check.failed?
      assert_includes check.details, 'ART-808-h is already used by src-content/profile/site/articles/other/h.profile.yaml in this repository'
      assert_equal 'SKIP', results.fetch('contract').status
    end
  end

  def test_a_public_article_at_the_same_path_fails_even_with_a_different_id
    # Given: a public article at the source path of a private article with a different id
    with_trees(private_article('ART-809-i', 'i', "Mine.\n"), public_files: public_article('ART-810-other', 'i', dir: ARTICLE_DIR)) do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-809-i'])

      # Then: targets-free fails naming the path that already exists
      check = results.fetch('targets-free')
      assert check.failed?
      assert_includes check.details, "#{ARTICLE_DIR}/i.adoc already exists in this repository"
      assert_includes check.details, "#{ARTICLE_DIR}/i.profile.yaml already exists in this repository"
    end
  end

  def test_two_articles_of_one_batch_with_the_same_target_fail
    # Given: two private articles that would write the same asset path
    files = private_article('ART-811-j', 'j', "J.\n").merge(private_article('ART-812-k', 'k', "K.\n"))
    files["#{ARTICLE_DIR}/k.profile.yaml"] = files["#{ARTICLE_DIR}/k.profile.yaml"].sub("#{ARTICLE_DIR}/k.adoc", "#{ARTICLE_DIR}/j.adoc")
    with_trees(files) do |private_root, public_root|
      # When: the promotion checks run for both together
      results, = results_for(private_root, public_root, %w[ART-811-j ART-812-k])

      # Then: targets-free fails naming the path and both ids
      check = results.fetch('targets-free')
      assert check.failed?
      assert(check.details.any? { |d| d.include?("#{ARTICLE_DIR}/j.adoc is written by ART-811-j and ART-812-k") }, check.details.inspect)
    end
  end

  def test_a_private_term_in_a_text_asset_fails_the_private_only_check
    # Given: a private article whose PlantUML asset uses a private term in a comment
    files = private_article('ART-813-l', 'l', "Text.\n", assets: { 'flow.puml' => "@startuml\n' from manuscript.adoc\n@enduml\n" })
    with_trees(files, terms: "manuscript.adoc\n") do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-813-l'])

      # Then: private-only-material fails naming the asset file, the line, and the term
      check = results.fetch('private-only-material')
      assert check.failed?
      assert_includes check.details, "#{ARTICLE_DIR}/ART-813-l/flow.puml:2: private term 'manuscript.adoc'"
    end
  end

  def test_an_asset_in_an_unsupported_format_is_refused
    # Given: a private article whose asset directory holds a file of an unsupported format
    files = private_article('ART-814-m', 'm', "Text.\n", assets: { 'notes.docx' => 'binary' })
    with_trees(files) do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-814-m'])

      # Then: private-only-material fails naming the file and the supported formats
      check = results.fetch('private-only-material')
      assert check.failed?
      assert(check.details.any? { |d| d.include?("ART-814-m/notes.docx: asset format '.docx' is not carried") && d.include?('.puml') })
    end
  end

  def test_comment_blocks_in_an_asciidoc_fragment_stay_private
    # Given: a private article whose AsciiDoc fragment holds a comment block
    files = private_article('ART-815-n', 'n', "Text.\n",
                            assets: { 'part.adoc' => "Public part.\n\n////\nBeleg: private\n////\n" })
    with_trees(files) do |private_root, public_root|
      # When: the promotion checks run
      results, candidates = results_for(private_root, public_root, ['ART-815-n'])

      # Then: the fragment is carried without the block, and the block is kept with the name of its file
      refute results.fetch('private-only-material').failed?, results.fetch('private-only-material').details.inspect
      fragment = candidates.first.files.find { |file| file.path.end_with?('ART-815-n/part.adoc') }
      assert_includes fragment.content, 'Public part.'
      refute_includes fragment.content, 'Beleg'
      block = candidates.first.removed_blocks.find { |b| b.text.include?('Beleg: private') }
      assert_equal "#{ARTICLE_DIR}/ART-815-n/part.adoc", block.file
    end
  end

  def test_an_article_in_the_place_of_the_generated_listing_pages_fails_before_the_overlay_is_written
    # Given: a private article whose output path lies among the generated listing pages, which do not exist yet
    listing_dir = 'src-content/profile/site/articles/lists'
    files = private_article('ART-816-o', 'all', "Text.\n").to_h do |path, content|
      [path.sub(ARTICLE_DIR, listing_dir), content.gsub(ARTICLE_DIR, listing_dir)]
    end
    with_trees(files) do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-816-o'])

      # Then: targets-free fails saying the path is reserved for the generated listing pages
      check = results.fetch('targets-free')
      assert check.failed?
      assert(check.details.any? { |d| d.include?('reserved for the generated listing pages') }, check.details.inspect)
      assert_equal 'SKIP', results.fetch('contract').status
    end
  end

  def test_a_finding_after_a_removed_comment_block_names_the_line_of_the_private_source
    # Given: a private article that uses a private term in prose after a comment block
    body = "Intro.\n\n////\nprivate\nnotes\n////\n\nTaken from manuscript.adoc.\n"
    with_trees(private_article('ART-815-p', 'p', body), terms: "manuscript.adoc\n") do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-815-p'])

      # Then: private-only-material names the line the term has in the private source, not in the cleaned text
      check = results.fetch('private-only-material')
      assert check.failed?
      assert_equal ["#{ARTICLE_DIR}/p.adoc:10: private term 'manuscript.adoc'"], check.details
    end
  end

  def test_an_unresolved_reference_after_a_removed_comment_block_names_the_line_of_the_private_source
    # Given: a private article asking for a missing image after a comment block
    body = "Intro.\n\n////\nprivate\n////\n\nimage::missing.webp[]\n"
    files = private_article('ART-816-q', 'q', body, assetsdir: 'ART-816-q', assets: { 'other.webp' => 'binary' })
    with_trees(files) do |private_root, public_root|
      # When: the promotion checks run
      results, = results_for(private_root, public_root, ['ART-816-q'])

      # Then: references-resolve names the line the image has in the private source, not in the cleaned text
      check = results.fetch('references-resolve')
      assert check.failed?
      assert(check.details.any? { |d| d.start_with?("#{ARTICLE_DIR}/q.adoc:11: missing.webp does not resolve") },
             check.details.inspect)
    end
  end
end
