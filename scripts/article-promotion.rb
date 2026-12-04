#!/usr/bin/env ruby
# frozen_string_literal: true

# The checks that stand between a private article and the public repository.
#
# ADR-009 makes promotion a move: the article leaves `profile-private` and its
# only authoritative source is this repository from then on. Under a copy a
# failed promotion is harmless; under a move it leaves a rejected article in
# public history. So the checks run first, against exactly the content that
# would be written, and the promotion (issue #85) refuses to move anything that
# fails one of them. Issue #84.
#
# What "private-only" means is defined here and documented for authors in
# `ai-contracts/article-promotion.md`:
#
#   Every AsciiDoc comment block (`////` ... `////`) in an article source is
#   private-only. It never reaches the public repository; promotion leaves it
#   behind in the private one. Line comments (`// ...`) travel with the article
#   and must therefore hold only what may be public.
#
# Nothing in this file writes to either repository. A candidate is built in
# memory, and the checks that need a tree run against a temporary copy of the
# public content root with the candidate placed in it.

require 'fileutils'
require 'optparse'
require 'pathname'
require 'set'
require 'tmpdir'
require 'yaml'
require 'date'

require_relative 'validate-profile-metamodel'

module ArticlePromotion
  # An AsciiDoc comment block delimiter: four or more slashes on a line of their
  # own. The closing delimiter repeats the opening one exactly.
  COMMENT_BLOCK_DELIMITER = %r{\A(/{4,})\s*\z}.freeze

  # The status an article has right after promotion. ADR-008's lifecycle runs
  # private -> preview -> published; promotion performs the first step only.
  PROMOTED_STATUS = 'preview'

  # Markers that never belong in public article source, whoever wrote them.
  # Repository-specific terms (a client, a manuscript, a contract partner) are
  # not listed here, because naming them in this public file would publish
  # them. They live in the private repository, see PRIVATE_TERMS_FILE.
  LEFTOVER_DELIMITER = %r{\A/{4,}\s*\z}.freeze
  GENERIC_PRIVATE_MARKERS = {
    LEFTOVER_DELIMITER => 'a comment block delimiter left after cleaning',
    /TODO\(/ => 'an open author TODO',
    %r{src-content/notes/} => 'a path into the private notes tree'
  }.freeze

  # The asset formats promotion carries. Text assets are public source like the
  # article itself: they are checked for private markers and terms, and they
  # have no private-only marking of their own, so a note in a PlantUML or SVG
  # comment is published. Binary assets are images and are copied byte for
  # byte. Anything else is refused rather than carried unchecked.
  TEXT_ASSET_EXTENSIONS = %w[.adoc .puml .plantuml .iuml .dot .svg .txt .csv .json .yaml .yml].freeze
  BINARY_ASSET_EXTENSIONS = %w[.webp .png .jpg .jpeg .gif .avif .ico].freeze

  # One term per line, matched case-insensitively as a substring; blank lines
  # and lines starting with '#' are ignored. Kept in the private repository so
  # the list itself stays private.
  PRIVATE_TERMS_FILE = 'promotion-private-terms.txt'

  # A removed comment block, kept so the promotion can leave it behind with a
  # pointer to where it stood.
  RemovedBlock = Struct.new(:line, :heading, :text, :file, keyword_init: true)

  # One file of the candidate: where it goes, relative to the repository root,
  # and what it will contain. `binary` files are copied byte for byte.
  CandidateFile = Struct.new(:path, :content, :binary, :origin, keyword_init: true)

  Candidate = Struct.new(:id, :source_path, :sidecar_path, :files, :removed_blocks, :errors, keyword_init: true)

  Result = Struct.new(:name, :status, :reason, :details, keyword_init: true) do
    def failed?
      status == 'FAIL'
    end
  end

  # The checks, in the order they run, each with the reason it exists. The
  # names are what an author sees in a failure and what #85 refuses on.
  CHECKS = {
    'no-second-implementation' =>
      'ADR-009: the private repository holds content only. Enforced by `./gradlew checkPrivateCheckout`, ' \
      'which `checkArticlePromotion` depends on.',
    'private-only-material' =>
      'Comment blocks are private-only and are removed; nothing private may remain in what is moved.',
    'targets-free' =>
      'No candidate may reuse a public id or write over a public path, and no two candidates of a batch may ' \
      'share either. Asked of the unchanged public checkout, because the overlay would hide it.',
    'contract' =>
      'The moved article must validate against this repository\'s metamodel, next to the public content, ' \
      'with an accepted metadata_version and no id or relation that only the private tree resolves.',
    'references-resolve' =>
      'Includes, images and cross references must resolve inside this repository, not only inside the private one.',
    'status-preview-not-public' =>
      'Promotion lands an article as preview; it must not reach build/site until its status says published.'
  }.freeze

  MANUAL_STEPS = [
    'Read the cleaned text once against every source whose rights are not yours (for example a manuscript ' \
    'transferred to a publisher). No command decides whether a paraphrase follows a protected text too closely.'
  ].freeze

  module_function

  # Splits article text into what may be published and the comment blocks that
  # stay private. Returns [public_text, removed_blocks, errors].
  def split_private_only(text)
    public_lines = []
    removed = []
    errors = []
    heading = nil
    open_delimiter = nil
    block_start = nil
    block_lines = []
    skip_blank = false

    text.each_line.with_index(1) do |line, number|
      stripped = line.chomp
      if open_delimiter
        if stripped.rstrip == open_delimiter
          removed << RemovedBlock.new(line: block_start, heading: heading, text: block_lines.join)
          open_delimiter = nil
          block_lines = []
          # A removed block leaves the blank lines around it; keep one.
          skip_blank = public_lines.last&.strip&.empty?
        else
          block_lines << line
        end
        next
      end

      if (match = COMMENT_BLOCK_DELIMITER.match(stripped))
        open_delimiter = match[1]
        block_start = number
        next
      end

      if skip_blank && stripped.strip.empty?
        skip_blank = false
        next
      end
      skip_blank = false

      heading = stripped if stripped.start_with?('=')
      public_lines << line
    end

    errors << "comment block opened on line #{block_start} is never closed" if open_delimiter
    [public_lines.join, removed, errors]
  end

  def private_terms(private_root)
    file = Pathname.new(private_root).join(PRIVATE_TERMS_FILE)
    return [] unless file.file?

    file.read.lines.map(&:strip).reject { |line| line.empty? || line.start_with?('#') }
  end

  # Builds the candidate for one article: its cleaned source, its sidecar with
  # the promoted status, and its own asset directory, all at the paths they will
  # have in this repository. The private tree mirrors this one, so the path is
  # the same relative path in both.
  def build_candidate(private_root, artifact, validator)
    private_root = Pathname.new(private_root)
    id = artifact.metadata['id']
    errors = []
    files = []

    source = validator.article_source_path(artifact)
    source_rel = source.relative_path_from(private_root).to_s
    sidecar_rel = artifact.path.relative_path_from(private_root).to_s

    public_text, removed, split_errors = split_private_only(source.read(encoding: 'UTF-8'))
    removed.each { |block| block.file = source_rel }
    errors.concat(split_errors.map { |error| "#{source_rel}: #{error}" })

    if sidecar_rel == source_rel
      # Front matter: the metadata travels inside the source.
      public_text = with_status(public_text, front_matter: true)
    else
      files << CandidateFile.new(path: sidecar_rel, content: with_status(artifact.path.read(encoding: 'UTF-8')),
                                 binary: false, origin: artifact.path)
    end
    files.unshift(CandidateFile.new(path: source_rel, content: public_text, binary: false, origin: source))

    asset_dir = validator.article_asset_dir(artifact)
    if asset_dir.directory?
      Pathname.glob(asset_dir.join('**', '*'), File::FNM_DOTMATCH).select(&:file?).sort.each do |file|
        rel = file.relative_path_from(private_root).to_s
        extension = file.extname.downcase
        if extension == '.adoc'
          # An AsciiDoc fragment becomes article text through include::, so the
          # article's rule applies: its comment blocks stay private.
          text, blocks, block_errors = split_private_only(file.read(encoding: 'UTF-8'))
          blocks.each { |block| block.file = rel }
          removed.concat(blocks)
          errors.concat(block_errors.map { |error| "#{rel}: #{error}" })
          files << CandidateFile.new(path: rel, content: text, binary: false, origin: file)
        elsif TEXT_ASSET_EXTENSIONS.include?(extension)
          files << CandidateFile.new(path: rel, content: file.read(encoding: 'UTF-8'), binary: false, origin: file)
        elsif BINARY_ASSET_EXTENSIONS.include?(extension)
          files << CandidateFile.new(path: rel, content: nil, binary: true, origin: file)
        else
          errors << "#{rel}: asset format '#{file.extname}' is not carried by promotion; " \
                    "supported are #{(TEXT_ASSET_EXTENSIONS + BINARY_ASSET_EXTENSIONS).join(' ')}"
        end
      end
    end

    Candidate.new(id: id, source_path: source_rel, sidecar_path: sidecar_rel, files: files,
                  removed_blocks: removed, errors: errors)
  end

  # Sets the promoted status in a sidecar or in front matter, keeping every
  # other line as it was so the moved metadata is the authored metadata.
  def with_status(text, front_matter: false)
    lines = text.lines
    range = if front_matter
              return text unless lines.first&.chomp == '---'

              closing = lines[1..].index { |line| line.chomp == '---' }
              return text unless closing

              (1..closing)
            else
              (0...lines.length)
            end
    index = range.find { |i| lines[i] =~ /\Astatus:/ }
    return text unless index

    lines[index] = "status: #{PROMOTED_STATUS}\n"
    lines.join
  end

  # --- checks -------------------------------------------------------------

  def check_private_only_material(candidates, private_root)
    terms = private_terms(private_root)
    details = []
    candidates.each do |candidate|
      details.concat(candidate.errors)
      candidate.files.reject(&:binary).each do |file|
        file.content.each_line.with_index(1) do |line, number|
          GENERIC_PRIVATE_MARKERS.each do |pattern, what|
            next if pattern == LEFTOVER_DELIMITER && !file.path.end_with?('.adoc')

            details << "#{file.path}:#{number}: #{what}" if line =~ pattern
          end
          terms.each do |term|
            details << "#{file.path}:#{number}: private term '#{term}'" if line.downcase.include?(term.downcase)
          end
        end
      end
    end
    note = "#{candidates.sum { |c| c.removed_blocks.length }} comment block(s) stay private"
    note += terms.empty? ? '; no private term list found' : "; #{terms.length} private term(s) checked"
    result('private-only-material', details, note)
  end

  # Asked of the unchanged public checkout, before anything is placed in the
  # overlay: no candidate may reuse a public id or write over a public path,
  # and no two candidates of one batch may share either.
  def check_targets_free(public_root, candidates)
    public_root = Pathname.new(public_root).expand_path
    details = []
    public_ids = public_artifacts_by_id(public_root)

    candidates.each do |candidate|
      (public_ids[candidate.id] || []).each do |path|
        details << "#{candidate.id} is already used by #{path} in this repository"
      end
      candidate.files.each do |file|
        details << "#{file.path} already exists in this repository" if public_root.join(file.path).exist?
      end
    end

    candidates.group_by(&:id).each do |id, group|
      details << "#{id} is named #{group.length} times in this batch" if group.length > 1
    end
    candidates.flat_map { |c| c.files.map { |f| [f.path, c.id] } }.group_by(&:first).each do |path, owners|
      ids = owners.map(&:last).uniq
      details << "#{path} is written by #{ids.join(' and ')} in this batch" if ids.length > 1
    end

    result('targets-free', details.uniq, 'ids and paths checked against the unchanged public checkout and the batch')
  end

  def public_artifacts_by_id(public_root)
    validator = ProfileArtifactValidator.new(root: public_root, profile_dir: public_root.join('src-content', 'profile'))
    validator.scan_artifacts.group_by { |a| a.metadata['id'] }
             .transform_values { |list| list.map { |a| a.path.relative_path_from(public_root).to_s } }
  end

  def check_contract(overlay_root, candidates)
    validator = overlay_validator(overlay_root)
    validator.validate
    errors = validator.errors.dup
    ids = candidates.map(&:id)
    duplicates = validator.scan_artifacts.group_by { |artifact| artifact.metadata['id'] }
                          .select { |id, artifacts| ids.include?(id) && artifacts.length > 1 }
    duplicates.each_key { |id| errors << "#{id} already exists in this repository" }
    result('contract', errors.uniq, 'validated next to the public content')
  end

  def check_references(overlay_root, candidates)
    details = []
    candidates.each do |candidate|
      candidate.files.reject(&:binary).select { |file| file.path.end_with?('.adoc') }.each do |file|
        unresolved_references(overlay_root, file).each { |detail| details << detail }
      end
    end
    result('references-resolve', details, 'includes, images and xrefs resolved against this repository')
  end

  def check_status(overlay_root, candidates)
    validator = overlay_validator(overlay_root)
    artifacts = validator.scan_artifacts
    excluded = validator.excluded_article_sources(artifacts, target: 'public').to_set
    details = []
    candidates.each do |candidate|
      artifact = artifacts.find { |a| a.metadata['id'] == candidate.id }
      if artifact.nil?
        details << "#{candidate.id} is not found after the move"
        next
      end
      status = artifact.metadata['status']
      details << "#{candidate.id} has status '#{status}' after the move, expected '#{PROMOTED_STATUS}'" unless status == PROMOTED_STATUS
      details << "#{candidate.source_path} would be rendered into build/site" unless excluded.include?(candidate.source_path)
    end
    result('status-preview-not-public', details, "lands as #{PROMOTED_STATUS}, excluded from build/site")
  end

  def result(name, details, note)
    Result.new(name: name, status: details.empty? ? 'PASS' : 'FAIL', reason: note, details: details)
  end

  def overlay_validator(overlay_root)
    ProfileArtifactValidator.new(root: overlay_root, profile_dir: overlay_root.join('src-content', 'profile'))
  end

  # --- references ---------------------------------------------------------

  INCLUDE = /\Ainclude::([^\[]+)\[([^\]]*)\]/.freeze
  IMAGE = /image::?([^\s\[]+)\[/.freeze
  XREF = /xref:([^\s\[#]+)(?:#[^\[]*)?\[/.freeze

  def unresolved_references(overlay_root, file)
    path = Pathname.new(file.path)
    attrs = {
      'includesdir' => 'src-content/profile/includes',
      'basedir' => 'src-content/profile/site',
      'docdir' => path.dirname.to_s,
      'docfile' => path.to_s,
      'docname' => path.basename('.adoc').to_s
    }
    details = []
    file.content.each_line.with_index(1) do |line, number|
      next if line.start_with?('//')

      if (definition = line.chomp.match(/\A:(assetsdir|imagesdir):\s*(.*)\z/))
        attrs[definition[1]] = substitute(definition[2].strip, attrs)
        next
      end

      if (include = INCLUDE.match(line))
        next if include[2].include?('optional')

        check_target(overlay_root, path, include[1], attrs, nil, file.path, number, details)
      end
      line.scan(IMAGE) do |(target)|
        next if target =~ %r{\A[a-z]+://}

        check_target(overlay_root, path, target, attrs, attrs['imagesdir'], file.path, number, details)
      end
      line.scan(XREF) do |(target)|
        check_target(overlay_root, path, target, attrs, nil, file.path, number, details)
      end
    end
    details
  end

  def check_target(overlay_root, page, target, attrs, relative_to, file, number, details)
    resolved = substitute(target, attrs)
    if resolved.include?('{')
      details << "#{file}:#{number}: cannot resolve #{target}"
      return
    end
    resolved = File.join(relative_to, resolved) if relative_to && !resolved.start_with?('src-content/')
    full = if resolved.start_with?('src-content/')
             overlay_root.join(resolved)
           else
             overlay_root.join(page.dirname, resolved)
           end
    details << "#{file}:#{number}: #{target} does not resolve in this repository" unless full.cleanpath.exist?
  end

  def substitute(value, attrs)
    value.gsub(/\{([a-z_-]+)\}/) { attrs.key?(Regexp.last_match(1)) ? attrs[Regexp.last_match(1)] : "{#{Regexp.last_match(1)}}" }
  end

  # --- orchestration ------------------------------------------------------

  def load_private(private_root)
    private_root = Pathname.new(private_root).expand_path
    validator = ProfileArtifactValidator.new(root: private_root, profile_dir: private_root.join('src-content', 'profile'),
                                             includes_dir: Pathname.new(__dir__).join('..', 'src-content', 'profile', 'includes'))
    [private_root, validator, validator.scan_artifacts]
  end

  def candidates_for(private_root, ids)
    private_root, validator, artifacts = load_private(private_root)
    missing = []
    candidates = ids.map do |id|
      artifact = artifacts.find { |a| a.metadata['id'] == id && a.metadata['type'] == 'Article' }
      next(missing << id) && nil unless artifact

      build_candidate(private_root, artifact, validator)
    end.compact
    [candidates, missing]
  end

  # Places the candidates into a temporary copy of the public content root and
  # yields that root. The real checkout is never written.
  def with_overlay(public_root, candidates)
    Dir.mktmpdir('article-promotion') do |dir|
      overlay = Pathname.new(dir)
      FileUtils.mkdir_p(overlay.join('src-content'))
      FileUtils.cp_r(Pathname.new(public_root).join('src-content', 'profile'), overlay.join('src-content'))
      revinfo = Pathname.new(public_root).join('src-content', 'revinfo.adoc')
      FileUtils.cp(revinfo, overlay.join('src-content')) if revinfo.file?
      write_candidates(overlay, candidates)
      yield overlay
    end
  end

  def write_candidates(root, candidates)
    candidates.each do |candidate|
      candidate.files.each do |file|
        target = Pathname.new(root).join(file.path)
        FileUtils.mkdir_p(target.dirname)
        if file.binary
          FileUtils.cp(file.origin, target)
        else
          target.write(file.content, encoding: 'UTF-8')
        end
      end
    end
  end

  def run_checks(private_root, public_root, ids)
    candidates, missing = candidates_for(private_root, ids)
    unless missing.empty?
      return [[Result.new(name: 'articles-found', status: 'FAIL', reason: 'every named article exists privately',
                          details: missing.map { |id| "#{id} is not an Article in #{private_root}" })], candidates]
    end

    results = [Result.new(name: 'no-second-implementation', status: 'GRADLE',
                          reason: 'checked by ./gradlew checkPrivateCheckout', details: [])]
    results << check_private_only_material(candidates, private_root)
    results << check_targets_free(public_root, candidates)
    # The overlay would hide exactly what targets-free looks for: a candidate
    # written over a public file replaces it, and the validator then sees only
    # the candidate. So the tree checks run only when the targets are free.
    if results.last.failed?
      %w[contract references-resolve status-preview-not-public].each do |name|
        results << Result.new(name: name, status: 'SKIP', reason: 'not run: targets-free failed', details: [])
      end
      return [results, candidates]
    end

    with_overlay(public_root, candidates) do |overlay|
      results << check_contract(overlay, candidates)
      results << check_references(overlay, candidates)
      results << check_status(overlay, candidates)
    end
    [results, candidates]
  end

  def report(results, candidates, io: $stdout)
    io.puts "Promotion checks for #{candidates.map(&:id).join(', ')}"
    results.each do |r|
      io.puts "  #{r.status.ljust(6)} #{r.name} — #{r.reason}"
      r.details.each { |detail| io.puts "           - #{detail}" }
    end
    io.puts '  MANUAL'
    MANUAL_STEPS.each { |step| io.puts "           - #{step}" }
  end
end

if $PROGRAM_NAME == __FILE__
  options = { private_root: nil, public_root: Pathname.new(__dir__).join('..').expand_path }
  parser = OptionParser.new do |opts|
    opts.banner = 'Usage: article-promotion.rb check --private-root DIR ARTICLE_ID...'
    opts.on('--private-root DIR') { |value| options[:private_root] = value }
    opts.on('--public-root DIR') { |value| options[:public_root] = Pathname.new(value).expand_path }
  end
  args = parser.parse(ARGV)
  command = args.shift
  abort(parser.banner) unless command == 'check' && options[:private_root] && !args.empty?

  ids = args.flat_map { |arg| arg.split(',') }.map(&:strip).reject(&:empty?)
  results, candidates = ArticlePromotion.run_checks(options[:private_root], options[:public_root], ids)
  ArticlePromotion.report(results, candidates)
  exit(results.any?(&:failed?) ? 1 : 0)
end
