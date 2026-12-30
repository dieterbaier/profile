#!/usr/bin/env ruby
# frozen_string_literal: true

# Social network profile texts and their update checklist (#164).
#
# The profile repository is the source of the headline and about texts that
# LinkedIn, Sessionize and any further target carry. Publishing them stays a
# manual step; this script prepares the texts and works out which target fields
# need updating.
#
#   generate  renders one plain UTF-8 text per language and shared field into
#             the output directory and writes checklist.md next to them.
#   confirm   records, for one target, the fingerprint of the text that was
#             copied to the platform. Only this command writes the confirmation
#             file; a build never does.
#
# The comparison is between the generated text and the last confirmed text. It
# is not a comparison with the live profile: an edit made directly on a platform
# is invisible here until someone looks at the platform again.

require 'asciidoctor'
require 'cgi'
require 'digest'
require 'fileutils'
require 'optparse'
require 'pathname'
require 'yaml'

class SocialNetworkProfiles
  ENCODING = 'UTF-8'
  CHECKLIST = 'checklist.md'
  CONFIRMATIONS_HEADER = <<~YAML
    # Zuletzt von Hand bestätigter Stand der Social-Network-Profile (#164).
    #
    # Je Ziel, Sprache und Feld der SHA-256 der Textdatei unter build/socialnetwork/,
    # die auf die Plattform übernommen wurde. Geschrieben ausschließlich von
    #   ./gradlew confirmSocialNetworkProfiles -Ptarget=<ziel>
    # nachdem der Text auf der Plattform eingetragen ist. Ein Build, ein Merge oder
    # ein fehlender Eintrag gilt nie als Übernahme. Nicht von Hand bearbeiten.
  YAML

  STATUS_LABELS = {
    changed: 'Aktualisierung erforderlich',
    confirmed: 'zuletzt bestätigt unverändert',
    unconfirmed: 'noch nicht bestätigt'
  }.freeze

  # The limits a target field may declare. Each one, when declared, must be a
  # positive whole number; anything else is a configuration error, not a limit
  # that is silently skipped.
  LIMITS = %w[max_chars max_words].freeze

  class Error < StandardError; end

  Text = Struct.new(:language, :field, :content, keyword_init: true) do
    def relative_path = "#{language}/#{field}.txt"
    def file_content = "#{content}\n"
    def fingerprint = "sha256:#{Digest::SHA256.hexdigest(file_content)}"
    # A word is a run of non-blank characters holding a letter or a digit, so a
    # dash between two clauses is not counted; a link counts as one word.
    def word_count = content.split.count { |token| token.match?(/[\p{L}\p{N}]/) }
  end

  attr_reader :root, :config_path, :confirmations_path, :output_dir

  def initialize(root:, config:, confirmations:, output_dir:)
    @root = Pathname.new(root).expand_path
    @config_path = absolute(config)
    @confirmations_path = absolute(confirmations)
    @output_dir = absolute(output_dir)
  end

  # Renders every text, checks it against the field limits of every target that
  # carries it, then writes texts and checklist. When a check fails, the texts of
  # an earlier run are removed and the checklist says why, so a stale text cannot
  # be mistaken for a fresh one and copied.
  def generate
    texts = checked_texts
    write_output(texts)
    texts
  end

  # Records the fingerprints of the texts in the output directory for one target,
  # optionally narrowed to a language and a field.
  #
  # The whole export must still be what the sources produce, not only the
  # selected files: the checklist is rewritten afterwards, and a checklist from
  # the current sources next to a text from an older run would offer that old
  # text for copying. If any text differs, nothing is recorded and the export is
  # invalidated, so it has to be generated and copied again.
  def confirm(target:, language: nil, field: nil)
    texts = checked_texts
    target_config = targets.fetch(target) do
      raise Error, "Unbekanntes Ziel '#{target}'. Bekannt: #{targets.keys.join(', ')}."
    end
    selected = target_entries(target, target_config).select do |entry|
      (language.nil? || entry[:language] == language) && (field.nil? || entry[:field] == field)
    end
    raise Error, "Für #{target} gibt es kein Feld zu Sprache #{language || '*'} und Feld #{field || '*'}." if selected.empty?

    verify_export(texts)

    confirmations = read_confirmations
    selected.each do |entry|
      text = texts.fetch([entry[:language], entry[:field]])
      ((confirmations[target] ||= {})[entry[:language]] ||= {})[entry[:field]] = text.fingerprint
    end

    write_confirmations(confirmations)
    write_checklist(texts)
    selected
  end

  private

  # Everything the export depends on, checked before anything is written: the
  # target configuration, the confirmed state the checklist compares with, the
  # texts and their limits. A failure here means a previous export can no longer
  # be trusted, so it is invalidated.
  def checked_texts
    read_confirmations
    texts = render_texts
    validate_limits(texts)
    texts
  rescue Error => e
    invalidate_output(e.message)
    raise
  end

  # A confirmation needs an export to refer to. Without any text there is nothing
  # that could have been copied, and nothing to invalidate either; a missing or
  # different text next to others means the export is inconsistent.
  def verify_export(texts)
    files = texts.values.map { |text| [text, output_dir.join(text.relative_path)] }
    if files.none? { |_, path| path.file? }
      raise Error, "#{relative(output_dir)} enthält keine Texte. Erst ./gradlew generateSocialNetworkProfiles ausführen und übernehmen."
    end

    stale = files.reject { |text, path| path.file? && path.read(encoding: ENCODING) == text.file_content }
    return if stale.empty?

    message = "Die Quellen haben sich seit dem Generieren geändert; nichts bestätigt. Betroffen: " \
              "#{stale.map { |_, path| relative(path) }.join(', ')}. Neu generieren, übernehmen und dann bestätigen."
    invalidate_output(message)
    raise Error, message
  end

  # Leaves no text behind that could be copied, and a checklist that says so.
  def invalidate_output(message)
    FileUtils.rm_rf(output_dir)
    FileUtils.mkdir_p(output_dir)
    lines = ['# Social-Network-Profile: FEHLER, nichts übernehmen', '',
             'Der Export ist ungültig. Die Texte früherer Läufe sind entfernt;',
             'erst nach einem fehlerfreien `./gradlew generateSocialNetworkProfiles` übernehmen.', '',
             '```text', *message.lines.map(&:chomp), '```']
    output_dir.join(CHECKLIST).write("#{lines.join("\n")}\n", encoding: ENCODING)
  end

  def load_yaml(path, what)
    YAML.safe_load(path.read(encoding: ENCODING), aliases: false)
  rescue Errno::ENOENT
    raise Error, "#{what} #{relative(path)} fehlt."
  rescue Psych::Exception => e
    raise Error, "#{what} #{relative(path)} ist kein gültiges YAML: #{e.message.lines.first.strip}"
  end

  def absolute(path)
    path = Pathname.new(path)
    path.absolute? ? path : root.join(path)
  end

  def relative(path)
    Pathname.new(path).relative_path_from(root).to_s
  rescue ArgumentError
    path.to_s
  end

  def config
    @config ||= begin
      data = load_yaml(config_path, 'Zielkonfiguration')
      raise Error, "#{relative(config_path)} ist keine Zielkonfiguration." unless data.is_a?(Hash)

      { 'languages' => Array, 'fields' => Hash, 'targets' => Hash }.each do |key, type|
        raise Error, "#{relative(config_path)} braucht '#{key}'." unless data[key].is_a?(type) && !data[key].empty?
      end
      data
    end
  end

  def languages = config.fetch('languages')
  def fields = config.fetch('fields')
  def targets = config.fetch('targets')

  # Each target field maps a platform label onto a shared field, for each
  # language the target carries. Languages and fields outside the shared set are
  # an error rather than skipped, because a silently missing field reads as
  # "nothing to update".
  def target_entries(target, target_config)
    target_languages = Array(target_config['languages'])
    target_fields = target_config['fields'] || {}
    unknown_languages = target_languages - languages
    raise Error, "Ziel #{target}: Sprache(n) #{unknown_languages.join(', ')} haben keine Quelle; keine Übersetzung wird erfunden." unless unknown_languages.empty?

    unknown_fields = target_fields.keys - fields.keys
    raise Error, "Ziel #{target}: Feld(er) #{unknown_fields.join(', ')} sind keine gemeinsamen Felder." unless unknown_fields.empty?

    target_fields.each { |field, field_config| validate_limit_types(target, field, field_config) }

    target_languages.flat_map do |language|
      target_fields.map do |field, field_config|
        { target: target, language: language, field: field, label: field_config['label'] || field,
          max_chars: field_config['max_chars'], max_words: field_config['max_words'] }
      end
    end
  end

  def validate_limit_types(target, field, field_config)
    LIMITS.each do |limit|
      next unless field_config.key?(limit)

      value = field_config[limit]
      next if value.is_a?(Integer) && value.positive?

      raise Error, "Ziel #{target}, Feld #{field}: #{limit} ist #{value.inspect}; erlaubt ist nur eine positive ganze Zahl."
    end
  end

  def render_texts
    languages.product(fields.keys).to_h do |language, field|
      [[language, field], Text.new(language: language, field: field, content: render_field(language, field))]
    end
  end

  # A field is one attribute a fragment sets, or a sequence of whole fragments
  # rendered in order. Paragraphs, discrete headings and flat bullet lists become
  # plain text; any other block fails the field rather than being dropped.
  def render_field(language, field)
    field_config = fields.fetch(field)
    sources = Array(field_config['sources'] || field_config['source']).map { |path| root.join(path.gsub('{lang}', language)) }
    raise Error, "Feld #{field}: keine Quelle konfiguriert." if sources.empty?
    if field_config['attribute'] && sources.size != 1
      raise Error, "Feld #{field}: ein Attribut kommt aus genau einer Quelle."
    end

    parts = sources.flat_map do |source|
      unless source.file?
        raise Error, "Feld #{field}, Sprache #{language}: Quelle #{relative(source)} fehlt; keine Übersetzung wird erfunden."
      end

      load_source(source, field_config['attribute']) do |document|
        document.blocks.map { |block| render_block(block, "Feld #{field}, Sprache #{language}: #{relative(source)}") }
      end
    end
    text = parts.reject(&:empty?).join("\n\n")
    raise Error, "Feld #{field}, Sprache #{language}: die Quellen ergeben keinen Text." if text.empty?
    if text.match?(/Unresolved directive|\{[a-z][\w-]*\}|include::|^:\w/)
      raise Error, "Feld #{field}, Sprache #{language}: ungelöstes AsciiDoc: #{text[0, 80]}"
    end

    text
  end

  def render_block(block, where)
    case block.context
    when :paragraph then plain_text(block.content)
    when :floating_title then plain_text(block.title)
    when :ulist
      block.items.map do |item|
        raise Error, "#{where}: verschachtelte Listen lassen sich nicht als Klartext übernehmen." unless item.blocks.empty?

        "• #{plain_text(item.text)}"
      end.join("\n")
    else
      raise Error, "#{where} enthält einen Block vom Typ #{block.context}; nur Absätze, Zwischenüberschriften und einfache Listen lassen sich als Klartext übernehmen."
    end
  end

  # Yields the loaded fragment and fails on any warning raised while loading or
  # rendering it - a missing include, an unknown attribute - instead of leaving a
  # gap or a literal {placeholder} in the text.
  def load_source(source, attribute)
    logger = Asciidoctor::MemoryLogger.new
    previous = Asciidoctor::LoggerManager.logger
    Asciidoctor::LoggerManager.logger = logger
    options = { safe: :safe, base_dir: root.to_s, attributes: { 'attribute-missing' => 'warn' } }
    # Included rather than loaded as the document, so its own includes resolve
    # relative to it, as they do in the site and CV builds.
    body = attribute ? "include::#{source}[]\n\n{#{attribute}}\n" : "include::#{source}[]\n"
    document = Asciidoctor.load(body, **options)
    if attribute && !document.attributes.key?(attribute)
      raise Error, "#{relative(source)} setzt das Attribut '#{attribute}' nicht."
    end

    result = yield document
    problems = logger.messages.reject { |message| %i[DEBUG INFO].include?(message[:severity]) }
    unless problems.empty?
      details = problems.map { |message| message[:message].is_a?(Hash) ? message[:message][:text] : message[:message].to_s }
      raise Error, "#{relative(source)}: #{details.uniq.join('; ')}"
    end

    result
  ensure
    Asciidoctor::LoggerManager.logger = previous if previous
  end

  # Converted inline HTML to plain text: emphasis drops its markup, a link keeps
  # its address after the link text, so nothing a reader could follow is lost.
  def plain_text(html)
    text = html.gsub(%r{<a [^>]*href="([^"]+)"[^>]*>(.*?)</a>}m) do
      href = CGI.unescapeHTML(Regexp.last_match(1))
      label = Regexp.last_match(2).gsub(/<[^>]+>/, '')
      CGI.unescapeHTML(label) == href ? href : "#{label} (#{href})"
    end
    text = text.gsub(/<br\s*\/?>/, "\n").gsub(/<[^>]+>/, '')
    CGI.unescapeHTML(text).split("\n").map(&:strip).reject(&:empty?).join(' ')
  end

  # max_chars is a platform limit, max_words a length the profile sets for a
  # field; both fail the build rather than cut the text.
  def validate_limits(texts)
    problems = targets.flat_map do |target, target_config|
      target_entries(target, target_config).flat_map do |entry|
        text = texts.fetch([entry[:language], entry[:field]])
        where = "#{target_config['name'] || target} #{entry[:language]} #{entry[:label]} (#{entry[:field]})"
        [
          (entry[:max_chars] && text.content.length > entry[:max_chars] &&
            "#{where}: #{text.content.length} Zeichen, erlaubt sind #{entry[:max_chars]}. Text kürzen; es wird nicht abgeschnitten."),
          (entry[:max_words] && text.word_count > entry[:max_words] &&
            "#{where}: #{text.word_count} Wörter, vorgesehen sind höchstens #{entry[:max_words]}. Text kürzen; es wird nicht abgeschnitten.")
        ].grep(String)
      end
    end
    raise Error, problems.join("\n") unless problems.empty?
  end

  def read_confirmations
    return {} unless confirmations_path.file?

    data = load_yaml(confirmations_path, 'Bestätigungsstand')
    return {} if data.nil?
    raise Error, "#{relative(confirmations_path)} ist kein Bestätigungsstand." unless data.is_a?(Hash)

    data
  end

  # Sorted in configuration order, so the file diffs only where a confirmation
  # changed. Entries for targets no longer configured are kept: removing a
  # target from the configuration is not a statement about the platform.
  def write_confirmations(confirmations)
    ordered = {}
    targets.each_key do |target|
      next unless confirmations[target]

      ordered[target] = {}
      (languages | confirmations[target].keys).each do |language|
        values = confirmations[target][language]
        next unless values

        ordered[target][language] = (fields.keys | values.keys).filter_map { |field| [field, values[field]] if values[field] }.to_h
      end
    end
    confirmations.each { |target, value| ordered[target] ||= value }

    FileUtils.mkdir_p(confirmations_path.dirname)
    confirmations_path.write(CONFIRMATIONS_HEADER + YAML.dump(ordered).delete_prefix("---\n"), encoding: ENCODING)
  end

  def write_output(texts)
    FileUtils.rm_rf(output_dir)
    texts.each_value do |text|
      path = output_dir.join(text.relative_path)
      FileUtils.mkdir_p(path.dirname)
      path.write(text.file_content, encoding: ENCODING)
    end
    write_checklist(texts)
  end

  def status(confirmed, text)
    return :unconfirmed if confirmed.nil?

    confirmed == text.fingerprint ? :confirmed : :changed
  end

  def profile_links
    @profile_links ||= begin
      path = config['contact_attributes'] && root.join(config['contact_attributes'])
      path&.file? ? Asciidoctor.load_file(path.to_s, safe: :safe, base_dir: root.to_s).attributes : {}
    end
  end

  def write_checklist(texts)
    confirmations = read_confirmations
    lines = [
      '# Social-Network-Profile: Aktualisierung',
      '',
      'Erzeugt von `./gradlew generateSocialNetworkProfiles` aus den öffentlichen Profilquellen.',
      "Vergleichsbasis ist `#{relative(confirmations_path)}`: der zuletzt von Hand bestätigte Stand,",
      'kein Abgleich mit dem Live-Profil. Was direkt auf einer Plattform geändert wurde, sieht diese Liste nicht.',
      '',
      'Offene Felder übernehmen, dann je Ziel bestätigen:',
      '`./gradlew confirmSocialNetworkProfiles -Ptarget=<ziel>` (eingrenzbar mit `-Planguage=de -Pfield=about`).'
    ]

    targets.each do |target, target_config|
      entries = target_entries(target, target_config)
      rows = entries.map do |entry|
        text = texts.fetch([entry[:language], entry[:field]])
        [entry, text, status(confirmations.dig(target, entry[:language], entry[:field]), text)]
      end
      open = rows.count { |_, _, state| state != :confirmed }
      name = target_config['name'] || target
      link_attribute = target_config['profile_link_attribute']
      link = link_attribute && profile_links[link_attribute]

      lines << ''
      lines << "## #{name} (`#{target}`): #{open.zero? ? 'unverändert' : "#{open} offen"}"
      lines << ''
      lines << "Profil: #{link || "kein Profil-Link (Attribut `#{link_attribute}` fehlt)"}"
      lines << ''
      rows.each do |entry, text, state|
        box = state == :confirmed ? '[x]' : '[ ]'
        limit = entry[:max_chars] ? "#{text.content.length}/#{entry[:max_chars]} Zeichen" : "#{text.content.length} Zeichen, keine dokumentierte Feldgrenze: Annahme im Editor prüfen"
        limit = "#{limit}, #{text.word_count}/#{entry[:max_words]} Wörter" if entry[:max_words]
        lines << "- #{box} #{entry[:language]} · #{entry[:label]} (`#{entry[:field]}`): " \
                 "#{STATUS_LABELS.fetch(state)}, Text `#{text.relative_path}` (#{limit})"
      end
    end

    FileUtils.mkdir_p(output_dir)
    output_dir.join(CHECKLIST).write("#{lines.join("\n")}\n", encoding: ENCODING)
  end
