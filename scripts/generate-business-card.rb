#!/usr/bin/env ruby
# frozen_string_literal: true

# Generates a compact digital business card from the owner's own CardDAV
# contact card (issue #172): a vCard and a QR code that contains that vCard
# itself, so the card can be passed on and imported without a network.
#
# The contact card stays where it is maintained (Murena Contacts, a Nextcloud
# CardDAV server). Nothing is written back, and there is no second copy to
# maintain: the card is read, reduced to an explicit allowlist of properties,
# and written to build/business-card/, a local output that no site target, CI
# artifact or deployment reads.
#
# Some properties are never taken over, whatever the allowlist says: photo,
# birthday, birthplace, anniversary, notes, geo position, keys, the Federated
# Cloud ID, and any address not typed as work or typed as home. An e-mail
# address or phone number typed as home is taken over only by a card marked
# `audience: private` whose rule names the type home. An allowlist that breaks
# this is a configuration error; a rule without type never picks a home value.
#
# One configuration may hold several cards (`cards:`), each written as
# business-card-<name>.vcf and business-card-<name>-qr.png.
#
#   ruby scripts/generate-business-card.rb --config FILE --output-dir DIR
#
# The QR code is written and read back with scripts/BinaryArtifacts.java, run
# with BINARY_ARTIFACT_CLASSPATH and PRIVACY_CHECK_JAVA, which Gradle passes.
#
# The configuration lives outside the repository (see
# templates/business-card/business-card.example.yaml). The password is read
# from the macOS keychain or an environment variable named in it, never from
# the file and never from an argument. Nothing printed contains a contact
# value, the user name or the password.

require 'base64'
require 'fileutils'
require 'net/http'
require 'open3'
require 'optparse'
require 'rexml/document'
require 'uri'
require 'yaml'

