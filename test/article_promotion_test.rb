# frozen_string_literal: true

# Behaviour specification for the article promotion saga.
#
# Bridged to: features/article-promotion.feature. Each test method is named
# after the sanitized scenario title, with Given/When/Then comment anchors inside
# it. Every test builds two temporary Git repositories, so no real promotion is
# needed to test it.

require 'minitest/autorun'
require 'tmpdir'
require 'pathname'
require 'yaml'
require 'stringio'
require 'open3'

require_relative '../scripts/article-promotion'

class ArticlePromotionTest < Minitest::Test
  DIR = 'src-content/profile/site/articles/topic'

  def sh(root, *args)
    out, status = Open3.capture2e('git', '-C', root.to_s, *args)
    raise out unless status.success?

    out
  end

  def init_repo(root, files)
    files.each do |relative, content|
      path = Pathname.new(root).join(relative)
      path.dirname.mkpath
      path.binwrite(content)
    end
    sh(root, 'init', '-q')
    sh(root, 'config', 'user.email', 'test@example.invalid')
    sh(root, 'config', 'user.name', 'Test')
    sh(root, 'config', 'commit.gpgsign', 'false')
    sh(root, 'add', '-A')
    sh(root, 'commit', '-q', '-m', 'initial')
  end

  def sidecar(id, slug, status: 'private')
    {
      'id' => id, 'type' => 'Article', 'title' => slug, 'status' => status,
      'owner' => 'Test Owner', 'created' => '2026-01-01', 'reviewed' => false, 'generated' => false,
      'language' => 'de', 'audience' => ['employers'], 'channels' => ['website'],
      'source' => "#{DIR}/#{slug}.adoc", 'tags' => ['test'], 'skills' => ['Test'],
      'metadata_version' => ProfileArtifactValidator.supported_metadata_versions.first
    }.to_yaml
  end

  def article_files(id, slug, body, status: 'private')
    {
      "#{DIR}/#{slug}.adoc" => "= #{slug}\n:assetsdir: #{id}\n:imagesdir: {assetsdir}\n\n#{body}",
      "#{DIR}/#{slug}.profile.yaml" => sidecar(id, slug, status: status),
      "#{DIR}/#{id}/picture.webp" => 'binary'
    }
  end

  PUBLIC_BASE = {
    'src-content/profile/includes/i18n/ui-de.adoc' => ":ui_article_list_all: Alle Artikel\n",
    'src-content/profile/site/articles/articles.adoc' => "= Artikel\n"
  }.freeze

  def with_repos(private_files, public_files: {}, terms: nil)
    Dir.mktmpdir('promote-private') do |private_root|
      Dir.mktmpdir('promote-public') do |public_root|
        private_files = private_files.merge(ArticlePromotion::PRIVATE_TERMS_FILE => terms) if terms
        init_repo(private_root, private_files.merge('README.md' => "private\n"))
        init_repo(public_root, PUBLIC_BASE.merge(public_files))
        yield Pathname.new(private_root), Pathname.new(public_root)
      end
    end
  end

  def promote(private_root, public_root, ids)
    io = StringIO.new
    ok = ArticlePromotion.promote(private_root, public_root, ids, io: io, date: '2026-12-04')
    [ok, io.string]
  end

  def status(root)
    sh(root, 'status', '--porcelain')
  end

  def head(root)
    sh(root, 'rev-parse', 'HEAD').strip
  end

  def test_a_valid_private_article_is_moved_in_as_preview
    # Given: a private article with a comment block and an image, and no public article with its id
    body = "image::picture.webp[]\n\n////\nBeleg: private\n////\n\nText.\n"
    with_repos(article_files('ART-601-a', 'a', body)) do |private_root, public_root|
      heads = [head(private_root), head(public_root)]

      # When: it is promoted
      ok, out = promote(private_root, public_root, ['ART-601-a'])

      # Then: the public checkout stages the article with status preview and without the block
      assert ok, out
      staged = sh(public_root, 'diff', '--cached', '--name-only').lines.map(&:strip).sort
      assert_equal ["#{DIR}/ART-601-a/picture.webp", "#{DIR}/a.adoc", "#{DIR}/a.profile.yaml"], staged
      assert_equal 'preview', YAML.safe_load(public_root.join("#{DIR}/a.profile.yaml").read)['status']
      refute_includes public_root.join("#{DIR}/a.adoc").read, 'Beleg'

      # And: the private checkout stages its removal and keeps the block in a residual note
      refute private_root.join("#{DIR}/a.adoc").exist?
      residual = private_root.join('src-content/notes/promoted/ART-601-a.adoc')
      assert_includes residual.read, 'Beleg: private'
      assert_includes sh(private_root, 'diff', '--cached', '--name-status'), "D\t#{DIR}/a.adoc"

      # And: the private content root survives its last article
      assert private_root.join('src-content/profile/site').directory?
      assert_includes sh(private_root, 'diff', '--cached', '--name-only'), 'src-content/profile/site/.gitkeep'

      # And: nothing is committed in either checkout
      assert_equal heads, [head(private_root), head(public_root)]
    end
  end

  def test_an_article_that_fails_a_check_moves_nothing
    # Given: a private article that uses a private term in its prose
    with_repos(article_files('ART-602-b', 'b', "From manuscript.adoc.\n"), terms: "manuscript.adoc\n") do |private_root, public_root|
      # When: it is promoted
      ok, out = promote(private_root, public_root, ['ART-602-b'])

      # Then: the promotion is refused naming the failed check and neither checkout changes
      refute ok
      assert_includes out, 'REFUSED: private-only-material failed'
      assert_empty status(private_root)
      assert_empty status(public_root)
    end
  end

  def test_a_missing_sibling_checkout_is_refused
    # Given: no private checkout at the named path
    with_repos({}) do |private_root, public_root|
      missing = private_root.join('does-not-exist')

      # When: it is promoted
      ok, out = promote(missing, public_root, ['ART-603-c'])

      # Then: the promotion is refused naming the path and the public checkout does not change
      refute ok
      assert_includes out, missing.to_s
      assert_empty status(public_root)
    end
  end

  def test_an_interrupted_promotion_is_resumed
    # Given: a private article whose cleaned candidate is already in the public checkout
    files = article_files('ART-604-d', 'd', "Text.\n\n////\nprivate\n////\n")
    candidates = nil
    with_repos(files) do |private_root, public_root|
      candidates, = ArticlePromotion.candidates_for(private_root, ['ART-604-d'])
      ArticlePromotion.write_candidates(public_root, candidates)
      sh(public_root, 'add', '-A')
      sh(public_root, 'commit', '-q', '-m', 'public write of an interrupted promotion')
      public_head = head(public_root)

      # When: it is promoted
      ok, out = promote(private_root, public_root, ['ART-604-d'])

      # Then: the private side is finished and nothing new is written to the public checkout
      assert ok, out
      assert_includes out, 'RESUMED: ART-604-d'
      assert_empty status(public_root)
      assert_equal public_head, head(public_root)
      refute private_root.join("#{DIR}/d.adoc").exist?
      assert private_root.join('src-content/notes/promoted/ART-604-d.adoc').file?
    end
  end

  def test_a_real_collision_is_refused
    # Given: a public article holding the id of a different private article
    public_files = {
      'src-content/profile/site/articles/other/e.adoc' => "= Other\n",
      'src-content/profile/site/articles/other/e.profile.yaml' =>
        sidecar('ART-605-e', 'e', status: 'published').sub("#{DIR}/e.adoc", 'src-content/profile/site/articles/other/e.adoc')
    }
    with_repos(article_files('ART-605-e', 'e', "Mine.\n"), public_files: public_files) do |private_root, public_root|
      # When: it is promoted
      ok, out = promote(private_root, public_root, ['ART-605-e'])

      # Then: the promotion is refused naming the public artifact and neither checkout changes
      refute ok
      assert_includes out, 'src-content/profile/site/articles/other/e.profile.yaml'
      assert_empty status(private_root)
      assert_empty status(public_root)
    end
  end

  def test_a_completed_promotion_is_refused
    # Given: an article that is public and no longer private
    public_files = article_files('ART-606-f', 'f', "Text.\n", status: 'preview')
    with_repos({}, public_files: public_files) do |private_root, public_root|
      # When: it is promoted
      ok, out = promote(private_root, public_root, ['ART-606-f'])

      # Then: the promotion is refused as already promoted and neither checkout changes
      refute ok
      assert_includes out, 'ART-606-f is already promoted'
      assert_empty status(private_root)
      assert_empty status(public_root)
    end
  end
end
