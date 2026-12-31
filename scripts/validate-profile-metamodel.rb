#!/usr/bin/env ruby
# frozen_string_literal: true

require 'cgi'
require 'date'
require 'digest'
require 'fileutils'
require 'json'
require 'optparse'
require 'pathname'
require 'set'
require 'yaml'

class ProfileArtifactValidator
  REQUIRED = %w[id type title status owner created metadata_version].freeze
  PROPERTIES = %w[id type title status owner created updated published reviewed generated language translation_of translation_source_digest translation_divergence audience channels summary summary_de summary_en source tags skills previous next series_overview ai_assistance relations metadata_version].freeze
  TYPES = %w[ProfilePage Article ShortThought CV Project ProfessionalExperience Education Skill Contact ProfileFragment].freeze
  STATUSES = %w[draft proposed preview reviewed published private archived deprecated].freeze
  # Which article statuses each publication target renders. The target decides
  # what is built, not where a file sits in the tree, so an article is kept out
  # of a target by its own metadata and by nothing else.
  #
  # 'public' is the deployment of dieterbaier.eu and carries 'published' only.
  # The article-comment allowlist has always selected on that single status; a
  # wider definition here meant the repository held two answers to "is this
  # article public", and the stricter one was the one reaching an external
  # system.
  #
  # 'private' is the local reading target for the private repository. It carries
  # the statuses that exist before an article is public, plus the public ones, so
  # that the owner reads a draft in the same shape as a finished page. It is not
  # a deployment: the target is rendered locally and never published, which is
  # why a wider status set is safe here and would not be above.
  #
  # 'preview' is built from this repository alone and carries the public site
  # plus the articles promoted for review, so a preview article is read in the
  # context it will be published into. It is served without authentication
  # (ADR-011), which is why it never carries anything that is not already
  # public source here. Issue #78.
  TARGET_STATUSES = {
    'public' => %w[published].freeze,
    'preview' => %w[preview published].freeze,
    'private' => %w[private preview published].freeze
  }.freeze
  # Statuses whose articles are part of the public site: rendered, listed,
  # navigable, and offered as related-article suggestions.
  PUBLIC_STATUSES = TARGET_STATUSES.fetch('public')
  # Statuses a target renders although they are not published. Each one says so
  # at the top of the page, in wording of its own (issue #88, ADR-011). Derived
  # from the targets, so a target that starts rendering another status cannot do
  # so without interface terms for it.
  NOTICE_STATUSES = (TARGET_STATUSES.values.flatten.uniq - PUBLIC_STATUSES).sort.freeze
  STATUS_NOTICE_INCLUDE = 'generated/{docname}-status.adoc'
  # The directive as Asciidoctor executes it: at the start of the line, not
  # escaped, nothing after the attribute list.
  STATUS_NOTICE_DIRECTIVE = %r{\Ainclude::\{docfile\}/\.\./generated/\{docname\}-status\.adoc\[[^\]]*\]\s*\z}.freeze
  COMMENT_BLOCK_DELIMITER = %r{\A/{4,}\s*\z}.freeze
  # The section on the legal page of every site language that says how AI is
  # used in writing. Each article's AI assistance badge links here, so the id
  # is the same in every language and is part of the published address.
  AI_ASSISTANCE_ANCHOR = 'ai-writing'
  # The badge as the header template renders it (theme/doctitle.adoc).
  AI_ASSISTANCE_BADGE = %r{<a class="ai-assistance" href="([^"]*)">(.*?)</a>}m.freeze
  # Words per minute for the reading time estimate, by page language. German
  # words are longer on average, so the same text has fewer of them and is read
  # at fewer words per minute; one rate for both would make a translation look
  # longer than its original. Rounded values for attentive reading of technical
  # prose, not a measurement.
  READING_WORDS_PER_MINUTE = { 'de' => 200, 'en' => 230 }.freeze
  # Delimiters of blocks whose content is not read as prose: listings, literal
  # blocks (diagram sources), passthroughs and comment blocks.
  READING_VERBATIM_DELIMITER = %r{\A(?:-{4,}|\.{4,}|\+{4,}|/{4,})\z}.freeze
  # Lines that are markup rather than text: line comments, attribute entries,
  # directives, block macros and block attribute lines.
  READING_SKIPPED_LINE = %r{\A(?://|:[^:\s]+:|(?:include|image|video|audio|toc|ifdef|ifndef|ifeval|endif)::|\[.*\]\z)}.freeze
  # Ubiquitous tags carry no discriminating meaning across articles. They are
  # ignored when computing related-article tag overlap, and the validator warns
  # when an article relies on them. Keep meaningful topical tags (for example
  # docs-as-code) out of this list even when most articles currently share them.
  UBIQUITOUS_TAGS = %w[profile].freeze
  # Maximum number of "Könnte Sie auch interessieren" entries per article.
  RELATED_LIMIT = 5
  # Number of most recent articles shown on the article landing page.
  RECENT_LIMIT = 10
  # Curated selection behind the CV section "Ausgewählte Veröffentlichungen",
  # relative to the profile root. Optional: without it the section is filled
  # from published website articles alone. Issue #154.
  CV_PUBLICATIONS_FILE = 'cv/publications.yaml'
  # Total number of entries the CV section shows, curated and filled together.
  CV_PUBLICATIONS_LIMIT = 5
  CV_PUBLICATION_KEYS = %w[article external].freeze
  CV_EXTERNAL_KEYS = %w[id title medium issue url language published].freeze
  # How the CV names and links this website's own articles. The PDF needs an
  # absolute link; the HTML CV links relative to the site root like every page.
  CV_PUBLICATIONS_SITE_NAME = 'dieterbaier.eu'
  CV_PUBLICATIONS_SITE_URL = 'https://dieterbaier.eu'
  # Default display language for article listings when none is requested.
  DEFAULT_LANGUAGE = 'de'
  ARTICLE_COMMENTS_REPOSITORY = 'dieterbaier/profile-artikelkommentare'
  ARTICLE_COMMENTS_TEMPLATE = 'artikelkommentar.yml'
  # Concrete authoring languages. There is deliberately no 'mixed' value: a page
  # may only include fragments of its own language, so an artifact is always
  # written in exactly one language. Absent metadata means DEFAULT_LANGUAGE.
  LANGUAGES = %w[de en].freeze
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/
  CHANNELS = %w[website cv readme github gitlab pdf].freeze
  RELATION_TYPES = %w[addresses depends_on constrains refines supersedes conflicts_with mitigates introduces_risk affects verifies documents relates_to].freeze
  RELATION_STATUSES = %w[proposed reviewed accepted rejected].freeze
  RELATION_KEYS = %w[type target status rationale evidence reviewed].freeze
  ARTIFACT_ID_PATTERN = /\A[A-Z]+-[0-9]{3,}(-[a-z0-9]+)*\z/

  # The article trees, relative to the profile root: one per site language.
  # Every AsciiDoc source in them is an article and must say so through Article
  # metadata, or it is rendered with no status rule covering it. Issue #91.
  ARTICLE_TREE_GLOBS = ['site/articles', 'site/*/articles'].freeze

  # What an article tree holds besides articles. This is the one place the
  # exceptions are named, as fnmatch patterns relative to the article tree.
  ARTICLE_TREE_NON_ARTICLES = {
    'articles.adoc' => 'the article landing page of the tree',
    'lists/*.adoc' => 'listing pages the listing generator writes into source',
    '**/.asciidoctorconfig.adoc' => 'Asciidoctor configuration for the editor preview',
    '**/generated/**/*' => 'generated includes, excluded from every target'
  }.freeze
  TAG_PATTERN = /\A[A-Za-z0-9][A-Za-z0-9-]*\z/

  # Where the accepted metadata contract versions are declared.
  #
  # ADR-009 rests its contract-drift protection on an enforced version, and that
  # rule only holds while there is exactly one declaration of the accepted set.
  # It lives in the schema, next to the field it governs, and is read from there
  # rather than restated here. A build that borrows this repository as its
  # metamodel — the sibling-checkout arrangement ADR-009 accepts — reads the same
  # file to find out what that checkout accepts, without running this script.
  #
  # Resolved from this script's own directory and not from `--root`: the set
  # describes the validator, not the content under validation. Pointed at another
  # checkout's content, this one still answers with its own contract, which is
  # the whole point of enforcing the version.
  SCHEMA_PATH = Pathname.new(__dir__).join('..', 'metamodel', 'profile-artifact.schema.yaml').expand_path

  # Raised when the publication selection cannot name the source of an article
  # it has to exclude. It is deliberately fatal: see excluded_article_sources.
  class UnresolvableArticleSource < StandardError; end

  # Raised when the schema cannot say which contract versions are accepted.
  # Fatal by construction: a validator that cannot state its own contract cannot
  # enforce it, and falling back to a built-in default here would restore the
  # silent mismatch the field exists to prevent.
  class UnreadableMetadataContract < StandardError; end

  # Reads the accepted contract versions from the schema. A class method because
  # the answer belongs to the checkout rather than to a validation run, and
  # because a private build may want it without scanning any content.
  def self.supported_metadata_versions(schema_path = SCHEMA_PATH)
    schema_path = Pathname.new(schema_path)
    raise UnreadableMetadataContract, "metamodel schema not found: #{schema_path}" unless schema_path.file?

    schema = YAML.safe_load(schema_path.read, aliases: false)
    versions = schema.is_a?(Hash) ? schema.dig('properties', 'metadata_version', 'enum') : nil
    unless versions.is_a?(Array) && !versions.empty? && versions.all? { |version| version.is_a?(String) }
      raise UnreadableMetadataContract,
            "#{schema_path} declares no metadata_version enum of strings; " \
            'the accepted contract versions are undefined'
    end

    versions.map(&:freeze).freeze
  rescue Psych::SyntaxError => e
    raise UnreadableMetadataContract, "#{schema_path} is not valid YAML: #{e.message.lines.first.strip}"
  end

  Artifact = Struct.new(:path, :metadata, keyword_init: true)
  attr_reader :errors, :warnings, :root, :profile_dir, :includes_dir, :target

  # `includes_dir` is where the shared interface terms, images, and docheader
  # live. It defaults to the content root's own `includes`, which is what the
  # public tree has. A content root that owns no includes passes the tree that
  # does: ADR-009 lets the private repository hold content only, so its build
  # reads the public checkout's includes rather than keeping a copy that would
  # drift.
  #
  # `target` is the publication target the generators write for. It decides
  # which articles the listings and related-article suggestions offer, and
  # nothing else: validation rules about what may be published, the CV
  # selection, and the comment allowlist stay tied to the public statuses
  # whatever target is generated. The public target is the default, so a run
  # that names none writes exactly what it always wrote.
  def initialize(root:, profile_dir:, includes_dir: nil, target: 'public')
    @root = Pathname.new(root).expand_path
    @profile_dir = Pathname.new(profile_dir).expand_path
    @includes_dir = Pathname.new(includes_dir || @profile_dir.join('includes')).expand_path
    @target = target
    @listed_statuses = TARGET_STATUSES.fetch(target) do
      raise ArgumentError, "unknown publication target '#{target}'"
    end
    @errors = []
    @warnings = []
  end

  def validate
    artifacts = scan
    validate_fields(artifacts)
    validate_ids(artifacts)
    validate_relations(artifacts)
    validate_series(artifacts)
    validate_languages(artifacts)
    validate_translations(artifacts)
    validate_ui_terms(artifacts)
    validate_link_references(artifacts)
    validate_article_assets(artifacts)
    validate_article_sources_have_metadata(artifacts)
    validate_article_sources_include_status_notice(artifacts)
    validate_fragment_languages
    validate_cv_publications(artifacts)
    artifacts
  end

  def generate(artifacts, output:)
    output_path = @root.join(output)
    FileUtils.mkdir_p(output_path.dirname)
    output_path.write(render_index(artifacts, output_path))
    output_path
  end

  # Writes one navigation include per article into a `generated/` directory next
  # to the article (for example .../architecture/generated/<slug>-navigation.adoc).
  # Placing the file beside its article keeps the filename unique per directory,
  # so articles that share a basename in different directories never collide, and
  # the fixed `include::generated/{docname}-navigation.adoc` resolves per article.
  # Each file holds previous/next series links and up to RELATED_LIMIT related
  # articles, or stays empty when nothing applies. Returns the written paths.
  def generate_article_navigation(artifacts)
    articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }
    by_id = articles.each_with_object({}) { |article, index| index[article.metadata['id']] = article }

    clean_generated_navigation

    articles.map do |article|
      nav_dir = article_source_path(article).dirname.join('generated')
      FileUtils.mkdir_p(nav_dir)
      nav_path = nav_dir.join("#{article_slug(article)}-navigation.adoc")
      nav_path.write(render_navigation(article, articles, by_id), encoding: 'UTF-8')
      nav_path
    end
  end

  # Writes one tag-list include per article into the same adjacent `generated/`
  # directory used by article navigation. Links are relative to the article and
  # lead to the tag listing of the article's own language, because listings are
  # generated per language and tags may differ between an original and its
  # translation.
  def generate_article_tag_includes(artifacts)
    articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }
    return [] if articles.empty?

    clean_generated_tag_includes

    articles.group_by { |article| artifact_language(article) }.flat_map do |_language, same_language|
      articles_dir = articles_base_dir(same_language)
      same_language.map do |article|
        tags_dir = article_source_path(article).dirname.join('generated')
        FileUtils.mkdir_p(tags_dir)
        tags_path = tags_dir.join("#{article_slug(article)}-tags.adoc")
        tags_path.write(render_article_tags(article, articles_dir), encoding: 'UTF-8')
        tags_path
      end
    end
  end

  # Writes the progressive-enhancement block used to create and display GitHub
  # issues for an article. The optional issue list is loaded by a local script
  # only after the reader explicitly requests it.
  def generate_article_comment_includes(artifacts)
    articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }

    clean_generated_comment_includes

    articles.map do |article|
      comments_dir = article_source_path(article).dirname.join('generated')
      FileUtils.mkdir_p(comments_dir)
      comments_path = comments_dir.join("#{article_slug(article)}-comments.adoc")
      comments_path.write(render_article_comments(article), encoding: 'UTF-8')
      comments_path
    end
  end

  # Writes the stable IDs of articles eligible for the public website. The
  # deployment workflow synchronizes this allowlist to the comments repository,
  # where its issue workflow uses it for semantic article-ID validation.
  def generate_article_comment_allowlist(artifacts, output:)
    article_ids = artifacts.select do |artifact|
      metadata = artifact.metadata
      metadata['type'] == 'Article' && metadata['status'] == 'published' &&
        Array(metadata['channels']).include?('website')
    end.map { |article| article.metadata['id'] }.sort

    output_path = root.join(output)
    FileUtils.mkdir_p(output_path.dirname)
    output_path.write(JSON.pretty_generate({ 'schema_version' => 1, 'article_ids' => article_ids }) + "\n", encoding: 'UTF-8')
    output_path
  end

  # Artifacts as they are on disk, without validating them. The build asks for
  # the publication selection while it configures itself, long before the
  # validator task runs, and a metadata error must be reported by that task
  # rather than by every Gradle invocation.
  def scan_artifacts
    scan
  end

  # The article sources a publication target must not render, as
  # repository-relative paths.
  #
  # The build excludes rather than includes because the site tree holds more
  # than articles: profile pages, the toolkit page, legal, and generated
  # list pages carry no article status and must keep rendering. An include list
  # would have to enumerate all of them and would silently drop whatever it
  # forgot; an exclude list only ever names articles that metadata rules out.
  #
  # Language variants are separate artifacts with their own status, so a
  # translation is selected on its own metadata and never inherits the status of
  # the article it was translated from.
  def excluded_article_sources(artifacts, target:)
    allowed = TARGET_STATUSES.fetch(target) do
      raise ArgumentError, "unknown publication target '#{target}'"
    end

    excluded = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }
                        .reject { |article| allowed.include?(article.metadata['status']) }

    unresolved = excluded.reject { |article| article_source_path(article).file? }
    unless unresolved.empty?
      # Fail closed. This selection is the only thing keeping an unpublished
      # article out of the target, and an article whose source cannot be named
      # cannot be kept out of anything. Continuing here would produce a list
      # that looks complete and silently omits exactly the articles that must
      # not be rendered, so the build stops instead.
      named = unresolved.map do |article|
        "#{relative(article.path)} (#{article.metadata['status']}) -> #{relative(article_source_path(article))}"
      end.sort
      raise UnresolvableArticleSource,
            "cannot determine the source file of #{unresolved.length} article(s) that must be excluded " \
            "from the '#{target}' target:\n  #{named.join("\n  ")}"
    end

    (excluded.map { |article| relative(article_source_path(article)) } + asset_fragment_sources).uniq.sort
  end

  # An `.adoc` inside a directory named like an artifact belongs to that
  # article's own assets: a fragment that the article pulls in with include::.
  # No target renders it as a page of its own, whatever the article's status,
  # so it is excluded from every target here. Otherwise the `**/*.adoc` render
  # source would turn a fragment of a preview article into a public page
  # (#141 review). The same predicate exempts it from the metadata rule.
  def asset_fragment_sources
    site = profile_dir.join('site')
    return [] unless site.directory?

    Pathname.glob(site.join('**', '*.adoc'), File::FNM_DOTMATCH)
            .select { |path| asset_fragment?(path.relative_path_from(site).to_s) }
            .map { |path| relative(path) }
  end

  def asset_fragment?(relative_path)
    relative_path.split('/')[0...-1].any? { |part| part =~ ARTIFACT_ID_PATTERN }
  end

  # An article's own assets live in a directory named after its ID, next to the
  # article source. Everything that article alone needs at read time goes there:
  # images the page requests from the rendered site, and diagram sources the
  # build compiles while rendering it.
  def article_asset_dir(article)
    article_source_path(article).dirname.join(article.metadata['id'].to_s)
  end

  # The asset directories a publication target may publish, as
  # repository-relative paths.
  #
  # This is an include list where `excluded_article_sources` is an exclude list,
  # and the asymmetry is deliberate. That one selects from a tree that holds
  # more than articles, so naming what may render would mean enumerating profile
  # pages, lists, and legal text, and silently dropping whatever the list
  # forgot. This one selects from directories that exist only because an article
  # owns them, so the complete set is derivable and an unnamed directory is not
  # a page that stopped rendering — it is an asset nobody can reach, which is
  # the state this convention exists to make impossible.
  #
  # So it fails closed. A directory whose owning article is absent, excluded by
  # status, or unresolvable is not listed and therefore not published; the
  # orphan case is reported separately by `validate_article_assets`, where a
  # finding belongs.
  def article_asset_dirs(artifacts, target:)
    allowed = TARGET_STATUSES.fetch(target) do
      raise ArgumentError, "unknown publication target '#{target}'"
    end

    artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }
             .select { |article| allowed.include?(article.metadata['status']) }
             .map { |article| article_asset_dir(article) }
             .select(&:directory?)
             .map { |dir| relative(dir) }
             .uniq
             .sort
  end

  # An asset directory is reached by being named after an article. One that no
  # article claims is not an unused file: it is a directory the author filled on
  # purpose and no target will ever copy, which reads as "the images are broken"
  # rather than as "the folder is misnamed". The build cannot notice it — it
  # only ever looks up the directories it already knows — so the validator does.
  def validate_article_assets(artifacts)
    claimed = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }
                       .map { |article| article_asset_dir(article).expand_path }
                       .to_set

    site_dir = profile_dir.join('site')
    return unless site_dir.directory?

    Pathname.glob(site_dir.join('**', '*')).select(&:directory?).sort.each do |dir|
      next unless dir.basename.to_s =~ ARTIFACT_ID_PATTERN
      next if claimed.include?(dir.expand_path)

      errors << "#{relative(dir)} is named like an artifact but no article declares that id; " \
                'no target publishes it'
    end
  end

  # Collisions between this content root and another one, reported as errors on
  # this validator. Used by the private validation against the public root, so a
  # draft that reuses a public id or output path stops the private build rather
  # than surfacing during a promotion. Issue #94. `other` is a validator for the
  # other root; it is only scanned, never validated or reported.
  def validate_collisions_with(artifacts, other)
    other_artifacts = other.scan_artifacts
    by_id = other_artifacts.group_by { |artifact| artifact.metadata['id'] }
    artifacts.each do |artifact|
      (by_id[artifact.metadata['id']] || []).each do |counterpart|
        errors << "id collision: #{labelled(self, artifact.path)} and #{labelled(other, counterpart.path)} " \
                  "both declare #{artifact.metadata['id']}"
      end
    end

    # Every page the other root renders, not only those with metadata: the
    # article landing page, profile pages and other sources without a sidecar
    # claim an output path just as much (#143 review).
    ids_by_source = other_artifacts.to_h { |artifact| [other.article_source_path(artifact).expand_path, artifact.metadata['id']] }
    by_output = {}
    other.rendered_sources.each do |source|
      output = other.source_output_path(source)
      by_output[output] ||= source if output
    end

    artifacts.each do |artifact|
      output = artifact_output_path(artifact)
      next unless output

      if output.match?(GENERATED_LISTING_OUTPUT)
        errors << "output path collision: #{labelled(self, article_source_path(artifact))} renders to #{output}, " \
                  'which is reserved for the generated listing pages'
        next
      end

      counterpart = by_output[output]
      next unless counterpart
      next if ids_by_source[counterpart.expand_path] == artifact.metadata['id'] # already reported as an id collision

      errors << "output path collision: #{labelled(self, article_source_path(artifact))} and " \
                "#{labelled(other, counterpart)} both render to #{output}"
    end
  end

  # The listing generator writes these pages at build time, so they need not be
  # in the checkout when the collision is checked. Their place is reserved.
  GENERATED_LISTING_OUTPUT = %r{(\A|/)articles/lists/[^/]+\.html\z}.freeze

  # The AsciiDoc sources a site build of this root renders as pages: everything
  # under the site source roots except generated includes, editor configuration,
  # and fragments in an article's own asset directory.
  def rendered_sources
    SITE_SOURCE_ROOTS.flat_map do |name|
      dir = profile_dir.join(name)
      next [] unless dir.directory?

      Pathname.glob(dir.join('**', '*.adoc')).reject do |path|
        relative_path = path.relative_path_from(dir).to_s
        relative_path.split('/').include?('generated') || path.basename.to_s == '.asciidoctorconfig.adoc' ||
          asset_fragment?(relative_path)
      end
    end.sort
  end

  # The output path of a source below a site source root, relative to the
  # rendered target.
  def source_output_path(path)
    relative = path.relative_path_from(profile_dir).to_s
    return nil if relative.start_with?('..')

    source_root = SITE_SOURCE_ROOTS.find { |name| relative.start_with?("#{name}/") }
    return nil if source_root.nil?

    relative.delete_prefix("#{source_root}/").sub(/\.adoc\z/, '.html')
  rescue ArgumentError
    nil
  end

  # The two trees mirror each other, so a path relative to its root is the same
  # string on both sides. The root's directory name says which side it is.
  def labelled(validator, path)
    "#{validator.root.basename}/#{validator.relative(path)}"
  end

  # An `.adoc` in an article tree is either an article with Article metadata or
  # one of the named exceptions. Without this, a file whose sidecar was forgotten
  # is not an artifact, falls under no status rule, and is rendered into the
  # public target like any other page. Files inside an article's own asset
  # directory are fragments of that article: never rendered on their own, see
  # `asset_fragment_sources`.
  def validate_article_sources_have_metadata(artifacts)
    articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }
    sources = articles.map { |article| article_source_path(article).expand_path }.to_set

    article_trees.each do |tree|
      Pathname.glob(tree.join('**', '*.adoc'), File::FNM_DOTMATCH).sort.each do |path|
        relative_path = path.relative_path_from(tree).to_s
        next if article_tree_non_article?(relative_path)
        next if asset_fragment?(relative_path)
        next if sources.include?(path.expand_path)

        errors << "#{relative(path)} lies in the article tree but no Article metadata names it as its source; " \
                  'add a .profile.yaml sidecar or front matter, or it is published without a status rule'
      end
    end
  end

  def article_trees
    ARTICLE_TREE_GLOBS.flat_map { |pattern| Pathname.glob(profile_dir.join(pattern)) }
                      .select(&:directory?).sort
  end

  def article_tree_non_article?(relative_path)
    ARTICLE_TREE_NON_ARTICLES.keys.any? do |pattern|
      File.fnmatch?(pattern, relative_path, File::FNM_PATHNAME | File::FNM_DOTMATCH)
    end
  end

  # Where a rendered target keeps the output of a given source tree.
  RENDER_ROOTS = [
    { source_dir: 'src-content/profile/site', output_dir: 'build/site', extension: '.html' }
  ].freeze

  PREVIEW_RENDER_ROOTS = [
    { source_dir: 'src-content/profile/site', output_dir: 'build/site-preview', extension: '.html' }
  ].freeze

  PRIVATE_RENDER_ROOTS = [
    { source_dir: 'src-content/profile/site', output_dir: 'build/site-private', extension: '.html' }
  ].freeze

  TARGET_RENDER_ROOTS = {
    'public' => RENDER_ROOTS,
    'preview' => PREVIEW_RENDER_ROOTS,
    'private' => PRIVATE_RENDER_ROOTS
  }.freeze

  # Outputs present in a rendered target that belong to an article the target
  # must not contain.
  #
  # This checks the result rather than the selection. Whatever the build did
  # with the exclusion list — applied it, mis-applied it, or was invoked in a
  # way that skipped it — an article that must not be public either has output
  # here or it does not.
  #
  # `output_root` is where the rendered target lives, which is not always the
  # root the content came from. The private target is rendered by the public
  # checkout into its own build directory, so its sources are relative to the
  # private root while its output is relative to the public one.
  def unexpected_target_outputs(artifacts, target:, render_roots: nil, output_root: nil)
    render_roots ||= TARGET_RENDER_ROOTS.fetch(target, RENDER_ROOTS)
    output_root = Pathname.new(output_root || root).expand_path

    excluded_article_sources(artifacts, target: target).flat_map do |source|
      render_roots.filter_map do |render_root|
        prefix = "#{render_root[:source_dir]}/"
        next unless source.start_with?(prefix)

        rendered = source.delete_prefix(prefix).sub(/\.adoc\z/, render_root[:extension])
        candidate = output_root.join(render_root[:output_dir], rendered)
        relative_to(candidate, output_root) if candidate.exist?
      end
    end.uniq.sort
  end

  # Pages a rendered target lacks although it must carry them: the article
  # pages its own status set selects. The other half of the result check.
  #
  # The preview target is rendered from a source tree the build stages and
  # fills while it runs. A renderer that looks at such a tree too early renders
  # nothing and says so only as NO-SOURCE (issue #72), and an empty target
  # passes every check that asks what must not be there. This asks what must.
  def missing_target_outputs(artifacts, target:, render_roots: nil, output_root: nil)
    allowed = TARGET_STATUSES.fetch(target) do
      raise ArgumentError, "unknown publication target '#{target}'"
    end
    render_roots ||= TARGET_RENDER_ROOTS.fetch(target, RENDER_ROOTS)
    output_root = Pathname.new(output_root || root).expand_path

    artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }
             .select { |article| allowed.include?(article.metadata['status']) }
             .flat_map do |article|
      source = relative(article_source_path(article))
      render_roots.filter_map do |render_root|
        prefix = "#{render_root[:source_dir]}/"
        next unless source.start_with?(prefix)

        rendered = source.delete_prefix(prefix).sub(/\.adoc\z/, render_root[:extension])
        candidate = output_root.join(render_root[:output_dir], rendered)
        relative_to(candidate, output_root) unless candidate.exist?
      end
    end.uniq.sort
  end

  # Generates the article listings from metadata: a "recent" include fragment
  # (RECENT_LIMIT newest public articles) plus standalone overview pages for all
  # articles, each tag, and each skill.
  #
  # The fragment lives under <articles-dir>/generated/lists, because it is an
  # include. The standalone pages live under <articles-dir>/lists - generated
  # output outside a 'generated/' directory, which is deliberate: they are
  # written where they are published, so the ordinary site build renders them.
  # A dedicated Asciidoctor task pointed at a directory that only appeared while
  # the build was running, and whether it saw that directory depended on the
  # environment. The location is Git-ignored like every other generated file.
  #
  # Returns written paths.
  # One listing set per language, built only from that language's articles: a
  # reader browsing the English listings should not be handed German articles.
  #
  # Unlike the per-article includes, these are standalone pages whose title is
  # parsed before any interface terms are available, so the wording is baked in
  # from the terms file rather than referenced as an attribute.
  def generate_article_lists(artifacts)
    all_articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }
    return [] if all_articles.empty?

    by_language = all_articles.group_by { |article| artifact_language(article) }

    @languages_with_articles = by_language.keys
    @tag_languages = Hash.new { |hash, key| hash[key] = [] }
    @skill_languages = Hash.new { |hash, key| hash[key] = [] }
    by_language.each do |language, articles|
      ordered = listed_articles(articles)
      tags_in_use(ordered).each { |tag| @tag_languages[tag] << language }
      skills_in_use(ordered).each { |skill| @skill_languages[skill] << language }
    end

    by_language.flat_map do |language, articles|
      generate_article_lists_for(articles, language)
    end
  end

  def generate_article_lists_for(articles, language)
    articles_dir = articles_base_dir(articles)
    return [] if articles_dir.nil?

    clean_generated_lists(articles_dir)

    lists_dir = articles_dir.join('generated', 'lists')
    # Standalone listing pages are written where they are published, so the main
    # site build picks them up as ordinary sources. A dedicated Asciidoctor task
    # pointed at a directory that only appears once the generator has run, and
    # whether it saw that directory depended on the environment.
    pages_dir = articles_dir.join('lists')
    FileUtils.mkdir_p(lists_dir)
    FileUtils.mkdir_p(pages_dir)

    terms = ui_terms_values(language)

    # Source and output location of the standalone pages are the same now.
    output_dir = pages_dir
    ordered = sort_articles(listed_articles(articles))
    written = []

    recent_path = lists_dir.join('recent.adoc')
    recent_path.write(render_list_fragment(ordered.first(RECENT_LIMIT), from_dir: articles_dir, language: language), encoding: 'UTF-8')
    written << recent_path

    all_path = pages_dir.join('all.adoc')
    all_path.write(render_list_page(title: terms.fetch('ui_article_list_all'), articles: ordered,
                                    output_dir: output_dir, articles_dir: articles_dir, language: language,
                                    other_languages: @languages_with_articles - [language]),
                   encoding: 'UTF-8')
    written << all_path

    tags_in_use(ordered).each do |tag|
      tagged = ordered.select { |article| Array(article.metadata['tags']).include?(tag) }
      path = pages_dir.join("tag-#{tag}.adoc")
      title = "#{terms.fetch('ui_article_list_tag_prefix')} #{tag}"
      path.write(render_list_page(title: title, articles: tagged, output_dir: output_dir,
                                  articles_dir: articles_dir, language: language,
                                  other_languages: @tag_languages[tag] - [language]),
                 encoding: 'UTF-8')
      written << path
    end

    skills_in_use(ordered).each do |skill|
      skilled = ordered.select { |article| Array(article.metadata['skills']).include?(skill) }
      path = pages_dir.join("skill-#{skill}.adoc")
      title = "#{terms.fetch('ui_article_list_skill_prefix')} #{humanize_slug(skill)}"
      path.write(render_list_page(title: title, articles: skilled, output_dir: output_dir,
                                  articles_dir: articles_dir, language: language,
                                  other_languages: @skill_languages[skill] - [language]),
                 encoding: 'UTF-8')
      written << path
    end

    written
  end

  # Writes one language switcher per page next to it, empty unless the page
  # really exists in more than one language. A page that merely falls back to the
  # default language is not offered as a variant: that would promise a
  # translation nobody wrote.
  # Derived from the page tree rather than from metadata: the article overview
  # and the generated listings are real pages a reader can land on, but they carry
  # no sidecar. Basing the switcher on artifacts left exactly those pages without
  # one, which is what made a second, differently shaped switcher look necessary.
  def generate_language_switchers(_artifacts = nil)
    clean_generated_language_switchers

    (page_language_groups.values + listing_language_groups.values)
      .select { |variants| variants.length > 1 }
      .flat_map { |variants| write_language_switchers(variants) }
  end

  # One switcher per variant, written next to its source so the fixed include in
  # the page chrome resolves per page.
  def write_language_switchers(variants)
    variants.map do |language, source|
      dir = source.dirname.join('generated')
      FileUtils.mkdir_p(dir)
      path = dir.join("#{source.basename('.adoc')}-langswitch.adoc")
      path.write(render_language_switcher(language, variants, source), encoding: 'UTF-8')
      path
    end
  end

  # Authored pages grouped by what they are, regardless of language: two pages
  # are variants when their output paths differ only by the language prefix.
  def page_language_groups
    site_pages.each_with_object({}) do |(output, source), groups|
      language = output_language(output)
      neutral = language == DEFAULT_LANGUAGE ? output : output.delete_prefix("#{language}/")
      (groups[neutral] ||= {})[language] = Pathname.new(source)
    end
  end

  # The generated listing pages, grouped the same way. They are generated before
  # the switchers, so their sources can be read from disk.
  def listing_language_groups
    groups = {}

    SITE_SOURCE_ROOTS.each do |source_root|
      Dir.glob(profile_dir.join(source_root, '**', 'articles', 'lists', '*.adoc').to_s).sort.each do |path|
        source = Pathname.new(path)
        relative = site_relative_dir(source.dirname)
        next if relative.nil?

        language = output_language(relative.to_s)
        (groups["listing:#{source.basename}"] ||= {})[language] = source
      end
    end

    groups
  end

  def output_language(output_path)
    prefix = output_path.to_s.split('/').first
    LANGUAGES.include?(prefix) && prefix != DEFAULT_LANGUAGE ? prefix : DEFAULT_LANGUAGE
  end

  # Artifacts that are translations of one another, keyed by their group, and
  # only those that are rendered as pages.
  def translation_groups(artifacts)
    artifacts.select { |artifact| page_artifact?(artifact) }
             .group_by { |artifact| translation_group_key(artifact) }
  end

  def page_artifact?(artifact)
    !artifact_output_path(artifact).nil?
  end

  # List items for the main navigation, so the switcher sits in the menu row
  # itself rather than as a separate block. The visible label is a flag; the
  # language name stays on title and aria-label, because a flag alone is not an
  # accessible name and stands for a country rather than a language.
  #
  # The flag is named as a class and drawn by the stylesheet, rather than
  # written as a character. As text it is a pair of regional indicator
  # characters, and only a font carrying the flag ligature turns those into a
  # flag; a device without one shows the two letters they are made of, which is
  # what a television browser does. Nothing in the build reports that, because
  # the character is rendered exactly as asked — just not as a flag.
  #
  # Both entries therefore carry `aria-label`, the current language included.
  # Drawing the flag leaves the element empty, and `title` is the last source
  # the accessible name computation consults and the one screen readers treat
  # most inconsistently. Without the label the current language can reach a
  # reader as a nameless element that claims `aria-current`.
  def render_language_switcher(current_language, variants, current_source)
    entries = variants.keys.sort.map do |language|
      name = "{ui_language_name_#{language}}"

      if language == current_language
        "            <span class=\"language-switch-current flag-#{language}\" lang=\"#{language}\" " \
          "title=\"#{name}\" aria-label=\"#{name}\" aria-current=\"true\"></span>"
      else
        href = h(page_link_href(current_source, variants[language]))
        "            <a class=\"flag-#{language}\" href=\"#{href}\" lang=\"#{language}\" " \
          "hreflang=\"#{language}\" title=\"#{name}\" aria-label=\"#{name}\"></a>"
      end
    end

    # One list item holding every language, rather than one item per language:
    # the menu row spaces its entries by a margin on every list item, so separate
    # items would each carry that full entry spacing and stand as far apart as
    # two menu entries do.
    #
    # Raw HTML without block delimiters: this file is included from inside the
    # menu's passthrough block, which already applies attribute substitution.
    # Splitting that block to include it as a block of its own would change the
    # whitespace of every rendered page.
    ['        <li class="language-switch">',
     *entries,
     '        </li>',
     ''].join("\n")
  end

  def clean_generated_language_switchers
    Dir.glob(profile_dir.join('**', 'generated', '*-langswitch.adoc').to_s).each do |path|
      File.delete(path)
    end
  end

  # The rendered site has no metadata, so the translation groups are handed to
  # the metadata injector as output paths it can match against the files it walks.
  def generate_language_alternates(artifacts, output:)
    groups = translation_groups(artifacts).values.select { |variants| variants.length > 1 }

    entries = groups.map do |variants|
      variants.sort_by { |variant| artifact_language(variant) }.to_h do |variant|
        [artifact_language(variant), artifact_output_path(variant)]
      end
    end

    output_path = root.join(output)
    FileUtils.mkdir_p(output_path.dirname)
    output_path.write(
      "#{JSON.pretty_generate({ 'schema_version' => 1, 'default_language' => DEFAULT_LANGUAGE, 'groups' => entries })}\n",
      encoding: 'UTF-8'
    )
    output_path
  end

  # Output path of a page artifact relative to the site root, or nil when the
  # artifact is not rendered as a site page. Derived from the resolved source
  # path rather than the raw metadata string, so it follows profile_dir like the
  # rest of the generator instead of assuming a fixed repository layout.
  def artifact_output_path(artifact)
    path = article_source_path(artifact)
    return nil unless path.to_s.end_with?('.adoc')

    source_output_path(path)
  end

  # Writes one provenance note per article next to it, empty for originals.
  # A translation always says what it came from; an outdated or deliberately
  # divergent one additionally says how it relates to that text. Both notes can
  # appear together, because staleness and intent are independent.
  def generate_translation_notes(artifacts)
    articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }
    by_id = index_by_id(artifacts)

    clean_generated_translation_notes

    articles.map do |article|
      notes_dir = article_source_path(article).dirname.join('generated')
      FileUtils.mkdir_p(notes_dir)
      path = notes_dir.join("#{article_slug(article)}-translation.adoc")
      path.write(render_translation_note(article, by_id), encoding: 'UTF-8')
      path
    end
  end

  # The freshness of a translation, derived by comparing the digest recorded at
  # translation time against the original's current source. The derived state is
  # a default, not a verdict: re-accepting the original clears it, which is the
  # intended answer to a cosmetic change such as a typo fix.
  def translation_state(article, by_id)
    original_id = article.metadata['translation_of']
    return nil if blank?(original_id)

    original = by_id[original_id]
    return nil if original.nil?

    recorded = article.metadata['translation_source_digest']
    outdated = !blank?(recorded) && recorded != source_digest(original)

    {
      original: original,
      outdated: outdated,
      divergent: !blank?(article.metadata['translation_divergence']),
      untracked: blank?(recorded)
    }
  end

  # Digest of an artifact's full source. The whole file counts, because a change
  # anywhere in it can change what the text says.
  def source_digest(artifact)
    path = article_source_path(artifact)
    return nil unless path.file?

    Digest::SHA256.hexdigest(path.read(encoding: 'UTF-8'))
  end

  def render_translation_note(article, by_id)
    state = translation_state(article, by_id)
    return '' if state.nil?

    href = h(article_link_href(article, state[:original]))
    title = h(state[:original].metadata['title'])

    lines = ['// Generated translation provenance. Do not edit manually.',
             '[subs="attributes"]',
             '++++',
             '<aside class="translation-note">',
             "  <p>{ui_translation_of} <a href=\"#{href}\">#{title}</a>.</p>"]
    lines << '  <p>{ui_translation_outdated}</p>' if state[:outdated]
    lines << '  <p>{ui_translation_divergent}</p>' if state[:divergent]
    lines.concat(['</aside>', '++++', ''])
    lines.join("\n")
  end

  def clean_generated_translation_notes
    Dir.glob(profile_dir.join('**', 'generated', '*-translation.adoc').to_s).each do |path|
      File.delete(path)
    end
  end

  # Writes one status notice per article next to it, empty for a published one.
  # ADR-011 takes the access boundary away from the preview target and puts this
  # notice in its place, so it is the only thing a reader of an unfinished
  # article is told about it. Issue #88.
  #
  # Unlike tags, listings, and link registries, the notice reads nothing but the
  # article's own metadata and writes nothing but the article's own `generated/`
  # directory. That is why it may run against the private tree, where the other
  # generators may not (ADR-009): it couples that tree to no public include.
  def generate_status_notices(artifacts)
    articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }

    clean_generated_status_notices

    articles.map do |article|
      notice_dir = article_source_path(article).dirname.join('generated')
      FileUtils.mkdir_p(notice_dir)
      path = notice_dir.join("#{article_slug(article)}-status.adoc")
      path.write(render_status_notice(article), encoding: 'UTF-8')
      path
    end
  end

  # Empty for a published article: the include then renders nothing at all, not
  # an empty container. A status that no target renders gets no wording, because
  # no reader can reach its page.
  def render_status_notice(article)
    status = article.metadata['status']
    return '' unless NOTICE_STATUSES.include?(status)

    ['// Generated status notice. Do not edit manually.',
     '[subs="attributes"]',
     '++++',
     "<aside class=\"status-notice status-notice-#{status}\" role=\"note\">",
     "  <p><strong>{ui_status_notice_#{status}_label}</strong> {ui_status_notice_#{status}_text}</p>",
     '</aside>',
     '++++',
     ''].join("\n")
  end

  def clean_generated_status_notices
    Dir.glob(profile_dir.join('**', 'generated', '*-status.adoc').to_s).each do |path|
      File.delete(path)
    end
  end

  # Writes one AI assistance include per article next to it, empty for an
  # article that declares no `ai_assistance`. docheader.adoc includes it for
  # every page, ahead of the page header, so the badge reaches an article
  # without a line in its body: a translation's digest covers the original's
  # whole source, and stating the AI involvement must not mark it outdated.
  #
  # The include sits in the document header, so it holds attribute entries and
  # nothing else. The wording is the article's own, in its language; the link
  # goes to the legal page of the page language through the link registry.
  def generate_ai_assistance_includes(artifacts)
    articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }

    clean_generated_ai_assistance_includes

    articles.map do |article|
      include_dir = article_source_path(article).dirname.join('generated')
      FileUtils.mkdir_p(include_dir)
      path = include_dir.join("#{article_slug(article)}-ai-assistance.adoc")
      path.write(render_ai_assistance(article), encoding: 'UTF-8')
      path
    end
  end

  def render_ai_assistance(article)
    wording = article.metadata['ai_assistance']
    return '' if blank?(wording)

    [":ai_assistance: #{wording.strip}",
     ":ai_assistance_href: {url_legal}##{AI_ASSISTANCE_ANCHOR}",
     ''].join("\n")
  end

  def clean_generated_ai_assistance_includes
    Dir.glob(profile_dir.join('**', 'generated', '*-ai-assistance.adoc').to_s).each do |path|
      File.delete(path)
    end
  end

  # Writes one reading time include per article next to it. docheader.adoc
  # includes it ahead of the page header, like the AI assistance include and for
  # the same reason: the estimate reaches the page without a line in the
  # article, so it changes with the text without touching a translation's digest.
  #
  # The include holds the number only. The words around it are interface terms
  # of the page language (`ui_reading_time`), so the generator stays free of
  # wording and the cascade decides the language.
  def generate_reading_time_includes(artifacts)
    articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }

    clean_generated_reading_time_includes

    articles.map do |article|
      include_dir = article_source_path(article).dirname.join('generated')
      FileUtils.mkdir_p(include_dir)
      path = include_dir.join("#{article_slug(article)}-reading-time.adoc")
      path.write(render_reading_time(article), encoding: 'UTF-8')
      path
    end
  end

  def render_reading_time(article)
    source = article_source_path(article)
    return '' unless source.file?

    minutes = reading_time_minutes(source.read(encoding: 'UTF-8'), artifact_language(article))
    [":reading_time_minutes: #{minutes}", ''].join("\n")
  end

  # Whole minutes, rounded, never below one. An estimate for the reader, not
  # a measurement: it counts the words a reader reads as prose and divides by a
  # rate for the page language.
  def reading_time_minutes(text, language)
    rate = READING_WORDS_PER_MINUTE.fetch(language, READING_WORDS_PER_MINUTE.fetch(DEFAULT_LANGUAGE))
    [(reading_word_count(text) / rate.to_f).round, 1].max
  end

  # The words of an article's prose. Left out is what a reader does not read as
  # text: comments, attribute entries, directives, block attribute lines and the
  # content of verbatim blocks - listings, literal blocks, passthroughs and
  # diagram sources. Includes are not followed; an article's generated includes
  # carry navigation, not text. A token counts when it holds a letter or digit,
  # so list markers and table separators do not.
  def reading_word_count(text)
    fence = nil
    text.each_line.sum do |line|
      stripped = line.strip
      if fence
        fence = nil if stripped == fence
        next 0
      end
      if stripped.match?(READING_VERBATIM_DELIMITER)
        fence = stripped
        next 0
      end
      next 0 if stripped.match?(READING_SKIPPED_LINE)

      stripped.split(/\s+/).count { |token| token.match?(/[[:alnum:]]/) }
    end
  end

  def clean_generated_reading_time_includes
    Dir.glob(profile_dir.join('**', 'generated', '*-reading-time.adoc').to_s).each do |path|
      File.delete(path)
    end
  end

  # Asks a rendered target whether every article shows the AI assistance badge
  # its metadata declares, and only that one: the article's own wording, linked
  # to a page of the article's language that carries the AI section. The
  # generator, the header template, the link registry and the legal page each
  # hold a part of the badge, and a reader is the only one who would notice a
  # wrong part. Returns one finding per problem, relative to `output_root`.
  def ai_assistance_badge_findings(artifacts, output_root:)
    output_root = Pathname.new(output_root).expand_path
    articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }

    articles.flat_map do |article|
      output = artifact_output_path(article)
      next [] if output.nil?

      page = output_root.join(output)
      next [] unless page.file?

      ai_assistance_page_findings(article, page, output_root)
    end
  end

  def ai_assistance_page_findings(article, page, output_root)
    where = relative_to(page, output_root)
    badges = page.read(encoding: 'UTF-8').scan(AI_ASSISTANCE_BADGE)
    wording = article.metadata['ai_assistance']

    if blank?(wording)
      return badges.empty? ? [] : ["#{where} shows an AI assistance badge, but its article declares none"]
    end
    return ["#{where} shows no AI assistance badge, but its article declares '#{wording}'"] if badges.empty?
    return ["#{where} shows #{badges.length} AI assistance badges instead of one"] if badges.length > 1

    href, text = badges.first
    findings = []
    expected_text = asciidoc_escaped(wording.strip)
    findings << "#{where} shows the AI assistance badge as '#{text}' instead of '#{expected_text}'" unless text == expected_text

    target, fragment = href.split('#', 2)
    unless fragment == AI_ASSISTANCE_ANCHOR
      findings << "#{where} links its AI assistance badge to '#{href}', not to '##{AI_ASSISTANCE_ANCHOR}'"
      return findings
    end

    target_page = page.dirname.join(target.to_s).expand_path
    unless target_page.file?
      findings << "#{where} links its AI assistance badge to '#{href}', which the target does not contain"
      return findings
    end

    target_html = target_page.read(encoding: 'UTF-8')
    language = artifact_language(article)
    target_language = target_html[/<html[^>]*\blang="([^"]*)"/, 1]
    unless target_language == language
      findings << "#{where} links its AI assistance badge to #{relative_to(target_page, output_root)}, " \
                  "a page in '#{target_language}' rather than the article's language '#{language}'"
    end
    unless target_html.include?(%(id="#{AI_ASSISTANCE_ANCHOR}"))
      findings << "#{relative_to(target_page, output_root)} has no section '##{AI_ASSISTANCE_ANCHOR}' " \
                  "for the AI assistance badge of #{where}"
    end
    findings
  end

  # A header attribute value as Asciidoctor puts it into the page: the header
  # substitutions replace these three characters and leave quotes alone.
  def asciidoc_escaped(value)
    value.gsub('&', '&amp;').gsub('<', '&lt;').gsub('>', '&gt;')
  end

  # A generated notice only reaches the page through the include line in the
  # article. An article without that line - most likely one written by hand in
  # the private repository - would render as if it were finished, so the line is
  # required rather than assumed. Required while the article is unfinished, which
  # is when it matters; a published article that lacks it shows nothing either
  # way. The template and every article in this repository carry it regardless.
  def validate_article_sources_include_status_notice(artifacts)
    artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }.each do |article|
      next unless NOTICE_STATUSES.include?(article.metadata['status'])

      path = article_source_path(article)
      next unless path.file?
      next if active_status_notice_include?(path.read(encoding: 'UTF-8'))

      errors << "#{relative(path)} does not include its status notice; add " \
                "'include::{docfile}/../#{STATUS_NOTICE_INCLUDE}[opts=optional]' below the title, " \
                'on a line of its own and outside any comment, ' \
                'or the page will not say that the article is unfinished'
    end
  end

  # Whether the text carries the include as a directive Asciidoctor runs. A
  # mention is not enough: a line comment, a comment block - which a private
  # article uses for exactly the material that must not be rendered - or the
  # path quoted in prose all contain the string and include nothing.
  def active_status_notice_include?(text)
    open_comment = nil
    text.each_line do |raw|
      line = raw.chomp.rstrip
      if open_comment
        open_comment = nil if line == open_comment
        next
      end
      if line.match?(COMMENT_BLOCK_DELIMITER)
        open_comment = line
        next
      end
      next if line.start_with?('//')
      return true if line.match?(STATUS_NOTICE_DIRECTIVE)
    end
    false
  end

  # Outdated translations stay publishable, so they are reported to the author
  # rather than failing the build.
  def report_translation_states(artifacts)
    by_id = index_by_id(artifacts)

    artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }.each do |article|
      state = translation_state(article, by_id)
      next if state.nil?

      location = relative(article.path)
      warnings << "#{location} is outdated: its original '#{state[:original].metadata['id']}' changed since " \
                  'the translation was accepted' if state[:outdated]
      warnings << "#{location} is a translation without a recorded 'translation_source_digest', so its " \
                  'freshness cannot be checked' if state[:untracked]
    end
  end

  # Records the original's current source digest for a translation without
  # touching the translation itself. This is the author override: it declares
  # that the change in the original needed no change here.
  def accept_translation(artifacts, artifact_id)
    by_id = index_by_id(artifacts)
    article = by_id[artifact_id]
    raise ArgumentError, "unknown artifact '#{artifact_id}'" if article.nil?

    original_id = article.metadata['translation_of']
    raise ArgumentError, "'#{artifact_id}' is not a translation" if blank?(original_id)

    original = by_id[original_id]
    raise ArgumentError, "unknown original '#{original_id}'" if original.nil?

    digest = source_digest(original)
    raise ArgumentError, "original '#{original_id}' has no readable source" if digest.nil?

    write_translation_digest(article, digest)
  end

  # The digest lives in the sidecar next to the translation, or in the front
  # matter when the artifact carries its metadata inline.
  def write_translation_digest(article, digest)
    path = article.path
    text = path.read(encoding: 'UTF-8')
    entry = "translation_source_digest: #{digest}"

    updated = if text.match?(/^(\s*)translation_source_digest:.*$/)
                text.sub(/^(\s*)translation_source_digest:.*$/) { "#{Regexp.last_match(1)}#{entry}" }
              else
                text.sub(/^(\s*)translation_of:.*$/) { "#{Regexp.last_match(0)}\n#{Regexp.last_match(1)}#{entry}" }
              end

    path.write(updated, encoding: 'UTF-8')
    path
  end

  # Writes one link registry per language into a generated include. Chrome and
  # content reference pages through these attributes instead of hard-coded paths,
  # so a reference resolves to the same-language page where one exists and to the
  # default language otherwise - always resolving, never leading nowhere.
  #
  # Values are prefixed with {basedir}, which every page already sets to the site
  # root. That keeps the registry independent of how deep a page sits and keeps
  # the relative paths the local and PDF builds rely on; root-relative URLs would
  # have broken both.
  def generate_link_registries(artifacts)
    registry_dir = includes_dir.join('generated', 'i18n')
    FileUtils.rm_rf(registry_dir)
    FileUtils.mkdir_p(registry_dir)

    pages = site_pages
    # Languages come from the page tree as well as from the metadata: the keys
    # are derived from the file tree, so the language list has to be too, or a
    # language whose pages carry no sidecar would get no registry at all.
    page_languages = pages.keys.filter_map do |output|
      prefix = output.split('/').first
      prefix if LANGUAGES.include?(prefix) && prefix != DEFAULT_LANGUAGE
    end
    languages = ([DEFAULT_LANGUAGE] + page_languages + artifacts.map { |artifact| artifact_language(artifact) }).uniq

    languages.map do |language|
      entries = link_registry_entries(pages, language)
      report_link_fallbacks(entries, language)
      path = registry_dir.join("links-#{language}.adoc")
      path.write(entries.map { |entry| entry[:lines] }.join, encoding: 'UTF-8')
      path
    end
  end

  # Writes the CV section "Ausgewählte Veröffentlichungen" once per CV language
  # to includes/generated/cv/publications-<lang>.adoc (issue #154). The curated
  # selection in CV_PUBLICATIONS_FILE comes first, in the order it is written;
  # the remaining places up to CV_PUBLICATIONS_LIMIT are filled with published
  # website articles, newest first. An empty selection writes a fragment without
  # content, so the CV shows no empty heading.
  #
  # `today` decides which external contributions are officially published. It
  # is a parameter so the behaviour tests do not depend on the calendar.
  def generate_cv_publications(artifacts, today: Date.today)
    output_dir = includes_dir.join('generated', 'cv')
    FileUtils.rm_rf(output_dir)
    FileUtils.mkdir_p(output_dir)

    cv_languages(artifacts).map do |language|
      entries = cv_publication_entries(artifacts, language: language, today: today)
      path = output_dir.join("publications-#{language}.adoc")
      path.write(render_cv_publications(entries, language), encoding: 'UTF-8')
      path
    end
  end

  # The CV section's entries in display order, for one CV language.
  #
  # Every contribution takes at most one place: articles that are translations
  # of one another share a place and are shown in the CV language where that
  # variant is published, and an external contribution is identified by its URL.
  # Only published articles qualify, whether curated or filled, so a draft or a
  # preview never reaches the public CV through the selection. An external
  # contribution qualifies once its 'published' date has been reached.
  def cv_publication_entries(artifacts, language:, today: Date.today)
    articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }
    by_id = articles.each_with_object({}) { |article, index| index[article.metadata['id']] = article }
    groups = articles.group_by { |article| translation_group_key(article) }
    used_groups = Set.new
    used_urls = Set.new
    entries = []

    cv_publication_selection.each do |item|
      break if entries.length >= CV_PUBLICATIONS_LIMIT

      if item.key?('article')
        article = by_id[item['article']]
        next if article.nil?

        key = translation_group_key(article)
        next if used_groups.include?(key)

        variant = cv_publication_variant(groups.fetch(key, []), article, language)
        next if variant.nil?

        used_groups << key
        entries << { kind: :article, article: variant }
      elsif (external = item['external']).is_a?(Hash)
        published = parse_iso_date(external['published'])
        next if published.nil? || published > today

        url = external['url'].to_s.strip
        next if url.empty? || used_urls.include?(url)

        used_urls << url
        entries << { kind: :external, id: external['id'], title: external['title'].to_s, medium: external['medium'].to_s,
                     issue: external['issue']&.to_s, url: url, language: external['language'],
                     published: published }
      end
    end

    # Filling ranks by the documented publication date only. 'created' says
    # when the source was started, not when readers could see the article, so
    # an article without 'published' never displaces one that has it.
    fill_candidates = public_articles(articles).select { |article| cv_published_date(article) }
    fill_candidates.sort_by { |article| [-cv_published_date(article).jd, article.metadata['id'].to_s] }.each do |candidate|
      break if entries.length >= CV_PUBLICATIONS_LIMIT

      key = translation_group_key(candidate)
      next if used_groups.include?(key)

      group = groups.fetch(key, [])
      next if group.any? { |member| member.metadata['series_overview'] == true }

      variant = cv_publication_variant(group, candidate, language)
      next if variant.nil?

      used_groups << key
      entries << { kind: :article, article: variant }
    end

    entries
  end

  # The CV section's entries as plain records, for a projection outside the CV
  # (issue #183): the same selection, with an absolute address. Nothing here
  # selects on its own; cv_publication_entries decides what qualifies. source
  # is the stable identity of the entry (#187): the article's ID, or the 'id'
  # of an external contribution, nil when it has none. summary is the
  # article's summary in its language; an external contribution has none.
  def cv_publication_records(artifacts, language:, today: Date.today)
    cv_publication_entries(artifacts, language: language, today: today).map do |entry|
      if entry[:kind] == :article
        article = entry[:article]
        summary = article.metadata["summary_#{artifact_language(article)}"]
        { source: article.metadata['id'].to_s, title: article.metadata['title'].to_s, publisher: CV_PUBLICATIONS_SITE_NAME,
          url: "#{CV_PUBLICATIONS_SITE_URL}/#{cv_article_output_path(article)}",
          published: cv_published_date(article), language: artifact_language(article),
          summary: blank?(summary) ? nil : summary.to_s.strip }
      else
        { source: entry[:id], title: entry[:title], publisher: [entry[:medium], entry[:issue]].reject { |part| blank?(part) }.join(' '),
          url: entry[:url], published: entry[:published], language: entry[:language], summary: nil }
      end
    end
  end

  # Every ID a selection entry can be known by: the articles and the 'id' of
  # each external contribution, published or not, so an assignment to an entry
  # that left the CV selection is still recognised (#187).
  def cv_publication_sources(artifacts)
    articles = artifacts.select { |artifact| artifact.metadata['type'] == 'Article' }.map { |article| article.metadata['id'].to_s }
    externals = cv_publication_selection.filter_map { |item| item['external'].is_a?(Hash) ? item['external']['id'] : nil }
    articles + externals.map(&:to_s)
  end

  # Removes previously generated article listings so removed tags, skills, or
  # articles do not leave stale pages or fragments behind.
  def clean_generated_lists(articles_dir)
    FileUtils.rm_rf(articles_dir.join('generated', 'lists'))
    FileUtils.rm_rf(articles_dir.join('lists'))
  end

  # Removes previously generated navigation files, including files left behind by
  # the earlier flat `generated/articles/` layout, so deletions and renames do not
  # leave stale navigation around.
  def clean_generated_navigation
    FileUtils.rm_rf(profile_dir.join('generated', 'articles'))
    Dir.glob(profile_dir.join('**', 'generated', '*-navigation.adoc').to_s).each do |path|
      File.delete(path)
    end
  end

  def clean_generated_tag_includes
    Dir.glob(profile_dir.join('**', 'generated', '*-tags.adoc').to_s).each do |path|
      File.delete(path)
    end
  end

  def clean_generated_comment_includes
    Dir.glob(profile_dir.join('**', 'generated', '*-comments.adoc').to_s).each do |path|
      File.delete(path)
    end
  end

  def report(artifacts)
    puts 'Profile metamodel validation report'
    puts "Profile target: #{relative(profile_dir)}"
    puts "Artifacts scanned: #{artifacts.length}"
    puts "Errors: #{errors.length}"
    puts "Warnings: #{warnings.length}"
    unless errors.empty?
      puts "\nErrors:"
      errors.each { |error| puts "  - #{error}" }
    end
    unless warnings.empty?
      puts "\nWarnings:"
      warnings.each { |warning| puts "  - #{warning}" }
    end
    puts
    puts(errors.empty? ? 'Validation passed.' : 'Validation failed.')
  end

  # Warnings raised while generating, after the validation report was printed.
  def report_warnings(since:)
    new_warnings = warnings.drop(since)
    return if new_warnings.empty?

    puts "\nWarnings:"
    new_warnings.each { |warning| puts "  - #{warning}" }
  end

  private

  def scan
    paths = Dir.glob(profile_dir.join('**/*.{adoc,yaml,yml}').to_s).reject { |path| path.include?('/generated/') }.sort
      paths.map do |path|
        path = Pathname.new(path)
        metadata = if path.extname == '.adoc'
                     front_matter(path)
                   elsif path.basename.to_s.end_with?('.profile.yaml', '.profile.yml')
                     YAML.safe_load(path.read, permitted_classes: [Date], aliases: false)
                   end
        Artifact.new(path: path, metadata: stringify(metadata)) if metadata
      rescue Psych::SyntaxError => e
        errors << "#{relative(path)} has invalid YAML: #{e.message.lines.first.strip}"
        nil
      end.compact
  end

  def front_matter(path)
    text = path.read
    return nil unless text.start_with?("---\n")
    parts = text.split(/^---\s*$/, 3)
    return nil if parts.length < 3
    YAML.safe_load(parts[1], permitted_classes: [Date], aliases: false)
  end

  def stringify(value)
    return nil unless value.is_a?(Hash)
    value.transform_keys(&:to_s)
  end

  def validate_fields(artifacts)
    artifacts.each do |artifact|
      unknown_keys = artifact.metadata.keys - PROPERTIES
      errors << "#{relative(artifact.path)} has unknown field(s): #{unknown_keys.sort.join(', ')}" unless unknown_keys.empty?

      REQUIRED.each do |field|
        errors << "#{relative(artifact.path)} missing required field '#{field}'" if blank?(artifact.metadata[field])
      end

      validate_string(artifact, 'id', pattern: ARTIFACT_ID_PATTERN)
      validate_string(artifact, 'title')
      validate_string(artifact, 'owner')
      validate_string(artifact, 'summary', required: false)
      validate_string(artifact, 'summary_de', required: false)
      validate_string(artifact, 'summary_en', required: false)
      validate_string(artifact, 'source', required: false)
      validate_string(artifact, 'metadata_version')
      validate_metadata_version(artifact)
      validate_enum(artifact, 'type', TYPES)
      validate_enum(artifact, 'status', STATUSES)
      validate_enum(artifact, 'language', LANGUAGES, required: false)
      validate_date(artifact, 'created')
      validate_date(artifact, 'updated', required: false)
      validate_date(artifact, 'published', required: false)
      validate_boolean(artifact, 'reviewed')
      validate_boolean(artifact, 'generated')
      validate_boolean(artifact, 'series_overview')
      if artifact.metadata.key?('series_overview') && artifact.metadata['type'] != 'Article'
        errors << "#{relative(artifact.path)} 'series_overview' is only allowed for Articles"
      end
      validate_string(artifact, 'ai_assistance', pattern: /\A[^\r\n]+\z/, required: false)
      if artifact.metadata.key?('ai_assistance') && artifact.metadata['type'] != 'Article'
        errors << "#{relative(artifact.path)} 'ai_assistance' is only allowed for Articles"
      end
      validate_string_array(artifact, 'audience')
      validate_string_array(artifact, 'channels', allowed: CHANNELS)
      validate_tags(artifact)
      validate_ubiquitous_tags(artifact)
      validate_skills(artifact)
      validate_string(artifact, 'previous', pattern: ARTIFACT_ID_PATTERN, required: false)
      validate_string(artifact, 'next', pattern: ARTIFACT_ID_PATTERN, required: false)
      validate_string(artifact, 'translation_of', pattern: ARTIFACT_ID_PATTERN, required: false)
      validate_string(artifact, 'translation_source_digest', pattern: DIGEST_PATTERN, required: false)
      validate_string(artifact, 'translation_divergence', required: false)
      validate_relations_field(artifact)

      if artifact.metadata['source']
        source = root.join(artifact.metadata['source'])
        errors << "#{relative(artifact.path)} source does not exist: #{artifact.metadata['source']}" unless source.exist?
      end

      validate_article_source_resolvable(artifact)
    end
  end

  # An artifact says which version of this metadata contract it was written
  # against, and the validator accepts only versions it knows. `metadata_version`
  # is in REQUIRED, so an absent value is already reported as a missing field:
  # absence is not read as the initial version. A default here would let content
  # say nothing about its contract and still pass, and a checkout older than the
  # content beside it would then accept it silently — the mismatch ADR-009 names
  # and the reason the field exists.
  def validate_metadata_version(artifact)
    value = artifact.metadata['metadata_version']
    # Absent, empty, or not a string: already reported by REQUIRED and
    # validate_string. Only the value is this check's business.
    return unless value.is_a?(String) && !value.empty?
    return if supported_metadata_versions.include?(value)

    errors << "#{relative(artifact.path)} declares metadata_version '#{value}', " \
              "which this checkout does not accept (accepted: #{supported_metadata_versions.join(', ')})"
  end

  def supported_metadata_versions
    @supported_metadata_versions ||= self.class.supported_metadata_versions
  end

  # A sidecar says which file it describes. This is not what keeps the
  # publication selection safe — `article_source_path` resolves a sidecar to the
  # article beside it, and `excluded_article_sources` stops the build when it
  # cannot resolve one. It is a separate rule: an article whose source is
  # implicit is one rename away from describing a different file, and the
  # metamodel treats `source` as the link between metadata and content.
  # Front matter is its own source and needs no declaration.
  def validate_article_source_resolvable(artifact)
    return unless artifact.metadata['type'] == 'Article'
    return if artifact.path.extname == '.adoc'

    if blank?(artifact.metadata['source'])
      errors << "#{relative(artifact.path)} is an Article sidecar and must declare 'source'"
      return
    end

    resolved = article_source_path(artifact)
    return if resolved.file?
    # An absent source is already reported by the shared source check; this only
    # adds the case where the path exists but is not a file to render.
    return unless resolved.exist?

    errors << "#{relative(artifact.path)} source is not a file: #{artifact.metadata['source']}"
  end

  def validate_ids(artifacts)
    by_id = artifacts.group_by { |artifact| artifact.metadata['id'] }
    by_id.each do |id, matches|
      next if blank?(id) || matches.length == 1
      errors << "duplicate profile artifact id '#{id}' in #{matches.map { |m| relative(m.path) }.join(', ')}"
    end
  end

  def validate_relations(artifacts)
    known = artifacts.map { |artifact| artifact.metadata['id'] }.compact.to_set
    artifacts.each do |artifact|
      Array(artifact.metadata['relations']).each_with_index do |relation, index|
        location = "#{relative(artifact.path)} relation ##{index + 1}"
        unless relation.is_a?(Hash)
          errors << "#{location} must be a mapping"
          next
        end
        type = relation['type']
        target = relation['target']
        unknown_keys = relation.keys - RELATION_KEYS
        errors << "#{location} has unknown key(s): #{unknown_keys.sort.join(', ')}" unless unknown_keys.empty?
        errors << "#{location} missing type" if blank?(type)
        errors << "#{location} missing target" if blank?(target)
        errors << "#{location} missing status" if blank?(relation['status'])
        errors << "#{location} unknown type '#{type}'" if type && !RELATION_TYPES.include?(type)
        errors << "#{location} unknown status '#{relation['status']}'" if relation['status'] && !RELATION_STATUSES.include?(relation['status'])
        errors << "#{location} target must match #{ARTIFACT_ID_PATTERN.inspect}" if target && target !~ ARTIFACT_ID_PATTERN
        errors << "#{location} rationale must be a string" if relation.key?('rationale') && !relation['rationale'].is_a?(String)
        errors << "#{location} evidence must be a string" if relation.key?('evidence') && !relation['evidence'].is_a?(String)
        errors << "#{location} reviewed must be true or false" if relation.key?('reviewed') && !boolean?(relation['reviewed'])
        warnings << "#{location} references external artifact '#{target}'" if target && !known.include?(target)
      end
    end
  end

  def validate_string(artifact, field, pattern: nil, required: true)
    value = artifact.metadata[field]
    return if !required && value.nil?

    unless value.is_a?(String) && !value.empty?
      errors << "#{relative(artifact.path)} field '#{field}' must be a non-empty string"
      return
    end

    errors << "#{relative(artifact.path)} field '#{field}' must match #{pattern.inspect}" if pattern && value !~ pattern
  end

  def validate_enum(artifact, field, allowed, required: true)
    value = artifact.metadata[field]
    return if !required && value.nil?

    errors << "#{relative(artifact.path)} unknown #{field} '#{value}'" unless allowed.include?(value)
  end

  def validate_date(artifact, field, required: true)
    value = artifact.metadata[field]
    return if !required && value.nil?

    if value.is_a?(Date)
      return
    elsif value.is_a?(String)
      begin
        parsed = Date.iso8601(value)
        return if parsed.to_s == value
      rescue Date::Error
        # handled below
      end
    end

    errors << "#{relative(artifact.path)} field '#{field}' must be an ISO-8601 date"
  end

  def validate_boolean(artifact, field)
    value = artifact.metadata[field]
    return if value.nil?

    errors << "#{relative(artifact.path)} field '#{field}' must be true or false" unless boolean?(value)
  end

  def validate_string_array(artifact, field, allowed: nil)
    value = artifact.metadata[field]
    return if value.nil?

    unless value.is_a?(Array)
      errors << "#{relative(artifact.path)} field '#{field}' must be an array"
      return
    end

    value.each_with_index do |item, index|
      unless item.is_a?(String)
        errors << "#{relative(artifact.path)} field '#{field}' item ##{index + 1} must be a string"
        next
      end
      errors << "#{relative(artifact.path)} field '#{field}' item ##{index + 1} unknown value '#{item}'" if allowed && !allowed.include?(item)
    end
  end

  def validate_tags(artifact)
    tags = artifact.metadata['tags']
    return if tags.nil?

    unless tags.is_a?(Array)
      errors << "#{relative(artifact.path)} field 'tags' must be an array"
      return
    end

    duplicates = tags.group_by(&:itself).select { |_tag, matches| matches.length > 1 }.keys
    errors << "#{relative(artifact.path)} field 'tags' contains duplicate value(s): #{duplicates.join(', ')}" unless duplicates.empty?

    tags.each_with_index do |tag, index|
      unless tag.is_a?(String) && tag =~ TAG_PATTERN
        errors << "#{relative(artifact.path)} field 'tags' item ##{index + 1} must match #{TAG_PATTERN.inspect}"
      end
    end
  end

  def validate_skills(artifact)
    skills = artifact.metadata['skills']
    return if skills.nil?

    unless skills.is_a?(Array)
      errors << "#{relative(artifact.path)} field 'skills' must be an array"
      return
    end

    duplicates = skills.group_by(&:itself).select { |_skill, matches| matches.length > 1 }.keys
    errors << "#{relative(artifact.path)} field 'skills' contains duplicate value(s): #{duplicates.join(', ')}" unless duplicates.empty?

    skills.each_with_index do |skill, index|
      unless skill.is_a?(String) && skill =~ TAG_PATTERN
        errors << "#{relative(artifact.path)} field 'skills' item ##{index + 1} must match #{TAG_PATTERN.inspect}"
      end
    end
  end

  def validate_relations_field(artifact)
    relations = artifact.metadata['relations']
    return if relations.nil? || relations.is_a?(Array)

    errors << "#{relative(artifact.path)} field 'relations' must be an array"
  end

  def validate_ubiquitous_tags(artifact)
    return unless artifact.metadata['type'] == 'Article'

    tags = artifact.metadata['tags']
    return unless tags.is_a?(Array)

    used = (tags & UBIQUITOUS_TAGS).sort
    return if used.empty?

    warnings << "#{relative(artifact.path)} uses ubiquitous tag(s) with no discriminating meaning for related articles: #{used.join(', ')}"
  end

  def validate_series(artifacts)
    by_id = index_by_id(artifacts)
    artifacts.each do |artifact|
      self_id = artifact.metadata['id']

      unless artifact.metadata['type'] == 'Article'
        if %w[previous next].any? { |field| !blank?(artifact.metadata[field]) }
          errors << "#{relative(artifact.path)} 'previous'/'next' are only allowed for Articles"
        end
        next
      end

      %w[previous next].each do |field|
        target = artifact.metadata[field]
        next if blank?(target)

        referenced = by_id[target]
        if referenced.nil?
          errors << "#{relative(artifact.path)} field '#{field}' references unknown artifact '#{target}'"
        elsif referenced.metadata['type'] != 'Article'
          errors << "#{relative(artifact.path)} field '#{field}' must reference an Article, but '#{target}' is a #{referenced.metadata['type']}"
        elsif PUBLIC_STATUSES.include?(artifact.metadata['status']) &&
              !PUBLIC_STATUSES.include?(referenced.metadata['status'])
          # The public site renders the series link but not its target, so the
          # reader would follow it into a 404. Naming both sides here is what
          # separates "still writing the next part" from a broken published page.
          errors << "#{relative(artifact.path)} is #{artifact.metadata['status']} and declares #{field} '#{target}', " \
                    "which is #{referenced.metadata['status']} and therefore not on the public site"
        end
      end

      nxt = artifact.metadata['next']
      if !blank?(nxt) && (paired = by_id[nxt]) && paired.metadata['previous'] != self_id
        warnings << "#{relative(artifact.path)} declares next '#{nxt}', but '#{nxt}' does not declare previous '#{self_id}'"
      end

      prv = artifact.metadata['previous']
      if !blank?(prv) && (paired = by_id[prv]) && paired.metadata['next'] != self_id
        warnings << "#{relative(artifact.path)} declares previous '#{prv}', but '#{prv}' does not declare next '#{self_id}'"
      end
    end
  end

  # Declared language of an artifact. Absent metadata means the default
  # language, so existing single-language content stays valid unchanged.
  def artifact_language(artifact)
    artifact.metadata['language'] || DEFAULT_LANGUAGE
  end

  # Language implied by an artifact's location. The first path segment naming a
  # non-default language marks a language subtree; everything else is the
  # default language. One rule covers site pages ('site/en/...'), fragments
  # ('includes/i18n/en/...') and CV variants ('cv/en/...') alike.
  def location_language(artifact)
    segments = artifact.path.relative_path_from(profile_dir).each_filename.to_a
    segments.find { |segment| LANGUAGES.include?(segment) && segment != DEFAULT_LANGUAGE } || DEFAULT_LANGUAGE
  end

  # Keeps the declared language and the file location in sync, so the language
  # of a page can be derived from either side without them drifting apart.
  def validate_languages(artifacts)
    artifacts.each do |artifact|
      declared = artifact.metadata['language']
      # An invalid value is already reported by the enum check.
      next unless declared.nil? || LANGUAGES.include?(declared)

      expected = location_language(artifact)
      next if declared == expected
      next if declared.nil? && expected == DEFAULT_LANGUAGE

      if declared.nil?
        errors << "#{relative(artifact.path)} lies in the '#{expected}' language subtree and must declare 'language: #{expected}'"
      else
        errors << "#{relative(artifact.path)} declares 'language: #{declared}', but its location implies '#{expected}'"
      end
    end
  end

  # Validates translation provenance: which artifact an artifact was translated
  # from, and that the translation fields only appear where they mean something.
  # The original may be in any language; it does not have to be the default one.
  def validate_translations(artifacts)
    by_id = index_by_id(artifacts)

    artifacts.each do |artifact|
      location = relative(artifact.path)
      target = artifact.metadata['translation_of']

      if blank?(target)
        %w[translation_source_digest translation_divergence].each do |field|
          next if blank?(artifact.metadata[field])
          errors << "#{location} field '#{field}' is only allowed on a translation, which requires 'translation_of'"
        end
        next
      end

      if target == artifact.metadata['id']
        errors << "#{location} field 'translation_of' must not reference the artifact itself"
        next
      end

      if translation_cycle?(artifact, by_id)
        errors << "#{location} field 'translation_of' forms a translation cycle through '#{target}'"
        next
      end

      original = by_id[target]
      if original.nil?
        errors << "#{location} field 'translation_of' references unknown artifact '#{target}'"
        next
      end

      unless blank?(original.metadata['translation_of'])
        errors << "#{location} field 'translation_of' must reference the original, but '#{target}' is itself a translation"
        next
      end

      if artifact_language(original) == artifact_language(artifact)
        errors << "#{location} is declared as a translation of '#{target}', but both are written in '#{artifact_language(artifact)}'"
      end
    end
  end

  # Content fragments deliberately do not fall back. A link leading to a German
  # page is still usable, so it falls back and says so; a German paragraph inside
  # an English page is not, so the build stops instead of producing a page in
  # mixed languages. This walks the include tree of every page and rejects any
  # fragment that is not available in the page's own language.
  def validate_fragment_languages
    fragment_root = includes_dir.join('i18n')

    pages = page_sources
    pages.each do |page, language|
      walk_includes(page, language, fragment_root)
    end

    report_fragment_coverage(fragment_root, pages.values.uniq)
  end

  # Pages that carry a language: everything the site renders plus the readme.
  def page_sources
    sources = site_pages.values.map { |path| Pathname.new(path) }
    readme = profile_dir.join('readme', 'README.adoc')
    sources << readme if readme.file?

    sources.to_h { |path| [path, path_language(path)] }
  end

  # Language implied by a path, using the same language-subtree rule as the
  # metadata check.
  def path_language(path)
    segments = path.relative_path_from(profile_dir).each_filename.to_a
    segments.find { |segment| LANGUAGES.include?(segment) && segment != DEFAULT_LANGUAGE } || DEFAULT_LANGUAGE
  end

  # Follows include directives from a page, carrying the attributes defined along
  # the way so attribute-driven includes such as '{pe-description-file}' resolve.
  # Conditional blocks are not evaluated: every branch is walked, which can only
  # ask for more translations than a build needs, never fewer.
  def walk_includes(page, language, fragment_root)
    visited = Set.new
    queue = [[page, { 'includesdir' => includes_dir.to_s, 'lang' => language }]]

    until queue.empty?
      current, attributes = queue.shift
      next unless visited.add?(current.to_s)
      next unless current.file?

      attributes = attributes.dup
      current.read(encoding: 'UTF-8').each_line do |line|
        if (definition = line.match(/\A:([a-z0-9_-]+):\s+(\S.*?)\s*\z/))
          attributes[definition[1]] = definition[2]
          next
        end

        target = include_target(line, attributes)
        next if target.nil?

        resolved = (current.dirname + target).cleanpath
        next unless check_fragment_language(resolved, page, language, fragment_root)

        queue << [resolved, attributes]
      end
    end
  end

  # The include target of a line, with known attributes substituted, or nil when
  # the line is not an include, is escaped, or stays unresolvable.
  def include_target(line, attributes)
    match = line.match(/\A(\\)?include::([^\[]+)\[/)
    return nil if match.nil? || match[1]

    target = match[2].gsub(/\{([a-z0-9_-]+)\}/) { attributes[Regexp.last_match(1)] || Regexp.last_match(0) }
    target.include?('{') ? nil : target
  end

  # Reports a fragment that belongs to another language or is missing in the
  # page's language. Returns whether the include tree should be followed further.
  def check_fragment_language(resolved, page, language, fragment_root)
    return true unless resolved.to_s.start_with?("#{fragment_root}/")

    fragment_language = resolved.relative_path_from(fragment_root).each_filename.first
    return true unless LANGUAGES.include?(fragment_language)

    relative_fragment = resolved.relative_path_from(fragment_root.join(fragment_language))

    if fragment_language != language
      errors << "#{relative(page)} is written in '#{language}' but includes the '#{fragment_language}' fragment " \
                "#{relative(resolved)}; a page may only include fragments of its own language"
      return false
    end

    unless resolved.file?
      errors << "#{relative(page)} is written in '#{language}', but the fragment '#{relative_fragment}' " \
                "is not available in '#{language}': #{relative(resolved)} is missing"
      return false
    end

    true
  end

  # Untranslated fragments are not an error on their own - only including one on
  # a page of another language is. Reporting them makes the gap visible before
  # someone writes the page that needs them.
  def report_fragment_coverage(fragment_root, languages_in_use)
    default_dir = fragment_root.join(DEFAULT_LANGUAGE)
    return unless default_dir.directory?

    default_fragments = Dir.glob(default_dir.join('**/*.adoc').to_s)
                           .map { |path| Pathname.new(path).relative_path_from(default_dir).to_s }
                           .sort

    # Reported for every language that has pages, whether or not its fragment
    # directory exists yet: a language with no fragments at all is the emptiest
    # coverage there is, not a reason to stay silent.
    (languages_in_use - [DEFAULT_LANGUAGE]).sort.each do |language|
      language_dir = fragment_root.join(language)
      missing = default_fragments.reject { |fragment| language_dir.join(fragment).file? }
      next if missing.empty?

      warnings << "#{language}: #{missing.length} of #{default_fragments.length} content fragment(s) are not " \
                  "translated yet"
    end
  end

  # Page references are attribute references resolved by the generated link
  # registry. A reference no page can satisfy would render as a dead link on
  # every page that carries it, so it is rejected at source level.
  def validate_link_references(artifacts)
    known = site_pages.keys
                                 .reject { |output| language_prefixed?(output) }
                                 .map { |output| link_registry_key(output) }
                                 .to_set

    source_paths.each do |path|
      path.read(encoding: 'UTF-8').each_line.with_index do |line, index|
        line.scan(/\{(url_[a-z0-9_]+)\}/).flatten.each do |reference|
          next if known.include?(reference.sub(/_(lang|marker|pdf)\z/, ''))

          errors << "#{relative(path)} line #{index + 1}: unknown page reference '{#{reference}}'"
        end
      end
    end
  end

  # Authored profile sources that can carry page references.
  def source_paths
    Dir.glob(profile_dir.join('**/*.{adoc,html}').to_s)
       .reject { |path| path.include?('/generated/') }
       .sort
       .map { |path| Pathname.new(path) }
  end

  # Source roots the site build renders into the site root. Every AsciiDoc file
  # below them becomes a page, so the registry is derived from the file tree
  # rather than from metadata: a page without a sidecar - the toolkit, legal and
  # overview pages - still has to be linkable.
  SITE_SOURCE_ROOTS = %w[site cv].freeze

  # Site pages keyed by their output path relative to the site root. Language
  # variants live below their language prefix and are matched to their
  # default-language page by the remaining path.
  def site_pages
    SITE_SOURCE_ROOTS.each_with_object({}) do |source_root, pages|
      dir = profile_dir.join(source_root)
      next unless dir.directory?

      Dir.glob(dir.join('**/*.adoc').to_s).sort.each do |path|
        relative_source = Pathname.new(path).relative_path_from(dir).to_s
        next if relative_source.include?('generated/')
        # Editor configuration, not a page.
        next if File.basename(relative_source).start_with?('.')

        pages[relative_source.sub(/\.adoc\z/, '.html')] = path
      end
    end
  end

  # Attribute name for a page, derived from its output path so every site page
  # has a stable key without a hand-maintained mapping.
  def link_registry_key(output_path)
    "url_#{output_path.sub(/\.html\z/, '').gsub(%r{[/\-.]}, '_')}"
  end

  def link_registry_entries(pages, language)
    default_pages = pages.reject { |output, _| language_prefixed?(output) }

    default_pages.keys.sort.map do |output|
      variant = language == DEFAULT_LANGUAGE ? nil : pages["#{language}/#{output}"]
      target = variant ? "#{language}/#{output}" : output
      resolved = variant ? language : DEFAULT_LANGUAGE
      key = link_registry_key(output)

      # A link that falls back is marked with the language it leads to. The
      # marker is plain text, because attribute values are substituted into HTML
      # passthrough blocks where markup would be escaped. It starts with {nbsp}
      # rather than a space: AsciiDoc strips leading whitespace from attribute
      # values, and putting the space in the markup instead would leave a
      # trailing space on every default-language page.
      marker = resolved == language ? '' : "{nbsp}(#{DEFAULT_LANGUAGE})"

      # An attribute entry needs the space after the colon; ':name:value' is not
      # one and would end the document header, leaving every later reference
      # unresolved. An empty value is written as a bare ':name:'.
      marker_line = marker.empty? ? ":#{key}_marker:" : ":#{key}_marker: #{marker}"

      lines = ":#{key}: {basedir}/#{target}\n:#{key}_lang: #{resolved}\n#{marker_line}\n"

      # The CV is the only page that also ships as a PDF, and the PDF is written
      # next to its HTML. Giving it a registry entry keeps the download link in
      # the shared CV chrome language-aware like every other reference.
      lines += ":#{key}_pdf: {basedir}/#{target.sub(/\.html\z/, '.pdf')}\n" if output == 'cv.html'

      {
        key: key,
        output: output,
        resolved: resolved,
        fallback: resolved != language,
        lines: lines
      }
    end
  end

  def language_prefixed?(output_path)
    prefix = output_path.split('/').first
    LANGUAGES.include?(prefix) && prefix != DEFAULT_LANGUAGE
  end

  # Falling back is legitimate, but it is worth knowing about: it is the list of
  # pages a reader in that language still gets in the default language.
  def report_link_fallbacks(entries, language)
    return if language == DEFAULT_LANGUAGE

    falling_back = entries.select { |entry| entry[:fallback] }
    return if falling_back.empty?

    warnings << "#{language}: #{falling_back.length} of #{entries.length} page reference(s) fall back to " \
                "'#{DEFAULT_LANGUAGE}': #{falling_back.map { |entry| entry[:output] }.sort.join(', ')}"
  end

  # Interface terms must be complete per language. Content references may fall
  # back to the default language and say so, but a menu label or a status message
  # has nowhere to say it, so a missing key is an error rather than a fallback.
  def validate_ui_terms(artifacts)
    i18n_dir = includes_dir.join('i18n')

    # Checked without testing the directory first: docheader.adoc includes the
    # default terms unconditionally, so a missing directory breaks every page and
    # must produce the same contract error as a missing file.
    default_path = ui_terms_path(i18n_dir, DEFAULT_LANGUAGE)
    unless default_path.file?
      errors << "missing interface terms for the default language: #{relative(default_path)}"
      return
    end

    default_keys = ui_terms_keys(default_path)
    if default_keys.empty?
      errors << "#{relative(default_path)} defines no 'ui_*' interface terms"
      return
    end

    # Asked for the statuses that occur, not for every status a target could
    # render: a missing term only breaks a page that shows the notice.
    notice_statuses = artifacts.map { |artifact| artifact.metadata['status'] }.uniq & NOTICE_STATUSES
    notice_keys = notice_statuses.flat_map { |status| %W[ui_status_notice_#{status}_label ui_status_notice_#{status}_text] }
    missing_notice_keys = notice_keys - default_keys
    unless missing_notice_keys.empty?
      errors << "#{relative(default_path)} is missing the status notice term(s) #{missing_notice_keys.join(', ')}; " \
                'every status a target renders before publication needs its own wording'
    end

    languages_in_use = artifacts.map { |artifact| artifact_language(artifact) }.uniq

    (LANGUAGES - [DEFAULT_LANGUAGE]).each do |language|
      path = ui_terms_path(i18n_dir, language)

      unless path.file?
        # Only a language that content actually uses needs its interface terms.
        errors << "#{language} content exists, but its interface terms are missing: #{relative(path)}" if languages_in_use.include?(language)
        next
      end

      keys = ui_terms_keys(path)
      missing = default_keys - keys
      unknown = keys - default_keys

      errors << "#{relative(path)} is missing interface term(s): #{missing.sort.join(', ')}" unless missing.empty?
      errors << "#{relative(path)} defines interface term(s) unknown to #{relative(default_path)}: #{unknown.sort.join(', ')}" unless unknown.empty?
    end

    ([DEFAULT_LANGUAGE] + LANGUAGES).uniq.each do |language|
      path = ui_terms_path(i18n_dir, language)
      validate_ui_terms_format(path) if path.file?
    end
  end

  # Interface term files are included into the AsciiDoc document header, where a
  # blank line - and a comment line inside an include - ends the header. Anything
  # after that point silently stops being a header attribute, which disables
  # ':stylesheet:' and ':copycss:' and makes the site render with the default
  # Asciidoctor theme. The symptom looks nothing like the cause, so the format is
  # validated rather than left to memory.
  def validate_ui_terms_format(path)
    path.read(encoding: 'UTF-8').lines.each_with_index do |line, index|
      next if line.match?(/\A:ui_[a-z0-9_]+:\s/)

      reason = if line.strip.empty?
                 'a blank line ends the AsciiDoc header'
               elsif line.start_with?('//')
                 'a comment line inside a header include ends the header'
               else
                 'only attribute entries are allowed'
               end
      errors << "#{relative(path)} line #{index + 1}: #{reason}; interface term files must contain nothing but ':ui_*:' entries"
    end
  end

  def ui_terms_path(i18n_dir, language)
    i18n_dir.join("ui-#{language}.adoc")
  end

  # Interface terms as values, resolved the same way the AsciiDoc cascade does:
  # the default language defines every key, the page language overrides what it
  # translates. Used where a value has to be baked into generated output because
  # no page header is available to resolve an attribute reference.
  def ui_terms_values(language)
    i18n_dir = includes_dir.join('i18n')
    [DEFAULT_LANGUAGE, language].uniq.each_with_object({}) do |candidate, terms|
      path = ui_terms_path(i18n_dir, candidate)
      next unless path.file?

      path.read(encoding: 'UTF-8').lines.each do |line|
        match = line.match(/\A:(ui_[a-z0-9_]+):\s+(\S.*?)\s*\z/)
        terms[match[1]] = match[2] if match
      end
    end
  end

  # Attribute names defined in an interface term file, ignoring comments.
  def ui_terms_keys(path)
    path.read(encoding: 'UTF-8').lines.filter_map do |line|
      match = line.match(/\A:(ui_[a-z0-9_]+):/)
      match && match[1]
    end
  end

  # Walks the translation_of chain and reports whether it revisits an artifact.
  def translation_cycle?(artifact, by_id)
    seen = [artifact.metadata['id']].compact
    current = artifact

    loop do
      target = current.metadata['translation_of']
      return false if blank?(target)
      return true if seen.include?(target)

      seen << target
      current = by_id[target]
      return false if current.nil?
    end
  end

  # Languages that have a CV; each gets its own publications fragment.
  def cv_languages(artifacts)
    languages = artifacts.select { |artifact| artifact.metadata['type'] == 'CV' }
                         .map { |artifact| artifact_language(artifact) }.uniq
    languages.sort_by { |language| [language == DEFAULT_LANGUAGE ? 0 : 1, language] }
  end

  # The curated items, or none when the selection file is absent or unreadable.
  # Validation reports what is wrong with the file; generation only skips what
  # it cannot use.
  def cv_publication_selection
    path = profile_dir.join(CV_PUBLICATIONS_FILE)
    return [] unless path.file?

    data = YAML.safe_load(path.read(encoding: 'UTF-8'), permitted_classes: [Date], aliases: false)
    selected = data.is_a?(Hash) ? data['selected'] : nil
    return [] unless selected.is_a?(Array)

    selected.filter_map { |item| stringify(item) }
            .select { |item| (item.keys & CV_PUBLICATION_KEYS).length == 1 }
  rescue Psych::SyntaxError
    []
  end

  # The variant of a translation group the CV shows: the published one in the
  # CV language, otherwise the referenced article, otherwise the published
  # original, otherwise the first published variant by id. Nil when no variant
  # is published.
  def cv_publication_variant(group, referenced, language)
    published = group.select { |member| PUBLIC_STATUSES.include?(member.metadata['status']) }
    return nil if published.empty?

    published.find { |member| artifact_language(member) == language } ||
      (published.include?(referenced) ? referenced : nil) ||
      published.find { |member| blank?(member.metadata['translation_of']) } ||
      published.min_by { |member| member.metadata['id'].to_s }
  end

  def render_cv_publications(entries, language)
    lines = ['// Generated from cv/publications.yaml and the article metadata (issue #154). Do not edit manually.']
    return "#{lines.join("\n")}\n" if entries.empty?

    lines.concat([
      'ifeval::["{backend}" == "pdf"]',
      ":cv-publications-base: #{CV_PUBLICATIONS_SITE_URL}",
      'endif::[]',
      'ifeval::["{backend}" != "pdf"]',
      ':cv-publications-base: {basedir}',
      'endif::[]',
      '',
      '[.new-section]',
      '== {ui_cv_publications}',
      ''
    ])
    entries.each do |entry|
      lines.concat(render_cv_publication_entry(entry, language))
    end
    lines << ''
    lines.join("\n")
  end

  def render_cv_publication_entry(entry, language)
    if entry[:kind] == :article
      article = entry[:article]
      href = "{cv-publications-base}/#{cv_article_output_path(article)}"
      details = [CV_PUBLICATIONS_SITE_NAME, cv_published_date(article) && format_date(cv_published_date(article))]
      entry_language = artifact_language(article)
      title = article.metadata['title'].to_s
    else
      href = entry[:url]
      details = [[entry[:medium], entry[:issue]].reject { |part| blank?(part) }.join(' ')]
      entry_language = entry[:language]
      title = entry[:title]
    end
    details << entry_language.to_s.upcase if !blank?(entry_language) && entry_language != language
    details = details.reject { |part| blank?(part) }

    ["* link:#{href}[#{asciidoc_link_text(title)}^] +", "#{details.join(', ')}"]
  end

  # The article's documented publication date, or nil. Unlike
  # publication_date, the CV never falls back to 'created': issue #154 makes
  # the publication date the measure, and a CV must not state a date nobody
  # recorded.
  def cv_published_date(article)
    parse_iso_date(article.metadata['published'])
  end

  # Output path of an article relative to the site root. Falls back to the path
  # below the profile root for trees that do not follow the site layout.
  def cv_article_output_path(article)
    path = article_source_path(article)
    source_output_path(path) || path.relative_path_from(profile_dir).sub_ext('.html').to_s
  end

  # Link text inside an AsciiDoc macro ends at the first unescaped ']'.
  def asciidoc_link_text(text)
    text.gsub(']', '\\]')
  end

  def parse_iso_date(value)
    return value if value.is_a?(Date)
    return nil if blank?(value)

    Date.iso8601(value.to_s)
  rescue Date::Error
    nil
  end

  def validate_cv_publications(artifacts)
    path = profile_dir.join(CV_PUBLICATIONS_FILE)
    return unless path.file?

    label = relative(path)
    begin
      data = YAML.safe_load(path.read(encoding: 'UTF-8'), permitted_classes: [Date], aliases: false)
    rescue Psych::SyntaxError => e
      errors << "#{label} has invalid YAML: #{e.message.lines.first.strip}"
      return
    end

    unless data.is_a?(Hash) && (data['selected'].nil? || data['selected'].is_a?(Array))
      errors << "#{label} must be a mapping with a 'selected' list"
      return
    end
    unknown = data.keys.map(&:to_s) - %w[selected]
    errors << "#{label} has unknown key(s): #{unknown.sort.join(', ')}" unless unknown.empty?

    by_id = index_by_id(artifacts)
    seen = {}
    Array(data['selected']).each_with_index do |raw, index|
      item = stringify(raw)
      where = "#{label} entry #{index + 1}"
      if item.nil? || (item.keys & CV_PUBLICATION_KEYS).length != 1 || !(item.keys - CV_PUBLICATION_KEYS).empty?
        errors << "#{where} must have exactly one of 'article' (an article ID) or 'external' (a contribution elsewhere)"
        next
      end

      if item.key?('article')
        validate_cv_selected_article(item['article'], where, by_id, seen)
      else
        validate_cv_external(item['external'], where, seen, by_id)
      end
    end
  end

  def validate_cv_selected_article(id, where, by_id, seen)
    unless id.is_a?(String) && id.match?(ARTIFACT_ID_PATTERN)
      errors << "#{where} 'article' must be an artifact ID"
      return
    end

    article = by_id[id]
    if article.nil?
      errors << "#{where} references unknown artifact '#{id}'"
      return
    end
    unless article.metadata['type'] == 'Article'
      errors << "#{where} must reference an Article, but '#{id}' is a #{article.metadata['type']}"
      return
    end

    key = "article:#{translation_group_key(article)}"
    warnings << "#{where} selects '#{id}', which is already selected; it is shown once" if seen.key?(key)
    seen[key] = true

    status = article.metadata['status']
    return if PUBLIC_STATUSES.include?(status)

    warnings << "#{where} selects '#{id}', which is #{status}; the CV shows it once it is published"
  end

  def validate_cv_external(external, where, seen, by_id = {})
    unless external.is_a?(Hash)
      errors << "#{where} 'external' must be a mapping with title, medium and url"
      return
    end

    external = stringify(external)
    unknown = external.keys - CV_EXTERNAL_KEYS
    errors << "#{where} 'external' has unknown key(s): #{unknown.sort.join(', ')}" unless unknown.empty?
    %w[title medium url].each do |field|
      value = external[field]
      errors << "#{where} 'external' is missing '#{field}'" unless value.is_a?(String) && !value.strip.empty?
    end
    if external['url'].is_a?(String) && !external['url'].match?(%r{\Ahttps?://\S+\z})
      errors << "#{where} 'external' url must be an absolute http(s) URL"
    end
    if external.key?('issue') && !(external['issue'].is_a?(String) && !external['issue'].strip.empty?)
      errors << "#{where} 'external' issue must be a non-empty string"
    end
    if external.key?('language') && !LANGUAGES.include?(external['language'])
      errors << "#{where} 'external' language must be one of #{LANGUAGES.join(', ')}"
    end

    if external.key?('published')
      errors << "#{where} 'external' published must be an ISO date (YYYY-MM-DD)" if parse_iso_date(external['published']).nil?
    else
      warnings << "#{where} '#{external['title']}' has no 'published' date; the CV shows it once it is officially published"
    end

    if external.key?('id')
      id = external['id']
      if !(id.is_a?(String) && id.match?(ARTIFACT_ID_PATTERN))
        errors << "#{where} 'external' id must have the form of an artifact ID, such as EXT-001-it-spektrum"
      elsif seen.key?("id:#{id}") || by_id.key?(id)
        errors << "#{where} 'external' id '#{id}' is already taken"
      end
      seen["id:#{id}"] = true
    end

    url = external['url'].to_s.strip
    return if url.empty?

    warnings << "#{where} repeats the URL #{url}; it is shown once" if seen.key?("url:#{url}")
    seen["url:#{url}"] = true
  end

  def public_articles(artifacts)
    artifacts.select do |artifact|
      artifact.metadata['type'] == 'Article' && PUBLIC_STATUSES.include?(artifact.metadata['status'])
    end
  end

  # The articles the generated listings of this run offer: those the target
  # being generated for carries. For the public target these are exactly the
  # public articles.
  def listed_articles(artifacts)
    artifacts.select do |artifact|
      artifact.metadata['type'] == 'Article' && @listed_statuses.include?(artifact.metadata['status'])
    end
  end

  # Newest first by publication date, ties broken by id for deterministic output.
  def sort_articles(articles)
    articles.sort_by { |article| [-publication_ordinal(article), article.metadata['id'].to_s] }
  end

  def publication_ordinal(article)
    date = publication_date(article)
    date ? date.jd : 0
  end

  # Publication date is 'published' when present, otherwise 'created'.
  def publication_date(article)
    raw = article.metadata['published'] || article.metadata['created']
    return raw if raw.is_a?(Date)

    begin
      Date.iso8601(raw.to_s)
    rescue Date::Error
      nil
    end
  end

  def format_date(date)
    date.nil? ? '' : date.strftime('%d.%m.%Y')
  end

  # Language-specific summary with fallback to the language-neutral 'summary'.
  def summary_for(article, language)
    article.metadata["summary_#{language}"] || article.metadata['summary'] || ''
  end

  def tags_in_use(articles)
    articles.flat_map { |article| Array(article.metadata['tags']) }.uniq.sort
  end

  def skills_in_use(articles)
    articles.flat_map { |article| Array(article.metadata['skills']) }.uniq.sort
  end

  # Turns a slug into a readable heading, e.g. "Software-Architektur" -> "Software Architektur".
  def humanize_slug(slug)
    slug.to_s.tr('-', ' ')
  end

  # The articles directory a set of articles belongs to; the listings live
  # beneath it. Derived from the enclosing 'articles' directory rather than from
  # the common ancestor of the sources: with a single article in one language the
  # common ancestor is that article's own subdirectory, which would bury that
  # language's listings one level too deep.
  def articles_base_dir(articles)
    dirs = articles.map { |article| article_source_path(article).dirname }
    return nil if dirs.empty?

    roots = dirs.filter_map { |dir| enclosing_articles_dir(dir) }.uniq
    return roots.min_by { |dir| dir.to_s.length } unless roots.empty?

    dirs.reduce { |common, dir| common_ancestor(common, dir) }
  end

  # Nearest ancestor directory named 'articles', or nil when the sources do not
  # follow that convention.
  def enclosing_articles_dir(dir)
    current = dir
    until current.basename.to_s == 'articles'
      parent = current.parent
      return nil if parent == current

      current = parent
    end
    current
  end

  def common_ancestor(first, second)
    shared = []
    first.each_filename.to_a.zip(second.each_filename.to_a).each do |left, right|
      break if left.nil? || left != right

      shared << left
    end
    Pathname.new("/#{shared.join('/')}")
  end

  # Relative href from an output directory to a target output path.
  def article_href(from_dir, target_path)
    target_path.relative_path_from(from_dir).to_s
  end

  def tag_page_output_path(articles_dir, tag)
    articles_dir.join('lists', "tag-#{tag}.html")
  end

  def render_list_fragment(articles, from_dir:, language:)
    ['// Generated article list. Do not edit manually.',
     '++++',
     article_list_html(articles, from_dir: from_dir, articles_dir: from_dir, language: language),
     '++++',
     ''].join("\n")
  end

  # Names the other languages that publish articles for this listing. Deliberately
  # without a count: a number would be a claim about how much is on the other side,
  # and 'one further article' is already wrong when that language has fewer. Naming
  # the languages stays true for any number of articles and any number of languages.
  def other_languages_note(language, others, terms)
    return '' if others.empty?

    names = others.sort.map { |other| terms.fetch("ui_language_name_#{other}", other) }
    sentence = terms.fetch('ui_article_list_other_languages', '').sub('%languages%', names.join(', '))
    return '' if sentence.empty?

    "<p class=\"article-list-languages\">#{h(sentence)}</p>"
  end

  def render_list_page(title:, articles:, output_dir:, articles_dir:, language:, other_languages: [])
    body = [other_languages_note(language, other_languages, ui_terms_values(language)),
            '<p class="article-list-back"><a href="../articles.html">&#8592; {ui_article_list_back}</a></p>',
            article_list_html(articles, from_dir: output_dir, articles_dir: articles_dir, language: language)]
           .reject(&:empty?).join("\n")

    ['// Generated article list page. Do not edit manually.',
     "= #{title}",
     ':lang: ' + language,
     'ifdef::buildsite[]',
     ":basedir: #{site_root_relative_prefix(output_dir)}",
     'endif::[]',
     'include::{includesdir}/../../revinfo.adoc[]',
     ':revdate!:',
     ':revnumber!:',
     ':revremark!:',
     ':active: articles',
     'include::{includesdir}/docheader.adoc[]',
     '',
     '[subs="attributes"]',
     '++++',
     body,
     '++++',
     ''].join("\n")
  end

  # Relative prefix from an output directory back to the site root, used as
  # {basedir}. A hard-coded '../..' only holds for the default language, which
  # sits directly under the site root; a language subtree is one level deeper and
  # would resolve its stylesheet and menu links inside its own directory.
  def site_root_relative_prefix(output_dir)
    relative = site_relative_dir(output_dir)
    return '../..' if relative.nil?

    depth = relative.each_filename.count
    depth.zero? ? '.' : Array.new(depth, '..').join('/')
  end

  # Path of a directory relative to the site root it belongs to, or nil when it
  # is outside the rendered source roots.
  def site_relative_dir(dir)
    SITE_SOURCE_ROOTS.each do |source_root|
      root = profile_dir.join(source_root)
      next unless dir.to_s == root.to_s || dir.to_s.start_with?("#{root}/")

      return dir.relative_path_from(root)
    end
    nil
  end

  def article_list_html(articles, from_dir:, articles_dir:, language:)
    return '<div class="article-list"></div>' if articles.empty?

    cards = articles.map { |article| article_card_html(article, from_dir: from_dir, articles_dir: articles_dir, language: language) }
    ['<div class="article-list">', *cards, '</div>'].join("\n")
  end

  def article_card_html(article, from_dir:, articles_dir:, language:)
    href = h(article_href(from_dir, article_source_path(article).sub_ext('.html')))
    title = h(article.metadata['title'])
    date = publication_date(article)
    summary = summary_for(article, language)
    tags = Array(article.metadata['tags'])

    parts = ['  <article class="skillbox article-card">']
    parts << "    <h3 class=\"article-card-title\"><a href=\"#{href}\">#{title}</a></h3>"
    unless date.nil?
      parts << "    <p class=\"article-card-date\"><time datetime=\"#{h(date.iso8601)}\">#{h(format_date(date))}</time></p>"
    end
    parts << "    <p class=\"article-card-summary\">#{h(summary)}</p>" unless summary.empty?
    unless tags.empty?
      parts << "    <p class=\"article-card-tags\">#{tag_links_html(tags, from_dir: from_dir, articles_dir: articles_dir)}</p>"
    end
    parts << '  </article>'
    parts.join("\n")
  end

  def render_article_tags(article, articles_dir)
    tags = Array(article.metadata['tags'])
    return '' if tags.empty?

    from_dir = article_source_path(article).dirname
    ['// Generated article tags. Do not edit manually.',
     '++++',
     "<p class=\"article-card-tags article-tags\">#{tag_links_html(tags, from_dir: from_dir, articles_dir: articles_dir)}</p>",
     '++++',
     ''].join("\n")
  end

  def render_article_comments(article)
    article_id = article.metadata['id'].to_s
    article_title = article.metadata['title'].to_s
    issue_title = "[Artikelkommentar] [#{article_id}] #{article_title}"
    new_issue_url = "https://github.com/#{ARTICLE_COMMENTS_REPOSITORY}/issues/new?" \
                    "template=#{CGI.escape(ARTICLE_COMMENTS_TEMPLATE)}&title=#{CGI.escape(issue_title)}&" \
                    "article_id=#{CGI.escape(article_id)}&article_title=#{CGI.escape(article_title)}"

    # Status wording for the browser script. The values stay AsciiDoc attribute
    # references so the block's "subs=attributes" resolves them against the page's
    # own interface terms, which makes the script itself free of any wording.
    comment_terms = {
      'i18n-empty' => '{ui_comments_empty}',
      'i18n-loading' => '{ui_comments_loading}',
      'i18n-error' => '{ui_comments_error}',
      'i18n-count-one' => '{ui_comments_count_one}',
      'i18n-count-many' => '{ui_comments_count_many}'
    }.map { |name, value| "data-#{name}=\"#{value}\"" }.join(' ')

    ['// Generated article comments. Do not edit manually.',
     'ifdef::buildsite[]',
     '[subs="attributes"]',
     '++++',
     "<section class=\"article-comments\" data-article-comments data-repository=\"#{h(ARTICLE_COMMENTS_REPOSITORY)}\" data-article-id=\"#{h(article_id)}\" #{comment_terms}>",
     '  <h2>{ui_comments_heading}</h2>',
     '  <p>{ui_comments_intro}</p>',
     '  <p class="article-comments-notice">{ui_comments_notice} <a href="{url_legal}#comments">{ui_comments_notice_link}</a></p>',
     "  <p><a class=\"article-comment-create fingerPointsTo\" href=\"#{h(new_issue_url)}\" target=\"_blank\" rel=\"noopener noreferrer\">{ui_comments_create}</a></p>",
     '  <button class="article-comments-load" type="button">{ui_comments_load}</button>',
     '  <p class="article-comments-status" aria-live="polite"></p>',
     '  <ul class="article-comments-list"></ul>',
     '</section>',
     '<script src="{basedir}/stylesheet/article-comments.js?v={theme_version}"></script>',
     '++++',
     'endif::[]',
     ''].join("\n")
  end

  def tag_links_html(tags, from_dir:, articles_dir:)
    tags.map do |tag|
      href = h(article_href(from_dir, tag_page_output_path(articles_dir, tag)))
      "<a class=\"article-card-tag\" href=\"#{href}\">#{h(tag)}</a>"
    end.join(' ')
  end

  def render_navigation(article, all_articles, by_id)
    previous = series_link_target(by_id, article.metadata['previous'])
    nxt = series_link_target(by_id, article.metadata['next'])
    related = related_articles(article, all_articles)

    sections = [
      nav_prev_html(article, previous),
      nav_related_html(article, related),
      nav_next_html(article, nxt)
    ].compact
    return '' if sections.empty?

    lines = []
    lines << '// Generated article navigation. Do not edit manually.'
    # The wording comes from the interface terms of the page this include
    # lands on, so a translated article gets translated navigation.
    lines << '[subs="attributes"]'
    lines << '++++'
    lines << '<nav class="article-nav" aria-label="{ui_article_nav_label}">'
    lines.concat(sections)
    lines << '</nav>'
    lines << '++++'
    lines << ''
    lines.join("\n")
  end

  def nav_prev_html(from_article, target)
    return nil if target.nil?

    href = h(article_link_href(from_article, target))
    title = h(target.metadata['title'])
    "  <div class=\"article-nav-prev\">\n" \
      "    <a href=\"#{href}\" rel=\"prev\"><span class=\"article-nav-label\">&#8592; {ui_article_nav_prev}</span>" \
      "<span class=\"article-nav-title\">#{title}</span></a>\n" \
      '  </div>'
  end

  def nav_next_html(from_article, target)
    return nil if target.nil?

    href = h(article_link_href(from_article, target))
    title = h(target.metadata['title'])
    "  <div class=\"article-nav-next\">\n" \
      "    <a href=\"#{href}\" rel=\"next\"><span class=\"article-nav-label\">{ui_article_nav_next} &#8594;</span>" \
      "<span class=\"article-nav-title\">#{title}</span></a>\n" \
      '  </div>'
  end

  def nav_related_html(from_article, related)
    return nil if related.empty?

    page_language = artifact_language(from_article)
    items = related.map do |target|
      marker = artifact_language(target) == page_language ? '' : "&#160;(#{artifact_language(target)})"
      "      <li><a href=\"#{h(article_link_href(from_article, target))}\">#{h(target.metadata['title'])}#{marker}</a></li>"
    end
    ['  <div class="article-nav-related">',
     '    <span class="article-nav-heading">{ui_article_nav_related}</span>',
     '    <ul>',
     *items,
     '    </ul>',
     '  </div>'].join("\n")
  end

  def related_articles(article, all_articles)
    self_id = article.metadata['id']
    # Translations of this article are excluded along with the article itself.
    # They share its tags, and resolving a suggestion to the reader's language
    # would otherwise turn a variant of this very article into a recommendation
    # to read it.
    self_group = translation_group_key(article)
    own_variants = all_articles.select { |candidate| translation_group_key(candidate) == self_group }
                               .map { |candidate| candidate.metadata['id'] }
    excluded = (own_variants + [self_id, article.metadata['previous'], article.metadata['next']]).compact.to_set
    self_tags = meaningful_tags(article)
    linked = related_relation_ids(article, all_articles)

    candidates = all_articles.reject do |candidate|
      excluded.include?(candidate.metadata['id']) || !@listed_statuses.include?(candidate.metadata['status'])
    end

    scored = candidates.filter_map do |candidate|
      shared = (self_tags & meaningful_tags(candidate)).length
      is_linked = linked.include?(candidate.metadata['id'])
      next unless is_linked || shared.positive?

      { article: candidate, linked: is_linked, shared: shared }
    end

    ranked = scored.sort_by do |entry|
      [entry[:linked] ? 0 : 1, -entry[:shared], -date_ordinal(entry[:article]), entry[:article].metadata['id'].to_s]
    end.map { |entry| entry[:article] }

    prefer_same_language(ranked, artifact_language(article), all_articles).first(RELATED_LIMIT)
  end

  # Recommendations are resolved like page references: the same-language variant
  # of a suggested article wins, and a suggestion that exists only in the default
  # language is still offered rather than dropped - a reader can follow it, and
  # the link says which language it leads to.
  def prefer_same_language(articles, language, all_articles)
    groups = all_articles.group_by { |candidate| translation_group_key(candidate) }
    seen = Set.new

    articles.filter_map do |candidate|
      key = translation_group_key(candidate)
      next unless seen.add?(key)

      variant = groups.fetch(key, []).find { |sibling| artifact_language(sibling) == language }
      variant || candidate
    end
  end

  # Articles that are translations of one another share a group key, so a
  # suggestion can be swapped for its variant in the reader's language.
  def translation_group_key(article)
    article.metadata['translation_of'] || article.metadata['id']
  end

  def related_relation_ids(article, all_articles)
    self_id = article.metadata['id']
    article_ids = all_articles.map { |candidate| candidate.metadata['id'] }.to_set
    ids = Set.new

    Array(article.metadata['relations']).each do |relation|
      target = relation.is_a?(Hash) ? relation['target'] : nil
      ids << target if target && article_ids.include?(target)
    end

    all_articles.each do |other|
      next if other.metadata['id'] == self_id

      Array(other.metadata['relations']).each do |relation|
        ids << other.metadata['id'] if relation.is_a?(Hash) && relation['target'] == self_id
      end
    end

    ids
  end

  def meaningful_tags(article)
    Array(article.metadata['tags']) - UBIQUITOUS_TAGS
  end

  # A series neighbour the target being generated for renders, or nil. A
  # preview article may point at a part that is still a draft; the preview
  # target does not render that part, so a link to it would lead nowhere.
  # For the public target this changes nothing that is rendered: validation
  # already refuses a published article whose neighbour is unpublished.
  def series_link_target(by_id, id)
    target = lookup_article(by_id, id)
    target if target && @listed_statuses.include?(target.metadata['status'])
  end

  def lookup_article(by_id, id)
    return nil if blank?(id)

    article = by_id[id]
    article if article && article.metadata['type'] == 'Article'
  end

  # Relative href between two pages. Every page, generated listings included, is
  # rendered where its source lives, so the source paths give the right depth.
  def page_link_href(from_source, to_source)
    to_source.sub_ext('.html').relative_path_from(from_source.dirname).to_s
  end

  def article_link_href(from_article, to_article)
    from_dir = article_source_path(from_article).dirname
    target = article_source_path(to_article).sub_ext('.html')
    target.relative_path_from(from_dir).to_s
  end

  # The article file an artifact describes.
  #
  # A sidecar is named '<slug>.profile.yaml', so its article is found by
  # dropping the whole '.profile.yaml' suffix. Replacing only the extension
  # yields '<slug>.profile.adoc', a file that does not exist — and a selection
  # built on a path that resolves to nothing excludes nothing, which is how a
  # draft would reach a public target.
  def article_source_path(article)
    source = article.metadata['source']
    return root.join(source) if source.is_a?(String) && !source.empty?

    basename = article.path.basename.to_s
    if (slug = basename[/\A(.+)\.profile\.ya?ml\z/, 1])
      return article.path.dirname.join("#{slug}.adoc")
    end

    article.path.sub_ext('.adoc')
  end
  # Promotion (scripts/article-promotion.rb) moves an article's source, so it
  # asks the same question this validator answers rather than a second copy.
  public :article_source_path

  def article_slug(article)
    article_source_path(article).basename('.adoc').to_s
  end

  def date_ordinal(article)
    value = article.metadata['created']
    return value.jd if value.is_a?(Date)

    begin
      Date.iso8601(value.to_s).jd
    rescue Date::Error
      0
    end
  end

  def index_by_id(artifacts)
    artifacts.each_with_object({}) do |artifact, index|
      id = artifact.metadata['id']
      index[id] = artifact unless blank?(id)
    end
  end

  def boolean?(value)
    value == true || value == false
  end

  def render_index(artifacts, output_path)
    lines = []
    lines << '[[profile-artifact-index]]'
    lines << '= Profile Artifact Index'
    lines << ''
    lines << '// Generated from profile artifact metadata. Do not edit manually.'
    lines << ''
    lines << '[cols="1,1,2,1,2,2", options="header"]'
    lines << '|==='
    lines << '| ID | Type | Title | Status | Channels | Source'
    artifacts.sort_by { |artifact| artifact.metadata['id'].to_s }.each do |artifact|
      metadata = artifact.metadata
      source = metadata['source'] || relative(artifact.path)
      lines << "| #{cell(metadata['id'])}"
      lines << "| #{cell(metadata['type'])}"
      lines << "| #{cell(metadata['title'])}"
      lines << "| #{cell(metadata['status'])}"
      lines << "| #{cell(Array(metadata['channels']).join(', '))}"
      lines << "| `#{cell(source)}`"
    end
    lines << '|==='
    lines << ''
    lines.join("\n")
  end

  def blank?(value)
    value.nil? || (value.respond_to?(:empty?) && value.empty?)
  end

  def cell(value)
    value.to_s.gsub('|', '\|').gsub("\n", ' ')
  end

  def h(value)
    CGI.escapeHTML(value.to_s)
  end

  def relative(path)
    relative_to(path, root)
  end
  # The collision report names a counterpart in another root by that root.
  public :relative

  # Paths are reported relative to the tree they belong to. A rendered target may
  # live under a different root than the content that produced it, so the base is
  # passed in rather than always being `root`.
  def relative_to(path, base)
    Pathname.new(path).expand_path.relative_path_from(Pathname.new(base).expand_path).to_s
  rescue ArgumentError
    path.to_s
  end
end

if $PROGRAM_NAME == __FILE__
  default_root = Pathname.new(__dir__).join('..').expand_path
  options = {
    root: default_root,
    profile_dir: nil,
    generate: false,
    generate_status_notices: false,
    output: nil,
    article_comment_allowlist: nil,
    accept_translation: nil,
    language_alternates: nil,
    list_public_source_exclusions: false,
    list_target_asset_dirs: false,
    verify_public_target_output: false,
    verify_target_completeness: false,
    verify_ai_assistance_badges: false,
    includes_dir: nil,
    target: 'public',
    output_root: nil
  }
  OptionParser.new do |parser|
    parser.on('--root PATH') { |value| options[:root] = Pathname.new(value) }
    parser.on('--profile-dir PATH') { |value| options[:profile_dir] = Pathname.new(value) }
    parser.on('--generate') { options[:generate] = true }
    # Only the per-article status notices. The private target asks for these
    # and nothing else, because the other generators write into the public
    # includes tree (ADR-009). Issue #88.
    parser.on('--generate-status-notices') { options[:generate_status_notices] = true }
    parser.on('--output PATH') { |value| options[:output] = value }
    parser.on('--article-comment-allowlist PATH') { |value| options[:article_comment_allowlist] = value }
    parser.on('--accept-translation ID') { |value| options[:accept_translation] = value }
    parser.on('--language-alternates PATH') { |value| options[:language_alternates] = value }
    parser.on('--list-public-source-exclusions') { options[:list_public_source_exclusions] = true }
    parser.on('--list-target-asset-dirs') { options[:list_target_asset_dirs] = true }
    parser.on('--verify-public-target-output') { options[:verify_public_target_output] = true }
    # The converse: every article page the target's status set selects is there.
    parser.on('--verify-target-completeness') { options[:verify_target_completeness] = true }
    # The AI assistance badges of a rendered target; needs --output-root.
    parser.on('--verify-ai-assistance-badges') { options[:verify_ai_assistance_badges] = true }
    # Where the shared includes live. A content root that owns none - the private
    # repository, per ADR-009 - points at the tree that does.
    parser.on('--includes-dir PATH') { |value| options[:includes_dir] = Pathname.new(value) }
    # Which publication target the selection and output questions are about.
    parser.on('--target NAME') { |value| options[:target] = value }
    # Where the rendered target lives, when that is not the content root.
    parser.on('--output-root PATH') { |value| options[:output_root] = Pathname.new(value) }
    # Another content root this one must not collide with: the private
    # validation names the public root here. Issue #94.
    parser.on('--compare-root PATH') { |value| options[:compare_root] = Pathname.new(value) }
  end.parse!

  root = options[:root]
  profile_dir = options[:profile_dir] || root.join('src-content/profile')
  output = options[:output] || 'src-content/profile/generated/profile-artifact-index.adoc'

  target = options[:target]
  unless ProfileArtifactValidator::TARGET_STATUSES.key?(target)
    warn "unknown target '#{target}'; known targets: #{ProfileArtifactValidator::TARGET_STATUSES.keys.join(', ')}"
    exit(1)
  end

  validator = ProfileArtifactValidator.new(
    root: root,
    profile_dir: profile_dir,
    includes_dir: options[:includes_dir],
    target: target
  )

  # Answers the build's question about publication selection and nothing else.
  # It reports no findings and fails on no metadata error, because the build
  # asks while it configures itself: a validation failure here would break every
  # Gradle invocation instead of the validator task that owns that report.
  if options[:list_public_source_exclusions]
    begin
      puts validator.excluded_article_sources(validator.scan_artifacts, target: target)
    rescue ProfileArtifactValidator::UnresolvableArticleSource => e
      warn "Publication selection failed: #{e.message}"
      exit(1)
    end
    exit(0)
  end

  # Asked the same way and for the same reason as the selection above: while the
  # build configures itself, so it reports no findings and fails on no metadata
  # error.
  if options[:list_target_asset_dirs]
    begin
      puts validator.article_asset_dirs(validator.scan_artifacts, target: target)
    rescue ProfileArtifactValidator::UnresolvableArticleSource => e
      warn "Publication selection failed: #{e.message}"
      exit(1)
    end
    exit(0)
  end

  # Checks the rendered output rather than the selection that produced it, so
  # the guarantee holds even for a build invoked in a way that skipped the
  # selection.
  if options[:verify_public_target_output]
    begin
      unexpected = validator.unexpected_target_outputs(
        validator.scan_artifacts,
        target: target,
        output_root: options[:output_root]
      )
    rescue ProfileArtifactValidator::UnresolvableArticleSource => e
      warn "Publication selection failed: #{e.message}"
      exit(1)
    end

    if unexpected.empty?
      puts "The '#{target}' target contains no output of an article it must not carry."
      exit(0)
    end

    warn "The '#{target}' target contains output of #{unexpected.length} article(s) it must not carry " \
         "(accepted statuses: #{ProfileArtifactValidator::TARGET_STATUSES.fetch(target).join(', ')}):"
    unexpected.each { |path| warn "  - #{path}" }
    exit(1)
  end

  if options[:verify_target_completeness]
    missing = validator.missing_target_outputs(
      validator.scan_artifacts,
      target: target,
      output_root: options[:output_root]
    )

    if missing.empty?
      puts "The '#{target}' target contains the page of every article it must carry."
      exit(0)
    end

    warn "The '#{target}' target lacks the page of #{missing.length} article(s) it must carry " \
         "(accepted statuses: #{ProfileArtifactValidator::TARGET_STATUSES.fetch(target).join(', ')}):"
    missing.each { |path| warn "  - #{path}" }
    exit(1)
  end

  # Asked of a rendered target like the publication status above, and for the
  # same reason no findings of the metadata are reported here: the validator
  # task owns those.
  if options[:verify_ai_assistance_badges]
    output_root = options[:output_root] or abort('--verify-ai-assistance-badges needs --output-root')
    abort("#{output_root} does not exist") unless output_root.directory?

    findings = validator.ai_assistance_badge_findings(validator.scan_artifacts, output_root: output_root)
    if findings.empty?
      puts "Every article in #{output_root} shows the AI assistance badge its metadata declares."
      exit(0)
    end

    warn "AI assistance badges in #{output_root} do not match the article metadata:"
    findings.each { |finding| warn "  - #{finding}" }
    exit(1)
  end

  artifacts = validator.validate
  if options[:compare_root]
    compare_root = options[:compare_root].expand_path
    other = ProfileArtifactValidator.new(root: compare_root, profile_dir: compare_root.join('src-content/profile'))
    validator.validate_collisions_with(artifacts, other)
  end
  validator.report(artifacts)
  exit(1) unless validator.errors.empty?

  if options[:accept_translation]
    path = validator.accept_translation(artifacts, options[:accept_translation])
    puts "Accepted current original for #{options[:accept_translation]}: #{path.relative_path_from(root)}"
    exit(0)
  end

  if options[:generate_status_notices] && !options[:generate]
    notice_paths = validator.generate_status_notices(artifacts)
    puts "Generated #{notice_paths.length} status notice(s)."
  end

  warnings_before_generate = validator.warnings.length
  if options[:generate]
    path = validator.generate(artifacts, output: output)
    puts "Generated: #{path.relative_path_from(root)}"
    nav_paths = validator.generate_article_navigation(artifacts)
    puts "Generated #{nav_paths.length} article navigation include(s)."
    tag_paths = validator.generate_article_tag_includes(artifacts)
    puts "Generated #{tag_paths.length} article tag include(s)."
    comment_paths = validator.generate_article_comment_includes(artifacts)
    puts "Generated #{comment_paths.length} article comment include(s)."
    allowlist_path = validator.generate_article_comment_allowlist(
      artifacts,
      output: options[:article_comment_allowlist] || 'build/article-comments/allowed-article-ids.json'
    )
    puts "Generated article comment allowlist: #{allowlist_path.relative_path_from(root)}"
    list_paths = validator.generate_article_lists(artifacts)
    puts "Generated #{list_paths.length} article list file(s)."
    note_paths = validator.generate_translation_notes(artifacts)
    puts "Generated #{note_paths.length} translation note(s)."
    notice_paths = validator.generate_status_notices(artifacts)
    puts "Generated #{notice_paths.length} status notice(s)."
    ai_assistance_paths = validator.generate_ai_assistance_includes(artifacts)
    puts "Generated #{ai_assistance_paths.length} AI assistance include(s)."
    reading_time_paths = validator.generate_reading_time_includes(artifacts)
    puts "Generated #{reading_time_paths.length} reading time include(s)."
    switcher_paths = validator.generate_language_switchers(artifacts)
    puts "Generated #{switcher_paths.length} language switcher(s)."
    alternates_path = validator.generate_language_alternates(
      artifacts,
      output: options[:language_alternates] || 'build/site-metadata/language-alternates.json'
    )
    puts "Generated language alternates: #{alternates_path.relative_path_from(root)}"
    registry_paths = validator.generate_link_registries(artifacts)
    puts "Generated #{registry_paths.length} link registry file(s)."
    publication_paths = validator.generate_cv_publications(artifacts)
    puts "Generated #{publication_paths.length} CV publication list(s)."
    validator.report_translation_states(artifacts)
    validator.report_warnings(since: warnings_before_generate)
  end
end