end

if $PROGRAM_NAME == __FILE__
  command = ARGV.shift
  options = { root: Dir.pwd, config: 'src-content/socialnetwork/targets.yaml',
              confirmations: 'src-content/socialnetwork/confirmations.yaml', output_dir: 'build/socialnetwork' }
  filters = {}
  OptionParser.new do |parser|
    parser.banner = 'Usage: generate-social-network-profiles.rb generate|confirm [options]'
    parser.on('--root DIR') { |value| options[:root] = value }
    parser.on('--config FILE') { |value| options[:config] = value }
    parser.on('--confirmations FILE') { |value| options[:confirmations] = value }
    parser.on('--output-dir DIR') { |value| options[:output_dir] = value }
    parser.on('--target ID') { |value| filters[:target] = value }
    parser.on('--language LANG') { |value| filters[:language] = value }
    parser.on('--field FIELD') { |value| filters[:field] = value }
  end.parse!

  begin
    generator = SocialNetworkProfiles.new(**options)
    case command
    when 'generate'
      texts = generator.generate
      puts "#{texts.size} Texte und #{SocialNetworkProfiles::CHECKLIST} unter #{options[:output_dir]} erzeugt."
    when 'confirm'
      raise SocialNetworkProfiles::Error, 'Bestätigen braucht ein Ziel: -Ptarget=<ziel>.' if filters[:target].to_s.empty?

      confirmed = generator.confirm(target: filters[:target], language: filters[:language], field: filters[:field])
      confirmed.each { |entry| puts "Bestätigt: #{entry[:target]} #{entry[:language]} #{entry[:field]}" }
    else
      raise SocialNetworkProfiles::Error, 'Befehl fehlt: generate oder confirm.'
    end
  rescue SocialNetworkProfiles::Error => e
    warn e.message
    exit 1
  end
end
