#!/usr/bin/env ruby
# frozen_string_literal: true

# Privacy gate for known private contact values (issue #174, ADR-013).
#
# The profile is public on purpose: name, professional details and the birth
# date the CV shows are released, and so are the public contact channels and the
# address of the legal notice. What is not released is the private home
# address, the private phone number and the personal e-mail address. The
# personal CV PDF carries them and is built from the same sources as the public
# pages, so the boundary between the two is an attribute, and a mistake there
# raises no error: the page renders either way.
#
# This check asks the finished artifacts instead. It knows the concrete private
# values, which are handed in from outside and never kept in the repository,
# and looks for each of them in the forms a page can carry it in: an e-mail
# address in another case, as entities, percent-encoded or as "name [at]
# domain", a phone number with any separators and with or without the country
# code, a street with "Straße", "Strasse" or "Str.". It does not block e-mail
# addresses or dates in general; that would block the legal notice and the CV.
#
# It fails closed. A finding, an artifact it cannot read, and a missing
# configuration where one is required all stop the publication. What it prints
# names the file, the scope and the category of a value, never the value or the
# text around it, because its output ends up in CI logs.
#
# Two modes:
#
#   --target-dir DIR [--target-dir DIR ...] [--label LABEL]
#       checks rendered publication targets: every file, including file names
#   --git-pre-push
#       reads the pre-push lines from stdin and checks the commits about to be
#       pushed: commit metadata, Co-authored-by trailers, and changed files;
#       commit e-mail addresses must be released (see git-hooks/README.adoc)
#
# Configuration, read from the environment:
#
#   PRIVACY_CHECK_VALUES   lines of `<category>: <value>`, categories email,
#                          phone and address; `#` starts a comment. When it is
#                          not set, the values are taken from the personal CV
#                          attributes CONTACT_EMAIL, CONTACT_TEL,
#                          CONTACT_TEL_PRINT, CONTACT_STREET and
#                          CONTACT_PLZ/CONTACT_CITY, which a local .env holds.
#   SITE_EMAIL, SITE_STREET, SITE_PLZ, SITE_CITY
#                          the released values of the legal notice; a private
#                          value equal to one of them is a contradiction in the
#                          configuration and fails rather than being dropped
#   REQUIRE_PRIVACY_CHECK  `true` in the publication pipeline: an incomplete
#                          configuration fails instead of skipping the check
#   BINARY_ARTIFACT_CLASSPATH, PRIVACY_CHECK_JAVA
#                          how to run scripts/BinaryArtifacts.java for PDFs and
#                          QR codes; Gradle passes both

require 'base64'
require 'cgi'
require 'open3'
require 'optparse'
require 'pathname'
require 'uri'

