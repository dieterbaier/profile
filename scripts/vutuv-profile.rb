#!/usr/bin/env ruby
# frozen_string_literal: true

# Read-only reconciliation of the vutuv.de profile with the public profile
# sources (#181, slice #183, ADR-014).
#
# The profile sources are leading; vutuv is a one-way projection of them. This
# script reads the vutuv profile through the API, keeps only the fields it
# manages, maps the public German sources onto the same fields and reports,
# per section, what matches, what is new, what changed, what exists only on
# vutuv and what is ambiguous. It never writes to vutuv: the HTTP client knows
# GET only.
#
#   check  writes the report to --report (default build/vutuv/report.md)
#
# It fails closed. A token for another account, a read that fails or comes back
# incomplete, a source it cannot map, and a privacy configuration that is
# missing or matches the report all stop the run before a report is written.
# No message carries the token, a response body or a private value.

require 'asciidoctor'
require 'cgi'
require 'date'
require 'json'
require 'net/http'
require 'open3'
require 'optparse'
require 'pathname'
require 'uri'
require 'set'
require 'yaml'

require_relative 'check-private-contact-data'

module VutuvProfile
  class Error < StandardError; end

  SECTIONS = %w[work_experiences links social_media_accounts tags publications].freeze
  STATUS_LABELS = {
    match: 'übereinstimmend',
    new: 'neu (nur in den Quellen)',
    changed: 'geändert',
    remote_only: 'nur auf vutuv, wird nicht angetastet',
    ambiguous: 'mehrdeutig, keine Zuordnung geraten'
  }.freeze

  # --- reading vutuv ----------------------------------------------------------

  # The only way this slice talks to vutuv. It has no method that writes.
  class ReadOnlyClient
    def initialize(api_base:, token:, timeout: 20)
      @api_base = api_base.chomp('/')
      @token = token
      @timeout = timeout
    end

    # Returns the parsed JSON body of a successful GET. Fails with the status
    # and the path only, never with the body or the token.
    def get(path)
      uri = URI("#{@api_base}#{path}")
      request = Net::HTTP::Get.new(uri)
      request['Authorization'] = "Bearer #{@token}"
      request['Accept'] = 'application/json'
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                                     open_timeout: @timeout, read_timeout: @timeout) do |http|
        http.request(request)
      end
      raise Error, "GET #{path}: HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

      JSON.parse(response.body)
    rescue JSON::ParserError
      raise Error, "GET #{path}: keine lesbare JSON-Antwort"
    rescue SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, IOError => e
      raise Error, "GET #{path}: #{e.class}"
    end
  end

  # Reads the managed part of the profile. Everything else in a response, such
  # as private e-mail addresses in /me, is dropped right here and never reaches
  # the report.
  class Remote
    def initialize(client, account)
      @client = client
      @account = account
    end

    def read
      me = @client.get('/me')
      raise Error, 'GET /me: unerwartete Antwort' unless me.is_a?(Hash)
      unless me['username'] == @account
        raise Error, "Das Token gehört nicht zum Konto #{@account}; nichts wird verglichen."
      end

      profile = { headline: me['headline_markdown'].to_s.strip }
      SECTIONS.each { |section| profile[section.to_sym] = read_section(section) }
      profile
    end

    private

    # A section is complete when every page was read and the entries add up to
    # the total vutuv names. Anything else would turn missing entries into
    # "new", so it stops the run.
    def read_section(section)
      entries = []
      total = nil
      cursor = nil
      loop do
        path = "/users/#{@account}/#{section}#{cursor ? "?cursor=#{URI.encode_www_form_component(cursor)}" : ''}"
        page = @client.get(path)
        unless page.is_a?(Hash) && page['entries'].is_a?(Array) && page['total'].is_a?(Integer)
          raise Error, "GET #{path}: unerwartete Antwort, Abschnitt #{section} unvollständig"
        end

        total = page['total']
        entries.concat(page['entries'])
        cursor = page['next_cursor']
        break if cursor.nil? || cursor.to_s.empty?
      end
      if entries.size != total || entries.any? { |entry| !entry.is_a?(Hash) || entry['id'].to_s.empty? }
        raise Error, "Abschnitt #{section} unvollständig gelesen (#{entries.size} von #{total} Einträgen mit ID)"
      end

      entries.map { |entry| project(section, entry) }
    end

    def project(section, entry)
      case section
      when 'work_experiences'
        { id: entry['id'], title: entry['title'].to_s.strip, organization: entry['organization'].to_s.strip,
          start_year: year_of(entry['start']), end_year: year_of(entry['end']) }
      when 'links'
        { id: entry['id'], url: entry['url'].to_s.strip, description: entry['description'].to_s.strip }
      when 'social_media_accounts'
        { id: entry['id'], provider: entry['provider'].to_s.strip, url: entry['url'].to_s.strip }
      when 'tags'
        { id: entry['id'], name: entry['name'].to_s.strip }
      when 'publications'
        { id: entry['id'], title: entry['title'].to_s.strip, url: entry['url'].to_s.strip,
          published_year: entry['published_year'] || year_of(entry['published']) }
      end
    end

    def year_of(value)
      value.to_s[/\A(\d{4})/, 1]&.to_i
    end
  end

  # --- the public sources -----------------------------------------------------

  class Sources
    def initialize(root:, config:, publications: nil)
      @root = Pathname.new(root)
      @config = config
      @publications = publications
    end

    def read
      {
        headline: headline,
        work_experiences: work_experiences,
        links: configured_links('links') { |item, url| { url: url, description: item.fetch('description').to_s } },
        social_media_accounts: configured_links('social_media_accounts') { |item, url| { provider: item.fetch('provider').to_s, url: url } },
        tags: tags,
        publications: publications
      }
    end

    private

    def language = @config.fetch('language')
    def i18n = @root.join('src-content/profile/includes/i18n', language)

    def attributes(path)
      raise Error, "Quelle #{relative(path)} fehlt." unless path.file?

      # Loaded whole: an attribute entry after a blank line is in the body, and
      # the skills matrix sets most of its entries there.
      logger = Asciidoctor::LoggerManager.logger
      Asciidoctor::LoggerManager.logger = Asciidoctor::MemoryLogger.new
      # Attribute values carry entities (&amp;); vutuv gets the characters.
      Asciidoctor.load_file(path.to_s, safe: :safe, base_dir: @root.to_s).attributes
                 .transform_values { |value| value.is_a?(String) ? CGI.unescapeHTML(value) : value }
    ensure
      Asciidoctor::LoggerManager.logger = logger if logger
    end

    def headline
      value = attributes(i18n.join('profile/profile_headline.adoc'))['profile_headline'].to_s.strip
      raise Error, 'profile_headline.adoc setzt keinen Profil-Slogan.' if value.empty?

      value
    end

    # One entry per station, by its pe-* attributes. A timeframe holds years
    # only; months are not invented.
    def work_experiences
      Dir.glob(i18n.join('professional_experience/*/master.adoc').to_s).sort.map do |file|
        attrs = attributes(Pathname.new(file))
        company = attrs['pe-company'].to_s.strip
        role = attrs['pe-role'].to_s.strip
        raise Error, "#{relative(file)}: pe-company oder pe-role fehlt." if company.empty? || role.empty?

        start_year, end_year = timeframe(attrs['pe-timeframe'].to_s, file)
        { title: role, organization: company, start_year: start_year, end_year: end_year }
      end
    end

    def timeframe(text, file)
      case text.strip
      when /\A(?:Seit|Since)\s+(\d{4})\z/i then [Regexp.last_match(1).to_i, nil]
      when /\A(\d{4})\s*[–-]\s*(\d{4})\z/ then [Regexp.last_match(1).to_i, Regexp.last_match(2).to_i]
      else raise Error, "#{relative(file)}: Zeitraum '#{text}' lässt sich nicht in Jahre abbilden."
      end
    end

    def configured_links(key)
      links = profile_links
      Array(@config[key]).map do |item|
        url = links[item.fetch('attribute')].to_s.strip
        raise Error, "profileLinks.adoc setzt #{item['attribute']} nicht." if url.empty?

        yield item, url
      end
    end

    def profile_links
      @profile_links ||= attributes(@root.join('src-content/profile/includes/profileLinks.adoc'))
    end

    # Every skill the matrix lists, as one tag each. Titles, badges and colours
    # are presentation.
    def tags
      attrs = attributes(i18n.join('skills/skills_matrix.adoc'))
      attrs.select { |name, _| name.start_with?('skill_') && !name.end_with?('_title', '_badge', '_badge_color') }
           .sort_by { |name, _| name }
           .map { |_, value| { name: value.to_s.strip } }
           .reject { |tag| tag[:name].empty? }
    end

    def publications
      records = @publications ? @publications.call(language) : cv_publications
      records.map do |record|
        { title: record[:title].to_s, url: record[:url].to_s, published_year: record[:published]&.year }
      end
    end

    # The selection the CV shows, from the same code (issue #154).
    def cv_publications
      original = $PROGRAM_NAME
      $PROGRAM_NAME = 'vutuv-profile' # keeps the validator's command line entry from running
      load @root.join('scripts/validate-profile-metamodel.rb').to_s unless defined?(ProfileArtifactValidator)
      validator = ProfileArtifactValidator.new(root: @root, profile_dir: @root.join('src-content/profile'))
      validator.cv_publication_records(validator.scan_artifacts, language: language)
    ensure
      $PROGRAM_NAME = original
    end

    def relative(path) = Pathname.new(path).relative_path_from(@root).to_s
  end

  # --- comparing --------------------------------------------------------------

  Row = Struct.new(:status, :local, :remote, :note, keyword_init: true)

  # Compares by meaning, not by raw JSON: a link is the same link over http or
  # https and with or without a trailing slash, but a changed address is shown
  # as a change; a tag matches regardless of case.
  module Compare
    LEGAL_FORMS = %w[gmbh ag se kg co inc ltd mbh].freeze

    module_function

    def all(local, remote)
      {
        headline: headline(local[:headline], remote[:headline]),
        work_experiences: entries(local[:work_experiences], remote[:work_experiences],
                                  key: method(:same_station?), fields: %i[title organization start_year end_year]),
        links: entries(local[:links], remote[:links], key: ->(l, r) { url_key(l[:url]) == url_key(r[:url]) },
                                                      fields: %i[url description], equal: method(:same_link_field?)),
        social_media_accounts: entries(local[:social_media_accounts], remote[:social_media_accounts],
                                       key: ->(l, r) { l[:provider].casecmp?(r[:provider]) },
                                       fields: %i[provider url], equal: method(:same_link_field?)),
        tags: entries(local[:tags], remote[:tags], key: ->(l, r) { l[:name].casecmp?(r[:name]) }, fields: []),
        publications: entries(local[:publications], remote[:publications],
                              key: ->(l, r) { url_key(l[:url]) == url_key(r[:url]) },
                              fields: %i[title url published_year], equal: method(:same_link_field?))
      }
    end

    def headline(local, remote)
      [Row.new(status: local == remote ? :match : :changed, local: { headline: local }, remote: { headline: remote })]
    end

    # Each local entry is matched with the remote entries its key accepts. One
    # candidate is a match or a change; none is new; several are ambiguous, as
    # is a remote entry that more than one local entry claims. Remote entries
    # no one claims are reported as remote-only and left alone.
    def entries(local, remote, key:, fields:, equal: ->(_field, a, b) { a == b })
      candidates = local.map { |item| remote.select { |other| key.call(item, other) } }
      claims = Hash.new(0)
      candidates.each { |found| found.each { |other| claims[other[:id]] += 1 } }

      rows = local.zip(candidates).map do |item, found|
        if found.empty?
          Row.new(status: :new, local: item)
        elsif found.size > 1 || claims[found.first[:id]] > 1
          Row.new(status: :ambiguous, local: item, note: "Kandidaten: #{found.map { |other| other[:id] }.join(', ')}")
        else
          other = found.first
          differing = fields.reject { |field| equal.call(field, item[field], other[field]) }
          Row.new(status: differing.empty? ? :match : :changed, local: item, remote: other,
                  note: differing.empty? ? nil : "abweichend: #{differing.join(', ')}")
        end
      end
      claimed = candidates.flatten.map { |other| other[:id] }
      rows + remote.reject { |other| claimed.include?(other[:id]) }.map { |other| Row.new(status: :remote_only, remote: other) }
    end

    # A station is the same when the organizations name the same company and,
    # where vutuv knows a start year, it is the same year.
    def same_station?(local, remote)
      ours = organization_tokens(local[:organization])
      theirs = organization_tokens(remote[:organization])
      return false if ours.empty? || theirs.empty?
      return false unless ours.subset?(theirs) || theirs.subset?(ours)

      remote[:start_year].nil? || remote[:start_year] == local[:start_year]
    end

    def organization_tokens(name)
      name.downcase.scan(/[[:alnum:]]+/).reject { |token| LEGAL_FORMS.include?(token) }.to_set
    end

    def url_key(url)
      url.to_s.strip.downcase.sub(%r{\Ahttps?://}, '').sub(/\Awww\./, '').chomp('/')
    end

    def same_link_field?(field, ours, theirs)
      return ours.to_s.chomp('/') == theirs.to_s.chomp('/') if field == :url

      ours == theirs
    end
  end

  # --- report and privacy -----------------------------------------------------

  module Report
    TITLES = {
      headline: 'Headline', work_experiences: 'Berufsstationen', links: 'Links',
      social_media_accounts: 'Netzwerkprofile', tags: 'Skills (Tags)', publications: 'Veröffentlichungen'
    }.freeze

    module_function

    def render(account, comparison)
      lines = ["# vutuv-Abgleich: #{account}", '',
               'Erzeugt von `./gradlew checkVutuvProfile`. Nur gelesen, nichts geschrieben.',
               'Verglichen werden die verwalteten Felder (`src-content/socialnetwork/vutuv.yaml`) mit den öffentlichen deutschen Quellen.',
               'Biografien und angehefteter Beitrag sind nicht Teil davon; sie laufen über `generateSocialNetworkProfiles`.']
      comparison.each do |section, rows|
        counts = STATUS_LABELS.keys.filter_map { |status| (n = rows.count { |row| row.status == status }).positive? ? "#{n} #{STATUS_LABELS[status]}" : nil }
        lines += ['', "## #{TITLES.fetch(section)}: #{counts.empty? ? 'keine Einträge' : counts.join(', ')}", '']
        rows.each { |row| lines << "- #{STATUS_LABELS.fetch(row.status)}: #{describe(row)}" }
      end
      "#{lines.join("\n")}\n"
    end

    def describe(row)
      parts = []
      parts << "Quelle `#{summary(row.local)}`" if row.local
      parts << "vutuv `#{summary(row.remote)}`" if row.remote
      parts << row.note if row.note
      parts.join(' · ')
    end

    def summary(entry)
      entry.reject { |key, _| key == :id }.values.compact.map(&:to_s).reject(&:empty?).join(' | ')
            .then { |text| text.empty? ? '(leer)' : text }
            .then { |text| entry[:id] ? "#{text} [#{entry[:id]}]" : text }
    end
  end

  # Asks the privacy gate (ADR-013) about the report before it is written. A
  # missing configuration is not a reason to skip: the report holds data read
  # from outside the repository.
  module Privacy
    module_function

    def check!(text, env)
      values, missing = PrivateContactData.load_values(env)
      unless missing.empty?
        raise Error, "Privacy-Konfiguration ohne #{missing.join(', ')}-Wert (PRIVACY_CHECK_VALUES oder CONTACT_* in .env); kein Bericht."
      end

      haystack = PrivateContactData::Haystack.new(text)
      found = values.select { |value| value.found_in?(haystack) }.map(&:label).uniq
      raise Error, "Der Bericht enthielte einen privaten Wert (#{found.join(', ')}); kein Bericht geschrieben." unless found.empty?
    rescue PrivateContactData::ConfigError => e
      raise Error, "Privacy-Konfiguration unbrauchbar: #{e.message}"
    end
  end

  # --- token ------------------------------------------------------------------

  module Token
    module_function

    # From VUTUV_TOKEN, otherwise from the macOS keychain. Never an argument.
    def fetch(env, config)
      token = env['VUTUV_TOKEN'].to_s.strip
      return token unless token.empty?

      service = config['keychain_service'].to_s
      unless service.empty?
        out, status = Open3.capture2('security', 'find-generic-password', '-s', service, '-a', config.fetch('account'), '-w',
                                     err: File::NULL)
        return out.strip if status.success? && !out.strip.empty?
      end
      raise Error, 'Kein Token: VUTUV_TOKEN setzen (Umgebung oder .env) oder im Schlüsselbund ablegen ' \
                   "(security add-generic-password -s #{service} -a #{config['account']} -w)."
    rescue Errno::ENOENT
      raise Error, 'Kein Token: VUTUV_TOKEN setzen (Umgebung oder .env).'
    end
  end

  # --- the run ----------------------------------------------------------------

  def self.load_config(path)
    config = YAML.safe_load(File.read(path, encoding: 'UTF-8'))
    raise Error, "#{path}: keine Zuordnung." unless config.is_a?(Hash)

    %w[account api_base language].each { |key| raise Error, "#{path}: #{key} fehlt." if config[key].to_s.empty? }
    config
  rescue Errno::ENOENT
    raise Error, "#{path} fehlt."
  rescue Psych::SyntaxError
    raise Error, "#{path} ist kein gültiges YAML."
  end

  # Reads, compares and writes the report. The report is written only when
  # every read succeeded and the privacy gate passed; a failure removes the
  # report of an earlier run, so no stale comparison is left to act on.
  def self.check(root:, config:, client:, report:, env:, publications: nil)
    report = Pathname.new(report)
    local = Sources.new(root: root, config: config, publications: publications).read
    remote = Remote.new(client, config.fetch('account')).read
    text = Report.render(config.fetch('account'), Compare.all(local, remote))
    Privacy.check!(text, env)
    report.dirname.mkpath
    report.write(text, encoding: 'UTF-8')
    text
  rescue Error
    report.delete if report.file?
    raise
  end
end

if $PROGRAM_NAME == __FILE__
  command = ARGV.shift
  options = { root: Dir.pwd, config: 'src-content/socialnetwork/vutuv.yaml', report: 'build/vutuv/report.md', env_file: '.env' }
  OptionParser.new do |parser|
    parser.banner = 'Usage: vutuv-profile.rb check [--report FILE]'
    parser.on('--report FILE') { |value| options[:report] = value }
    parser.on('--config FILE') { |value| options[:config] = value }
  end.parse!

  begin
    abort('Usage: vutuv-profile.rb check [--report FILE]') unless command == 'check'
    env = PrivateContactData.env_with_file(ENV, options[:env_file])
    config = VutuvProfile.load_config(options[:config])
    client = VutuvProfile::ReadOnlyClient.new(api_base: config.fetch('api_base'), token: VutuvProfile::Token.fetch(env, config))
    VutuvProfile.check(root: options[:root], config: config, client: client, report: options[:report], env: env)
    puts "vutuv-Abgleich geschrieben: #{options[:report]} (nur gelesen, nichts geschrieben)"
  rescue VutuvProfile::Error => e
    warn "vutuv-Abgleich abgebrochen: #{e.message}"
    exit 1
  end
end