module BusinessCard
  class Error < StandardError; end

  # Never taken over (#172). An address is only allowed with TYPE=work.
  DENIED = %w[PHOTO LOGO SOUND BDAY BIRTHPLACE ANNIVERSARY NOTE GEO KEY CLOUD X-NEXTCLOUD-CLOUD-ID
              X-ABDATE X-ANNIVERSARY RELATED].freeze
  # The private e-mail address and phone number (ADR-013): with TYPE=home only on
  # a private card, and only through a rule that names the type.
  HOME_TYPED = %w[EMAIL TEL].freeze
  CARD_NAME = /\A[a-z0-9][a-z0-9-]*\z/

  def self.home?(property)
    HOME_TYPED.include?(property.name) && property.types.include?('home')
  end

  # TYPE selects a value; it does not prove what the value is. An address typed
  # both home and work is still a home address.
  def self.never?(property)
    DENIED.include?(property.name) ||
      (property.name == 'ADR' && (!property.types.include?('work') || property.types.include?('home')))
  end

  # --- vCard -----------------------------------------------------------------

  Property = Struct.new(:group, :name, :params, :value, :raw) do
    def types
      params.select { |key, _| key == 'TYPE' }.flat_map { |_, value| value.delete('"').split(',') }.map(&:downcase) +
        params.select { |key, value| value.nil? && key }.map { |key, _| key.downcase }
    end
  end

  module VCard
    module_function

    # Unfolds and splits a vCard into properties. Only the first card counts;
    # a resource holding more than one is refused by the caller.
    def parse(text)
      lines = text.to_s.gsub("\r\n", "\n").gsub(/\n[ \t]/, '').split("\n").reject(&:empty?)
      raise Error, 'the contact card is no vCard' unless lines.first&.casecmp?('BEGIN:VCARD') && lines.last&.casecmp?('END:VCARD')
      raise Error, 'the resource holds more than one vCard' if lines.count { |line| line.casecmp?('BEGIN:VCARD') } > 1

      lines[1..-2].map { |line| parse_line(line) }
    end

    def parse_line(line)
      head, value = split_unquoted(line, ':')
      raise Error, 'the contact card has a line without a value' if value.nil?

      name, *param_parts = split_params(head)
      group, name = name.include?('.') ? name.split('.', 2) : [nil, name]
      params = param_parts.map do |part|
        key, param_value = part.split('=', 2)
        # The value is kept as written, quotes included, so a quoted value
        # holding : ; or , is written back intact.
        [key.upcase, param_value]
      end
      Property.new(group, name.upcase, params, value, line)
    end

    def split_unquoted(line, separator)
      quoted = false
      line.each_char.with_index do |char, index|
        quoted = !quoted if char == '"'
        return [line[0...index], line[(index + 1)..]] if char == separator && !quoted
      end
      [line, nil]
    end

    def split_params(head)
      parts = []
      rest = head
      loop do
        part, rest = split_unquoted(rest, ';')
        parts << part
        break if rest.nil?
      end
      parts
    end

    # Writes a card in the source's version, with CRLF and lines folded at 75
    # octets as RFC 6350 and RFC 2426 require.
    def render(version, properties)
      lines = ['BEGIN:VCARD', "VERSION:#{version}"] + properties.map { |property| line_for(property) } + ['END:VCARD']
      lines.map { |line| fold(line) }.join("\r\n") + "\r\n"
    end

    def line_for(property)
      params = property.params.map { |key, value| value.nil? ? key : "#{key}=#{value}" }
      [property.name, *params].join(';') + ":#{property.value}"
    end

    def fold(line)
      return line if line.bytesize <= 75

      chunks = []
      current = +''
      line.each_char do |char|
        if current.bytesize + char.bytesize > (chunks.empty? ? 75 : 74)
          chunks << current
          current = +''
        end
        current << char
      end
      chunks << current
      chunks.join("\r\n ")
    end
  end

  # --- selection -------------------------------------------------------------

  Rule = Struct.new(:property, :types, :index)

  # The rules of one card. Only a card with `audience: private` may name a home
  # e-mail address or phone number.
  def self.rules_from(config)
    private_card = config['audience'].to_s == 'private'
    unless config['audience'].nil? || %w[private business].include?(config['audience'].to_s)
      raise Error, "audience must be private or business, not #{config['audience'].inspect}"
    end
    fields = config['fields']
    raise Error, 'the configuration lists no fields' unless fields.is_a?(Array) && !fields.empty?

    fields.each_with_index.map do |field, position|
      field = { 'property' => field } if field.is_a?(String)
      raise Error, "field #{position + 1} of the configuration names no property" unless field.is_a?(Hash) && field['property']

      property = field['property'].to_s.upcase
      if DENIED.include?(property)
        raise Error, "field #{position + 1} names #{property}, which a business card never carries"
      end
      address_types = Array(field['type']).map(&:to_s).map(&:downcase)
      if property == 'ADR' && (!address_types.include?('work') || address_types.include?('home'))
        raise Error, "field #{position + 1} names ADR without type work or with type home; a private address is never taken over"
      end

      types = Array(field['type']).map { |type| type.to_s.downcase }
      if HOME_TYPED.include?(property) && types.include?('home') && !private_card
        raise Error, "field #{position + 1} names #{property} with type home; only a card with audience: private carries it"
      end
      index = field['index']
      unless index.nil? || (index.is_a?(Integer) && index >= 1)
        raise Error, "field #{position + 1} has index #{index.inspect}; the index counts from 1"
      end

      Rule.new(property, types, index)
    end
  end

  # The cards of a configuration, by name: `cards:` with one entry per card, or a
  # single card from top-level `fields`, written as business-card.vcf.
  def self.cards_from(config)
    cards = config['cards']
    raise Error, 'the configuration has both cards and top-level fields; keep one' if cards && config['fields']
    return { nil => rules_from(config) } unless cards
    raise Error, 'cards must map a card name to its fields' unless cards.is_a?(Hash) && !cards.empty?

    cards.to_h do |name, card|
      raise Error, "card name #{name.inspect} must be lower case letters, digits and hyphens" unless name.to_s.match?(CARD_NAME)
      raise Error, "card #{name} lists no fields" unless card.is_a?(Hash)

      begin
        [name.to_s, rules_from(card)]
      rescue Error => e
        raise Error, "card #{name}: #{e.message}"
      end
    end
  end

  # The properties the allowlist selects, in its order. A rule with types takes
  # every value carrying all of them, a rule with an index only that one of
  # the matching values (1-based).
  def self.select(properties, rules)
    selected = rules.flat_map do |rule|
      matches = properties.select do |property|
        property.name == rule.property && (rule.types - property.types).empty? && !never?(property) &&
          (!home?(property) || rule.types.include?('home'))
      end
      matches = [matches[rule.index - 1]].compact if rule.index
      matches
    end.uniq

    selected.each { |property| raise Error, "#{property.name} must not be taken over" if never?(property) }
    %w[FN N].each do |required|
      raise Error, "the selection has no #{required}, which every vCard needs" unless selected.any? { |property| property.name == required }
    end
    # The group prefix (item1.EMAIL) is dropped: it ties a property to labels
    # such as item1.X-ABLabel, which the allowlist does not carry along.
    selected.map { |property| Property.new(nil, property.name, property.params, property.value, nil) }
  end

  def self.compact_card(source_text, rules)
    properties = VCard.parse(source_text)
    version = properties.find { |property| property.name == 'VERSION' }&.value || '3.0'
    VCard.render(version, select(properties.reject { |property| property.name == 'VERSION' }, rules))
  end

  # --- CardDAV ---------------------------------------------------------------

  # Reads the configured card. The transport is injectable for tests; the real
  # one is Net::HTTP over HTTPS with basic authentication.
  class CardDav
    REPORT_BODY = <<~XML
      <?xml version="1.0" encoding="utf-8"?>
      <card:addressbook-query xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">
        <d:prop><card:address-data/></d:prop>
        <card:filter>
          <card:prop-filter name="UID">
            <card:text-match collation="i;octet" match-type="equals">%<uid>s</card:text-match>
          </card:prop-filter>
        </card:filter>
      </card:addressbook-query>
    XML

    Response = Struct.new(:code, :body)

    def initialize(config, password:, transport: nil)
      @config = config
      @password = password
      @transport = transport || method(:http)
    end

    def fetch
      if @config['resource']
        response = request('GET', https_uri(@config['resource']))
        check(response, 'reading the contact card')
        response.body
      elsif @config['addressbook'] && @config['uid']
        body = format(REPORT_BODY, uid: @config['uid'].to_s.encode(xml: :text))
        response = request('REPORT', https_uri(@config['addressbook']), body)
        check(response, 'searching the address book')
        card = card_from_multistatus(response.body)
        uids = VCard.parse(card).select { |property| property.name == 'UID' }.map(&:value)
        raise Error, 'the address book returned a card whose UID is not the configured one' unless uids == [@config['uid'].to_s]

        card
      else
        raise Error, 'the configuration names neither carddav.resource nor carddav.addressbook with carddav.uid'
      end
    end

    private

    def https_uri(url)
      uri = URI(url.to_s)
      raise Error, 'the CardDAV address must use HTTPS' unless uri.is_a?(URI::HTTPS)

      uri
    rescue URI::InvalidURIError
      raise Error, 'the CardDAV address is no valid URL'
    end

    def request(method, uri, body = nil)
      @transport.call(method, uri, body, @config['username'].to_s, @password)
    end

    def check(response, what)
      return if response.code.to_i.between?(200, 299)

      reason = case response.code.to_i
               when 401, 403 then 'the server refused the credentials (check the app password)'
               when 404 then 'the server has no such resource'
               else "the server answered #{response.code}"
               end
      raise Error, "#{what} failed: #{reason}"
    end

    def card_from_multistatus(xml)
      document = REXML::Document.new(xml)
      cards = REXML::XPath.match(document, '//*[local-name()="address-data"]').map(&:text).compact
      raise Error, 'the address book has no card with the configured UID' if cards.empty?
      raise Error, "the address book has #{cards.size} cards with the configured UID" if cards.size > 1

      cards.first
    rescue REXML::ParseException
      raise Error, 'the address book answered with something that is no CardDAV response'
    end

    def http(method, uri, body, username, password)
      request = Net::HTTPGenericRequest.new(method, !body.nil?, true, uri.request_uri,
                                            body ? { 'Content-Type' => 'application/xml; charset=utf-8', 'Depth' => '1' } : {})
      request.body = body if body
      request.basic_auth(username, password)
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 30) do |connection|
        connection.request(request)
      end
      Response.new(response.code, response.body.to_s.dup.force_encoding('UTF-8'))
    rescue SocketError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError => e
      raise Error, "the CardDAV server could not be reached (#{e.class.name.split('::').last})"
    end
  end

  # The lookup of the app password, printed by security to its standard output.
  def self.keychain_command(source)
    command = ['security', 'find-generic-password', '-s', source['keychain_service'].to_s]
    command += ['-a', source['keychain_account'].to_s] if source['keychain_account']
    command + ['-w']
  end

  def self.password(config, env)
    source = config['password']
    raise Error, 'the configuration names no password source (carddav.password)' unless source.is_a?(Hash)

    if source['keychain_service']
      out, status = Open3.capture2(*keychain_command(source), err: File::NULL)
      raise Error, 'the keychain has no password for the configured service' unless status.success? && !out.strip.empty?

      out.strip
    elsif source['env']
      value = env[source['env'].to_s].to_s
      raise Error, "the environment variable #{source['env']} is not set" if value.empty?

      value
    else
      raise Error, 'carddav.password names neither keychain_service nor env'
    end
  end

  # --- output ----------------------------------------------------------------

  def self.qr_command(classpath, java)
    [java, '-Djava.awt.headless=true', '-cp', classpath, File.expand_path('BinaryArtifacts.java', __dir__)]
  end

  # Writes the vCard and its QR code, then decodes the code and compares it with
  # the card, so an unusable or truncated code is an error here and not a
  # surprise on the other phone.
  def self.output_paths(output_dir, name = nil)
    base = name ? "business-card-#{name}" : 'business-card'
    [File.join(output_dir, "#{base}.vcf"), File.join(output_dir, "#{base}-qr.png")]
  end

  def self.write(card, output_dir, qr_command:, name: nil)
    FileUtils.mkdir_p(output_dir)
    vcard_path, qr_path = output_paths(output_dir, name)
    [vcard_path, qr_path].each { |file| FileUtils.rm_f(file) }

    _out, err, status = Open3.capture3(*qr_command, 'encode-qr', qr_path, stdin_data: card)
    unless status.success?
      FileUtils.rm_f(qr_path)
      message = err.lines.find { |line| line.start_with?('encode-qr:') }&.sub('encode-qr: ', '')&.strip
      raise Error, "the QR code could not be written: #{message || "exit #{status.exitstatus}"}. " \
                   'Select fewer fields in the configuration.'
    end

    out, status = Open3.capture2(*qr_command, 'decode-qr', qr_path, err: File::NULL)
    decoded = out.lines.map { |line| line.chomp.split("\t", 3) }.find { |_index, scope, _content| scope == 'qr' }
    unless status.success? && decoded && Base64.decode64(decoded[2].to_s).force_encoding('UTF-8') == card
      FileUtils.rm_f(qr_path)
      raise Error, 'the QR code does not decode to the vCard it was written from'
    end

    File.write(vcard_path, card)
    [vcard_path, qr_path]
  end

  # Every card of the configuration from one contact card. All cards are reduced
  # before anything is written, earlier outputs are removed first, and a failing
  # card leaves no output behind, so the directory never mixes old and new cards.
  def self.clear_outputs(output_dir)
    FileUtils.rm_f(Dir.glob(File.join(output_dir, 'business-card*.{vcf,png}')))
  end

  # The source is the vCard text or a callable that fetches it, so a failing
  # fetch also leaves no earlier card behind.
  def self.generate(source, config, output_dir, qr_command:)
    clear_outputs(output_dir)
    source_text = source.respond_to?(:call) ? source.call : source
    cards = cards_from(config).to_h do |name, rules|
      [name, compact_card(source_text, rules)]
    rescue Error => e
      raise Error, name ? "card #{name}: #{e.message}" : e.message
    end
    cards.to_h do |name, card|
      [name, { card: card, paths: write(card, output_dir, qr_command: qr_command, name: name) }]
    rescue Error => e
      clear_outputs(output_dir)
      raise Error, name ? "card #{name}: #{e.message}" : e.message
    end
  end