module PrivateContactData
  CATEGORIES = %w[email phone address].freeze

  # Raised for a configuration that cannot be used. Its message never contains
  # a configured value.
  class ConfigError < StandardError; end

  # --- configuration ---------------------------------------------------------

  # Returns { 'email' => [...], 'phone' => [...], 'address' => [...] }.
  def self.parse_config(text)
    values = Hash.new { |hash, key| hash[key] = [] }
    text.to_s.each_line.with_index(1) do |line, number|
      stripped = line.strip
      next if stripped.empty? || stripped.start_with?('#')

      category, value = stripped.split(':', 2).map { |part| part&.strip }
      unless CATEGORIES.include?(category)
        raise ConfigError, "line #{number} of the privacy configuration has no known category " \
                           "(expected one of #{CATEGORIES.join(', ')})"
      end
      raise ConfigError, "line #{number} of the privacy configuration has an empty #{category} value" if value.to_s.empty?

      values[category] << value
    end
    values
  end

  # The values the check looks for, from PRIVACY_CHECK_VALUES or, without it,
  # from the personal CV attributes. A `.` is the build's placeholder for an
  # attribute that is not set and is no value.
  def self.config_from_env(env)
    return parse_config(env['PRIVACY_CHECK_VALUES']) if env['PRIVACY_CHECK_VALUES'].to_s.strip != ''

    given = ->(name) { (value = env[name].to_s.strip).empty? || value == '.' ? nil : value }
    values = Hash.new { |hash, key| hash[key] = [] }
    values['email'] << given['CONTACT_EMAIL'] if given['CONTACT_EMAIL']
    values['phone'] << given['CONTACT_TEL'] if given['CONTACT_TEL']
    values['phone'] << given['CONTACT_TEL_PRINT'] if given['CONTACT_TEL_PRINT']
    values['address'] << given['CONTACT_STREET'] if given['CONTACT_STREET']
    values
  end

  def self.missing_categories(values)
    CATEGORIES.reject { |category| values[category]&.any? }
  end

  # The released values of the legal notice, as one text per value.
  def self.released_from_env(env)
    given = ->(name) { (value = env[name].to_s.strip).empty? || value == '.' ? nil : value }
    released = []
    released << given['SITE_EMAIL'] if given['SITE_EMAIL']
    released << given['SITE_STREET'] if given['SITE_STREET']
    released << [given['SITE_PLZ'], given['SITE_CITY']].compact.join(' ') if given['SITE_PLZ'] || given['SITE_CITY']
    released
  end

  # --- matching --------------------------------------------------------------

  # One private value and the normalized forms it is searched in.
  class Value
    MIN_PHONE_DIGITS = 6

    attr_reader :category, :number

    def initialize(category, raw, number)
      @category = category
      @number = number
      @needle = case category
                when 'email' then Normalize.email(raw)
                when 'phone' then Normalize.phone_core(raw)
                when 'address' then Normalize.address(raw)
                end
      if category == 'phone' && @needle.length < MIN_PHONE_DIGITS
        raise ConfigError, "phone value #{number} has fewer than #{MIN_PHONE_DIGITS} digits, " \
                           'which would match ordinary numbers'
      end
      raise ConfigError, "#{category} value #{number} is empty once normalized" if @needle.empty?
    end

    def label
      "#{category} (value #{number})"
    end

    def found_in?(haystack)
      haystack = Haystack.new(haystack) unless haystack.is_a?(Haystack)
      case category
      when 'email' then haystack.email_forms.any? { |form| form.include?(@needle) }
      when 'phone' then haystack.phone_runs.any? { |digits| digits.include?(@needle) }
      when 'address' then haystack.address_forms.any? { |form| form.include?(@needle) }
      end
    end
  end

  # One text in the normalized forms the values are searched in, each computed
  # once however many values are looked for. Forms with markup removed are kept
  # next to the decoded text, because a tag can split a value as well as hold
  # one in an attribute.
  class Haystack
    def initialize(text)
      @decoded = Normalize.decoded(text)
    end

    # A tag between two words separates them, a tag inside a word does not,
    # and the text cannot say which one it is, so both are searched.
    def forms
      @forms ||= [@decoded, @decoded.gsub(/<[^>]*>/, ' '), @decoded.gsub(/<[^>]*>/, '')].uniq
    end

    def email_forms
      @email_forms ||= forms.map { |form| Normalize.email_text(form) }
    end

    def phone_runs
      @phone_runs ||= forms.flat_map { |form| Normalize.phone_runs(form) }.uniq
    end

    def address_forms
      @address_forms ||= forms.map { |form| Normalize.address(form) }
    end
  end

  module Normalize
    module_function

    # Entities and percent-encoding, the two ways a page carries a character
    # without writing it.
    def decoded(text)
      text = text.to_s.dup.force_encoding('UTF-8').scrub(' ')
      decoded = CGI.unescapeHTML(text)
      decoded.b.gsub(/%[0-9A-Fa-f]{2}/n) { |escape| [escape[1..]].pack('H2') }.force_encoding('UTF-8').scrub(' ')
    end

    def email(raw)
      raw.to_s.strip.downcase.sub(/\Amailto:/, '')
    end

    def email_text(text)
      text.downcase
                   .gsub(/\s*[\[(]\s*(?:at|ät)\s*[\])]\s*/, '@')
                   .gsub(/\s*[\[(]\s*(?:dot|punkt)\s*[\])]\s*/, '.')
    end

    # The national number without trunk prefix or country code, so +49 170 …,
    # 0049 170 … and 0170 … are one value. A number from another country keeps
    # its country code, which still matches every written form that has it.
    def phone_core(raw)
      digits = raw.to_s.gsub(/\D/, '')
      digits = digits.delete_prefix('00')
      digits = digits.delete_prefix('49') if raw.to_s.strip.start_with?('+49', '0049')
      digits.delete_prefix('0')
    end

    # Runs of digits and the separators a phone number is written with, reduced
    # to their digits. A `tel:` link and a written number are both such a run.
    # Any white space separates, a tab, a line break and the Unicode spaces such
    # as the narrow no-break space included, and so does any dash (#190): the
    # gate fails closed, so a separator it does not know must not hide a number.
    def phone_runs(text)
      text.scan(/\d[\d\s\p{Zs}\p{Pd}\/().]*\d/).map { |run| run.gsub(/\D/, '') }
    end

    def address(text)
      text.to_s.downcase
          .tr(" ", ' ')
          .gsub('ß', 'ss')
          .gsub(/stra(?:ss|s)e\b/, 'str')
          .gsub(/str\./, 'str')
          .gsub(/[.,]/, ' ')
          .gsub(/(\d)\s+([a-z])\b/, '\1\2')
          .gsub(/\s+/, ' ')
          .strip
    end
  end

  def self.build_values(config)
    config.flat_map do |category, raws|
      raws.each_with_index.map { |raw, index| Value.new(category, raw, index + 1) }
    end
  end

  # A private value that matches a released one cannot be both. Dropping it
  # would silently weaken the check, and keeping it would fail on the legal
  # notice, so the configuration is refused.
  def self.check_released_overlap(values, released)
    values.each do |value|
      next unless released.any? { |text| value.found_in?(text) }

      raise ConfigError, "#{value.label} matches a released value of the legal notice; " \
                         'a value cannot be private and released at once'
    end
  end

  # --- extraction ------------------------------------------------------------

  # Runs scripts/BinaryArtifacts.java. Content travels base64-encoded on stdout
  # and stays in memory; nothing extracted is written to disk.
  class BinaryReader
    TOOL = File.expand_path('BinaryArtifacts.java', __dir__)

    def initialize(classpath:, java: 'java')
      @classpath = classpath
      @java = java
    end

    def available?
      !@classpath.to_s.empty?
    end

    # Returns, per file, a list of [scope, text] pairs, or :unreadable.
    def read(mode, files)
      return {} if files.empty?

      out, status = Open3.capture2(@java, '-Djava.awt.headless=true', '-cp', @classpath, TOOL, mode, *files.map(&:to_s),
                                   err: File::NULL)
      raise ConfigError, "the binary artifact reader failed (exit #{status.exitstatus})" unless status.success?

      results = Hash.new { |hash, key| hash[key] = [] }
      out.each_line do |line|
        index, scope, content = line.chomp.split("\t", 3)
        file = files[Integer(index)]
        if scope == 'error'
          results[file] = :unreadable
        elsif results[file] != :unreadable
          results[file] << [scope, Base64.decode64(content.to_s).force_encoding('UTF-8')]
        end
      end
      files.each { |file| results[file] = :unreadable unless results.key?(file) }
      results
    end
  end

  TEXT_EXTENSIONS = %w[.html .htm .xml .svg .md .txt .json .css .js .adoc .webmanifest .htaccess .csv .yaml .yml].freeze
  PDF_EXTENSIONS = %w[.pdf].freeze
  QR_IMAGE_EXTENSIONS = %w[.png].freeze
  # Read as bytes: metadata such as an author or comment is stored uncompressed
  # in these formats, and that is the part that could carry a contact value.
  RAW_EXTENSIONS = %w[.png .jpg .jpeg .webp .gif .ico .woff2 .woff].freeze
  # A contact card is never part of a public target, whatever it contains.
  FORBIDDEN_EXTENSIONS = %w[.vcf .vcard].freeze

  # A path as a report may print it. A file or directory name that contains a
  # private value would otherwise carry the value into the log, so such a name
  # is replaced by a numbered placeholder, the same one for the same path.
  class Redactor
    def initialize(values)
      @values = values
      @names = {}
    end

    def call(path)
      path = path.to_s
      return path unless private?(path)

      parts = path.split('/').map { |part| private?(part) ? placeholder(part) : part }
      redacted = parts.join('/')
      private?(redacted) ? placeholder(path) : redacted
    end

    private

    def private?(text)
      haystack = Haystack.new(text)
      @values.any? { |value| value.found_in?(haystack) }
    end

    def placeholder(name)
      @names[name] ||= "[redacted name #{@names.size + 1}]"
    end
  end

  Finding = Struct.new(:path, :scope, :label) do
    def to_s
      "#{path}: #{scope} contains a private #{label}"
    end
  end

  # Checks files below one or more target directories.
  class TargetScanner
    attr_reader :findings, :unreadable

    def initialize(values, binary_reader, redactor: Redactor.new(values))
      @values = values
      @binary_reader = binary_reader
      @redactor = redactor
      @findings = []
      @unreadable = []
    end

    def scan(target_dir, label)
      root = Pathname.new(target_dir)
      files = Dir.glob('**/*', File::FNM_DOTMATCH, base: root.to_s)
                 .reject { |relative| File.basename(relative) == '.' || File.basename(relative) == '..' }
                 .select { |relative| (root + relative).file? }
                 .sort
      display = ->(relative) { @redactor.call("#{label}/#{relative}") }

      pdfs = []
      pngs = []
      files.each do |relative|
        path = root + relative
        extension = extension_of(relative)
        check(display[relative], 'file name', relative)

        if FORBIDDEN_EXTENSIONS.include?(extension)
          @unreadable << "#{display[relative]}: a contact card must not be part of a public target"
        elsif TEXT_EXTENSIONS.include?(extension)
          content = read_bytes(path)
          content ? check(display[relative], scope_for(extension), content) : @unreadable << "#{display[relative]}: file could not be read"
        elsif PDF_EXTENSIONS.include?(extension)
          pdfs << relative
        elsif RAW_EXTENSIONS.include?(extension)
          content = read_bytes(path)
          if content
            check(display[relative], 'file content', content.force_encoding('BINARY').encode('UTF-8', invalid: :replace, undef: :replace, replace: ' '))
          else
            @unreadable << "#{display[relative]}: file could not be read"
          end
          pngs << relative if QR_IMAGE_EXTENSIONS.include?(extension)
        else
          # The extension is part of the name and may hold a value too.
          @unreadable << "#{display[relative]}: file type #{extension.empty? ? '(none)' : @redactor.call(extension)} cannot be checked"
        end
      end

      read_binary('inspect-pdf', root, pdfs, display, 'PDF')
      read_binary('decode-qr', root, pngs, display, 'image')
    end

    def redact(path)
      @redactor.call(path)
    end

    def check(path, scope, text)
      haystack = Haystack.new(text)
      @values.each do |value|
        @findings << Finding.new(path, scope, value.label) if value.found_in?(haystack)
      end
    end

    private

    # The bytes of a file, or nil when it cannot be read. The exception is not
    # passed on: its message names the path.
    def read_bytes(path)
      path.binread
    rescue SystemCallError, IOError
      nil
    end

    def extension_of(relative)
      base = File.basename(relative)
      return '.htaccess' if base == '.htaccess'
      return '.webmanifest' if base.end_with?('.webmanifest')

      File.extname(base).downcase
    end

    def scope_for(extension)
      case extension
      when '.html', '.htm' then 'HTML'
      when '.svg' then 'SVG'
      else 'text'
      end
    end

    SCOPE_NAMES = {
      'text' => 'PDF text', 'metadata' => 'PDF metadata', 'links' => 'PDF links and annotations',
      'outline' => 'PDF outline and form fields', 'qr' => 'QR code content'
    }.freeze

    def read_binary(mode, root, relatives, display, kind)
      return if relatives.empty?

      unless @binary_reader&.available?
        relatives.each { |relative| @unreadable << "#{display[relative]}: no reader for #{kind} files is configured" }
        return
      end

      results = @binary_reader.read(mode, relatives.map { |relative| (root + relative).to_s })
      relatives.each do |relative|
        result = results[(root + relative).to_s]
        if result == :unreadable
          # An image that is no QR code is ordinary; an image that cannot be
          # opened at all is not checked, so it fails like any other.
          @unreadable << "#{display[relative]}: #{kind} could not be read"
          next
        end
        result.each do |scope, text|
          next if scope == 'none'

          check(display[relative], SCOPE_NAMES.fetch(scope, scope), text)
        end
      end
    end
  end

  # --- git pre-push ----------------------------------------------------------

  ZERO_SHA = /\A0+\z/.freeze

  module Git
    module_function

    def run(*args)
      out, status = Open3.capture2('git', *args, err: File::NULL)
      raise ConfigError, "git #{args.first} failed" unless status.success?

      out
    end

    # The commits a push would add to the remote, from the lines git hands a
    # pre-push hook: `<local ref> <local sha> <remote ref> <remote sha>`. A new
    # branch excludes only what the tracking refs of the target remote already
    # hold; history known from another remote is not public at this one. Without
    # a remote name, as for a push to a URL, nothing is excluded.
    def commits_to_push(lines, remote = nil)
      known = remote.to_s.match?(%r{\A[\w.-]+\z}) ? ["--remotes=#{remote}"] : []
      lines.flat_map do |line|
        _local_ref, local_sha, _remote_ref, remote_sha = line.split
        next [] if local_sha.nil? || local_sha.match?(ZERO_SHA) # a deletion pushes nothing

        new_branch = remote_sha.nil? || remote_sha.match?(ZERO_SHA)
        range = new_branch ? [local_sha, *(known.empty? ? [] : ['--not', *known])] : ["#{remote_sha}..#{local_sha}"]
        run('rev-list', *range).split
      end.uniq
    end

    def allowed_emails(root)
      file = File.join(root, 'scripts', 'git-hooks', 'allowed-commit-emails')
      versioned = File.exist?(file) ? File.readlines(file, chomp: true) : []
      local = begin
        run('config', '--get-all', 'profile.allowedCommitEmail').split("\n")
      rescue ConfigError
        []
      end
      (versioned + local).map(&:strip).reject { |entry| entry.empty? || entry.start_with?('#') }
    end

    def email_allowed?(email, allowed)
      allowed.any? { |pattern| File.fnmatch?(pattern.downcase, email.downcase) }
    end

    COAUTHOR = /^co-authored-by:\s*.*<([^>]+)>\s*$/i.freeze

    # Returns [violations, scanner] for one commit.
    def check_commit(sha, values, allowed)
      problems = []
      short = sha[0, 12]
      author, committer = run('log', '-1', '--format=%ae%n%ce', sha).split("\n")
      message = run('log', '-1', '--format=%an%n%cn%n%B', sha)
      { 'author' => author, 'committer' => committer }.each do |role, email|
        problems << "commit #{short}: #{role} e-mail address is not released for commits" unless email_allowed?(email.to_s, allowed)
      end
      message.scan(COAUTHOR).flatten.each do |email|
        problems << "commit #{short}: a Co-authored-by trailer uses an e-mail address not released for commits" unless email_allowed?(email, allowed)
      end

      scanner = TargetScanner.new(values, nil)
      scanner.check("commit #{short}", 'commit metadata', [author, committer, message].join("\n"))
      # -m compares a merge with each of its parents, so content that first
      # appears in the merge, such as a conflict resolution, is checked too.
      changed = run('diff-tree', '-r', '--root', '-m', '--no-commit-id', '--name-only', '--diff-filter=AMR', '-z', sha)
                .split("\0").reject(&:empty?).uniq
      changed.each do |path|
        shown = scanner.redact("commit #{short}: #{path}")
        scanner.check(shown, 'file name', path)
        content, status = Open3.capture2('git', 'cat-file', 'blob', "#{sha}:#{path}", err: File::NULL, binmode: true)
        next unless status.success?

        scanner.check(shown, 'changed file',
                      content.force_encoding('BINARY').encode('UTF-8', invalid: :replace, undef: :replace, replace: ' '))
      end
      problems + scanner.findings.map(&:to_s)
    end
  end

  # The local .env, read the way the Gradle build reads it: `KEY=value` lines,
  # `#` and `!` start a comment. A variable set in the environment wins.
  def self.env_with_file(env, file)
    return env.to_h unless file && File.exist?(file)

    merged = {}
    File.readlines(file, chomp: true).each do |line|
      next if line.strip.empty? || line.lstrip.start_with?('#', '!')

      key, value = line.split(/\s*[=:]\s*/, 2)
      merged[key.strip] = value.to_s.strip if key
    end
    merged.merge(env.to_h.reject { |_key, value| value.to_s.empty? })
  end

  def self.load_values(env)
    config = config_from_env(env)
    missing = missing_categories(config)
    values = build_values(config)
    check_released_overlap(values, released_from_env(env))
    [values, missing]
  end
