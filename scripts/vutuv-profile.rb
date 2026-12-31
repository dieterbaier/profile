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

  SECTIONS = %w[work_experiences links social_media_accounts messengers tags publications].freeze
  STATUS_LABELS = {
    match: 'übereinstimmend',
    new: 'neu (nur in den Quellen)',
    changed: 'geändert',
    candidate: 'Kandidat, Zuordnung zu klären',
    remote_only: 'nur auf vutuv, wird nicht angetastet',
    ambiguous: 'mehrdeutig, keine Zuordnung geraten'
  }.freeze

  # The only address the owner's token is ever sent to (ADR-014).
  PRODUCTION_API = 'https://vutuv.de/api/2.0'

  # The most tags one profile may carry (Vutuv.Tags, @max_user_tags, e85a67d).
  MAX_TAGS = 15

  # Every value the check consumes, by key, and the form it must have. Extra
  # keys are ignored; a missing required key, a wrong type or an unsupported
  # format makes the read incomplete. Kinds:
  #   :string    a non-empty string, key required
  #   :nullable  a string or null, key required
  #   :url       an absolute http(s) address, key required
  #   :date      YYYY or YYYY-MM (vutuv.de/developers/data-model) or null, key required
  #   :boolean   true, false or null
  #   :count     a whole number of at least 0, key required
  #   :optional_url, :optional_date, :optional_boolean  as above, but the key may be missing
  # Stations come as YYYY-MM or null (checked on the public profile
  # 2026-12-30); a publication's date as YYYY or YYYY-MM, per the data model.
  REQUIRED_FIELDS = {
    'work_experiences' => { 'title' => :string, 'organization' => :string, 'start' => :date, 'end' => :date,
                            'description' => :nullable },
    'links' => { 'url' => :url, 'description' => :nullable, 'verified' => :optional_boolean },
    'social_media_accounts' => { 'provider' => :string, 'url' => :url, 'verified' => :optional_boolean },
    'messengers' => { 'provider' => :string, 'contact' => :string },
    'tags' => { 'name' => :string, 'slug' => :string, 'endorsements' => :count, 'honor' => :boolean },
    'publications' => { 'title' => :string, 'url' => :optional_url, 'published' => :optional_date,
                        'publisher' => :nullable, 'description' => :nullable }
  }.freeze
  DATE_FORMAT = /\A\d{4}(?:-(?:0[1-9]|1[0-2]))?\z/
  ID_FORMAT = /\A[A-Za-z0-9-]{1,64}\z/

  # How vutuv turns a network handle into the address it shows: the fixed base
  # plus the handle (Vutuv.Profiles.SocialMediaAccount, vutuv e85a67d). A
  # network account is the provider and its handle; the address is derived.
  # Only providers the projection uses are listed; another one fails rather
  # than being guessed.
  HANDLE_BASES = {
    'LinkedIn' => 'https://www.linkedin.com/in/',
    'GitHub' => 'https://github.com/',
    'XING' => 'https://www.xing.com/profile/'
  }.freeze

  # The same for messengers (Vutuv.Profiles.Messenger, vutuv e85a67d): the
  # contact is the id the address ends in. The section is not in the API
  # reference, but the API reads and writes it like the network accounts; its
  # entries carry provider and contact (VutuvWeb.AgentDocs.SectionDocs).
  MESSENGER_BASES = {
    'Threema' => 'https://threema.id/'
  }.freeze

  # The stored form of a messenger contact and the rule vutuv checks it
  # against (Vutuv.Profiles.Messenger tidy/2 and @handle_rules, e85a67d): a
  # Threema ID loses its spaces, is upper-cased and has 8 characters of A-Z
  # and 0-9. Both sides are compared in that form, so vutuv's normalisation
  # is no difference on the next run.
  MESSENGER_CONTACTS = {
    'Threema' => { tidy: ->(value) { value.delete(' ').upcase }, format: /\A[A-Z0-9]{8}\z/ }
  }.freeze

  # A station's description in the form both sides are compared in: line
  # breaks as \n, no trailing spaces, no empty lines around it. The sources
  # hold Markdown lists, which vutuv renders as they are. No description is
  # nil on both sides, whether vutuv holds null or an empty text (#192).
  def self.station_description(value)
    text = value.to_s.gsub("\r\n", "\n").lines.map(&:rstrip).join("\n").strip
    text.empty? ? nil : text
  end

  # A text vutuv trims and stores as null when empty (trim_fields, e85a67d).
  def self.text_or_nil(value)
    text = value.to_s.strip
    text.empty? ? nil : text
  end

  def self.messenger_contact(provider, value)
    rule = MESSENGER_CONTACTS[provider]
    rule ? rule[:tidy].call(value.to_s) : value.to_s
  end

  # What vutuv does with a tag name it is sent (Vutuv.Tags.Tag, MatchKey,
  # Vutuv.WebAddress and Vutuv.SlugHelpers, e85a67d), so a name it would refuse
  # stops the run before anything is written, and the key it links a name by
  # is the key compared here. What depends on vutuv's catalog, such as an
  # alias, cannot be told from here; it is assigned by vutuv_id.
  module TagName
    # A slug runs to 60 characters, and a slug already taken gets "_" and
    # eight characters more. Whether it is taken is vutuv's to know, so a new
    # name is kept within the shorter bound.
    MAX_SLUG = 60 - 9
    SYMBOL_WORDS = [[/\A\./, 'dot'], [/(?<=[a-z0-9])#/, 'sharp'], [/(?<=[a-z0-9+])\+/, 'p'], [%r{/}, '_']].freeze
    GERMAN_FOLDS = { 'ä' => 'ae', 'ö' => 'oe', 'ü' => 'ue', 'ß' => 'ss' }.freeze
    WEBSITE_TLDS = %w[com de org info biz eu ch at ru cn uk nl fr es it pl br in
                      tv shop store online site xyz top club casino bet vip].freeze
    ADDRESSES = [
      %r{(?u)<a\b[^>]*>[\s\S]*?</\p{L}+>}i,
      %r{(?u)\[url[^\]]*\][\s\S]*?\[/url\]}i,
      /(?u)!?\[[^\]]*\]\([^)]*\)/,
      %r{(?u)</?\p{L}[^>]*>},
      %r{(?u)\p{L}[\p{L}\p{Nd}+.-]*://\S+},
      /(?u)\bwww\.\S+/i,
      /(?u)(?:mailto:)?[\p{L}\p{Nd}._%+'-]+@[\p{L}\p{Nd}.-]+\.\p{L}{2,}/,
      %r{(?u)\b[\p{L}\p{Nd}][\p{L}\p{Nd}-]*(?:\.[\p{L}\p{Nd}-]+)+/\S*},
      %r{(?u)\b[\p{L}\p{Nd}][\p{L}\p{Nd}-]*(?:\.[\p{L}\p{Nd}-]+)*\.(?:#{WEBSITE_TLDS.join('|')})\b/?}i
    ].freeze

    module_function

    # Tag.normalize_value: trimmed, every leading "#" dropped, white space
    # collapsed. vutuv stores and links the name in this form.
    def normalize(name)
      name.to_s.strip.sub(/\A[[:space:]#]*#/, '').gsub(/[[:space:]]+/, ' ').strip
    end

    # MatchKey.normalize: zero-width characters dropped, lower case, every run
    # of white space, "_" and "-" one "-"; no key without a letter or digit.
    def key(name)
      key = name.to_s.gsub(/[\u0000​‌‍﻿]/, '').downcase.gsub(/[[:space:]_-]+/, '-').gsub(/\A-+|-+\z/, '')
      key.match?(/[a-z0-9]/) ? key : nil
    end

    # WebAddress.link_only?: nothing but addresses and punctuation.
    def link_only?(name)
      text = name.to_s.strip
      return false if text.empty?

      stripped = ADDRESSES.reduce(text) { |acc, pattern| acc.gsub(pattern, ' ') }
      stripped != text && !stripped.match?(/[\p{L}\p{N}]/)
    end

    # SlugHelpers.tagify: the slug a new tag of this name gets.
    def slug(name)
      text = SYMBOL_WORDS.reduce(name.to_s.downcase.strip) { |acc, (pattern, word)| acc.gsub(pattern, word) }
      text = text.gsub(Regexp.union(GERMAN_FOLDS.keys), GERMAN_FOLDS)
      text.unicode_normalize(:nfd).gsub(/\p{Mn}/, '').gsub(/[^a-z0-9[:space:]_-]/, '')
          .gsub(/[[:space:]-]+/, '_').gsub(/_+/, '_').gsub(/\A_+|_+\z/, '')
    end

    # Why vutuv would refuse the name, or nil.
    def problem(name)
      return 'hat keine Buchstaben oder Ziffern' unless key(name)
      return 'ist eine Web- oder E-Mail-Adresse' if link_only?(name)
      return 'ist länger als 255 Zeichen' if name.length > 255
      return "ergibt einen Slug länger als #{MAX_SLUG} Zeichen" if slug(name).length > MAX_SLUG

      nil
    end
  end

  # --- reading vutuv ----------------------------------------------------------

  # The only way this slice talks to vutuv. It has no method that writes.
  class ReadOnlyClient
    # The client the command line uses. It refuses any address but the
    # production API before a token is even looked up, so a misconfigured base
    # never receives it. Tests hand in their own client or address instead.
    def self.production(api_base:, timeout: 20)
      unless api_base == PRODUCTION_API
        raise Error, "api_base muss #{PRODUCTION_API} sein; das Token wird an keine andere Adresse geschickt."
      end

      new(api_base: api_base, token: yield, timeout: timeout)
    end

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

      unless me.key?('headline_markdown') && (me['headline_markdown'].nil? || me['headline_markdown'].is_a?(String))
        raise Error, 'GET /me: headline_markdown fehlt; nichts wird verglichen.'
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
      seen_cursors = []
      loop do
        path = "/users/#{@account}/#{section}#{cursor ? "?cursor=#{URI.encode_www_form_component(cursor)}" : ''}"
        page = @client.get(path)
        unless page.is_a?(Hash) && page['entries'].is_a?(Array) && page['total'].is_a?(Integer)
          raise Error, "GET #{path}: unerwartete Antwort, Abschnitt #{section} unvollständig"
        end

        raise Error, "Abschnitt #{section}: total ändert sich zwischen den Seiten" if total && total != page['total']

        total = page['total']
        entries.concat(page['entries'])
        cursor = page['next_cursor']
        break if cursor.nil? || cursor.to_s.empty?
        raise Error, "Abschnitt #{section}: Cursor wiederholt sich" if seen_cursors.include?(cursor)

        seen_cursors << cursor
      end
      if entries.size != total
        raise Error, "Abschnitt #{section} unvollständig gelesen (#{entries.size} von #{total} Einträgen)"
      end

      entries.each_with_index { |entry, index| validate_entry(section, entry, index) }
      ids = entries.map { |entry| entry['id'] }
      raise Error, "Abschnitt #{section}: eine ID kommt mehrfach vor" if ids.uniq.size != ids.size

      entries.map { |entry| project(section, entry) }
    end

    # Names the section, the position and the key, never the value.
    def validate_entry(section, entry, index)
      where = "Abschnitt #{section}, Eintrag #{index + 1}"
      raise Error, "#{where}: kein Objekt" unless entry.is_a?(Hash)
      raise Error, "#{where}: id fehlt" unless entry['id'].is_a?(String) && !entry['id'].strip.empty?
      # Ids go into request paths and messages; vutuv's are UUIDs, so anything
      # else is refused rather than sent or printed.
      raise Error, "#{where}: id hat ein unerwartetes Format" unless entry['id'].match?(ID_FORMAT)

      REQUIRED_FIELDS.fetch(section).each do |key, kind|
        optional = kind.to_s.start_with?('optional_')
        next if optional && !entry.key?(key)
        raise Error, "#{where}: #{key} fehlt" unless entry.key?(key)

        raise Error, "#{where}: #{key} hat einen unerwarteten Typ oder ein unerwartetes Format" unless valid_value?(kind, entry[key])
      end
    end

    def valid_value?(kind, value)
      case kind.to_s.delete_prefix('optional_').to_sym
      when :string then value.is_a?(String) && !value.strip.empty?
      when :nullable then value.nil? || value.is_a?(String)
      when :date then value.nil? || (value.is_a?(String) && value.match?(DATE_FORMAT))
      when :boolean then [true, false, nil].include?(value)
      when :count then value.is_a?(Integer) && value >= 0
      when :url then (kind.to_s.start_with?('optional_') && value.nil?) || Compare.absolute_url?(value)
      end
    end

    def project(section, entry)
      case section
      when 'work_experiences'
        { id: entry['id'], title: entry['title'].to_s.strip, organization: entry['organization'].to_s.strip,
          start_year: year_of(entry['start']), start_month: month_of(entry['start']),
          end_year: year_of(entry['end']), end_month: month_of(entry['end']),
          description: VutuvProfile.station_description(entry['description']) }
      when 'links'
        { id: entry['id'], url: entry['url'].to_s.strip, description: entry['description'].to_s.strip,
          verified: entry['verified'] == true }
      when 'social_media_accounts'
        provider = entry['provider'].to_s.strip
        url = entry['url'].to_s.strip
        { id: entry['id'], provider: provider, handle: Handle.from_url(provider, url), url: url,
          verified: entry['verified'] == true }
      when 'messengers'
        provider = entry['provider'].to_s.strip
        { id: entry['id'], provider: provider, contact: VutuvProfile.messenger_contact(provider, entry['contact'].to_s.strip) }
      when 'tags'
        { id: entry['id'], name: entry['name'].to_s.strip, slug: entry['slug'].to_s.strip, endorsements: entry['endorsements'],
          honor: entry['honor'] == true }
      when 'publications'
        { id: entry['id'], title: entry['title'].to_s.strip, url: entry['url'].to_s.strip,
          publisher: VutuvProfile.text_or_nil(entry['publisher']),
          published_year: year_of(entry['published']), published_month: month_of(entry['published']),
          description: VutuvProfile.station_description(entry['description']) }
      end
    end

    def year_of(value)
      value.to_s[/\A(\d{4})/, 1]&.to_i
    end

    def month_of(value)
      value.to_s[/\A\d{4}-(\d{2})/, 1]&.to_i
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
        social_media_accounts: configured_links('social_media_accounts') { |item, url| social_account(item, url) },
        messengers: configured_links('messengers') { |item, url| messenger(item, url) },
        tags: tags,
        publications: publications
      }
    end

    # Every managed section must have entries. An empty inventory means a
    # source went missing, not that the profile has nothing, and reading it as
    # empty would show every remote entry as one to clean up.
    def self.require_inventory!(inventory)
      empty = inventory.select { |_, value| value.respond_to?(:empty?) && value.empty? }.keys
      raise Error, "Keine Quelleinträge für #{empty.join(', ')}; kein Abgleich gegen einen leeren Bestand." unless empty.empty?

      inventory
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

    # One entry per station, by its pe-* attributes and its description file.
    # A timeframe holds years only; months are not invented, and a month on
    # vutuv is removed (owner decision, #185). The station's directory is its
    # stable identity: vutuv.yaml assigns it to a vutuv entry by vutuv_id, so
    # a corrected organization or start year patches that entry.
    def work_experiences
      assigned = station_assignments
      stations = Dir.glob(i18n.join('professional_experience/*/master.adoc').to_s).sort.map do |file|
        attrs = attributes(Pathname.new(file))
        company = attrs['pe-company'].to_s.strip
        role = attrs['pe-role'].to_s.strip
        raise Error, "#{relative(file)}: pe-company oder pe-role fehlt." if company.empty? || role.empty?

        station = File.basename(File.dirname(file))
        start_year, end_year = timeframe(attrs['pe-timeframe'].to_s, file)
        entry = { station: station, title: role, organization: company, start_year: start_year, start_month: nil,
                  end_year: end_year, end_month: nil, description: description(attrs, file) }
        assigned[station] ? entry.merge(vutuv_id: assigned[station]) : entry
      end
      unknown_assignments!(assigned, stations.map { |entry| entry[:station] }, 'work_experiences', 'Station(en)')

      stations
    end

    def station_assignments
      assignments('work_experiences', 'station', 'einer Station')
    end

    # A station without pe-description-file has no description (#192); a
    # named file that is missing or empty is an error, not an empty text.
    def description(attrs, file)
      name = attrs['pe-description-file'].to_s
      return nil if name.empty?

      path = i18n.join('professional_experience', name)
      raise Error, "#{relative(file)}: Beschreibung #{name} fehlt." unless path.file?

      text = VutuvProfile.station_description(path.read(encoding: 'UTF-8'))
      raise Error, "#{relative(file)}: Beschreibung #{name} ist leer." if text.nil?

      text
    end

    def timeframe(text, file)
      case text.strip
      when /\A(?:Seit|Since)\s+(\d{4})\z/i then [Regexp.last_match(1).to_i, nil]
      when /\A(\d{4})\s*[–-]\s*(\d{4})\z/ then [Regexp.last_match(1).to_i, Regexp.last_match(2).to_i]
      else raise Error, "#{relative(file)}: Zeitraum '#{text}' lässt sich nicht in Jahre abbilden."
      end
    end

    # An entry may name the vutuv entry it is (vutuv_id): an assignment the
    # owner confirmed, for a remote entry that only resembles the source.
    def configured_links(key)
      links = profile_links
      required = key == 'links' ? %w[attribute description] : %w[attribute provider]
      Array(@config[key]).map.with_index(1) do |item, position|
        unless item.is_a?(Hash) && required.all? { |field| item[field].is_a?(String) && !item[field].strip.empty? }
          raise Error, "vutuv.yaml: jeder Eintrag unter #{key} braucht #{required.join(' und ')} (Eintrag #{position})."
        end

        url = links[item['attribute']].to_s.strip
        raise Error, "profileLinks.adoc setzt #{item['attribute']} nicht." if url.empty?
        raise Error, "#{item['attribute']}: keine absolute http(s)-Adresse." unless Compare.absolute_url?(url)

        entry = yield item, url
        with_vutuv_id(entry, item, key, position)
      end
    end

    def social_account(item, url)
      provider = item.fetch('provider').to_s
      handle = Handle.from_url(provider, url)
      raise Error, "#{item['attribute']}: #{provider}-Adresse lässt sich nicht als Handle abbilden." unless handle

      { provider: provider, handle: handle, url: url }
    end

    def messenger(item, url)
      provider = item.fetch('provider').to_s
      contact = Handle.from_url(provider, url, bases: MESSENGER_BASES)
      contact = VutuvProfile.messenger_contact(provider, contact) if contact
      rule = MESSENGER_CONTACTS[provider]
      unless contact && rule && contact.match?(rule[:format])
        raise Error, "#{item['attribute']}: #{provider}-Adresse lässt sich nicht als Kontakt abbilden."
      end

      { provider: provider, contact: contact }
    end

    def profile_links
      @profile_links ||= attributes(@root.join('src-content/profile/includes/profileLinks.adoc'))
    end

    # The skills of the matrix that become tags (#186). vutuv holds at most
    # MAX_TAGS per profile, fewer than the matrix lists, so vutuv.yaml selects
    # them by their attribute (tags: [{skill:, name:}]); the name in the matrix
    # stays the only one maintained, and a selected skill may carry the name its
    # tag has on vutuv instead, for a compound such as "Java / Spring Boot".
    # A selected skill may also name the vutuv tag it is (vutuv_id), for a tag
    # vutuv linked to one of another name. Without a selection every skill is a
    # tag, as the read-only check has it.
    # A group is what a *_title attribute names; titles, badges and colours are
    # presentation. A skill outside every group, an excluded or unknown one,
    # two tags vutuv would link to the same global tag, or more than MAX_TAGS
    # fail rather than being guessed.
    def tags
      attrs = attributes(i18n.join('skills/skills_matrix.adoc'))
      groups = attrs.keys.filter_map { |name| name[/\Askill_(.+)_title\z/, 1] }.sort_by { |group| -group.length }
      excluded = Array(@config['excluded_skill_groups']).map(&:to_s)
      unknown = excluded - groups
      raise Error, "vutuv.yaml schließt Skill-Gruppe(n) #{unknown.join(', ')} aus, die die Matrix nicht hat." unless unknown.empty?

      skills = attrs.select { |name, _| name.start_with?('skill_') && !name.end_with?('_title', '_badge', '_badge_color') }
                    .sort_by { |name, _| name }
                    .filter_map do |name, value|
                      group = groups.find { |candidate| name.start_with?("skill_#{candidate}_") }
                      raise Error, "Skills-Matrix: #{name} gehört zu keiner Gruppe." unless group
                      next if excluded.include?(group) || value.to_s.strip.empty?

                      [name, value.to_s.strip]
                    end.to_h
      selected = @config.key?('tags') ? selected_tags(skills) : skills.map { |skill, name| { skill: skill, name: TagName.normalize(name) } }
      check_tags!(selected)
    end

    def selected_tags(skills)
      Array(@config['tags']).map.with_index(1) do |item, position|
        skill = item.is_a?(Hash) ? item['skill'].to_s : ''
        raise Error, "vutuv.yaml: Tag #{skill.empty? ? 'ohne skill' : skill} nennt keinen Skill der Matrix außerhalb der ausgeschlossenen Gruppen." unless skills.key?(skill)

        name = TagName.normalize(item['name'])
        name = TagName.normalize(skills.fetch(skill)) if name.empty?
        tag = { skill: skill, name: name }
        with_vutuv_id(tag, item, 'tags', position)
      end
    end

    # An assignment's vutuv_id has the form vutuv gives its ids; a message
    # names it by its key and position, never by the value (ADR-013).
    def with_vutuv_id(entry, item, key, position)
      return entry unless item.key?('vutuv_id')

      id = item['vutuv_id'].to_s
      raise Error, "vutuv.yaml: die vutuv_id hat nicht die Form von vutuv (#{key}, Eintrag #{position})." unless id.match?(ID_FORMAT)

      entry.merge(vutuv_id: id)
    end

    def check_tags!(tags)
      tags.each do |tag|
        problem = TagName.problem(tag[:name])
        raise Error, "vutuv.yaml: der Tag-Name von #{tag[:skill]} #{problem}; vutuv lehnt ihn ab." if problem
      end
      # Two names are one tag on vutuv when their keys are the same, or when
      # one's key is the slug the other's tag gets, as "cpp" for "C++".
      keys = tags.map { |tag| TagName.key(tag[:name]) }
      slugs = tags.map { |tag| TagName.key(TagName.slug(tag[:name])) }
      twice = keys.each_with_index.select do |key, index|
        keys.each_index.any? { |other| other != index && (keys[other] == key || slugs[other] == key) }
      end.map(&:first).uniq
      raise Error, "vutuv.yaml: mehrere Tags führen auf vutuv zum selben Tag (#{twice.join(', ')})." unless twice.empty?
      raise Error, "vutuv.yaml wählt #{tags.size} Tags; vutuv erlaubt höchstens #{MAX_TAGS}." if @config.key?('tags') && tags.size > MAX_TAGS

      tags
    end

    # The publications the CV selects (#187), with title, address, the
    # publisher or medium the CV names, year and month, and the article's
    # summary as description. Each is identified by its source, the article's
    # ID or the 'id' of an external contribution, and assigned to its vutuv
    # entry by vutuv_id (publications: [{source:, vutuv_id:}]). An assignment
    # of a source that left the selection is kept, and its entry stays on
    # vutuv: no other publication may take it over, so one that would is to
    # clarify (taken). An assignment that names no source at all, a source
    # assigned twice and an entry assigned to two sources are errors.
    def publications
      records, known = @publications ? [@publications.call(language), nil] : cv_publications
      assigned = publication_assignments
      # An external contribution without an id is still projected, matched by
      # its address only; it cannot be assigned until it has one. The CV, and
      # so the website, never depends on vutuv.
      entries = records.map do |record|
        source = record[:source].to_s.empty? ? nil : record[:source].to_s
        published = record[:published]
        entry = { source: source, title: record[:title].to_s, url: record[:url].to_s,
                  publisher: VutuvProfile.text_or_nil(record[:publisher]),
                  published_year: published&.year, published_month: published&.month,
                  description: VutuvProfile.station_description(record[:summary]) }
        source && assigned[source] ? entry.merge(vutuv_id: assigned[source]) : entry
      end
      unknown_assignments!(assigned, known || entries.filter_map { |entry| entry[:source] }, 'publications', 'Veröffentlichung(en)')

      inactive = assigned.except(*entries.filter_map { |entry| entry[:source] }).values
      entries.map { |entry| entry[:vutuv_id] || inactive.empty? ? entry : entry.merge(taken: inactive) }
    end

    def publication_assignments
      assignments('publications', 'source', 'einer Veröffentlichung')
    end

    # The assignments under key, as {name => vutuv_id}. One entry per source
    # and one source per entry: a second assignment would otherwise silently
    # win, and the wrong entry be patched. A vutuv_id has the form vutuv gives
    # its ids. The values are not checked yet, so a message names the
    # assignment by its key and position, never by a value (ADR-013).
    def assignments(key, field, what)
      pairs = Array(@config[key]).map.with_index(1) do |item, position|
        name = item.is_a?(Hash) ? item[field].to_s : ''
        id = item.is_a?(Hash) ? item['vutuv_id'].to_s : ''
        if name.empty? || !id.match?(ID_FORMAT)
          raise Error, "vutuv.yaml: jede Zuordnung #{what} braucht #{field} und eine vutuv_id in der Form von vutuv " \
                       "(#{key}, Zuordnung #{position})."
        end

        [name, id]
      end
      ['dieselbe Quelle', 'dieselbe vutuv-ID'].each_with_index do |same, index|
        twice = positions(pairs) { |pair| pair[index] }
        raise Error, "vutuv.yaml ordnet unter #{key} #{same} mehrfach zu (Zuordnungen #{twice.join(' und ')})." if twice
      end
      pairs.to_h
    end

    # The positions of the first value that occurs more than once, or nil.
    def positions(items)
      values = items.map { |item| yield item }
      twice = values.tally.find { |_, count| count > 1 }&.first
      twice && values.each_index.select { |index| values[index] == twice }.map(&:next)
    end

    def unknown_assignments!(assigned, known, key, what)
      unknown = assigned.keys.each_with_index.filter_map { |name, index| index + 1 unless known.include?(name) }
      return if unknown.empty?

      raise Error, "vutuv.yaml ordnet unbekannte #{what} zu (#{key}, Zuordnung #{unknown.join(', ')})."
    end

    # The selection the CV shows, from the same code (issue #154), and every
    # source an entry of it can be known by.
    def cv_publications
      original = $PROGRAM_NAME
      $PROGRAM_NAME = 'vutuv-profile' # keeps the validator's command line entry from running
      load @root.join('scripts/validate-profile-metamodel.rb').to_s unless defined?(ProfileArtifactValidator)
      validator = ProfileArtifactValidator.new(root: @root, profile_dir: @root.join('src-content/profile'))
      artifacts = validator.scan_artifacts
      [validator.cv_publication_records(artifacts, language: language), validator.cv_publication_sources(artifacts)]
    ensure
      $PROGRAM_NAME = original
    end

    def relative(path) = Pathname.new(path).relative_path_from(@root).to_s
  end

  # --- network handles --------------------------------------------------------

  module Handle
    module_function

    # The handle an address stands for, or nil when the provider is not known
    # or the address is not the base plus one plain segment. Scheme and host
    # are compared without case, a trailing slash is the same profile.
    def from_url(provider, url, bases: HANDLE_BASES)
      base = bases[provider]
      return nil unless base && Compare.absolute_url?(url)

      key = Compare.url_key(url)
      prefix = Compare.url_key(base)
      return nil unless key.start_with?(prefix)

      rest = key.delete_prefix(prefix).chomp('/')
      rest.match?(%r{\A[^/?#]+\z}) ? rest : nil
    end
  end

  # --- comparing --------------------------------------------------------------

  # candidates: the ids of the remote entries an ambiguous entry could be.
  Row = Struct.new(:status, :local, :remote, :note, :candidates, keyword_init: true)

  # Compares by meaning, not by raw JSON, and separates proven identity from a
  # likeness. A key returns :same when the identity is proven (the same address
  # up to the case of scheme and host, a default port and an empty path, the
  # same provider, the same tag name up to case, a station that already is the
  # source station in every field), :candidate when it is only likely (http
  # against https, a trailing slash below the root, the same organization or
  # one name inside the other), and nil otherwise. Only a
  # proven identity is reported as a match or a change; a likeness asks to be
  # clarified. A station the owner assigned by vutuv_id is that entry (#185).
  module Compare
    LEGAL_FORMS = %w[gmbh ag se kg co inc ltd mbh].freeze
    STATION_FIELDS = %i[title organization start_year start_month end_year end_month description].freeze
    PUBLICATION_FIELDS = %i[title url publisher published_year published_month description].freeze

    module_function

    def all(local, remote)
      {
        headline: headline(local[:headline], remote[:headline]),
        work_experiences: entries(local[:work_experiences], remote[:work_experiences],
                                  key: method(:station_identity),
                                  fields: STATION_FIELDS),
        links: entries(local[:links], remote[:links], key: method(:url_identity),
                                                      fields: %i[url description], equal: method(:same_link_field?)),
        social_media_accounts: entries(local[:social_media_accounts], remote[:social_media_accounts],
                                       key: ->(l, r) { account_identity(l, r, :handle) },
                                       fields: %i[provider handle]),
        messengers: entries(local[:messengers], remote[:messengers],
                            key: ->(l, r) { account_identity(l, r, :contact) },
                            fields: %i[provider contact]),
        tags: entries(local[:tags], remote[:tags], key: method(:tag_identity), fields: []),
        publications: entries(local[:publications], remote[:publications], key: method(:publication_identity),
                                                                         fields: PUBLICATION_FIELDS, equal: method(:same_link_field?))
      }
    end

    def headline(local, remote)
      [Row.new(status: local == remote ? :match : :changed, local: { headline: local }, remote: { headline: remote })]
    end

    # Each local entry is matched with the remote entries its key accepts.
    # One proven entry is a match or a change; one likely entry is a candidate
    # to clarify; none is new; several are ambiguous, as is a remote entry that
    # more than one local entry claims. Remote entries no one claims are
    # reported as remote-only and left alone.
    def entries(local, remote, key:, fields:, equal: ->(_field, a, b) { a == b })
      ids = remote.map { |other| other[:id] }
      local.each do |item|
        next unless item[:vutuv_id] && !ids.include?(item[:vutuv_id])

        name = item[:station] || item[:source] || item[:skill] || item[:url]
        raise Error, "Die Zuordnung von #{name} per vutuv_id nennt keinen Eintrag auf vutuv; die Zuordnung ist veraltet."
      end
      # A confirmed assignment is the identity; only an entry without one is matched by its key.
      assigned = ->(item, other) { item[:vutuv_id] ? (item[:vutuv_id] == other[:id] ? :same : nil) : key.call(item, other) }
      found_with = local.map { |item| remote.filter_map { |other| (kind = assigned.call(item, other)) && [other, kind] } }
      # A proven entry outranks the ones that only resemble it; those are then
      # not claimed and stay untouched.
      found_with = found_with.map { |found| found.any? { |_, kind| kind == :same } ? found.select { |_, kind| kind == :same } : found }
      candidates = found_with.map { |found| found.map(&:first) }
      claims = Hash.new(0)
      candidates.each { |found| found.each { |other| claims[other[:id]] += 1 } }

      rows = local.zip(found_with).map do |item, found|
        if found.empty?
          Row.new(status: :new, local: item)
        elsif found.size > 1 || claims[found.first.first[:id]] > 1
          ids = found.map { |other, _| other[:id] }
          Row.new(status: :ambiguous, local: item, note: "Kandidaten: #{ids.join(', ')}", candidates: ids)
        else
          other, kind = found.first
          differing = fields.reject { |field| equal.call(field, item[field], other[field]) }
          note = differing.empty? ? nil : "abweichend: #{differing.join(', ')}"
          if kind == :candidate
            Row.new(status: :candidate, local: item, remote: other, note: ['nur ähnlich, nicht belegt', note].compact.join('; '))
          else
            Row.new(status: differing.empty? ? :match : :changed, local: item, remote: other, note: note)
          end
        end
      end
      claimed = candidates.flatten.map { |other| other[:id] }
      rows + remote.reject { |other| claimed.include?(other[:id]) }.map { |other| Row.new(status: :remote_only, remote: other) }
    end

    # A network account or a messenger is the provider and its value: vutuv
    # holds several per provider. Proven: the same provider and the same
    # handle or contact. The same provider with another value is only a
    # candidate; it is assigned by vutuv_id, never overwritten on a guess.
    def account_identity(local, remote, value)
      return nil unless local[:provider].casecmp?(remote[:provider])

      local[value] && local[value] == remote[value] ? :same : :candidate
    end

    # Without an assignment by vutuv_id, organization and start year prove
    # nothing: both are what the sources correct (#185). Proven is therefore
    # only an entry that already is the station, every compared field the same,
    # which a second run finds. Likely is the same organization name, or one
    # name's words inside the other's, legal forms aside, whatever role and
    # years: it is to clarify and assigned by vutuv_id, never patched or
    # created on a guess.
    def station_identity(local, remote)
      return :same if STATION_FIELDS.all? { |field| local[field] == remote[field] }

      ours = organization_tokens(local[:organization])
      theirs = organization_tokens(remote[:organization])
      return nil if ours.empty? || theirs.empty?

      ours.subset?(theirs) || theirs.subset?(ours) ? :candidate : nil
    end

    # A tag is the global tag vutuv links a name to: Tag.find_by_value
    # (e85a67d) looks the name's match key up in the name and in the slug of
    # every global tag (TagName.key), so "cpp" is the tag "C++" with the slug
    # cpp. The same key in either is the same tag, which is also why vutuv
    # shows the global tag's name, not the one sent; a name matching one tag
    # by its name and another by its slug is ambiguous. The same letters with
    # the separators left out, such as "Docsascode" against "Docs as Code", is
    # only likely. An alias vutuv resolves to another tag is not in the
    # profile's data; it is assigned by vutuv_id.
    def tag_identity(local, remote)
      ours = TagName.key(local[:name])
      theirs = [remote[:name], remote[:slug]].filter_map { |value| TagName.key(value) }
      return nil if ours.nil? || theirs.empty?
      return :same if theirs.include?(ours)

      theirs.any? { |key| key.delete('-') == ours.delete('-') } ? :candidate : nil
    end

    def organization_name(name)
      name.to_s.downcase.split.join(' ')
    end

    def organization_tokens(name)
      name.downcase.scan(/[[:alnum:]]+/).reject { |token| LEGAL_FORMS.include?(token) }.to_set
    end

    # Proven: the same address once scheme and host are lower case, a default
    # port is dropped and an empty path is the root; userinfo, path, query and
    # fragment are kept as they are. Likely: the same apart from http against
    # https or a trailing slash below the root, which a server may treat as
    # another resource.
    def url_identity(local, remote)
      ours = url_key(local[:url])
      theirs = url_key(remote[:url])
      return nil if ours.nil? || theirs.nil?
      return :same if ours == theirs

      loose(ours) == loose(theirs) ? :candidate : nil
    end

    def url_key(url)
      return nil unless absolute_url?(url)

      uri = URI.parse(url.strip)
      port = uri.port == uri.default_port ? '' : ":#{uri.port}"
      userinfo = uri.userinfo ? "#{uri.userinfo}@" : ''
      path = uri.path.to_s.empty? ? '/' : uri.path
      "#{uri.scheme.downcase}://#{userinfo}#{uri.host.downcase}#{port}#{path}" \
        "#{uri.query ? "?#{uri.query}" : ''}#{uri.fragment ? "##{uri.fragment}" : ''}"
    end

    # The likeness behind a candidate: scheme and a trailing slash of the path
    # set aside, everything else still exact.
    def loose(key)
      rest = key.sub(%r{\Ahttps?://}, '')
      authority, tail = rest.split('/', 2)
      path, suffix = "/#{tail}".match(/\A([^?#]*)(.*)\z/m).captures
      "#{authority}#{path.length > 1 ? path.chomp('/') : path}#{suffix}"
    end

    def absolute_url?(url)
      return false unless url.is_a?(String) && !url.strip.empty?

      uri = URI.parse(url.strip)
      %w[http https].include?(uri.scheme&.downcase) && !uri.host.to_s.empty?
    rescue URI::InvalidURIError
      false
    end

    # A publication without an assignment is proven by its address alone, as a
    # link is; a changed address proves no new entry, so the same title under
    # another address (case and surrounding space aside, as vutuv's own
    # Publication.dedup_key has it) is only likely, and so is an address that
    # only resembles it. Either is to clarify and assigned by vutuv_id (#187).
    # An entry assigned to a source that left the selection is taken: matched
    # by another publication it is only a candidate, never patched.
    def publication_identity(local, remote)
      title = ->(entry) { entry[:title].to_s.strip.downcase }
      found = url_identity(local, remote) ||
              (!title.call(local).empty? && title.call(local) == title.call(remote) ? :candidate : nil)
      found && Array(local[:taken]).include?(remote[:id]) ? :candidate : found
    end

    def same_link_field?(field, ours, theirs)
      return url_key(ours) == url_key(theirs) && !url_key(ours).nil? if field == :url

      ours == theirs
    end
  end

  # --- report and privacy -----------------------------------------------------

  module Report
    TITLES = {
      headline: 'Headline', work_experiences: 'Berufsstationen', links: 'Links',
      social_media_accounts: 'Netzwerkprofile', messengers: 'Messenger', tags: 'Skills (Tags)', publications: 'Veröffentlichungen'
    }.freeze

    module_function

    def render(account, comparison)
      lines = ["# vutuv-Abgleich: #{account}", '',
               'Erzeugt von `./gradlew checkVutuvProfile`. Nur gelesen, nichts geschrieben.',
               'Verglichen werden die verwalteten Felder (`src-content/socialnetwork/vutuv.yaml`) mit den öffentlichen deutschen Quellen.',
               'Biografien und angehefteter Beitrag sind nicht Teil davon; sie laufen über `generateSocialNetworkProfiles`.',
               'Berufsstationen mit Rolle, Organisation, Jahren und Beschreibung; ein Monat auf vutuv ist eine Abweichung (#185).',
               'Veröffentlichungen mit Titel, Adresse, Verlag, Jahr, Monat und Beschreibung, je Quelle per vutuv_id zuzuordnen (#187).',
               'Ein Kandidat ist nur ähnlich und wird erst nach Klärung zugeordnet.']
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

    # A station reads as role, organization and period; its description is
    # too long for one line and shows only as a differing field.
    def summary(entry)
      entry = station_summary(entry) if entry.key?(:start_year)
      entry = tag_summary(entry) if entry.key?(:endorsements)
      entry = publication_summary(entry) if entry.key?(:published_year)
      entry.reject { |key, _| %i[id vutuv_id verified taken].include?(key) }.values.compact.map(&:to_s).reject(&:empty?).join(' | ')
            .then { |text| text.empty? ? '(leer)' : text }
            .then { |text| entry[:id] ? "#{text} [#{entry[:id]}]" : text }
    end
  end

  module Report
    module_function

    # A tag on vutuv reads with its endorsements, the reason it is not deleted
    # lightly, and an honor tag says so.
    def tag_summary(entry)
      { id: entry[:id], name: entry[:name], endorsements: "#{entry[:endorsements]} Endorsement(s)",
        honor: entry[:honor] ? 'Honor-Tag' : nil }
    end

    # A publication reads with its date and, in the sources, the source it is
    # assigned by; the description is too long for a line and shows as a
    # difference only.
    def publication_summary(entry)
      published = entry[:published_month] ? format('%<y>d-%<m>02d', y: entry[:published_year], m: entry[:published_month]) : entry[:published_year]
      { id: entry[:id], title: entry[:title], publisher: entry[:publisher], published: published, url: entry[:url],
        source: entry[:source] && "Quelle #{entry[:source]}" }
    end

    def station_summary(entry)
      date = ->(year, month) { year && month ? format('%<y>d-%<m>02d', y: year, m: month) : year }
      { id: entry[:id], title: entry[:title], organization: entry[:organization],
        start: date.call(entry[:start_year], entry[:start_month]), end: date.call(entry[:end_year], entry[:end_month]) }
    end
  end

  # Asks the privacy gate (ADR-013) about the report before it is written. A
  # missing configuration is not a reason to skip: the report holds data read
  # from outside the repository.
  module Privacy
    module_function

    def check!(text, env, what: 'Der Bericht', consequence: 'kein Bericht geschrieben')
      values, missing = PrivateContactData.load_values(env)
      unless missing.empty?
        raise Error, "Privacy-Konfiguration ohne #{missing.join(', ')}-Wert (PRIVACY_CHECK_VALUES oder CONTACT_* in .env); #{consequence}."
      end

      haystack = PrivateContactData::Haystack.new(text)
      found = values.select { |value| value.found_in?(haystack) }.map(&:label).uniq
      raise Error, "#{what} enthielte einen privaten Wert (#{found.join(', ')}); #{consequence}." unless found.empty?
    rescue PrivateContactData::ConfigError => e
      raise Error, "Privacy-Konfiguration unbrauchbar: #{e.message}"
    end

    # A message as it may be shown: one that would hold a private value names
    # only its category. Fail-closed: without a complete, usable privacy
    # configuration the message cannot be checked, so the diagnosis of the
    # gate is shown instead, which names categories and lines, never a value.
    def safe_message(message, env)
      check!(message, env, what: 'Die Fehlermeldung', consequence: 'ihr Text wird nicht ausgegeben')
      message
    rescue Error => e
      e.message
    end

    # The same error, its message made safe to show.
    def safe_error(error, env)
      message = safe_message(error.message, env)
      message == error.message ? error : error.exception(message)
    end
  end

  # --- token ------------------------------------------------------------------

  module Token
    module_function

    # From VUTUV_TOKEN, otherwise from the macOS keychain. Never an argument.
    # The write token (profile:write) is a token of its own, VUTUV_WRITE_TOKEN
    # or the keychain item <keychain_service>-write, asked for only by a run
    # that writes. sync_run drops the variable a run does not use from its
    # environment before anything else sees it.
    def fetch(env, config, write: false)
      variable = write ? 'VUTUV_WRITE_TOKEN' : 'VUTUV_TOKEN'
      token = env[variable].to_s.strip
      return token unless token.empty?

      service = config['keychain_service'].to_s
      service = "#{service}-write" if write && !service.empty?
      unless service.empty?
        out, status = Open3.capture2('security', 'find-generic-password', '-s', service, '-a', config.fetch('account'), '-w',
                                     err: File::NULL)
        return out.strip if status.success? && !out.strip.empty?
      end
      raise Error, "Kein #{write ? 'Schreib-Token' : 'Token'}: #{variable} setzen (Umgebung oder .env) oder im Schlüsselbund ablegen " \
                   "(security add-generic-password -s #{service} -a #{config['account']} -w)."
    rescue Errno::ENOENT
      raise Error, "Kein #{write ? 'Schreib-Token' : 'Token'}: #{variable} setzen (Umgebung oder .env)."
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

  # The whole command line run. The report of an earlier run is removed first,
  # so a run that fails at any step, the configuration and the token included,
  # leaves no stale comparison to act on.
  def self.run(root:, config_path:, report:, env:)
    report = Pathname.new(report)
    report.delete if report.file?
    config = load_config(config_path)
    client = ReadOnlyClient.production(api_base: config.fetch('api_base')) { Token.fetch(env, config) }
    check(root: root, config: config, client: client, report: report, env: env)
  end

  # Reads, compares and writes the report. The report is written only when
  # every read succeeded and the privacy gate passed; a failure removes the
  # report of an earlier run, so no stale comparison is left to act on.
  def self.check(root:, config:, client:, report:, env:, publications: nil)
    report = Pathname.new(report)
    report.delete if report.file?
    local = Sources.require_inventory!(Sources.new(root: root, config: config, publications: publications).read)
    remote = Remote.new(client, config.fetch('account')).read
    text = Report.render(config.fetch('account'), Compare.all(local, remote))
    Privacy.check!(text, env)
    report.dirname.mkpath
    report.write(text, encoding: 'UTF-8')
    text
  rescue Error => e
    report.delete if report.file?
    raise Privacy.safe_error(e, env)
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

  env = nil
  begin
    abort('Usage: vutuv-profile.rb check [--report FILE]') unless command == 'check'
    env = PrivateContactData.env_with_file(ENV, options[:env_file])
    VutuvProfile.run(root: options[:root], config_path: options[:config], report: options[:report], env: env)
    puts "vutuv-Abgleich geschrieben: #{options[:report]} (nur gelesen, nichts geschrieben)"
  rescue VutuvProfile::Error => e
    warn "vutuv-Abgleich abgebrochen: #{VutuvProfile::Privacy.safe_message(e.message, env || ENV)}"
    exit 1
  rescue StandardError => e
    # A failure no check of this run foresaw: its text is not checked, so only its class is shown.
    warn "vutuv-Abgleich abgebrochen: unerwarteter Fehler (#{e.class}); sein Text wird nicht ausgegeben."
    exit 1
  end
end
