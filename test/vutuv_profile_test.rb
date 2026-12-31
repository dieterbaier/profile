# frozen_string_literal: true

# Behaviour specification for the read-only vutuv reconciliation.
#
# Bridged to: features/vutuv-profile.feature. Each test method is named after
# the sanitized scenario title, with Given/When/Then comment anchors inside it.
# Every contact value here is synthetic; nothing talks to vutuv.de.

require 'minitest/autorun'
require 'minitest/mock'
require 'fileutils'
require 'socket'
require 'tmpdir'

require_relative '../scripts/validate-profile-metamodel'
require_relative '../scripts/vutuv-profile'

class VutuvProfileTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  ACCOUNT = 'erika'
  PRIVACY_ENV = {
    'PRIVACY_CHECK_VALUES' => "email: erika.privat@example.org\nphone: +49 170 5550123\naddress: Musterweg 7"
  }.freeze

  # Records every request and answers from a fixed profile. It has a get only,
  # like the real client, so a write would fail loudly.
  class StubClient
    attr_reader :requests

    def initialize(me:, sections:)
      @me = me
      @sections = sections
      @requests = []
    end

    def get(path)
      @requests << [:get, path]
      return @me if path == '/me'

      section = path[%r{/users/[^/]+/(\w+)}, 1]
      entries = @sections.fetch(section, [])
      { 'total' => entries.size, 'entries' => entries }
    end
  end

  def setup
    @dir = Dir.mktmpdir('vutuv-profile')
    @report = File.join(@dir, 'report.md')
    @config = { 'account' => ACCOUNT, 'api_base' => 'https://vutuv.example/api/2.0', 'language' => 'de' }
    @local = {
      headline: 'Architektin & Beraterin',
      work_experiences: [{ title: 'Architektin', organization: 'Beispiel GmbH', start_year: 2015, end_year: nil, start_month: nil, end_month: nil, description: '- Beispielprojekt' }],
      links: [{ url: 'https://erika.example/kontakt', description: 'Kontakt' }],
      social_media_accounts: [{ provider: 'GitHub', url: 'https://github.example/erika' }],
      messengers: [{ provider: 'Threema', contact: 'ERIKA123' }],
      tags: [{ name: 'Domain Driven Design' }],
      publications: [{ source: 'ART-101-ein-artikel', title: 'Ein Artikel', url: 'https://erika.example/a.html', publisher: 'erika.example',
                       published_year: 2026, published_month: 2, description: nil }]
    }
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def remote_sections(overrides = {})
    {
      'work_experiences' => [{ 'id' => 'w1', 'title' => 'Architektin', 'organization' => 'Beispiel', 'start' => '2015-03', 'end' => nil, 'description' => '- Beispielprojekt' }],
      'links' => [{ 'id' => 'l1', 'url' => 'https://erika.example/kontakt', 'description' => 'Kontakt' }],
      'social_media_accounts' => [{ 'id' => 's1', 'provider' => 'GitHub', 'url' => 'https://github.example/erika' }],
      'messengers' => [{ 'id' => 'm1', 'provider' => 'Threema', 'contact' => 'ERIKA123' }],
      'tags' => [{ 'id' => 't1', 'name' => 'Domain Driven Design', 'slug' => 'domain_driven_design', 'endorsements' => 2, 'honor' => false }],
      'publications' => [{ 'id' => 'p1', 'title' => 'Ein Artikel', 'url' => 'https://erika.example/a.html', 'published' => '2026-02',
                           'publisher' => 'erika.example', 'description' => nil }]
    }.merge(overrides)
  end

  def me(username: ACCOUNT, headline: 'Architektin & Beraterin')
    # A real /me carries private e-mail addresses; they must never reach the report.
    { 'username' => username, 'headline_markdown' => headline,
      'emails' => [{ 'id' => 'e1', 'value' => 'erika.privat@example.org' }] }
  end

  # Runs the check with the local sources replaced by @local.
  def check(client, env: PRIVACY_ENV)
    local = @local
    sources = Object.new
    sources.define_singleton_method(:read) { local }
    VutuvProfile::Sources.stub(:new, sources) do
      VutuvProfile.check(root: ROOT, config: @config, client: client, report: @report, env: env)
    end
  end

  def test_a_check_reads_and_writes_nothing_to_vutuv
    # Given: a vutuv stub with a profile of the configured account
    client = StubClient.new(me: me, sections: remote_sections)

    # When: the profile is checked
    report = check(client)

    # Then: every request to the stub is a GET
    assert_equal [:get], client.requests.map(&:first).uniq
    assert_equal 1 + VutuvProfile::SECTIONS.size, client.requests.size
    assert_includes report, 'nichts geschrieben'
    refute_includes report, 'erika.privat@example.org'

    # And: the HTTP client offers no method that writes
    assert_equal [:get], VutuvProfile::ReadOnlyClient.public_instance_methods(false)
  end

  def test_a_token_of_another_account_stops_the_check_before_anything_is_compared
    # Given: a vutuv stub whose token belongs to another account
    client = StubClient.new(me: me(username: 'someone-else'), sections: remote_sections)

    # When: the profile is checked
    error = assert_raises(VutuvProfile::Error) { check(client) }

    # Then: the check fails naming the configured account, reads nothing beyond the profile, and leaves no report
    assert_includes error.message, "Konto #{ACCOUNT}"
    assert_equal [[:get, '/me']], client.requests
    refute File.exist?(@report)
  end

  def test_an_incomplete_read_stops_the_check_and_removes_an_earlier_report
    # Given: a report of an earlier check
    File.write(@report, 'alter Bericht')

    # And: a vutuv stub whose section returns fewer entries than its total
    client = StubClient.new(me: me, sections: remote_sections)
    def client.get(path)
      page = super
      page['total'] += 1 if path.end_with?('/tags')
      page
    end

    # When: the profile is checked
    error = assert_raises(VutuvProfile::Error) { check(client) }

    # Then: the check fails naming the section and no report is left
    assert_includes error.message, 'Abschnitt tags unvollständig'
    refute File.exist?(@report)
  end

  def test_an_entry_several_remote_entries_could_be_is_reported_as_ambiguous
    # Given: a station that two remote entries of the same organization could be
    sections = remote_sections('work_experiences' => [
                                 { 'id' => 'w1', 'title' => 'Beraterin - APM', 'organization' => 'Beispiel', 'start' => nil, 'end' => nil, 'description' => '- Beispielprojekt' },
                                 { 'id' => 'w2', 'title' => 'Beraterin - EDA', 'organization' => 'Beispiel GmbH', 'start' => nil, 'end' => nil, 'description' => '- Beispielprojekt' }
                               ])

    # When: the profile is checked
    report = check(StubClient.new(me: me, sections: sections))

    # Then: the station is reported as ambiguous with both remote ids, not matched
    line = report.lines.find { |entry| entry.include?('Quelle `Architektin | Beispiel GmbH') }
    assert_match(/\A- mehrdeutig/, line)
    assert_includes line, 'w1, w2'
    refute_match(/übereinstimmend: Quelle `Architektin \| /, report)
  end

  def test_fields_are_compared_by_meaning_not_by_raw_json
    # Given: a link that vutuv holds over http, a tag in another case and the same headline
    sections = remote_sections('links' => [{ 'id' => 'l1', 'url' => 'http://erika.example/kontakt/', 'description' => 'Kontakt' }],
                               'tags' => [{ 'id' => 't1', 'name' => 'domain driven design', 'slug' => 'domain_driven_design', 'endorsements' => 0, 'honor' => false }])

    # When: the profile is checked
    report = check(StubClient.new(me: me, sections: sections))

    # Then: the link over http is a candidate to clarify, not a proven change; the tag and the headline match
    assert_match(/^- Kandidat, Zuordnung zu klären: Quelle `https:\/\/erika.example\/kontakt \| Kontakt` · vutuv `http:\/\/erika.example\/kontakt\/ \| Kontakt \[l1\]` · nur ähnlich, nicht belegt; abweichend: url$/, report)
    assert_match(/^- übereinstimmend: Quelle `Domain Driven Design` · vutuv `domain driven design \| 0 Endorsement\(s\) \[t1\]`$/, report)
    assert_match(/^## Headline: 1 übereinstimmend$/, report)
  end

  def test_entries_only_on_vutuv_are_reported_and_left_alone
    # Given: a remote tag no source names
    sections = remote_sections('tags' => remote_sections['tags'] + [{ 'id' => 't9', 'name' => 'Kritisches Denken', 'slug' => 'kritisches_denken', 'endorsements' => 5, 'honor' => false }])

    # When: the profile is checked
    report = check(StubClient.new(me: me, sections: sections))

    # Then: it is reported as only on vutuv and not to be touched
    assert_includes report, '- nur auf vutuv, wird nicht angetastet: vutuv `Kritisches Denken | 5 Endorsement(s) [t9]`'
  end

  def test_a_private_value_in_the_report_stops_it
    # Given: a remote entry that carries a synthetic private e-mail address
    sections = remote_sections('links' => [{ 'id' => 'l2', 'url' => 'https://erika.example/mail', 'description' => 'Erika.Privat@example.org' }])

    # When: the profile is checked
    error = assert_raises(VutuvProfile::Error) { check(StubClient.new(me: me, sections: sections)) }

    # Then: the check fails naming the category, not the value, and writes no report
    assert_includes error.message, 'email (value 1)'
    refute_includes error.message.downcase, 'erika.privat'
    refute File.exist?(@report)

    # And: a missing privacy configuration fails the check as well
    error = assert_raises(VutuvProfile::Error) { check(StubClient.new(me: me, sections: remote_sections), env: {}) }
    assert_includes error.message, 'Privacy-Konfiguration'
    refute File.exist?(@report)
  end

  def test_a_value_of_the_configuration_never_reaches_an_error_message
    # Given: the real sources, with a synthetic private phone number pasted as the vutuv_id of an assignment
    config = VutuvProfile.load_config(File.join(ROOT, 'src-content/socialnetwork/vutuv.yaml'))
    phone = config.merge('publications' => [{ 'source' => 'ART-002-smarter-cicd', 'vutuv_id' => '+49 170 5550123' }])
    client = StubClient.new(me: me, sections: remote_sections)
    run = ->(cfg) { assert_raises(VutuvProfile::Error) { VutuvProfile.check(root: ROOT, config: cfg, client: client, report: @report, env: PRIVACY_ENV) } }

    # When: the profile is checked
    error = run.call(phone)

    # Then: the check stops before the read, naming the assignment by its key and position, not by its value
    assert_includes error.message, 'in der Form von vutuv (publications, Zuordnung 1)'
    refute_includes error.message, '5550123'
    assert_empty client.requests
    refute File.exist?(@report)

    # And: any other message that would show a private value names only its category
    error = run.call(config.merge('tags' => [{ 'skill' => 'erika.privat@example.org' }]))
    assert_includes error.message, 'Die Fehlermeldung enthielte einen privaten Wert (email'
    refute_includes error.message.downcase, 'erika.privat'
    refute File.exist?(@report)

    # And: with a privacy configuration of only some categories, the message is not shown, only the diagnosis of the gate
    partial = { 'PRIVACY_CHECK_VALUES' => 'email: erika.privat@example.org' }
    error = assert_raises(VutuvProfile::Error) do
      VutuvProfile.check(root: ROOT, config: config.merge('tags' => [{ 'skill' => 'erika.privat@example.org' }]), client: client,
                         report: @report, env: partial)
    end
    assert_includes error.message, 'Privacy-Konfiguration ohne'
    assert_includes error.message, 'ihr Text wird nicht ausgegeben'
    refute_includes error.message.downcase, 'erika.privat'
    refute File.exist?(@report)

    # And: a managed link that is no mapping stops the run by its key and position, not by its value
    error = run.call(config.merge('links' => ['erika.privat@example.org']))
    assert_includes error.message, 'jeder Eintrag unter links braucht attribute und description (Eintrag 1)'
    refute_includes error.message.downcase, 'erika.privat'
    assert_empty client.requests
    refute File.exist?(@report)
  end

  def test_a_failed_request_names_status_and_path_never_the_token_or_the_body
    # Given: a server that rejects the token with a body
    server = TCPServer.new('127.0.0.1', 0)
    seen = Queue.new
    thread = Thread.new do
      socket = server.accept
      seen << socket.gets
      nil while (line = socket.gets) && line != "\r\n"
      body = '{"detail": "token vutuv_pat_SYNTHETIC rejected for erika.privat@example.org"}'
      socket.write("HTTP/1.1 401 Unauthorized\r\nContent-Type: application/problem+json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      socket.close
    end
    client = VutuvProfile::ReadOnlyClient.new(api_base: "http://127.0.0.1:#{server.addr[1]}/api/2.0", token: 'vutuv_pat_SYNTHETIC', timeout: 5)

    # When: the client reads from it
    error = assert_raises(VutuvProfile::Error) { client.get('/me') }

    # Then: the error names the status and the path and holds neither the token nor the body
    assert_equal 'GET /me: HTTP 401', error.message
    assert_match(%r{\AGET /api/2.0/me HTTP/1.1}, seen.pop)
  ensure
    thread&.join(5)
    server&.close
  end

  def test_a_likeness_is_reported_as_a_candidate_not_as_a_match
    # Given: a remote station of an organization whose name only contains the source's, and a link that differs in the case of its path
    @local[:work_experiences] = [{ title: 'Architektin', organization: 'Beispiel', start_year: 2015, end_year: nil }]
    sections = remote_sections(
      'work_experiences' => [{ 'id' => 'w7', 'title' => 'Architektin', 'organization' => 'Beispiel Solutions', 'start' => '2015-01', 'end' => nil, 'description' => '- Beispielprojekt' }],
      'links' => [{ 'id' => 'l1', 'url' => 'https://ERIKA.example/Kontakt', 'description' => 'Kontakt' }]
    )

    # When: the profile is checked
    report = check(StubClient.new(me: me, sections: sections))

    # Then: the station is a candidate to clarify, not a match or a change
    assert_match(/^- Kandidat, Zuordnung zu klären: Quelle `Architektin \| Beispiel \| 2015` · vutuv `Architektin \| Beispiel Solutions \| 2015-01 \[w7\]`/, report)
    refute_match(/^- (übereinstimmend|geändert): Quelle `Architektin \|/, report)

    # And: the link with another path case is a different link, the host case is not a difference
    assert_includes report, '- neu (nur in den Quellen): Quelle `https://erika.example/kontakt | Kontakt`'
    assert_includes report, '- nur auf vutuv, wird nicht angetastet: vutuv `https://ERIKA.example/Kontakt | Kontakt [l1]`'
  end

  def test_an_inconsistent_read_stops_the_check
    broken = {
      'a missing field' => [remote_sections('tags' => [{ 'id' => 't1' }]), 'Abschnitt tags, Eintrag 1: name fehlt'],
      'a missing nullable key' => [remote_sections('work_experiences' => [{ 'id' => 'w1', 'title' => 'A', 'organization' => 'B', 'start' => nil }]),
                                   'Abschnitt work_experiences, Eintrag 1: end fehlt'],
      'a duplicate id' => [remote_sections('tags' => [{ 'id' => 't1', 'name' => 'A', 'slug' => 'a', 'endorsements' => 0, 'honor' => false }, { 'id' => 't1', 'name' => 'B', 'slug' => 'b', 'endorsements' => 0, 'honor' => false }]),
                           'Abschnitt tags: eine ID kommt mehrfach vor']
    }
    broken.each do |case_name, (sections, message)|
      # Given: a report of an earlier check and a vutuv stub with an entry that has a missing field, a missing nullable key or a duplicate id
      File.write(@report, 'alter Bericht')

      # When: the profile is checked
      error = assert_raises(VutuvProfile::Error, case_name) { check(StubClient.new(me: me, sections: sections)) }

      # Then: the check fails naming section, position and key, and no report is left
      assert_includes error.message, message
      refute File.exist?(@report), case_name
    end

    # And: a profile without headline_markdown and a repeated cursor stop it as well
    no_headline = me.reject { |key, _| key == 'headline_markdown' }
    error = assert_raises(VutuvProfile::Error) { check(StubClient.new(me: no_headline, sections: remote_sections)) }
    assert_includes error.message, 'headline_markdown fehlt'

    looping = StubClient.new(me: me, sections: remote_sections)
    def looping.get(path)
      page = super
      # Every page of the tags points to the same next page.
      path.include?('/tags') ? page.merge('next_cursor' => 'c1', 'entries' => [], 'total' => 0) : page
    end
    error = assert_raises(VutuvProfile::Error) { check(looping) }
    assert_includes error.message, 'Abschnitt tags: Cursor wiederholt sich'
  end

  def test_a_value_in_an_unsupported_form_stops_the_check
    {
      'a publication address that is an object' => ['publications', { 'url' => { 'href' => 'https://erika.example/a.html' } }, 'url'],
      'a publication address without scheme' => ['publications', { 'url' => 'erika.example/a.html' }, 'url'],
      'a publication date that is an object' => ['publications', { 'published' => { 'arbitrary' => 'synthetischer Wert' } }, 'published'],
      'a publication date out of range' => ['publications', { 'published' => '2026-13' }, 'published'],
      'a station date that is no date' => ['work_experiences', { 'start' => 'kaputt' }, 'start'],
      'a station month out of range' => ['work_experiences', { 'end' => '2026-99' }, 'end']
    }.each do |case_name, (section, change, key)|
      # Given: a report of an earlier check and an entry whose address or date has an unsupported form
      File.write(@report, 'alter Bericht')
      sections = remote_sections
      sections[section] = [sections[section].first.merge(change)]

      # When: the profile is checked
      error = assert_raises(VutuvProfile::Error, case_name) { check(StubClient.new(me: me, sections: sections)) }

      # Then: the check fails naming section, position and key, not the value, and no report is left
      assert_includes error.message, "Abschnitt #{section}, Eintrag 1: #{key} hat einen unerwarteten Typ", case_name
      refute_includes error.message, 'synthetischer Wert', case_name
      refute_includes error.message, 'kaputt', case_name
      refute File.exist?(@report), case_name
    end

    # And: a publication without address and date is read
    sections = remote_sections('publications' => [{ 'id' => 'p1', 'title' => 'Ein Artikel', 'publisher' => nil, 'description' => nil }])
    assert_includes check(StubClient.new(me: me, sections: sections)), 'vutuv `Ein Artikel [p1]`'
  end

  def test_an_address_keeps_its_fragment_and_a_trailing_slash_below_the_root
    # Given: source links to two fragments of one page and to a path, vutuv holds one fragment and the path with a trailing slash
    @local[:links] = [{ url: 'https://erika.example/ressourcen#artikel-a', description: 'A' },
                      { url: 'https://erika.example/ressourcen#artikel-b', description: 'B' },
                      { url: 'https://erika.example/artikel', description: 'Artikel' }]
    sections = remote_sections('links' => [{ 'id' => 'l1', 'url' => 'https://erika.example/ressourcen#artikel-b', 'description' => 'B' },
                                           { 'id' => 'l2', 'url' => 'https://erika.example/artikel/', 'description' => 'Artikel' }])

    # When: the profile is checked
    report = check(StubClient.new(me: me, sections: sections))

    # Then: only the same fragment matches, the other fragment is a different address
    assert_includes report, '- übereinstimmend: Quelle `https://erika.example/ressourcen#artikel-b | B` · vutuv `https://erika.example/ressourcen#artikel-b | B [l1]`'
    assert_includes report, '- neu (nur in den Quellen): Quelle `https://erika.example/ressourcen#artikel-a | A`'

    # And: a trailing slash below the root is a candidate, at the root it is the same address
    assert_match(/^- Kandidat, Zuordnung zu klären: Quelle `https:\/\/erika.example\/artikel \| Artikel` · vutuv `https:\/\/erika.example\/artikel\/ \| Artikel \[l2\]`/, report)
    assert_equal VutuvProfile::Compare.url_key('https://Erika.example'), VutuvProfile::Compare.url_key('https://erika.example/')
  end

  def test_a_run_that_fails_before_reading_leaves_no_report
    config_path = File.join(@dir, 'vutuv.yaml')
    {
      'a missing configuration' => [nil, 'fehlt'],
      'an invalid configuration' => ["account: [\n", 'kein gültiges YAML'],
      'a missing token' => ["account: #{ACCOUNT}\napi_base: #{VutuvProfile::PRODUCTION_API}\nlanguage: de\n", 'Kein Token']
    }.each do |case_name, (content, message)|
      # Given: a report of an earlier check and a missing configuration, an invalid one or no token
      File.write(@report, 'alter Bericht')
      content ? File.write(config_path, content) : FileUtils.rm_f(config_path)

      # When: the run starts
      error = assert_raises(VutuvProfile::Error, case_name) do
        VutuvProfile.run(root: ROOT, config_path: config_path, report: @report, env: PRIVACY_ENV)
      end

      # Then: it fails and no report is left
      assert_includes error.message, message, case_name
      refute File.exist?(@report), case_name
    end
  end

  def test_an_empty_source_inventory_stops_the_check
    # Given: a report of an earlier check and sources without any station
    File.write(@report, 'alter Bericht')
    @local[:work_experiences] = []

    # When: the profile is checked
    error = assert_raises(VutuvProfile::Error) { check(StubClient.new(me: me, sections: remote_sections)) }

    # Then: the check fails naming the section, and no report is left
    assert_includes error.message, 'Keine Quelleinträge für work_experiences'
    refute File.exist?(@report)
  end

  def test_the_token_goes_to_the_production_api_only
    # Given: configured addresses other than the production API
    ['http://vutuv.de/api/2.0', 'https://vutuv.de.example/api/2.0', 'https://user@vutuv.de/api/2.0',
     'https://vutuv.de:8443/api/2.0', 'https://vutuv.de/api/2.0?x=1', 'https://vutuv.de/api/1.0'].each do |base|
      looked_up = false

      # When: the production client is built for them
      error = assert_raises(VutuvProfile::Error, base) do
        VutuvProfile::ReadOnlyClient.production(api_base: base) { looked_up = true }
      end

      # Then: it is refused before the token is even looked up, so no request can carry it
      assert_includes error.message, VutuvProfile::PRODUCTION_API
      refute looked_up, base
    end

    # And: the production address is accepted
    client = VutuvProfile::ReadOnlyClient.production(api_base: VutuvProfile::PRODUCTION_API) { 'vutuv_pat_SYNTHETIC' }
    assert_kind_of VutuvProfile::ReadOnlyClient, client
  end

  def test_the_industries_of_the_skills_matrix_are_no_tags
    # Given: the real skills matrix and the real configuration without its selection of tags
    config = VutuvProfile.load_config(File.join(ROOT, 'src-content/socialnetwork/vutuv.yaml')).except('tags')

    # When: the tags are read
    tags = VutuvProfile::Sources.new(root: ROOT, config: config).send(:tags).map { |tag| tag[:name] }

    # Then: no skill of the industries group is a tag, every other skill is
    matrix = Asciidoctor.load_file(File.join(ROOT, 'src-content/profile/includes/i18n/de/skills/skills_matrix.adoc'), safe: :safe).attributes
    industries = matrix.select { |name, _| name.match?(/\Askill_branches_\d+\z/) }.values.map { |value| CGI.unescapeHTML(value) }
    refute_empty industries
    industries.each { |industry| refute_includes tags, industry }
    assert_includes tags, 'Domain Driven Design'

    # And: excluding a group the matrix does not have fails
    error = assert_raises(VutuvProfile::Error) do
      VutuvProfile::Sources.new(root: ROOT, config: config.merge('excluded_skill_groups' => ['nope'])).send(:tags)
    end
    assert_includes error.message, 'nope'
  end

  def test_the_selected_skills_are_the_tags
    # Given: the real skills matrix and the owner's selection in the real configuration (#186)
    config = VutuvProfile.load_config(File.join(ROOT, 'src-content/socialnetwork/vutuv.yaml'))

    # When: the tags are read
    tags = VutuvProfile::Sources.new(root: ROOT, config: config).send(:tags)

    # Then: they are the 15 selected skills, a compound named as its tag on vutuv, every other by its name in the matrix
    assert_equal VutuvProfile::MAX_TAGS, tags.size
    names = tags.to_h { |tag| [tag[:skill], tag[:name]] }
    assert_equal 'Spring Boot', names['skill_development_1']
    assert_equal 'Domain Driven Design', names['skill_architecture_1']
    refute names.key?('skill_platform_2'), 'Helm is not selected'

    # And: a name is read in the form vutuv stores it, without the hashtag sign and with single spaces
    skills = ->(*items) { config.merge('tags' => items) }
    hashtag = skills.call({ 'skill' => 'skill_development_1', 'name' => '#Spring   Boot' })
    assert_equal 'Spring Boot', VutuvProfile::Sources.new(root: ROOT, config: hashtag).send(:tags).first[:name]

    # And: a selection naming no skill, an excluded one, two names vutuv links to one tag, a name vutuv refuses, or more than vutuv allows fails
    sixteen = (1..16).map { |n| { 'skill' => 'skill_architecture_1', 'name' => "Tag #{n}" } }
    {
      'nennt keinen Skill der Matrix' => skills.call({ 'skill' => 'skill_nope_1' }),
      'skill_branches_1 nennt keinen Skill' => skills.call({ 'skill' => 'skill_branches_1' }),
      'mehrere Tags führen auf vutuv zum selben Tag (spring-boot)' => skills.call({ 'skill' => 'skill_development_1', 'name' => 'Spring Boot' },
                                                                                   { 'skill' => 'skill_development_3', 'name' => 'spring_boot' }),
      'mehrere Tags führen auf vutuv zum selben Tag (rest-api)' => skills.call({ 'skill' => 'skill_integration_3', 'name' => 'REST API' },
                                                                               { 'skill' => 'skill_integration_1', 'name' => '#REST API' }),
      'mehrere Tags führen auf vutuv zum selben Tag (cpp)' => skills.call({ 'skill' => 'skill_development_1', 'name' => 'C++' },
                                                                          { 'skill' => 'skill_development_3', 'name' => 'cpp' }),
      'der Tag-Name von skill_development_1 ist eine Web- oder E-Mail-Adresse; vutuv lehnt ihn ab' =>
        skills.call({ 'skill' => 'skill_development_1', 'name' => 'https://erika.example' }),
      'der Tag-Name von skill_development_3 ist eine Web- oder E-Mail-Adresse' => skills.call({ 'skill' => 'skill_development_3', 'name' => 'erika@example.org' }),
      'der Tag-Name von skill_development_1 ergibt einen Slug länger als 51 Zeichen' =>
        skills.call({ 'skill' => 'skill_development_1', 'name' => (['Architektur'] * 5).join(' ') }),
      'wählt 16 Tags; vutuv erlaubt höchstens 15' => skills.call(*sixteen)
    }.each do |message, invalid|
      error = assert_raises(VutuvProfile::Error, message) { VutuvProfile::Sources.new(root: ROOT, config: invalid).send(:tags) }
      assert_includes error.message, message
    end
  end

  def test_the_publications_are_the_cvs_own_selection
    # Given: a profile with a published German article, its English translation, a draft, an external contribution, and a selection naming all four
    Dir.mktmpdir('vutuv-cv') do |dir|
      # The real path: the temporary directory sits behind a symbolic link on macOS.
      root = Pathname.new(File.realpath(dir))
      profile = root + 'src-content/profile'
      (profile + 'includes/i18n').mkpath
      notice = ":ui_status_notice_preview_label: Vorschau\n:ui_status_notice_preview_text: Unfertig.\n"
      (profile + 'includes/i18n/ui-de.adoc').write(":ui_cv_publications: Ausgewählte Veröffentlichungen\n#{notice}")
      (profile + 'includes/i18n/ui-en.adoc').write(":ui_cv_publications: Selected publications\n#{notice}")
      version = ProfileArtifactValidator.supported_metadata_versions.first
      (profile + 'cv').mkpath
      (profile + 'cv/cv.adoc').write("= CV\n")
      (profile + 'cv/cv.profile.yaml').write({ 'id' => 'CV-001-cv-de', 'type' => 'CV', 'title' => 'CV', 'status' => 'published',
                                               'owner' => 'Test', 'created' => '2026-01-01', 'language' => 'de',
                                               'metadata_version' => version, 'source' => 'src-content/profile/cv/cv.adoc' }.to_yaml)
      [['ART-101-original', 'original', 'de', 'published', nil], ['ART-102-translation', 'translation', 'en', 'published', 'ART-101-original'],
       ['ART-103-draft', 'draft', 'de', 'draft', nil]].each do |id, slug, language, status, translation_of|
        rel = language == 'de' ? 'articles' : "#{language}/articles"
        (profile + rel).mkpath
        (profile + "#{rel}/#{slug}.adoc").write("= #{slug}\ninclude::{docfile}/../generated/{docname}-status.adoc[opts=optional]\n")
        metadata = { 'id' => id, 'type' => 'Article', 'title' => slug, 'status' => status, 'owner' => 'Test', 'created' => '2026-01-01',
                     'published' => '2026-02-01', 'language' => language, 'metadata_version' => version, 'source' => "src-content/profile/#{rel}/#{slug}.adoc" }
        metadata['translation_of'] = translation_of if translation_of
        metadata["summary_#{language}"] = "Zusammenfassung von #{slug}."
        (profile + "#{rel}/#{slug}.profile.yaml").write(metadata.to_yaml)
      end
      external = { 'id' => 'EXT-001-beitrag', 'title' => 'Ein Beitrag', 'medium' => 'Fachmagazin', 'issue' => '2/2026',
                   'url' => 'https://magazin.example/beitrag', 'language' => 'de', 'published' => '2026-02-01' }
      selection = ->(item) { (profile + 'cv/publications.yaml').write({ 'selected' => [{ 'article' => 'ART-102-translation' }, { 'article' => 'ART-103-draft' }, item] }.to_yaml) }
      selection.call({ 'external' => external })

      # When: the publications are read for vutuv through the CV's own selection
      config = { 'account' => ACCOUNT, 'api_base' => VutuvProfile::PRODUCTION_API, 'language' => 'de' }
      projected = VutuvProfile::Sources.new(root: root, config: config).send(:publications)

      # Then: they are what the German CV lists: the German variant once, no draft
      validator = ProfileArtifactValidator.new(root: root, profile_dir: profile)
      artifacts = validator.validate
      validator.generate_cv_publications(artifacts)
      cv = (profile + 'includes/generated/cv/publications-de.adoc').read.scan(/^\* link:\{cv-publications-base\}\/([^\[]+)\[/).flatten
      assert_equal cv.map { |path| "https://dieterbaier.eu/#{path}" }, projected.map { |entry| entry[:url] }.grep(%r{\Ahttps://dieterbaier\.eu/})
      assert_equal ['https://dieterbaier.eu/articles/original.html', 'https://magazin.example/beitrag'], projected.map { |entry| entry[:url] }

      # And: each is identified by its source and carries the CV's publisher or medium, year and month, and an article its summary
      assert_equal [['ART-101-original', 'dieterbaier.eu', 2026, 2, 'Zusammenfassung von original.'],
                    ['EXT-001-beitrag', 'Fachmagazin 2/2026', 2026, 2, nil]],
                   projected.map { |entry| entry.values_at(:source, :publisher, :published_year, :published_month, :description) }

      # And: one publication assigned, the newly selected one without an assignment, is read as it is, without anything on vutuv
      assigned = ->(*pairs) { config.merge('publications' => pairs.map { |source, id| { 'source' => source, 'vutuv_id' => id } }) }
      read = ->(cfg) { VutuvProfile::Sources.new(root: root, config: cfg).send(:publications) }
      assert_equal [['ART-101-original', 'p1'], ['EXT-001-beitrag', nil]],
                   read.call(assigned.call(%w[ART-101-original p1])).map { |entry| entry.values_at(:source, :vutuv_id) }

      # And: an assignment of a source outside the selection is kept, and its entry is taken for every other publication
      kept = read.call(assigned.call(%w[ART-103-draft p9]))
      refute(kept.any? { |entry| entry[:vutuv_id] })
      assert(kept.all? { |entry| entry[:taken] == ['p9'] })

      # And: an unknown source, a source assigned twice and an entry assigned twice fail
      {
        'ordnet unbekannte Veröffentlichung(en) zu (publications, Zuordnung 2)' => assigned.call(%w[ART-101-original p1], %w[ART-999-nope p2]),
        'ordnet unter publications dieselbe Quelle mehrfach zu (Zuordnungen 1 und 2)' => assigned.call(%w[ART-101-original p1], %w[ART-101-original p2]),
        'ordnet unter publications dieselbe vutuv-ID mehrfach zu (Zuordnungen 1 und 2)' => assigned.call(%w[ART-101-original p1], %w[EXT-001-beitrag p1])
      }.each do |message, invalid|
        error = assert_raises(VutuvProfile::Error, message) { read.call(invalid) }
        assert_includes error.message, message
      end

      # And: an external contribution without an id is still read, by its address only and without a source
      selection.call({ 'external' => external.except('id') })
      assert_equal [nil, 'https://magazin.example/beitrag'], read.call(config).last.values_at(:source, :url)
    end
  end

  def test_the_public_sources_map_onto_the_managed_fields
    # Given: the public German profile sources
    config = VutuvProfile.load_config(File.join(ROOT, 'src-content/socialnetwork/vutuv.yaml'))
    cv = lambda do |_language|
      [{ source: 'ART-101-ein-artikel', title: 'Ein Artikel', publisher: 'dieterbaier.eu', url: 'https://dieterbaier.eu/articles/a.html',
         published: Date.new(2026, 4, 6), summary: "Ein Artikel über Beispiele.\n" }]
    end

    # When: they are read for vutuv, the CV selection replaced by one publication and its assignments left out
    local = VutuvProfile::Sources.new(root: ROOT, config: config.except('publications'), publications: cv).read

    # Then: the headline is the profile slogan, every station has years only, and a publication keeps its source, title, address, publisher, year, month and summary
    slogan = Asciidoctor.load_file(File.join(ROOT, 'src-content/profile/includes/i18n/de/profile/profile_headline.adoc'), safe: :safe)
                        .attr('profile_headline')
    assert_equal CGI.unescapeHTML(slogan), local[:headline]
    refute_empty local[:work_experiences]
    local[:work_experiences].each do |station|
      assert_kind_of Integer, station[:start_year]
      assert(station[:end_year].nil? || station[:end_year].is_a?(Integer))
      assert_nil station[:start_month], 'a month would be invented'
      assert_nil station[:end_month], 'a month would be invented'
      next if station[:station] == 'LassUnsLesen'

      assert station[:description]&.start_with?('- '), "#{station[:station]}: the description is the station's Markdown list"
    end
    # And: a station without a description file has none, as the owner decided for "Lass uns lesen" (#192)
    bookshop = local[:work_experiences].find { |station| station[:station] == 'LassUnsLesen' }
    assert_nil bookshop[:description]
    assert_equal ['Inhaber (nicht operativ)', 2020, 2024, '01a2c1a3-8957-707a-9817-be6afd5c3c09'],
                 bookshop.values_at(:title, :start_year, :end_year, :vutuv_id)
    # And: every station is identified by its directory, and an assignment names one vutuv entry, a station assigned twice fails; a new station needs none
    directories = Dir.glob(File.join(ROOT, 'src-content/profile/includes/i18n/de/professional_experience/*/master.adoc')).map { |file| File.basename(File.dirname(file)) }
    assert_equal directories.sort, local[:work_experiences].map { |station| station[:station] }
    ids = local[:work_experiences].filter_map { |station| station[:vutuv_id] }
    assert_equal ids.uniq, ids
    twice = config.except('publications').merge('work_experiences' => [{ 'station' => 'Novatec', 'vutuv_id' => 'w1' }, { 'station' => 'Novatec', 'vutuv_id' => 'w2' }])
    error = assert_raises(VutuvProfile::Error) { VutuvProfile::Sources.new(root: ROOT, config: twice, publications: cv).read }
    assert_includes error.message, 'ordnet unter work_experiences dieselbe Quelle mehrfach zu (Zuordnungen 1 und 2)'
    assert_equal [{ source: 'ART-101-ein-artikel', title: 'Ein Artikel', url: 'https://dieterbaier.eu/articles/a.html', publisher: 'dieterbaier.eu',
                    published_year: 2026, published_month: 4, description: 'Ein Artikel über Beispiele.' }], local[:publications]
    # And: the real CV selection is read with the real assignments, each naming one vutuv entry; a new publication needs none
    real = VutuvProfile::Sources.new(root: ROOT, config: config).send(:publications)
    refute_empty real
    ids = real.filter_map { |publication| publication[:vutuv_id] }
    assert_equal ids.uniq, ids
    # And: LinkedIn is the one network account, code forges are website links, Threema is a messenger (owner decision, #184)
    assert_equal %w[LinkedIn], local[:social_media_accounts].map { |account| account[:provider] }
    assert_equal %w[Kontakt GitLab Sessionize GitHub Arbeitgeber], local[:links].map { |link| link[:description] }
    assert_equal %w[Threema], local[:messengers].map { |messenger| messenger[:provider] }
    refute_empty local[:messengers].first[:contact]

    # And: a timeframe that holds no years fails rather than being guessed
    sources = VutuvProfile::Sources.new(root: ROOT, config: config.except('publications'), publications: cv)
    error = assert_raises(VutuvProfile::Error) { sources.send(:timeframe, 'Frühjahr bis Herbst', File.join(ROOT, 'x/master.adoc')) }
    assert_includes error.message, 'nicht in Jahre abbilden'

    # And: a description file that is named but missing fails rather than becoming no description
    error = assert_raises(VutuvProfile::Error) do
      sources.send(:description, { 'pe-description-file' => 'Fehlt/description.adoc' }, File.join(ROOT, 'x/master.adoc'))
    end
    assert_includes error.message, 'Beschreibung Fehlt/description.adoc fehlt'
  end
end