end

if $PROGRAM_NAME == __FILE__
  options = { targets: [], label: nil, git: false }
  OptionParser.new do |opts|
    opts.banner = 'usage: check-private-contact-data.rb [--env-file FILE] (--target-dir DIR ... [--label LABEL] | --git-pre-push)'
    opts.on('--target-dir DIR') { |value| options[:targets] << value }
    opts.on('--label LABEL') { |value| options[:label] = value }
    opts.on('--git-pre-push') { options[:git] = true }
    opts.on('--remote NAME') { |value| options[:remote] = value }
    opts.on('--env-file FILE') { |value| options[:env_file] = value }
  end.parse!

  environment = PrivateContactData.env_with_file(ENV, options[:env_file])

  required = environment['REQUIRE_PRIVACY_CHECK'].to_s.downcase == 'true'
  # Until the values are known, a target path cannot be redacted, so it is
  # not printed.
  label = 'targets'

  begin
    values, missing = PrivateContactData.load_values(environment)
  rescue PrivateContactData::ConfigError => e
    warn "Privacy check (#{label}): #{e.message}"
    exit 1
  end
  redactor = PrivateContactData::Redactor.new(values)
  label = redactor.call(options[:label] || options[:targets].join(', '))

  unless missing.empty?
    message = "the privacy configuration has no #{missing.join(', ')} value " \
              '(set PRIVACY_CHECK_VALUES, or CONTACT_* in .env)'
    if required || options[:git]
      warn "Privacy check#{options[:git] ? ' (pre-push)' : " (#{label})"} fails closed: #{message}."
      exit 1
    end
    puts "Privacy check (#{label}) skipped: #{message}. The publication pipeline requires it."
    exit 0
  end

  if options[:git]
    root = PrivateContactData::Git.run('rev-parse', '--show-toplevel').strip
    allowed = PrivateContactData::Git.allowed_emails(root)
    begin
      commits = PrivateContactData::Git.commits_to_push($stdin.read.lines, options[:remote])
      problems = commits.flat_map { |sha| PrivateContactData::Git.check_commit(sha, values, allowed) }
    rescue PrivateContactData::ConfigError => e
      warn "Privacy check (pre-push) fails closed: #{e.message}"
      exit 1
    rescue StandardError => e
      warn "Privacy check (pre-push) fails closed: #{e.class} while reading the commits"
      exit 1
    end
    if problems.empty?
      puts "Privacy check (pre-push): #{commits.size} commit(s) checked, nothing found"
      exit 0
    end
    warn 'Privacy check (pre-push) refuses the push:'
    problems.each { |problem| warn "  - #{problem}" }
    warn '  Values are not printed. Fix the commits before pushing; see scripts/git-hooks/README.adoc.'
    exit 1
  end

  abort('--target-dir is required') if options[:targets].empty?
  reader = PrivateContactData::BinaryReader.new(classpath: environment['BINARY_ARTIFACT_CLASSPATH'],
                                                java: environment['PRIVACY_CHECK_JAVA'] || 'java')
  scanner = PrivateContactData::TargetScanner.new(values, reader)
  begin
    options[:targets].each do |target|
      unless File.directory?(target)
        warn "Privacy check (#{label}): target #{redactor.call(target)} does not exist, so it cannot be checked"
        exit 1
      end
      scanner.scan(target, Pathname.new(target).basename.to_s.then { |base| "build/#{base}" })
    end
  rescue PrivateContactData::ConfigError => e
    warn "Privacy check (#{label}): #{e.message}"
    exit 1
  rescue StandardError => e
    # A message of an unexpected error can name a path; only its class is shown.
    warn "Privacy check (#{label}) fails closed: #{e.class} while reading the targets"
    exit 1
  end

  if scanner.findings.empty? && scanner.unreadable.empty?
    puts "Privacy check (#{label}): no private contact value found"
    exit 0
  end

  warn "Privacy check (#{label}) refuses the publication:"
  scanner.findings.each { |finding| warn "  - #{finding}" }
  scanner.unreadable.each { |problem| warn "  - #{problem}" }
  warn '  Values are not printed. See ADR-013 for what may be published.'
  exit 1
end
