# frozen_string_literal: true

# Behaviour specification bridge for the CV section "Ausgewählte
# Veröffentlichungen" (issue #154).
#
# Minitest is a classic (non-BDD) runner, so each test method name is a
# sanitized translation of a scenario title in features/cv-publications.feature,
# with Given/When/Then comment anchors separating Arrange, Act, and Assert. Each
# test builds an isolated temporary profile tree so the real repository is never
# touched.

require 'minitest/autorun'
require 'tmpdir'
require 'pathname'
require 'date'
require 'yaml'

require_relative '../scripts/validate-profile-metamodel'

class ProfileCvPublicationsTest < Minitest::Test
  TODAY = Date.new(2026, 12, 6)

  # Builds a tree with a CV per language, the given articles, and optionally a
  # curated selection, and yields a validated validator.
  def with_profile(articles: [], selection: nil, cv_languages: %w[de], valid: true)
    Dir.mktmpdir('profile-cv-publications-test') do |dir|
      root = Pathname.new(dir)
      (root + 'includes/i18n').mkpath
      # A preview article needs its notice wording, the same contract the
      # validator enforces for every tree.
      notice = ":ui_status_notice_preview_label: Vorschau\n:ui_status_notice_preview_text: Unfertig.\n"
      (root + 'includes/i18n/ui-de.adoc').write(":ui_cv_publications: Ausgewählte Veröffentlichungen\n#{notice}")
      (root + 'includes/i18n/ui-en.adoc').write(":ui_cv_publications: Selected publications\n#{notice}")

      cv_languages.each do |language|
        rel_dir = language == 'de' ? 'cv' : "cv/#{language}"
        (root + rel_dir).mkpath
        (root + "#{rel_dir}/cv.adoc").write("= CV\n")
        (root + "#{rel_dir}/cv.profile.yaml").write(
          { 'id' => "CV-00#{cv_languages.index(language) + 1}-cv-#{language}", 'type' => 'CV', 'title' => 'CV',
            'status' => 'published', 'owner' => 'Test Owner', 'created' => '2026-01-01', 'language' => language,
            'metadata_version' => ProfileArtifactValidator.supported_metadata_versions.first,
            'source' => "#{rel_dir}/cv.adoc" }.to_yaml
        )
      end

      articles.each do |article|
        language = article.fetch(:language, 'de')
        rel_dir = language == 'de' ? 'articles' : "#{language}/articles"
        (root + rel_dir).mkpath
        source_rel = "#{rel_dir}/#{article.fetch(:slug)}.adoc"
        (root + source_rel).write("= #{article.fetch(:title, article.fetch(:slug))}\n" \
                                  "include::{docfile}/../generated/{docname}-status.adoc[opts=optional]\n")
        (root + "#{rel_dir}/#{article.fetch(:slug)}.profile.yaml").write(metadata_yaml(article, source_rel, language))
      end

      (root + 'cv/publications.yaml').write({ 'selected' => selection }.to_yaml) if selection

      validator = ProfileArtifactValidator.new(root: root, profile_dir: root)
      artifacts = validator.validate
      assert_empty validator.errors if valid
      yield(validator, artifacts, root)
    end
  end

  def metadata_yaml(article, source_rel, language)
    metadata = {
      'id' => article.fetch(:id),
      'type' => 'Article',
      'title' => article.fetch(:title, article.fetch(:slug)),
      'status' => article.fetch(:status, 'published'),
      'owner' => 'Test Owner',
      'created' => article.fetch(:created, '2026-01-01'),
      'language' => language,
      'metadata_version' => ProfileArtifactValidator.supported_metadata_versions.first,
      'source' => source_rel
    }
    metadata['published'] = article[:published] if article.key?(:published)
    metadata['translation_of'] = article[:translation_of] if article.key?(:translation_of)
    metadata['series_overview'] = article[:series_overview] if article.key?(:series_overview)
    metadata.to_yaml
  end

  def fragment(root, language = 'de')
    path = root + "includes/generated/cv/publications-#{language}.adoc"
    path.exist? ? path.read : nil
  end

  # Link targets in the order the fragment lists them.
  def listed(root, language = 'de')
    fragment(root, language).to_s.scan(/^\* link:([^\[]+)\[/).flatten
  end

  def article_href(slug, language = 'de')
    prefix = language == 'de' ? '' : "#{language}/"
    "{cv-publications-base}/#{prefix}articles/#{slug}.html"
  end

  def external(url, published: nil, title: 'Ein Beitrag')
    entry = { 'title' => title, 'medium' => 'IT-SPEKTRUM', 'issue' => '1/2027', 'url' => url }
    entry['published'] = published if published
    { 'external' => entry }
  end

  def test_curated_entries_appear_in_the_maintained_order
    # Given: a selection naming two published articles, the older one first
    articles = [
      { id: 'ART-101-old', slug: 'old', published: '2026-01-10' },
      { id: 'ART-102-new', slug: 'new', published: '2026-05-10' }
    ]
    selection = [{ 'article' => 'ART-101-old' }, { 'article' => 'ART-102-new' }]

    with_profile(articles: articles, selection: selection) do |validator, artifacts, root|
      # When: the CV publications are generated
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: the older article is listed before the newer one
      assert_equal [article_href('old'), article_href('new')], listed(root)
    end
  end

  def test_an_external_contribution_shows_title_medium_issue_and_link
    # Given: a selection naming an officially published external contribution
    url = 'https://www.example.org/artikel/spec'
    selection = [external(url, published: '2026-12-01', title: 'Wenn die Spec nicht reicht [Teil 1]')]

    with_profile(selection: selection) do |validator, artifacts, root|
      # When: the CV publications are generated
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: its entry links the title to its URL and names the medium and the issue
      text = fragment(root)
      assert_includes text, "* link:#{url}[Wenn die Spec nicht reicht [Teil 1\\]^] +\nIT-SPEKTRUM 1/2027"
      assert_includes text, '== {ui_cv_publications}'
    end
  end

  def test_free_places_are_filled_with_the_newest_published_articles_up_to_five
    # Given: a selection with one article and seven further published articles
    articles = (1..8).map do |i|
      { id: format('ART-1%02d-item', i), slug: "item-#{i}", published: format('2026-03-%02d', i) }
    end
    selection = [{ 'article' => 'ART-101-item' }]

    with_profile(articles: articles, selection: selection) do |validator, artifacts, root|
      # When: the CV publications are generated
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: the selected article is followed by the four newest further articles
      assert_equal %w[item-1 item-8 item-7 item-6 item-5].map { |slug| article_href(slug) }, listed(root)
      assert_includes fragment(root), "dieterbaier.eu, 08.03.2026\n"
    end
  end

  def test_filling_uses_only_documented_publication_dates
    # Given: no selection, a published article with a recent creation date but
    # no publication date, and an older article with a publication date
    articles = [
      { id: 'ART-101-undated', slug: 'undated', created: '2026-11-30' },
      { id: 'ART-102-dated', slug: 'dated', created: '2026-01-01', published: '2026-02-01' }
    ]

    with_profile(articles: articles) do |validator, artifacts, root|
      # When: the CV publications are generated
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: only the article with a publication date is listed
      assert_equal [article_href('dated')], listed(root)
      assert_includes fragment(root), "dieterbaier.eu, 01.02.2026"
    end
  end

  def test_a_selected_article_without_a_publication_date_is_listed_without_a_date
    # Given: a selection naming a published article that has no publication date
    articles = [{ id: 'ART-101-undated', slug: 'undated', created: '2026-11-30' }]
    selection = [{ 'article' => 'ART-101-undated' }]

    with_profile(articles: articles, selection: selection) do |validator, artifacts, root|
      # When: the CV publications are generated
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: its entry names the website but no date
      assert_equal [article_href('undated')], listed(root)
      assert_includes fragment(root), "[undated^] +\ndieterbaier.eu\n"
      refute_includes fragment(root), '30.11.2026'
    end
  end

  def test_fewer_suitable_articles_leave_the_list_shorter
    # Given: no selection and two published articles
    articles = [
      { id: 'ART-101-one', slug: 'one', published: '2026-02-01' },
      { id: 'ART-102-two', slug: 'two', published: '2026-03-01' }
    ]

    with_profile(articles: articles) do |validator, artifacts, root|
      # When: the CV publications are generated
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: the list shows exactly those two articles
      assert_equal [article_href('two'), article_href('one')], listed(root)
    end
  end

  def test_series_overviews_are_skipped_when_filling
    # Given: a published series overview that is the newest article and an older published article
    articles = [
      { id: 'ART-101-overview', slug: 'overview', published: '2026-06-01', series_overview: true },
      { id: 'ART-102-part', slug: 'part', published: '2026-02-01' }
    ]

    with_profile(articles: articles) do |validator, artifacts, root|
      # When: the CV publications are generated
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: only the older article is listed
      assert_equal [article_href('part')], listed(root)
    end
  end

  def test_a_contribution_appears_at_most_once
    # Given: a selection naming the same article twice and the same external URL twice
    url = 'https://www.example.org/artikel/spec'
    articles = [{ id: 'ART-101-twice', slug: 'twice', published: '2026-02-01' }]
    selection = [
      { 'article' => 'ART-101-twice' },
      external(url, published: '2026-11-01'),
      { 'article' => 'ART-101-twice' },
      external(url, published: '2026-11-01')
    ]

    with_profile(articles: articles, selection: selection) do |validator, artifacts, root|
      # When: the CV publications are generated
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: each of them is listed once and the filling does not repeat the article
      assert_equal [article_href('twice'), url], listed(root)
      assert(validator.warnings.any? { |warning| warning.include?("selects 'ART-101-twice', which is already selected") })
      assert(validator.warnings.any? { |warning| warning.include?("repeats the URL #{url}") })
    end
  end

  def test_published_translations_share_one_place_and_the_cv_language_wins
    # Given: a German article and its published English translation, the English one selected
    articles = [
      { id: 'ART-101-original', slug: 'original', published: '2026-02-01' },
      { id: 'ART-102-translation', slug: 'translation', language: 'en', published: '2026-04-01',
        translation_of: 'ART-101-original' }
    ]
    selection = [{ 'article' => 'ART-102-translation' }]

    with_profile(articles: articles, selection: selection, cv_languages: %w[de en]) do |validator, artifacts, root|
      # When: the CV publications are generated for German and for English
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: each CV lists the variant in its own language, and only one of the two
      assert_equal [article_href('original')], listed(root, 'de')
      assert_equal [article_href('translation', 'en')], listed(root, 'en')
    end
  end

  def test_drafts_and_previews_stay_out_even_when_selected
    # Given: a selection naming a draft article and a preview article
    articles = [
      { id: 'ART-101-draft', slug: 'draft', status: 'draft' },
      { id: 'ART-102-preview', slug: 'preview', status: 'preview' }
    ]
    selection = [{ 'article' => 'ART-101-draft' }, { 'article' => 'ART-102-preview' }]

    with_profile(articles: articles, selection: selection) do |validator, artifacts, root|
      # When: the CV publications are generated
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: neither article is listed and validation warns that they are not published
      assert_empty listed(root)
      refute_includes fragment(root), 'draft.html'
      refute_includes fragment(root), 'preview.html'
      assert(validator.warnings.any? { |warning| warning.include?("'ART-101-draft', which is draft") })
      assert(validator.warnings.any? { |warning| warning.include?("'ART-102-preview', which is preview") })
    end
  end

  def test_an_external_contribution_appears_only_after_its_official_publication
    # Given: external contributions without a publication date and with a future one
    undated = 'https://www.example.org/artikel/undated'
    dated = 'https://www.example.org/artikel/dated'
    selection = [external(undated), external(dated, published: '2027-01-15')]

    with_profile(selection: selection) do |validator, artifacts, root|
      # When: the CV publications are generated before that date
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: they are left out
      assert_empty listed(root)
      assert(validator.warnings.any? { |warning| warning.include?("has no 'published' date") })

      # When: the CV publications are generated on that date
      validator.generate_cv_publications(artifacts, today: Date.new(2027, 1, 15))

      # Then: the dated one is listed from its date on
      assert_equal [dated], listed(root)
    end
  end

  def test_an_invalid_selection_is_reported_by_validation
    # Given: a selection with an unknown article ID, an external entry without a URL, and external ids that are malformed or taken
    external = { 'title' => 'Mit Link', 'medium' => 'IT-SPEKTRUM', 'url' => 'https://medium.example/beitrag' }
    selection = [
      { 'article' => 'ART-999-missing' },
      { 'external' => { 'title' => 'Ohne Link', 'medium' => 'IT-SPEKTRUM' } },
      { 'external' => external.merge('id' => 'beitrag eins') },
      { 'external' => external.merge('id' => 'EXT-001-beitrag', 'url' => 'https://medium.example/a') },
      { 'external' => external.merge('id' => 'EXT-001-beitrag', 'url' => 'https://medium.example/b') }
    ]

    with_profile(selection: selection, valid: false) do |validator, _artifacts, _root|
      # When: the profile metadata is validated (done while building the tree)

      # Then: validation reports each of these entries
      assert(validator.errors.any? { |error| error.include?("entry 1 references unknown artifact 'ART-999-missing'") })
      assert(validator.errors.any? { |error| error.include?("entry 2 'external' is missing 'url'") })
      assert(validator.errors.any? { |error| error.include?("entry 3 'external' id must have the form of an artifact ID") })
      refute(validator.errors.any? { |error| error.include?('entry 4') })
      assert(validator.errors.any? { |error| error.include?("entry 5 'external' id 'EXT-001-beitrag' is already taken") })
    end
  end

  def test_nothing_to_show_writes_no_section
    # Given: no selection and no published article
    articles = [{ id: 'ART-101-draft', slug: 'draft', status: 'draft' }]

    with_profile(articles: articles) do |validator, artifacts, root|
      # When: the CV publications are generated
      validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: the CV fragment contains no heading
      refute_nil fragment(root)
      refute_includes fragment(root), '=='
      assert_empty listed(root)
    end
  end

  def test_the_section_is_generated_for_every_cv_language
    # Given: a CV in German and in English
    articles = [{ id: 'ART-101-one', slug: 'one', published: '2026-02-01' }]

    with_profile(articles: articles, cv_languages: %w[de en]) do |validator, artifacts, root|
      # When: the CV publications are generated
      paths = validator.generate_cv_publications(artifacts, today: TODAY)

      # Then: each language gets its own fragment
      assert_equal %w[publications-de.adoc publications-en.adoc], paths.map { |path| path.basename.to_s }
      assert_equal [article_href('one')], listed(root, 'en')
      assert_includes fragment(root, 'en'), "dieterbaier.eu, 01.02.2026, DE\n"
    end
  end
end
