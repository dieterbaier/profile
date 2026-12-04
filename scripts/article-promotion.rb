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
require 'digest'
require 'open3'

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
  RemovedBlock = Struct.new(:line, :heading, :text, :delimiter, :file, keyword_init: true)

  # One file of the candidate: where it goes, relative to the repository root,
  # and what it will contain. `binary` files are copied byte for byte.
  # `source_lines` maps each line of a cleaned AsciiDoc file to its line in the
  # private source, because a finding is fixed there and removed comment blocks
  # shift every line after them (issue #147). Without it the lines are the same.
  CandidateFile = Struct.new(:path, :content, :binary, :origin, :source_lines, keyword_init: true) do
    # Yields each line of the content with its line number in the private source.
    def each_source_line
      content.each_line.with_index do |line, index|
        yield line, source_lines ? source_lines.fetch(index) : index + 1
      end
    end
  end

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
  # stay private. Returns [public_text, removed_blocks, errors, source_lines],
  # where source_lines[i] is the source line number of line i + 1 of public_text.
  def split_private_only(text)
    public_lines = []
    source_lines = []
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
          removed << RemovedBlock.new(line: block_start, heading: heading, text: block_lines.join,
                                      delimiter: open_delimiter)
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
      source_lines << number
    end

    errors << "comment block opened on line #{block_start} is never closed" if open_delimiter
    [public_lines.join, removed, errors, source_lines]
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

    public_text, removed, split_errors, source_lines = split_private_only(source.read(encoding: 'UTF-8'))
    removed.each { |block| block.file = source_rel }
    errors.concat(split_errors.map { |error| "#{source_rel}: #{error}" })

    if sidecar_rel == source_rel
      # Front matter: the metadata travels inside the source.
      public_text = with_status(public_text, front_matter: true)
    else
      files << CandidateFile.new(path: sidecar_rel, content: with_status(artifact.path.read(encoding: 'UTF-8')),
                                 binary: false, origin: artifact.path)
    end
    files.unshift(CandidateFile.new(path: source_rel, content: public_text, binary: false, origin: source,
                                    source_lines: source_lines))

    asset_dir = validator.article_asset_dir(artifact)
    if asset_dir.directory?
      Pathname.glob(asset_dir.join('**', '*'), File::FNM_DOTMATCH).select(&:file?).sort.each do |file|
        rel = file.relative_path_from(private_root).to_s
        extension = file.extname.downcase
        if extension == '.adoc'
          # An AsciiDoc fragment becomes article text through include::, so the
          # article's rule applies: its comment blocks stay private.
          text, blocks, block_errors, fragment_lines = split_private_only(file.read(encoding: 'UTF-8'))
          blocks.each { |block| block.file = rel }
          removed.concat(blocks)
          errors.concat(block_errors.map { |error| "#{rel}: #{error}" })
          files << CandidateFile.new(path: rel, content: text, binary: false, origin: file,
                                     source_lines: fragment_lines)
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
        file.each_source_line do |line, number|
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
    details.concat(output_collisions(public_root, candidates))

    result('targets-free', details.uniq, 'ids and paths checked against the unchanged public checkout and the batch')
  end

  # The output path is checked with the rule the private validation uses
  # (validate-profile-metamodel.rb, #143): against every page the public build
  # renders, and against the generated listing pages, which need not exist in
  # the checkout yet.
  def output_collisions(public_root, candidates)
    validator = ProfileArtifactValidator.new(root: public_root, profile_dir: public_root.join('src-content', 'profile'))
    rendered = validator.rendered_sources.to_h do |source|
      [validator.source_output_path(source), source.relative_path_from(public_root).to_s]
    end
    details = []
    outputs = candidates.map { |c| [c, validator.source_output_path(public_root.join(c.source_path))] }
    outputs.each do |candidate, output|
      next unless output

      if output.match?(ProfileArtifactValidator::GENERATED_LISTING_OUTPUT)
        details << "#{candidate.source_path} renders to #{output}, which is reserved for the generated listing pages"
      elsif (page = rendered[output]) && page != candidate.source_path
        details << "#{candidate.source_path} renders to #{output}, as #{page} in this repository does"
      end
    end
    outputs.select(&:last).group_by(&:last).each do |output, group|
      details << "#{output} is rendered by #{group.map { |c, _| c.id }.join(' and ')} in this batch" if group.length > 1
    end
    details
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
    file.each_source_line do |line, number|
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
      # A sidecar whose source is gone is what an interrupted private cleanup
      # leaves behind. It is not a candidate; promotion finishes removing it.
      next(missing << id) && nil unless validator.article_source_path(artifact).file?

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

  # --- promotion (issue #85) ---------------------------------------------
  #
  # The saga from ADR-009: validate, write public, remove private. The public
  # repository leads from its first write. Nothing is committed or pushed; both
  # checkouts are left with staged changes for the author to review.
  #
  # Every step is written so that a run stopped after it is recognized and
  # finished by the next run:
  #
  #   1. public files written         -> refused until the author stages them
  #   2. public files staged          -> interrupted: finish the private side
  #   3. residual note staged         -> interrupted: finish the private side
  #   4. private files removed        -> remnant: remove what is left, if any
  #
  # The residual note is staged before anything private is removed, so the
  # private-only material is never only in a file that is already gone.

  # Where the private-only material of a promoted article stays behind.
  RESIDUAL_DIR = 'src-content/notes/promoted'

  # What a public `id` means for the article being promoted. ADR-009 and #85:
  #   fresh       — not public yet; check, then move.
  #   interrupted — public copy is staged or committed and equals the
  #                 candidate; finish the private side.
  #   unrecorded  — public copy equals the candidate but is neither staged nor
  #                 committed; refuse until the author records it.
  #   collision   — public holds the id for something else; refuse.
  #   remnant     — public holds it and has it staged or committed, the
  #                 private source is gone, and the staged residual note lists
  #                 files still in the private checkout; remove those only.
  #   unsecured   — public holds it, the private source is gone, and files at
  #                 its paths are privately present without that secured
  #                 state; refuse, they may be unrelated.
  #   completed   — public holds it and nothing of it is private; skip.
  #   missing     — in neither repository.
  State = Struct.new(:id, :kind, :candidate, :public_path, :remnants, :kept, keyword_init: true)

  # A run stops after the named step when tests ask it to, so that every
  # intermediate state can be resumed in a test rather than in production.
  class Interrupted < StandardError; end
  STEPS = %i[public_written public_staged residual_staged private_removed].freeze

  def public_artifacts(public_root)
    root = Pathname.new(public_root).expand_path
    ProfileArtifactValidator.new(root: root, profile_dir: root.join('src-content', 'profile')).scan_artifacts
  end

  def classify(private_root, public_root, ids)
    private_root = Pathname.new(private_root).expand_path
    public_root = Pathname.new(public_root).expand_path
    candidates, missing = candidates_for(private_root, ids)
    published = public_artifacts(public_root).group_by { |artifact| artifact.metadata['id'] }

    states = missing.map do |id|
      counterpart = published[id]&.first
      next State.new(id: id, kind: :missing) unless counterpart

      public_path = counterpart.path.relative_path_from(public_root).to_s
      moved = recorded_moved_paths(private_root, id)
      if moved.nil?
        # No secured promotion state: anything privately at a public path of
        # this article may be unrelated. It is never removed.
        clashes = public_files_of(counterpart, public_root).select { |path| private_root.join(path).exist? }
        next State.new(id: id, kind: clashes.empty? ? :completed : :unsecured, public_path: public_path, remnants: clashes)
      end

      # The note proves that a path once belonged to the promotion, not that
      # the file there now is the one that was moved. Only a file whose bytes
      # still equal the recorded digest is a remnant; a different file at the
      # same path was made afterwards and is kept (#144 review).
      present = moved.keys.select { |path| private_root.join(path).file? }
      remnants, kept = present.partition { |path| moved[path] && digest(private_root.join(path)) == moved[path] }
      kind = if remnants.empty? then :completed
             elsif paths_recorded_in_public?(moved.keys, public_root) then :remnant
             else :unsecured
             end
      State.new(id: id, kind: kind, public_path: public_path, remnants: remnants, kept: kept)
    end
    candidates.each do |candidate|
      counterpart = published[candidate.id]&.first
      kind = if counterpart.nil? then :fresh
             elsif !matches_public?(candidate, public_root) then :collision
             elsif recorded_in_public?(candidate, public_root) then :interrupted
             else :unrecorded
             end
      states << State.new(id: candidate.id, kind: kind, candidate: candidate,
                          public_path: counterpart && counterpart.path.relative_path_from(public_root).to_s)
    end
    states.sort_by { |state| ids.index(state.id) || ids.length }
  end

  # The files a promoted article occupies, as paths relative to either root:
  # the trees mirror each other.
  def public_files_of(artifact, public_root)
    validator = ProfileArtifactValidator.new(root: public_root, profile_dir: public_root.join('src-content', 'profile'))
    source = validator.article_source_path(artifact)
    files = [source, artifact.path].uniq.map { |path| path.relative_path_from(public_root).to_s }
    asset_dir = validator.article_asset_dir(artifact)
    if asset_dir.directory?
      files += Pathname.glob(asset_dir.join('**', '*'), File::FNM_DOTMATCH).select(&:file?)
                       .map { |path| path.relative_path_from(public_root).to_s }
    end
    files.sort
  end

  # The interrupted saga is recognized by content, not by id: two articles can
  # share an id through a copy-paste, and trusting the id would overwrite public
  # content with private content.
  def matches_public?(candidate, public_root)
    candidate.files.all? do |file|
      target = Pathname.new(public_root).join(file.path)
      next false unless target.file?

      file.binary ? FileUtils.compare_file(file.origin, target) : target.read(encoding: 'UTF-8') == file.content
    end
  end

  # The public write counts only once Git holds it: every file is in the index
  # (staged or committed) and the working tree does not differ from it. A copy
  # that exists only as untracked files can vanish with a `git clean`, and the
  # private side must not be removed on the strength of it.
  def recorded_in_public?(candidate, public_root)
    paths_recorded_in_public?(candidate.files.map(&:path), public_root)
  end

  def paths_recorded_in_public?(paths, public_root)
    tracked = git(public_root, 'ls-files', '--', *paths).lines.map(&:strip)
    return false unless (paths - tracked).empty?

    _, status = Open3.capture2e('git', '-C', public_root.to_s, 'diff', '--quiet', '--', *paths)
    status.success?
  end

  def git(root, *args)
    out, status = Open3.capture2e('git', '-C', root.to_s, *args)
    raise "git #{args.join(' ')} failed in #{root}: #{out}" unless status.success?

    out
  end

  def git_checkout?(root)
    out, status = Open3.capture2e('git', '-C', root.to_s, 'rev-parse', '--show-toplevel')
    status.success? && Pathname.new(out.strip).realpath == Pathname.new(root).realpath
  end

  MOVED_HEADING = '== Moved to the public repository'

  def moved_paths(candidate)
    (candidate.files.map(&:path) + [candidate.sidecar_path]).uniq
  end

  def digest(path)
    Digest::SHA256.file(path).hexdigest
  end

  # The moved files a staged residual note records, as path => SHA-256 of the
  # private file as it was moved, or nil when the note is missing, not recorded
  # in Git, or has no list. Only such a note may decide what a resumed run
  # removes from the private checkout.
  def recorded_moved_paths(private_root, id)
    residual = Pathname.new(RESIDUAL_DIR).join("#{id}.adoc").to_s
    return nil unless private_root.join(residual).file?
    return nil if git(private_root, 'ls-files', '--', residual).strip.empty?

    _, status = Open3.capture2e('git', '-C', private_root.to_s, 'diff', '--quiet', '--', residual)
    return nil unless status.success?

    lines = private_root.join(residual).read(encoding: 'UTF-8').lines.map(&:chomp)
    start = lines.index(MOVED_HEADING)
    return nil unless start

    lines[(start + 1)..].take_while { |line| !line.start_with?('== ') }.each_with_object({}) do |line, moved|
      match = line.match(/\A\* `([^`]+)`(?: sha256 `(\h{64})`)?\z/)
      moved[match[1]] = match[2] if match
    end
  end

  def residual_text(candidate, public_root_name, date, private_root)
    lines = ["= Private-only material of #{candidate.id}", '',
             "Promoted on #{date} to `#{public_root_name}` as `#{candidate.source_path}` with status `#{PROMOTED_STATUS}`.",
             'The comment blocks below were removed from the article during promotion, as',
             '`ai-contracts/article-promotion.md` in the public repository defines. They stay here.', '']
    candidate.removed_blocks.each do |block|
      lines << "== #{block.file ? "`#{block.file}`, line" : 'Line'} #{block.line}#{block.heading ? ", under `#{block.heading.delete('`')}`" : ''}"
      lines << ''
      lines << block.delimiter
      lines << block.text.chomp
      lines << block.delimiter
      lines << ''
    end
    lines << 'No comment blocks were removed.' << '' if candidate.removed_blocks.empty?
    lines << MOVED_HEADING << ''
    lines.push('Promotion removes exactly these files from this checkout. A resumed run removes only a file at one',
               'of these paths whose content still has the digest recorded here; any other file there is kept.', '')
    moved_paths(candidate).each { |path| lines << "* `#{path}` sha256 `#{digest(private_root.join(path))}`" }
    lines << ''
    lines.join("\n")
  end

  # The private repository's content root has to survive its last article: Git
  # drops an empty directory, and a checkout without `src-content/profile/site`
  # stops checkPrivateCheckout and buildSitePrivate. The rehearsal of the first
  # real promotion found this.
  CONTENT_ROOT_KEEP = 'src-content/profile/site/.gitkeep'

  # Written before anything private is removed, so a run stopped at any later
  # point already leaves a content root behind.
  def keep_content_root(private_root, io)
    return if private_root.join(CONTENT_ROOT_KEEP).file?

    FileUtils.mkdir_p(private_root.join(CONTENT_ROOT_KEEP).dirname)
    private_root.join(CONTENT_ROOT_KEEP).write('')
    git(private_root, 'add', '--', CONTENT_ROOT_KEEP)
    io.puts "KEPT: #{CONTENT_ROOT_KEEP}, so the private content root survives its last article."
  end

  # Removes paths from the private checkout and stages the removal, whether or
  # not Git tracked them.
  def remove_private(private_root, paths)
    tracked = git(private_root, 'ls-files', '--', *paths).lines.map(&:strip)
    git(private_root, 'rm', '-q', '-r', '--', *tracked) unless tracked.empty?
    (paths - tracked).each { |path| FileUtils.rm_rf(private_root.join(path)) }
  end

  def step(name, stop_after)
    raise Interrupted, "stopped after #{name}" if stop_after == name
  end

  # Returns true when the promotion was carried out (or finished), false when it
  # was refused. A refusal changes nothing in either repository.
  def promote(private_root, public_root, ids, io: $stdout, date: Date.today.iso8601, stop_after: nil)
    private_root = Pathname.new(private_root).expand_path
    public_root = Pathname.new(public_root).expand_path

    unless private_root.directory?
      io.puts "REFUSED: the private checkout was not found at #{private_root}. Nothing changed."
      return false
    end
    [private_root, public_root].each do |root|
      next if git_checkout?(root)

      io.puts "REFUSED: #{root} is not the top of a Git checkout. Nothing changed."
      return false
    end

    states = classify(private_root, public_root, ids)
    refusals = states.select { |state| %i[collision unrecorded unsecured missing].include?(state.kind) }
    unless refusals.empty?
      refusals.each do |state|
        io.puts case state.kind
                when :collision then "REFUSED: #{state.id} is held by #{state.public_path} in the public repository, " \
                                     'which is not this article.'
                when :unsecured then "REFUSED: #{state.id} is public, but #{state.remnants.join(', ')} " \
                                     'is still in the private checkout without a staged residual note listing it, or the public ' \
                                     'copy is not staged or committed. Nothing is removed on that basis; check by hand.'
                when :unrecorded then "REFUSED: #{state.id} is in the public checkout but neither staged nor committed. " \
                                      'Stage it there (git add) and run again, or remove it.'
                else "REFUSED: #{state.id} exists in neither repository."
                end
      end
      io.puts 'Nothing changed in either repository.'
      return false
    end

    completed = states.select { |state| state.kind == :completed }
    completed.each do |state|
      kept = state.kept.to_a.empty? ? '' : " #{state.kept.join(', ')} differs from the promoted file and is kept."
      io.puts "SKIPPED: #{state.id} is already promoted (#{state.public_path}). Nothing to do.#{kept}"
    end
    if completed.length == states.length
      io.puts 'REFUSED: every named article is already promoted. Nothing changed.'
      return false
    end

    fresh = states.select { |state| state.kind == :fresh }
    unless fresh.empty?
      results, candidates = run_checks(private_root, public_root, fresh.map(&:id))
      report(results, candidates, io: io)
      if results.any?(&:failed?)
        io.puts "REFUSED: #{results.select(&:failed?).map(&:name).join(', ')} failed. Nothing changed in either repository."
        return false
      end

      # 1. Write public. From here on the public repository leads.
      write_candidates(public_root, fresh.map(&:candidate))
      step(:public_written, stop_after)
      git(public_root, 'add', '--', *fresh.flat_map { |state| state.candidate.files.map(&:path) })
      step(:public_staged, stop_after)
    end
    states.select { |state| state.kind == :interrupted }.each do |state|
      io.puts "RESUMED: #{state.id} is already recorded in the public repository; finishing the private side only."
    end

    # 2. Remove private. The residual note is staged first, so the private-only
    #    material is never only in a file that is already removed.
    keep_content_root(private_root, io) if states.any? { |state| %i[fresh interrupted remnant].include?(state.kind) }
    states.select { |state| %i[fresh interrupted].include?(state.kind) }.each do |state|
      candidate = state.candidate
      residual = Pathname.new(RESIDUAL_DIR).join("#{candidate.id}.adoc").to_s
      FileUtils.mkdir_p(private_root.join(residual).dirname)
      private_root.join(residual).write(residual_text(candidate, 'dieterbaier/profile', date, private_root), encoding: 'UTF-8')
      git(private_root, 'add', '--', residual)
      step(:residual_staged, stop_after)

      remove_private(private_root, moved_paths(candidate))
      asset_dir = private_root.join(candidate.source_path).dirname.join(candidate.id)
      FileUtils.rm_rf(asset_dir) if asset_dir.directory? && asset_dir.children.empty?
      step(:private_removed, stop_after)

      io.puts "PROMOTED: #{candidate.id} -> #{candidate.source_path} (status #{PROMOTED_STATUS}); " \
              "#{candidate.removed_blocks.length} comment block(s) kept in #{residual}"
    end

    states.select { |state| state.kind == :remnant }.each do |state|
      residual = private_root.join(RESIDUAL_DIR, "#{state.id}.adoc")
      remove_private(private_root, state.remnants)
      io.puts "FINISHED: removed what was left of #{state.id} in the private checkout " \
              "(#{state.remnants.join(', ')}); residual note #{residual.file? ? 'present' : 'MISSING — recover it from Git history'}."
      next if state.kept.to_a.empty?

      io.puts "KEPT: #{state.kept.join(', ')} differs from the file promoted as #{state.id}; it is not removed."
    end

    io.puts 'Nothing was committed or pushed. Review the staged changes in both checkouts:'
    io.puts "  git -C #{public_root} diff --cached --stat"
    io.puts "  git -C #{private_root} diff --cached --stat"
    io.puts 'Commit and push the public side first: it leads.'
    true
  end
end

if $PROGRAM_NAME == __FILE__
  options = { private_root: nil, public_root: Pathname.new(__dir__).join('..').expand_path }
  parser = OptionParser.new do |opts|
    opts.banner = 'Usage: article-promotion.rb check|promote --private-root DIR ARTICLE_ID...'
    opts.on('--private-root DIR') { |value| options[:private_root] = value }
    opts.on('--public-root DIR') { |value| options[:public_root] = Pathname.new(value).expand_path }
  end
  args = parser.parse(ARGV)
  command = args.shift
  abort(parser.banner) unless %w[check promote].include?(command) && options[:private_root] && !args.empty?

  ids = args.flat_map { |arg| arg.split(',') }.map(&:strip).reject(&:empty?)
  if command == 'promote'
    exit(ArticlePromotion.promote(options[:private_root], options[:public_root], ids) ? 0 : 1)
  end

  results, candidates = ArticlePromotion.run_checks(options[:private_root], options[:public_root], ids)
  ArticlePromotion.report(results, candidates)
  exit(results.any?(&:failed?) ? 1 : 0)
end