end

if $PROGRAM_NAME == __FILE__
  options = {}
  OptionParser.new do |opts|
    opts.on('--config FILE') { |value| options[:config] = value }
    opts.on('--output-dir DIR') { |value| options[:output_dir] = value }
  end.parse!

  begin
    raise BusinessCard::Error, '--config and --output-dir are required' unless options.values_at(:config, :output_dir).all?

    # Whatever fails below, no card of an earlier run is left to be passed on.
    BusinessCard.clear_outputs(options[:output_dir])
    classpath = ENV['BINARY_ARTIFACT_CLASSPATH'].to_s
    raise BusinessCard::Error, 'BINARY_ARTIFACT_CLASSPATH is not set; run ./gradlew generateBusinessCard' if classpath.empty?
    unless File.file?(options[:config])
      raise BusinessCard::Error, "no configuration at #{options[:config]}; start from templates/business-card/business-card.example.yaml"
    end

    config = begin
      YAML.safe_load(File.read(options[:config])) || {}
    rescue Psych::Exception
      raise BusinessCard::Error, 'the configuration is no valid YAML'
    end
    BusinessCard.cards_from(config)
    carddav = config['carddav'] or raise BusinessCard::Error, 'the configuration has no carddav section'
    source = -> { BusinessCard::CardDav.new(carddav, password: BusinessCard.password(carddav, ENV)).fetch }
    generated = BusinessCard.generate(source, config, options[:output_dir],
                                      qr_command: BusinessCard.qr_command(classpath, ENV['PRIVACY_CHECK_JAVA'] || 'java'))
    generated.each do |name, result|
      card = result[:card]
      names = BusinessCard::VCard.parse(card).map(&:name).reject { |property| property == 'VERSION' }
      puts "#{name ? "Business card #{name}" : 'Business card'} with #{names.join(', ')} (#{card.bytesize} bytes):"
      result[:paths].each { |path| puts "  #{path}" }
    end
    puts 'Local only: pass them on deliberately, never publish them.'
  rescue BusinessCard::Error => e
    warn "Business card not generated: #{e.message}"
    exit 1
  end
end
