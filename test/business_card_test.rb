# frozen_string_literal: true

# Behaviour specification bridge for the local business card.
#
# Bridged from features/business-card.feature by the sanitized scenario title.
# Every contact is synthetic. The QR scenarios need scripts/BinaryArtifacts.java,
# whose classpath Gradle passes: run them through ./gradlew testBusinessCard.

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require 'yaml'

require_relative '../scripts/generate-business-card'

class BusinessCardTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  SOURCE = <<~VCARD.gsub("\n", "\r\n")
    BEGIN:VCARD
    VERSION:3.0
    UID:synthetic-0001
    FN:Erika Mustermann
    N:Mustermann;Erika;;;
    ORG:Beispiel GmbH
    TITLE:Architektin
    item1.EMAIL;TYPE=INTERNET,WORK:erika@beispiel.example
    item1.X-ABLabel:Arbeit
    EMAIL;TYPE=INTERNET,HOME:erika.privat@example.org
    TEL;TYPE=CELL:+49 170 5550123
    TEL;TYPE=HOME,VOICE:+49 69 5550199
    ADR;TYPE=HOME:;;Beispielstraße 17a;Irgendwo;;12345;Deutschland
    BDAY:1980-01-01
    NOTE:Synthetische Notiz
    PHOTO;ENCODING=b;TYPE=JPEG:AAAA
     BBBB
    CLOUD:erika@cloud.example
    END:VCARD
  VCARD

  ALLOWLIST = {
    'fields' => [
      { 'property' => 'FN' }, { 'property' => 'N' }, { 'property' => 'ORG' },
      { 'property' => 'EMAIL', 'type' => 'work' }, { 'property' => 'TEL', 'type' => 'cell' }
    ]
  }.freeze

  def rules(config = ALLOWLIST)
    BusinessCard.rules_from(config)
  end

  def qr_command
    classpath = ENV['BINARY_ARTIFACT_CLASSPATH'].to_s
    flunk 'BINARY_ARTIFACT_CLASSPATH is not set; run ./gradlew testBusinessCard' if classpath.empty?
    BusinessCard.qr_command(classpath, ENV['PRIVACY_CHECK_JAVA'] || 'java')
  end

  def test_only_the_allowlisted_properties_are_taken_over
    # Given: a contact card with name, organisation, several e-mail addresses and phone numbers, an address, a photo, a birthday and a note
    # When: it is reduced with an allowlist of name, organisation, the work e-mail and the mobile number
    card = BusinessCard.compact_card(SOURCE, rules)

    # Then: the card holds exactly those, in the order of the allowlist
    assert_equal <<~VCARD.gsub("\n", "\r\n"), card
      BEGIN:VCARD
      VERSION:3.0
      FN:Erika Mustermann
      N:Mustermann;Erika;;;
      ORG:Beispiel GmbH
      EMAIL;TYPE=INTERNET,WORK:erika@beispiel.example
      TEL;TYPE=CELL:+49 170 5550123
      END:VCARD
    VCARD
    %w[privat Beispielstra 1980 Notiz PHOTO CLOUD 5550199 X-ABLabel].each { |absent| refute_includes card, absent }
  end

  def test_private_properties_are_never_taken_over
    # Given: the allowlist of a card not marked private that names a birthday, a birthplace, a photo, a note, a private address, a private e-mail address or a private phone number
    refused = {
      'BDAY' => { 'property' => 'BDAY' },
      'BIRTHPLACE' => { 'property' => 'birthplace' },
      'EMAIL' => { 'property' => 'EMAIL', 'type' => %w[internet home] },
      'TEL' => { 'property' => 'tel', 'type' => 'HOME' },
      'PHOTO' => { 'property' => 'photo' },
      'NOTE' => { 'property' => 'NOTE' },
      'CLOUD' => { 'property' => 'CLOUD' },
      'ADR' => { 'property' => 'ADR', 'type' => 'home' }
    }

    refused.each do |name, field|
      # When: the configuration is read
      error = assert_raises(BusinessCard::Error) { rules('fields' => [{ 'property' => 'FN' }, field]) }

      # Then: it is refused, naming the property, and a home value matched by a rule without type is left out
      assert_includes error.message, name
    end
    assert_equal 'ADR', rules('fields' => [{ 'property' => 'ADR', 'type' => 'work' }]).first.property
    untyped = BusinessCard.compact_card(SOURCE, rules('fields' => %w[FN N EMAIL TEL]))
    assert_includes untyped, 'erika@beispiel.example'
    assert_includes untyped, '+49 170 5550123'
    %w[erika.privat 5550199].each { |absent| refute_includes untyped, absent }
  end

  def test_an_address_typed_home_and_work_is_a_private_address
    # Given: a contact card with an address typed both home and work
    source = SOURCE.sub('ADR;TYPE=HOME:', 'ADR;TYPE=HOME,WORK:')

    # When: a rule asks for the work address, or names the type home
    card = BusinessCard.compact_card(source, rules('fields' => ['FN', 'N', { 'property' => 'ADR', 'type' => 'work' }]))
    error = assert_raises(BusinessCard::Error) { rules('fields' => ['FN', 'N', { 'property' => 'ADR', 'type' => %w[work home] }]) }

    # Then: the address is not taken over, and the rule naming home is refused
    refute_includes card, 'Beispielstra'
    assert_includes error.message, 'with type home'
  end

  def test_quoted_parameters_are_written_back_as_they_were
    # Given: a selected property with a quoted parameter that holds a colon, a semicolon and a comma
    line = 'EMAIL;TYPE=WORK;X-LABEL="Büro: Nord; Etage 2, Raum 3":erika@beispiel.example'
    source = SOURCE.sub("item1.EMAIL;TYPE=INTERNET,WORK:erika@beispiel.example\r\n", "#{line}\r\n")

    # When: the card is reduced
    card = BusinessCard.compact_card(source, rules('fields' => ['FN', 'N', { 'property' => 'EMAIL', 'type' => 'work' }]))

    # Then: the line is written back unchanged and parses to the same value
    assert_includes card.gsub("\r\n ", ''), "#{line}\r\n"
    email = BusinessCard::VCard.parse(card).find { |property| property.name == 'EMAIL' }
    assert_equal 'erika@beispiel.example', email.value
    assert_equal ['work'], email.types
  end

  def test_only_a_private_card_carries_the_private_e_mail_address_and_phone_number
    # Given: a card marked private with rules naming the type home, and one rule without type
    config = { 'audience' => 'private',
               'fields' => ['FN', 'N', { 'property' => 'EMAIL', 'type' => 'home' }, { 'property' => 'TEL', 'type' => 'home' }, 'EMAIL'] }

    # When: the card is reduced
    card = BusinessCard.compact_card(SOURCE, rules(config))

    # Then: it carries the home values its rules name, the rule without type picks no home value, and a private address stays refused
    emails = card.lines.grep(/\AEMAIL/)
    assert_equal ["EMAIL;TYPE=INTERNET,HOME:erika.privat@example.org\r\n", "EMAIL;TYPE=INTERNET,WORK:erika@beispiel.example\r\n"], emails
    assert_includes card, 'TEL;TYPE=HOME,VOICE:+49 69 5550199'
    error = assert_raises(BusinessCard::Error) { rules(config.merge('fields' => ['FN', { 'property' => 'ADR', 'type' => 'home' }])) }
    assert_includes error.message, 'ADR'
    error = assert_raises(BusinessCard::Error) { rules(config.merge('audience' => 'privat')) }
    assert_includes error.message, 'audience must be private or business'
  end

  def test_several_cards_are_written_from_one_contact_card
    # Given: a configuration with a business card and a private card, and outputs of an earlier run
    config = { 'cards' => {
      'business' => { 'fields' => ['FN', 'N', 'ORG', { 'property' => 'EMAIL', 'type' => 'work' }] },
      'private' => { 'audience' => 'private', 'fields' => ['FN', 'N', { 'property' => 'EMAIL', 'type' => 'home' }] }
    } }

    Dir.mktmpdir('business-cards') do |dir|
      %w[business-card.vcf business-card-qr.png business-card-old.vcf].each { |file| File.write(File.join(dir, file), 'stale') }

      # When: the cards are generated
      generated = BusinessCard.generate(SOURCE, config, dir, qr_command: qr_command)

      # Then: each card has its own vCard and QR code, earlier outputs are gone, and a failing card names itself and leaves no output behind
      assert_equal %w[business-card-business-qr.png business-card-business.vcf business-card-private-qr.png business-card-private.vcf],
                   Dir.children(dir).sort
      assert_includes File.read(File.join(dir, 'business-card-business.vcf')), 'Beispiel GmbH'
      refute_includes File.read(File.join(dir, 'business-card-business.vcf')), 'erika.privat'
      assert_includes File.read(File.join(dir, 'business-card-private.vcf')), 'erika.privat@example.org'
      generated.each_value { |result| assert_equal result[:card], decoded(result[:paths].last) }

      large = config.merge('cards' => config['cards'].merge('private' => { 'fields' => ['FN', 'N', 'TITLE'] }))
      error = assert_raises(BusinessCard::Error) do
        BusinessCard.generate(SOURCE.sub('TITLE:Architektin', "TITLE:#{'Architektur ' * 300}"), large, dir, qr_command: qr_command)
      end
      assert_match(/\Acard private: .*does not fit into a QR code/, error.message)
      assert_empty Dir.children(dir)
    end
    error = assert_raises(BusinessCard::Error) do
      BusinessCard.cards_from('cards' => { 'business' => { 'fields' => ['FN', 'N', { 'property' => 'TEL', 'type' => 'home' }] } })
    end
    assert_match(/\Acard business: .*only a card with audience: private/, error.message)
    assert_raises(BusinessCard::Error) { BusinessCard.cards_from('cards' => { 'Privat Karte' => { 'fields' => %w[FN N] } }) }
  end

  def test_an_index_counts_from_one
    # Given: an allowlist rule with an index of zero, a negative number or text
    [0, -1, 'first'].each do |index|
      # When: the configuration is read
      error = assert_raises(BusinessCard::Error) { rules('fields' => ['FN', 'N', { 'property' => 'URL', 'index' => index }]) }

      # Then: it is refused, naming the field
      assert_includes error.message, 'field 3'
      assert_includes error.message, 'counts from 1'
    end
  end

  def test_a_card_without_a_name_is_refused
    # Given: an allowlist without FN or N
    config = { 'fields' => [{ 'property' => 'FN' }, { 'property' => 'ORG' }] }

    # When: the card is reduced
    error = assert_raises(BusinessCard::Error) { BusinessCard.compact_card(SOURCE, rules(config)) }

    # Then: it fails, naming the missing property
    assert_includes error.message, 'no N'
  end

  def decoded(path)
    out, status = Open3.capture2(*qr_command, 'decode-qr', path)
    assert status.success?
    _index, scope, content = out.lines.first.chomp.split("\t", 3)
    assert_equal 'qr', scope
    Base64.decode64(content).force_encoding('UTF-8')
  end

  def test_the_qr_code_decodes_to_the_generated_vcard
    # Given: a compact card
    card = BusinessCard.compact_card(SOURCE, rules)

    Dir.mktmpdir('business-card') do |dir|
      # When: the vCard and the QR code are written
      vcard, qr = BusinessCard.write(card, dir, qr_command: qr_command)

      # Then: both are in the output directory and the QR code decodes to exactly the vCard
      assert_equal [File.join(dir, 'business-card.vcf'), File.join(dir, 'business-card-qr.png')], [vcard, qr]
      assert_equal card, File.read(vcard)
      assert_equal card, decoded(qr)
    end
  end

  def test_a_card_too_large_for_a_qr_code_is_refused
    # Given: a card larger than a QR code can hold
    large = SOURCE.sub('NOTE:Synthetische Notiz', "TITLE;TYPE=x:#{'Architektur ' * 300}")
    card = BusinessCard.compact_card(large, rules('fields' => [{ 'property' => 'FN' }, { 'property' => 'N' },
                                                               { 'property' => 'TITLE' }]))

    Dir.mktmpdir('business-card') do |dir|
      File.write(File.join(dir, 'business-card.vcf'), 'stale')

      # When: the QR code is written
      error = assert_raises(BusinessCard::Error) { BusinessCard.write(card, dir, qr_command: qr_command) }

      # Then: it fails with a message saying to select fewer fields, and no output is left behind
      assert_includes error.message, 'does not fit into a QR code'
      assert_includes error.message, 'Select fewer fields'
      assert_empty Dir.children(dir)
    end
  end

  # Records requests and answers them like a CardDAV server would.
  class RecordingTransport
    attr_reader :requests

    def initialize(&answer)
      @answer = answer
      @requests = []
    end

    def call(method, uri, body, username, password)
      @requests << [method, uri.to_s, body, username, password]
      @answer.call(method, uri, body)
    end
  end

  def multistatus(*cards)
    responses = cards.map do |card|
      "<d:response><d:href>/card.vcf</d:href><d:propstat><d:prop><card:address-data>#{card.encode(xml: :text)}" \
        '</card:address-data></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>'
    end
    '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">' \
      "#{responses.join}</d:multistatus>"
  end

  def test_the_card_is_read_from_carddav_by_resource_or_by_uid_read_only
    # Given: a CardDAV server reached through a recording transport
    transport = RecordingTransport.new do |method, _uri, _body|
      BusinessCard::CardDav::Response.new(method == 'GET' ? '200' : '207', method == 'GET' ? SOURCE : multistatus(SOURCE))
    end
    by_resource = { 'resource' => 'https://dav.example/addressbooks/u/contacts/card.vcf', 'username' => 'u' }
    by_uid = { 'addressbook' => 'https://dav.example/addressbooks/u/contacts/', 'uid' => 'synthetic-0001', 'username' => 'u' }

    # When: the card is read by its resource path and by its UID
    from_resource = BusinessCard::CardDav.new(by_resource, password: 'app-secret', transport: transport).fetch
    from_uid = BusinessCard::CardDav.new(by_uid, password: 'app-secret', transport: transport).fetch

    # Then: only GET and REPORT are sent, the UID search returns exactly one card, and plain HTTP is refused
    assert_equal SOURCE, from_resource
    # XML normalizes the line endings of the card it carries.
    assert_equal SOURCE.gsub("\r\n", "\n"), from_uid.gsub("\r\n", "\n")
    assert_equal %w[GET REPORT], transport.requests.map(&:first)
    assert_includes transport.requests.last[2], 'match-type="equals">synthetic-0001<'
    error = assert_raises(BusinessCard::Error) do
      BusinessCard::CardDav.new(by_resource.merge('resource' => 'http://dav.example/card.vcf'), password: 'x',
                                                                                              transport: transport).fetch
    end
    assert_includes error.message, 'HTTPS'
    assert_equal 2, transport.requests.size
  end

  def test_the_app_password_is_looked_up_by_service_and_account
    # Given: a password source naming a keychain service and an account
    source = { 'keychain_service' => 'profile-business-card', 'keychain_account' => 'erika-account' }

    # When: the keychain lookup is built
    with_account = BusinessCard.keychain_command(source)
    without_account = BusinessCard.keychain_command(source.slice('keychain_service'))

    # Then: it asks security for exactly that service and account and prints only the password
    assert_equal %w[security find-generic-password -s profile-business-card -a erika-account -w], with_account
    assert_equal %w[security find-generic-password -s profile-business-card -w], without_account
  end

  def test_errors_name_no_credentials_and_no_contact_values
    # Given: a server that refuses the credentials, and a search that finds two cards
    refusing = RecordingTransport.new { |_method, _uri, _body| BusinessCard::CardDav::Response.new('401', 'denied') }
    ambiguous = RecordingTransport.new do |_method, _uri, _body|
      BusinessCard::CardDav::Response.new('207', multistatus(SOURCE, SOURCE))
    end
    config = { 'addressbook' => 'https://dav.example/addressbooks/erika/contacts/', 'uid' => 'synthetic-0001',
               'username' => 'erika-account' }

    # When: the card is read
    messages = [refusing, ambiguous].map do |transport|
      assert_raises(BusinessCard::Error) do
        BusinessCard::CardDav.new(config, password: 'app-secret-123', transport: transport).fetch
      end.message
    end

    # Then: the message says what failed without the user name, the password or a contact value
    assert_includes messages[0], 'refused the credentials'
    assert_includes messages[1], '2 cards with the configured UID'
    messages.each do |message|
      %w[erika-account app-secret-123 Mustermann 5550123 synthetic-0001].each { |secret| refute_includes message, secret }
    end
  end

  def test_a_uid_search_accepts_only_the_card_with_the_configured_uid
    # Given: a server that answers a UID search with a single card of another UID
    other = SOURCE.sub('UID:synthetic-0001', 'UID:synthetic-0002')
    transport = RecordingTransport.new { |_method, _uri, _body| BusinessCard::CardDav::Response.new('207', multistatus(other)) }
    config = { 'addressbook' => 'https://dav.example/addressbooks/u/contacts/', 'uid' => 'synthetic-0001', 'username' => 'u' }

    # When: the card is read
    error = assert_raises(BusinessCard::Error) { BusinessCard::CardDav.new(config, password: 'x', transport: transport).fetch }

    # Then: it is refused without naming either UID
    assert_includes error.message, 'not the configured one'
    %w[synthetic-0001 synthetic-0002].each { |uid| refute_includes error.message, uid }
  end

  def test_a_failed_run_leaves_no_card_behind
    stale = %w[business-card.vcf business-card-qr.png business-card-private.vcf business-card-private-qr.png]
    config = { 'cards' => { 'private' => { 'audience' => 'private', 'fields' => %w[FN N] } } }

    Dir.mktmpdir('business-card-failure') do |dir|
      seed = lambda do
        stale.each { |file| File.write(File.join(dir, file), 'stale') }
        File.write(File.join(dir, 'notes.txt'), 'kept')
      end
      failing_fetch = -> { raise BusinessCard::Error, 'reading the contact card failed: the server has no such resource' }
      without_name = { 'cards' => { 'private' => { 'fields' => %w[FN ORG] } } }
      too_large = { 'cards' => { 'private' => { 'fields' => %w[FN N TITLE] } } }
      large_source = SOURCE.sub('TITLE:Architektin', "TITLE:#{'Architektur ' * 300}")

      [[failing_fetch, config], [SOURCE, without_name], [large_source, too_large]].each do |source, run_config|
        # Given: outputs of an earlier run
        seed.call

        # When: a run fails while reading the contact card, selecting the fields or writing a QR code
        assert_raises(BusinessCard::Error) { BusinessCard.generate(source, run_config, dir, qr_command: qr_command) }

        # Then: no business card file is left in the output directory, and other files there are kept
        assert_equal ['notes.txt'], Dir.children(dir)
      end

      # The command line clears earlier cards before it reads anything.
      seed.call
      config_file = File.join(dir, 'config.yaml')
      File.write(config_file, YAML.dump(config.merge('carddav' => { 'resource' => 'http://dav.example/card.vcf',
                                                                   'password' => { 'env' => 'SYNTHETIC_CARD_PASSWORD' } })))
      _out, err, status = Open3.capture3({ 'SYNTHETIC_CARD_PASSWORD' => 'x' }, 'ruby', File.join(ROOT, 'scripts/generate-business-card.rb'),
                                         '--config', config_file, '--output-dir', dir)
      refute status.success?
      assert_includes err, 'HTTPS'
      assert_equal %w[config.yaml notes.txt], Dir.children(dir).sort
    end
  end

  def test_the_business_card_stays_local
    # Given: the build, the workflows and the configuration template
    build = File.read(File.join(ROOT, 'build.gradle'))
    # What a workflow runs and uploads, without its comments.
    workflows = Dir.glob(File.join(ROOT, '.github/workflows/*.yml')).map do |path|
      YAML.safe_load(File.read(path), aliases: true).fetch('jobs').values
          .flat_map { |job| Array(job['steps']) }
          .map { |step| [step['run'], step.dig('with', 'path')].compact.join("\n") }.join("\n")
    end
    template = YAML.safe_load(File.read(File.join(ROOT, 'templates/business-card/business-card.example.yaml')))

    # When: they are read
    references = build.scan(/.*generateBusinessCard.*/)

    # Then: no other task depends on generateBusinessCard, no workflow runs it, its output is no uploaded path, and the template holds placeholders only
    assert_equal ["tasks.register('generateBusinessCard') {"], references.map(&:strip).reject { |line| line.start_with?('//') }
    workflows.each do |workflow|
      refute_includes workflow, 'generateBusinessCard'
      refute_includes workflow, 'business-card'
    end
    assert_includes build, "layout.buildDirectory.dir('business-card')"
    carddav = template.fetch('carddav')
    assert_match(%r{\Ahttps://carddav\.example\.org/}, carddav.fetch('resource'))
    assert_equal 'USER', carddav.fetch('username')
    refute carddav.fetch('password').key?('value'), 'the template must not hold a password'
    cards = template.fetch('cards')
    assert_equal %w[business private], cards.keys
    cards.each_value { |card| assert_equal %w[FN N], card.fetch('fields').first(2).map { |field| field.fetch('property') } }
    assert_equal 'private', cards.dig('private', 'audience')
    assert_equal %w[business private], BusinessCard.cards_from(template).keys
  end
end
