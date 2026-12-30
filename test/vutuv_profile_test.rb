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
      work_experiences: [{ title: 'Architektin', organization: 'Beispiel GmbH', start_year: 2015, end_year: nil }],
      links: [{ url: 'https://erika.example/kontakt', description: 'Kontakt' }],
      social_media_accounts: [{ provider: 'GitHub', url: 'https://github.example/erika' }],
      tags: [{ name: 'Domain Driven Design' }],
      publications: []
    }
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def remote_sections(overrides = {})
    {
      'work_experiences' => [{ 'id' => 'w1', 'title' => 'Architektin', 'organization' => 'Beispiel', 'start' => '2015-03', 'end' => nil }],
      'links' => [{ 'id' => 'l1', 'url' => 'https://erika.example/kontakt', 'description' => 'Kontakt' }],
      'social_media_accounts' => [{ 'id' => 's1', 'provider' => 'GitHub', 'url' => 'https://github.example/erika' }],
      'tags' => [{ 'id' => 't1', 'name' => 'Domain Driven Design', 'endorsements' => 2 }],
      'publications' => []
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
                                 { 'id' => 'w1', 'title' => 'Beraterin - APM', 'organization' => 'Beispiel', 'start' => nil, 'end' => nil },
                                 { 'id' => 'w2', 'title' => 'Beraterin - EDA', 'organization' => 'Beispiel GmbH', 'start' => nil, 'end' => nil }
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
                               'tags' => [{ 'id' => 't1', 'name' => 'domain driven design' }])

    # When: the profile is checked
    report = check(StubClient.new(me: me, sections: sections))

    # Then: the link is the same entry with a changed address, the tag and the headline match
    assert_match(/^- geändert: Quelle `https:\/\/erika.example\/kontakt \| Kontakt` · vutuv `http:\/\/erika.example\/kontakt\/ \| Kontakt \[l1\]` · abweichend: url$/, report)
    assert_match(/^- übereinstimmend: Quelle `Domain Driven Design` · vutuv `domain driven design \[t1\]`$/, report)
    assert_match(/^## Headline: 1 übereinstimmend$/, report)
  end

  def test_entries_only_on_vutuv_are_reported_and_left_alone
    # Given: a remote tag no source names
    sections = remote_sections('tags' => remote_sections['tags'] + [{ 'id' => 't9', 'name' => 'Kritisches Denken', 'endorsements' => 5 }])

    # When: the profile is checked
    report = check(StubClient.new(me: me, sections: sections))

    # Then: it is reported as only on vutuv and not to be touched
    assert_includes report, '- nur auf vutuv, wird nicht angetastet: vutuv `Kritisches Denken [t9]`'
  end

  def test_a_private_value_in_the_report_stops_it
    # Given: a remote entry that carries a synthetic private e-mail address
    sections = remote_sections('links' => [{ 'id' => 'l2', 'url' => 'mailto:Erika.Privat@example.org', 'description' => 'Mail' }])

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

  def test_the_public_sources_map_onto_the_managed_fields
    # Given: the public German profile sources
    config = VutuvProfile.load_config(File.join(ROOT, 'src-content/socialnetwork/vutuv.yaml'))
    cv = ->(_language) { [{ title: 'Ein Artikel', url: 'https://dieterbaier.eu/articles/a.html', published: Date.new(2026, 4, 6) }] }

    # When: they are read for vutuv
    local = VutuvProfile::Sources.new(root: ROOT, config: config, publications: cv).read

    # Then: the headline is the profile slogan, every station has years only, and the publications are the CV's selection
    slogan = Asciidoctor.load_file(File.join(ROOT, 'src-content/profile/includes/i18n/de/profile/profile_headline.adoc'), safe: :safe)
                        .attr('profile_headline')
    assert_equal CGI.unescapeHTML(slogan), local[:headline]
    refute_empty local[:work_experiences]
    local[:work_experiences].each do |station|
      assert_kind_of Integer, station[:start_year]
      assert(station[:end_year].nil? || station[:end_year].is_a?(Integer))
      refute station.key?(:start_month), 'a month would be invented'
    end
    assert_equal [{ title: 'Ein Artikel', url: 'https://dieterbaier.eu/articles/a.html', published_year: 2026 }], local[:publications]
    assert_equal %w[LinkedIn GitHub], local[:social_media_accounts].map { |account| account[:provider] }
    assert_equal %w[Kontakt GitLab Sessionize], local[:links].map { |link| link[:description] }

    # And: a timeframe that holds no years fails rather than being guessed
    sources = VutuvProfile::Sources.new(root: ROOT, config: config, publications: cv)
    error = assert_raises(VutuvProfile::Error) { sources.send(:timeframe, 'Frühjahr bis Herbst', File.join(ROOT, 'x/master.adoc')) }
    assert_includes error.message, 'nicht in Jahre abbilden'
  end
end
