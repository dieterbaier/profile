# frozen_string_literal: true

# Behaviour specification for writing the vutuv headline, links and network
# accounts.
#
# Bridged to: features/vutuv-sync.feature. Each test method is named after the
# sanitized scenario title, with Given/When/Then comment anchors inside it.
# Every contact value here is synthetic; nothing talks to vutuv.de.

require 'minitest/autorun'
require 'minitest/mock'
require 'digest'
require 'fileutils'
require 'socket'
require 'tmpdir'

require_relative '../scripts/validate-profile-metamodel'
require_relative '../scripts/vutuv-sync'

class VutuvSyncTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  ACCOUNT = 'erika'
  PRIVACY_ENV = {
    'PRIVACY_CHECK_VALUES' => "email: erika.privat@example.org\nphone: +49 170 5550123\naddress: Musterweg 7"
  }.freeze

  # A vutuv profile in memory. It answers reads, applies writes the way vutuv
  # does (a network account's address is the provider's base plus the handle),
  # and can refuse a write or lose its answer.
  GLOBAL_TAGS = { 'rest-api' => 'rest api' }.freeze

  class StubVutuv
    attr_reader :requests

    def initialize(me:, sections:, fail_on: nil, failure: nil, reads_fail_after_failure: false, after_write: nil)
      @me = me
      @sections = sections
      @fail_on = fail_on
      @failure = failure
      @after_write = after_write
      @reads_fail_after_failure = reads_fail_after_failure
      @requests = []
      @next_id = 0
    end

    def writes = @requests.reject { |method, _| method == :get }

    def get(path)
      raise VutuvProfile::Error, "GET #{path}: Errno::ECONNRESET" if @reads_failing

      @requests << [:get, path]
      return @me if path == '/me'

      entries = @sections.fetch(path[%r{/users/[^/]+/(\w+)}, 1], [])
      { 'total' => entries.size, 'entries' => entries }
    end

    def write(method, path, body)
      @requests << [method, path, body]
      if writes.size == @fail_on
        if @failure == :refused
          raise VutuvProfile::WriteError.new("#{method} #{path}: HTTP 422 (Felder: value)", unknown: false)
        end
        raise TypeError, 'no implicit conversion' if @failure == :crash

        apply(method, path, body)
        @reads_failing = @reads_fail_after_failure
        raise VutuvProfile::WriteError.new("#{method} #{path}: Ausgang unbekannt (Net::ReadTimeout)", unknown: true)
      end
      apply(method, path, body)
      @after_write&.call(@sections)
    end

    private

    def apply(method, path, body)
      case [method, path]
      in ['PATCH', '/me'] then @me['headline_markdown'] = body['headline']
      in ['POST', '/me/links'] then @sections['links'] << { 'id' => id, 'url' => body['value'], 'description' => body['description'] }
      in ['POST', '/me/social_media_accounts']
        @sections['social_media_accounts'] << { 'id' => id, 'provider' => body['provider'], 'url' => address(body) }
      # vutuv stores a Threema ID without spaces and in upper case.
      in ['POST', '/me/messengers']
        @sections['messengers'] << { 'id' => id, 'provider' => body['provider'], 'contact' => body['value'].delete(' ').upcase }
      in ['PATCH', %r{\A/me/messengers/(.+)\z}]
        entry = find('messengers', path)
        entry['provider'] = body['provider'] if body.key?('provider')
        entry['contact'] = body['value'].delete(' ').upcase if body.key?('value')
      in ['PATCH', %r{\A/me/links/(.+)\z}]
        entry = find('links', path)
        entry['url'] = body['value'] if body.key?('value')
        entry['description'] = body['description'] if body.key?('description')
      in ['PATCH', %r{\A/me/social_media_accounts/(.+)\z}]
        entry = find('social_media_accounts', path)
        entry['provider'] = body['provider'] if body.key?('provider')
        entry['url'] = address(entry.merge(body)) if body.key?('value')
      # vutuv keeps a station's month until it is set to null, and a year
      # without a month comes back as YYYY.
      in ['POST', '/me/work_experiences']
        @sections['work_experiences'] << station({ 'id' => id, 'start' => nil, 'end' => nil }, body)
      in ['PATCH', %r{\A/me/work_experiences/(.+)\z}]
        station(find('work_experiences', path), body)
      in ['DELETE', %r{\A/me/work_experiences/(.+)\z}]
        @sections['work_experiences'].delete(find('work_experiences', path))
      # vutuv links a name to the global tag with the same key and shows that
      # tag's own name; the stub knows one such tag.
      in ['POST', '/me/tags']
        name = GLOBAL_TAGS.fetch(VutuvProfile::TagName.key(body['name']), body['name'])
        @sections['tags'] << { 'id' => id, 'name' => name, 'slug' => VutuvProfile::TagName.slug(name), 'endorsements' => 0, 'honor' => false }
      in ['DELETE', %r{\A/me/tags/(.+)\z}]
        @sections['tags'].delete(find('tags', path))
      # vutuv answers a publication's date as YYYY or YYYY-MM.
      in ['POST', '/me/publications']
        @sections['publications'] << publication({ 'id' => id, 'authors' => nil, 'published' => nil }, body)
      in ['PATCH', %r{\A/me/publications/(.+)\z}]
        publication(find('publications', path), body)
      end
    end

    def station(entry, body)
      %w[title organization description].each { |field| entry[field] = body[field] if body.key?(field) }
      %w[start end].each do |side|
        year, month = entry[side].to_s.split('-')
        year = body["#{side}_year"]&.to_s || (body.key?("#{side}_year") ? nil : year)
        month = body.key?("#{side}_month") ? body["#{side}_month"] : month
        entry[side] = year && [year, month && format('%02d', month.to_i)].compact.join('-')
      end
      entry
    end

    def publication(entry, body)
      %w[title publisher url description].each { |field| entry[field] = body[field] if body.key?(field) }
      year, month = entry['published'].to_s.split('-')
      year = body.key?('published_year') ? body['published_year']&.to_s : year
      month = body.key?('published_month') ? body['published_month'] : month
      entry['published'] = year && [year, month && format('%02d', month.to_i)].compact.join('-')
      entry
    end

    def find(section, path) = @sections[section].find { |entry| entry['id'] == path.split('/').last }
    def address(body) = "#{VutuvProfile::HANDLE_BASES.fetch(body['provider'])}#{body['value']}"

    def id
      @next_id += 1
      "n#{@next_id}"
    end
  end

  def setup
    @dir = Dir.mktmpdir('vutuv-sync')
    @plan = File.join(@dir, 'plan.md')
    @config = { 'account' => ACCOUNT, 'api_base' => 'https://vutuv.example/api/2.0', 'language' => 'de' }
    @local = {
      headline: 'Architektin & Beraterin',
      work_experiences: [{ title: 'Architektin', organization: 'Beispiel', start_year: 2015, end_year: nil, start_month: nil, end_month: nil, description: '- Beispielprojekt' }],
      links: [{ url: 'https://erika.example/kontakt', description: 'Kontakt' }],
      # The remote account s1 has another handle; the owner assigned it, so it is patched, not guessed.
      social_media_accounts: [{ provider: 'GitHub', handle: 'erika', url: 'https://github.com/erika', vutuv_id: 's1' }],
      messengers: [{ provider: 'Threema', contact: 'ERIKA123' }],
      tags: [{ name: 'Domain Driven Design' }],
      publications: [{ source: 'ART-101-ein-artikel', title: 'Ein Artikel', url: 'https://erika.example/a.html', publisher: 'erika.example',
                       published_year: 2026, published_month: 2, description: 'Worum es geht.' }]
    }
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def me(headline: '🌱 Architektin')
    { 'username' => ACCOUNT, 'headline_markdown' => headline, 'emails' => [{ 'id' => 'e1', 'value' => 'erika.privat@example.org' }] }
  end

  # A profile whose headline, link and network account differ from @local.
  def sections(overrides = {})
    {
      'work_experiences' => [{ 'id' => 'w1', 'title' => 'Architektin', 'organization' => 'Beispiel', 'start' => '2015', 'end' => nil, 'description' => '- Beispielprojekt' }],
      'links' => [],
      'social_media_accounts' => [{ 'id' => 's1', 'provider' => 'GitHub', 'url' => 'https://github.com/erika-alt' }],
      'messengers' => [{ 'id' => 'm1', 'provider' => 'Threema', 'contact' => 'ERIKA123' }],
      'tags' => [{ 'id' => 't1', 'name' => 'Domain Driven Design', 'slug' => 'domain_driven_design', 'endorsements' => 0, 'honor' => false }],
      'publications' => [remote_publication('p1')]
    }.merge(overrides)
  end

  def sync(client, apply:, env: PRIVACY_ENV, report: nil)
    local = @local
    sources = Object.new
    sources.define_singleton_method(:read) { local }
    VutuvProfile::Sources.stub(:new, sources) do
      VutuvProfile.sync(root: ROOT, config: @config, client: client, plan_path: @plan, env: env, apply: apply, report: report)
    end
  end

  def planned(plan) = plan.ops.map { |op| [op.method, op.path, op.body] }

  # The vutuv entry of the source publication in @local, with what differs.
  def remote_publication(id, **fields)
    { 'id' => id, 'title' => 'Ein Artikel', 'authors' => nil, 'publisher' => 'erika.example', 'published' => '2026-02',
      'url' => 'https://erika.example/a.html', 'description' => 'Worum es geht.' }.merge(fields.transform_keys(&:to_s))
  end

  def test_a_plan_without_apply_writes_nothing
    # Given: a vutuv stub whose headline, link and network account differ from the sources
    client = StubVutuv.new(me: me, sections: sections)

    # When: the profile is planned without apply
    plan = sync(client, apply: false)

    # Then: the plan lists one PATCH of the headline, one POST of the link and one PATCH of the network account
    assert_equal [['PATCH', '/me', { 'headline' => 'Architektin & Beraterin' }],
                  ['POST', '/me/links', { 'value' => 'https://erika.example/kontakt', 'description' => 'Kontakt' }],
                  ['PATCH', '/me/social_media_accounts/s1', { 'value' => 'erika' }]], planned(plan)
    text = File.read(@plan)
    assert_includes text, '`POST /me/links` {"value":"https://erika.example/kontakt","description":"Kontakt"}'
    refute_includes text, 'erika.privat'

    # And: every request to the stub is a GET
    assert_empty client.writes
  end

  def test_apply_writes_exactly_the_plan_and_a_second_run_changes_nothing
    # Given: the same differing vutuv stub
    client = StubVutuv.new(me: me, sections: sections)
    expected = planned(sync(StubVutuv.new(me: me, sections: sections), apply: false))

    # When: the profile is planned with apply
    after = sync(client, apply: true)

    # Then: exactly the planned requests are sent, each with only its allowed fields
    assert_equal expected, client.writes
    assert after.converged?
    assert_includes File.read(@plan), 'Stand nach dem Schreiben'

    # And: the network account is written as provider and handle
    assert_equal({ 'value' => 'erika' }, client.writes.last[2])

    # And: a second run with unchanged data sends no request
    written = client.writes.size
    assert sync(client, apply: true).converged?
    assert_equal written, client.writes.size
  end

  def test_a_messenger_is_written_as_provider_and_its_canonical_contact
    # Given: a profile without a messenger, and a source Threema address in lower case
    @local[:headline] = '🌱 Architektin'
    sources = VutuvProfile::Sources.new(root: ROOT, config: @config)
    item = { 'attribute' => 'threema_url', 'provider' => 'Threema' }
    @local[:messengers] = [sources.send(:messenger, item, 'https://threema.id/erika123')]
    client = StubVutuv.new(me: me, sections: sections('messengers' => []))

    # When: the profile is planned with apply, and again
    sync(client, apply: true)
    second = sync(client, apply: true)

    # Then: the messenger is created with provider and the contact in vutuv's stored form
    assert_includes client.writes, ['POST', '/me/messengers', { 'provider' => 'Threema', 'value' => 'ERIKA123' }]

    # And: after vutuv's normalisation the next run sends nothing
    assert second.converged?
    assert_equal 1, client.writes.count { |_, path, _| path == '/me/messengers' }

    # And: a Threema address that is no 8-character id stops the run
    ['https://threema.example/ERIKA123', 'https://threema.id/abc'].each do |address|
      error = assert_raises(VutuvProfile::Error, address) { sources.send(:messenger, item, address) }
      assert_includes error.message, 'threema_url: Threema-Adresse lässt sich nicht als Kontakt abbilden'
    end
  end

  def test_the_provider_alone_is_no_identity
    # Given: a Threema contact and a LinkedIn account in the sources, vutuv holding other values of the same providers
    @local[:headline] = '🌱 Architektin'
    @local[:social_media_accounts] = [{ provider: 'LinkedIn', handle: 'erika', url: 'https://www.linkedin.com/in/erika' }]
    remote = sections('links' => [{ 'id' => 'l1', 'url' => 'https://erika.example/kontakt', 'description' => 'Kontakt' }],
                      'social_media_accounts' => [{ 'id' => 's7', 'provider' => 'LinkedIn', 'url' => 'https://www.linkedin.com/in/erika-alt', 'verified' => true }],
                      'messengers' => [{ 'id' => 'm7', 'provider' => 'Threema', 'contact' => 'ALT45678' }])
    client = StubVutuv.new(me: me, sections: remote)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: neither is overwritten; both are candidates to clarify, and the run is not a success
    assert_empty client.writes
    assert_includes error.message, 'Nicht vollständig abgeglichen: 2'
    assert_includes File.read(@plan), 'Netzwerkprofile: Kandidat, Zuordnung zu klären'

    # And: a confirmed assignment patches exactly that entry
    @local[:messengers] = [{ provider: 'Threema', contact: 'ERIKA123', vutuv_id: 'm7' }]
    @local[:social_media_accounts] = [{ provider: 'LinkedIn', handle: 'erika', url: 'https://www.linkedin.com/in/erika', vutuv_id: 's7' }]
    sync(client, apply: true)
    assert_equal [['PATCH', '/me/social_media_accounts/s7', { 'value' => 'erika' }], ['PATCH', '/me/messengers/m7', { 'value' => 'ERIKA123' }]],
                 client.writes

    # And: the exact entry next to a second one of the same provider leaves the second alone
    @local[:messengers] = [{ provider: 'Threema', contact: 'ERIKA123' }]
    remote = sections('links' => [{ 'id' => 'l1', 'url' => 'https://erika.example/kontakt', 'description' => 'Kontakt' }],
                      'messengers' => [{ 'id' => 'm1', 'provider' => 'Threema', 'contact' => 'ERIKA123' },
                                       { 'id' => 'm2', 'provider' => 'Threema', 'contact' => 'ZZZZ9999' }])
    @local[:social_media_accounts] = [{ provider: 'GitHub', handle: 'erika-alt', url: 'https://github.com/erika-alt' }]
    client = StubVutuv.new(me: me, sections: remote)
    assert sync(client, apply: true).converged?
    assert_empty client.writes
    assert_includes File.read(@plan), 'Messenger: vutuv `Threema | ZZZZ9999 [m2]`'
  end

  def test_entries_only_on_vutuv_and_entries_to_clarify_get_no_request
    # Given: a link and a network account only on vutuv, and a link that is only a candidate
    @local[:headline] = '🌱 Architektin'
    @local[:social_media_accounts] = [{ provider: 'GitHub', handle: 'erika-alt', url: 'https://github.com/erika-alt' }]
    remote = sections(
      'links' => [{ 'id' => 'l1', 'url' => 'http://erika.example/kontakt', 'description' => 'Kontakt' },
                  { 'id' => 'l2', 'url' => 'https://firma.example', 'description' => 'Firma' }],
      'social_media_accounts' => [{ 'id' => 's1', 'provider' => 'GitHub', 'url' => 'https://github.com/erika-alt' },
                                  { 'id' => 's2', 'provider' => 'XING', 'url' => 'https://www.xing.com/profile/erika' }]
    )
    client = StubVutuv.new(me: me, sections: remote)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: neither gets a request, the candidate is listed to clarify, and the run is not a success
    assert_empty client.writes
    assert_includes error.message, 'Nicht vollständig abgeglichen: 1'
    text = File.read(@plan)
    assert_includes text, 'keine ausführbaren; 1 Eintrag/Einträge zu klären, nicht vollständig abgeglichen'
    assert_includes text, '## Zu klären, kein Request: 1'
    assert_includes text, 'Links: Kandidat, Zuordnung zu klären: Quelle `https://erika.example/kontakt | Kontakt`'
    assert_includes text, '## Nur auf vutuv, wird nicht angetastet: 2'
  end

  def test_a_confirmed_assignment_turns_a_candidate_into_a_change_of_exactly_that_entry
    # Given: a link vutuv holds over http and the source names its vutuv id
    @local[:headline] = '🌱 Architektin'
    @local[:social_media_accounts] = [{ provider: 'GitHub', handle: 'erika-alt', url: 'https://github.com/erika-alt' }]
    @local[:links] = [{ url: 'https://erika.example/kontakt', description: 'Kontakt', vutuv_id: 'l1' }]
    remote = sections('links' => [{ 'id' => 'l1', 'url' => 'http://erika.example/kontakt', 'description' => 'Persönlich', 'verified' => true },
                                  { 'id' => 'l2', 'url' => 'https://erika.example/kontakt-alt', 'description' => 'Kontakt' }])
    client = StubVutuv.new(me: me, sections: remote)

    # When: the profile is planned with apply
    sync(client, apply: false)
    text = File.read(@plan)
    sync(client, apply: true)

    # Then: exactly that entry is patched with the new address
    assert_equal [['PATCH', '/me/links/l1', { 'value' => 'https://erika.example/kontakt', 'description' => 'Kontakt' }]], client.writes

    # And: the plan says that vutuv drops the verification of a verified entry
    assert_includes text, 'vutuv entfernt dabei die Verifizierung dieses Eintrags'

    # And: an assignment to an id vutuv does not have stops the run
    @local[:links] = [{ url: 'https://erika.example/kontakt', description: 'Kontakt', vutuv_id: 'gone' }]
    error = assert_raises(VutuvProfile::Error) { sync(StubVutuv.new(me: me, sections: sections), apply: true) }
    assert_includes error.message, 'Die Zuordnung von https://erika.example/kontakt per vutuv_id nennt keinen Eintrag'
    refute File.exist?(@plan)
  end

  def test_the_privacy_gate_checks_the_whole_plan_before_the_first_write
    # Given: a source link whose description carries a synthetic private e-mail address
    @local[:links] = [{ url: 'https://erika.example/kontakt', description: 'Erika.Privat@example.org' }]
    client = StubVutuv.new(me: me, sections: sections)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: the run fails naming the category, not the value, sends no request, and leaves no plan
    assert_includes error.message, 'Der Plan enthielte einen privaten Wert (email (value 1))'
    refute_includes error.message.downcase, 'erika.privat'
    assert_empty client.writes
    refute File.exist?(@plan)
  end

  def test_a_plan_outside_the_allowlist_or_the_limits_stops_before_the_first_write
    # Given: a request with a field the allowlist does not name, a value longer than vutuv accepts, and a tag name vutuv would store otherwise or refuse
    op = ->(body, method: 'POST', path: '/me/links') { VutuvProfile::Sync::Op.new(method: method, path: path, body: body) }
    plan = ->(*ops) { VutuvProfile::Sync::Plan.new(ops: ops, open: [], untouched: []) }
    publication = { 'title' => 'Ein Artikel', 'url' => 'https://erika.example/a.html', 'publisher' => nil, 'published_year' => 2026,
                    'published_month' => 2, 'description' => nil }
    cases = {
      'announce_to_followers?' => plan.call(op.call({ 'value' => 'https://erika.example', 'announce_to_followers?' => 'true' })),
      'länger als 45 Zeichen' => plan.call(op.call({ 'value' => 'https://erika.example', 'description' => 'x' * 46 })),
      'provider ist länger als 255 Zeichen' => plan.call(op.call({ 'provider' => 'x' * 256, 'value' => 'erika' },
                                                                 path: '/me/social_media_accounts')),
      'nicht in der Allowlist' => plan.call(op.call({ 'value' => 'x' }, method: 'POST', path: '/me/qualifications')),
      'name ist nicht in der Form, die vutuv speichert' => plan.call(op.call({ 'name' => '#REST API' }, path: '/me/tags')),
      'POST /me/publications mit nicht erlaubten Feldern announce_to_followers?' =>
        plan.call(op.call(publication.merge('announce_to_followers?' => false), path: '/me/publications')),
      'published_month ist kein Monat von 1 bis 12' => plan.call(op.call(publication.merge('published_month' => 13), path: '/me/publications')),
      'ein Monat ohne Jahr' => plan.call(op.call({ 'published_year' => nil, 'published_month' => 2 }.then { |body| body.except('published_year') },
                                                 method: 'PATCH', path: '/me/publications/p1')),
      'published_year ist kein Jahr zwischen 1900' => plan.call(op.call(publication.merge('published_year' => 1899), path: '/me/publications')),
      'url ist keine absolute http(s)-Adresse' => plan.call(op.call(publication.merge('url' => 'erika.example/a.html'), path: '/me/publications')),
      'name ergibt einen Slug länger als 51 Zeichen' => plan.call(op.call({ 'name' => 'Architektur ' * 5 }.transform_values(&:strip), path: '/me/tags'))
    }

    cases.each do |message, invalid|
      # When: the plan is validated
      error = assert_raises(VutuvProfile::Error, message) { VutuvProfile::Sync.validate!(invalid) }

      # Then: both stop the run naming request and field
      assert_includes error.message, message
      assert_includes error.message, 'nichts geschrieben'
    end

    # And: every field the allowlist names has a rule, so no field reaches vutuv unchecked
    rules = VutuvProfile::Sync::ALLOWED.flat_map { |_, _, fields| fields.values }
    assert(rules.all? { |kind, max| %i[year year_or_null null tag_name published_year month_or_null].include?(kind) ||
           (%i[text text_or_null address].include?(kind) && max.is_a?(Integer)) })
  end

  def test_a_refused_write_stops_the_run_and_plans_the_rest_again
    # Given: a vutuv stub that refuses the second write
    client = StubVutuv.new(me: me, sections: sections, fail_on: 2, failure: :refused)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: the run fails naming status and fields, sends nothing after it, and repeats nothing
    assert_includes error.message, 'POST /me/links: HTTP 422 (Felder: value)'
    assert_includes error.message, 'nach 1 von 3 Request(s) abgebrochen, nichts wiederholt'
    assert_equal %w[PATCH POST], client.writes.map(&:first)

    # And: the plan is computed again from a fresh read and lists the requests still open
    text = File.read(@plan)
    assert_includes text, 'Rest-Plan nach Abbruch'
    assert_includes text, '`POST /me/links`'
    assert_includes text, '`PATCH /me/social_media_accounts/s1`'
    refute_includes text, '`PATCH /me` '
  end

  def test_apply_writes_the_report_afresh_with_the_ids_of_the_new_entries
    # Given: a report of an earlier run and a profile that differs from the sources
    report = File.join(@dir, 'report.md')
    File.write(report, "veralteter Bericht\n")
    client = StubVutuv.new(me: me, sections: sections)

    # When: the profile is planned without apply, then with apply
    sync(client, apply: false, report: report)
    untouched = File.read(report)
    sync(client, apply: true, report: report)

    # Then: the plan leaves the report alone, the apply writes it afresh
    assert_equal "veralteter Bericht\n", untouched
    text = File.read(report)
    refute_includes text, 'veralteter Bericht'
    assert_includes text, 'Erzeugt von `./gradlew checkVutuvProfile`'

    # And: it names the entry just created by its vutuv id, as matching the source
    assert_includes text, 'übereinstimmend: Quelle `https://erika.example/kontakt | Kontakt` · vutuv `https://erika.example/kontakt | Kontakt [n1]`'
  end

  def test_an_apply_that_stops_before_reading_leaves_no_old_report
    # Given: a report of an earlier run and a configuration that is missing
    report = File.join(@dir, 'report.md')
    run = lambda do |apply|
      File.write(report, "veralteter Bericht\n")
      assert_raises(VutuvProfile::Error) do
        VutuvProfile.sync_run(root: ROOT, config_path: File.join(@dir, 'fehlt.yaml'), plan_path: @plan, env: PRIVACY_ENV,
                              apply: apply, report: report)
      end
    end

    # When: the profile is planned with apply, and without
    error = run.call(true)
    applied = File.exist?(report)
    run.call(false)

    # Then: the apply stops on the configuration and has removed the report, a plan leaves it alone
    assert_includes error.message, 'fehlt.yaml fehlt'
    refute applied, 'an apply leaves no old report'
    assert_equal "veralteter Bericht\n", File.read(report)
  end

  def test_a_message_that_would_show_a_private_value_names_only_its_category
    # Given: a report of an earlier run, and an assignment of a synthetic link that names a private address and no vutuv entry
    report = File.join(@dir, 'report.md')
    File.write(report, "veralteter Bericht\n")
    @local[:links] = [{ url: 'https://erika.example/erika.privat@example.org', description: 'Kontakt', vutuv_id: 'gone' }]
    client = StubVutuv.new(me: me, sections: sections)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true, report: report) }

    # Then: the run fails naming the category, not the value, writes nothing and leaves no report
    assert_includes error.message, 'Die Fehlermeldung enthielte einen privaten Wert (email'
    refute_includes error.message.downcase, 'erika.privat'
    assert_empty client.writes
    refute File.exist?(report)

    # And: with a privacy configuration of only some categories, the message is not shown, only the diagnosis of the gate
    File.write(report, "veralteter Bericht\n")
    error = assert_raises(VutuvProfile::Error) do
      sync(client, apply: true, report: report, env: { 'PRIVACY_CHECK_VALUES' => 'email: erika.privat@example.org' })
    end
    assert_includes error.message, 'Privacy-Konfiguration ohne'
    refute_includes error.message.downcase, 'erika.privat'
    assert_empty client.writes
    refute File.exist?(report)
    refute File.exist?(@plan)
  end

  def test_a_failed_apply_still_writes_the_report
    # Given: a report of an earlier run and a vutuv stub that refuses the second write
    report = File.join(@dir, 'report.md')
    File.write(report, "veralteter Bericht\n")
    client = StubVutuv.new(me: me, sections: sections, fail_on: 2, failure: :refused)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true, report: report) }

    # Then: the run fails as before and says the report was written afresh from the profile as the run left it
    assert_includes error.message, 'POST /me/links: HTTP 422 (Felder: value)'
    assert_includes error.message, "Bericht erneuert: #{report}"
    text = File.read(report)
    assert_includes text, 'Links: 1 neu (nur in den Quellen)'
    refute_includes text, 'veralteter Bericht'
  end

  def test_an_uncertain_post_is_not_repeated
    # Given: a vutuv stub that creates the link but loses the answer
    client = StubVutuv.new(me: me, sections: sections, fail_on: 2, failure: :lost)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: the run fails as uncertain and sends no second POST
    assert_includes error.message, 'Ausgang unbekannt'
    assert_equal 1, client.writes.count { |method, path, _| method == 'POST' && path == '/me/links' }
    assert_equal 2, client.writes.size

    # And: the fresh read shows the link as created, so the remaining plan holds no POST for it
    text = File.read(@plan)
    refute_includes text, '`POST /me/links`'
    assert_includes text, '`PATCH /me/social_media_accounts/s1`'

    # And: when the fresh read fails, the run stops without a new plan
    client = StubVutuv.new(me: me, sections: sections, fail_on: 2, failure: :lost, reads_fail_after_failure: true)
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }
    assert_includes error.message, 'erneute Abgleich ist unvollständig'
    assert_equal 2, client.writes.size
    refute File.exist?(@plan)
  end

  def test_the_privacy_gate_reads_the_values_as_they_are_sent
    # Given: a valid headline change and a source link whose description holds a synthetic private address split by a tab
    @local[:links] = [{ url: 'https://erika.example/kontakt', description: "Musterweg\t7" }]
    client = StubVutuv.new(me: me, sections: sections)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: the gate finds it although the rendered JSON escapes the tab, and nothing is sent
    assert_includes error.message, 'Der Plan enthielte einen privaten Wert (address (value 1))'
    refute_includes error.message, 'Musterweg'
    assert_empty client.writes
    refute File.exist?(@plan)
  end

  def test_an_unexpected_failure_of_a_write_is_uncertain_and_plans_the_rest_again
    # Given: a vutuv stub whose second write fails with an error that is no write error
    client = StubVutuv.new(me: me, sections: sections, fail_on: 2, failure: :crash)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: the run stops as uncertain, repeats nothing, and the plan is computed again
    assert_includes error.message, 'POST /me/links: Ausgang unbekannt (TypeError)'
    assert_equal 2, client.writes.size
    assert_includes File.read(@plan), 'Rest-Plan nach Abbruch'
  end

  def test_the_write_client_classifies_answers_it_does_not_expect
    # Given: a local server that answers a write with a list, with unknown error fields, or with a server error
    answers = {
      '422 []' => ['422 Unprocessable Entity', '[]'],
      '422 fields' => ['422 Unprocessable Entity', '{"errors":{"value":["is invalid"],"Erika.Privat@example.org":["x"]}}'],
      '500' => ['500 Internal Server Error', '{"title":"boom"}'],
      '200 broken' => ['200 OK', 'not json']
    }
    results = answers.transform_values do |(status, body)|
      server = TCPServer.new('127.0.0.1', 0)
      thread = Thread.new do
        socket = server.accept
        length = 0
        while (line = socket.gets) && line != "\r\n"
          length = line.split(':', 2).last.to_i if line.downcase.start_with?('content-length:')
        end
        socket.read(length)
        socket.write("HTTP/1.1 #{status}\r\nContent-Type: application/problem+json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        socket.close
      end
      client = VutuvProfile::WriteClient.new(api_base: "http://127.0.0.1:#{server.addr[1]}/api/2.0", token: 'vutuv_pat_SYNTHETIC', timeout: 5)

      # When: a link is posted
      outcome = begin
        client.write('POST', '/me/links', { 'value' => 'https://erika.example', 'description' => 'Kontakt' })
        :ok
      rescue VutuvProfile::WriteError => e
        e
      end
      thread.join
      server.close
      outcome
    end

    # Then: a 4xx is a refusal naming only fields the request carried, a 5xx is uncertain, and no value or token is printed
    assert_equal 'POST /me/links: HTTP 422', results['422 []'].message
    refute results['422 []'].unknown?
    assert_equal 'POST /me/links: HTTP 422 (Felder: value)', results['422 fields'].message
    assert_equal 'POST /me/links: HTTP 500, Ausgang unbekannt', results['500'].message
    assert results['500'].unknown?
    assert_equal :ok, results['200 broken']
    results.each_value { |outcome| refute_match(/SYNTHETIC|erika\.privat/i, outcome.to_s) }
  end

  def test_a_write_that_leaves_an_entry_to_clarify_is_no_success
    # Given: a vutuv stub where a second, identical contact link appears while the run writes
    appear = ->(sections) { sections['links'] << { 'id' => 'l9', 'url' => 'https://erika.example/kontakt', 'description' => 'Kontakt' } if sections['links'].size == 1 }
    client = StubVutuv.new(me: me, sections: sections, after_write: appear)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: the safe writes are sent, the run is not reported as reconciled, and what is open stays visible
    assert_includes error.message, 'Nicht vollständig abgeglichen'
    text = File.read(@plan)
    assert_includes text, 'Stand nach dem Schreiben'
    assert_includes text, '## Zu klären, kein Request: 1'
  end

  def test_a_source_value_vutuv_would_refuse_stops_before_the_first_write
    # Given: a valid headline change and a source link that is no absolute http(s) address
    sources = VutuvProfile::Sources.new(root: ROOT, config: { 'links' => [{ 'attribute' => 'contact_url', 'description' => 'Kontakt' }] }.merge(@config))
    sources.define_singleton_method(:profile_links) { { 'contact_url' => 'ftp://erika.example/kontakt' } }
    local = @local
    reading = Object.new
    reading.define_singleton_method(:read) { local.merge(links: sources.send(:configured_links, 'links') { |item, url| { url: url, description: item['description'] } }) }
    client = StubVutuv.new(me: me, sections: sections)

    # When: the profile is planned with apply
    error = VutuvProfile::Sources.stub(:new, reading) do
      assert_raises(VutuvProfile::Error) do
        VutuvProfile.sync(root: ROOT, config: @config, client: client, plan_path: @plan, env: PRIVACY_ENV, apply: true)
      end
    end

    # Then: the run fails naming the attribute and sends nothing
    assert_includes error.message, 'contact_url: keine absolute http(s)-Adresse'
    assert_empty client.writes

    # And: a POST without a field its endpoint needs stops the run as well
    post = VutuvProfile::Sync::Op.new(method: 'POST', path: '/me/links', body: { 'value' => 'https://erika.example' })
    error = assert_raises(VutuvProfile::Error) { VutuvProfile::Sync.validate!(VutuvProfile::Sync::Plan.new(ops: [post], open: [], untouched: [])) }
    assert_includes error.message, 'ohne Pflichtfeld description'
  end

  # --- stations (#185) --------------------------------------------------------

  STATION = { station: 'Beispiel', title: 'Architektin', organization: 'Beispiel GmbH', start_year: 2016, start_month: nil,
              end_year: nil, end_month: nil, description: "- Architektur\n- Beratung" }.freeze

  def imported(overrides = {})
    { 'id' => 'w1', 'title' => 'Architektin', 'organization' => 'Beispiel', 'start' => '2015-03', 'end' => nil,
      'description' => nil }.merge(overrides)
  end

  def test_an_assigned_station_is_patched_onto_the_sources_even_with_another_organization_and_start_year
    # Given: an imported station with another organization, start year, month and no description, assigned by vutuv_id
    @local[:work_experiences] = [STATION.merge(vutuv_id: 'w1')]
    client = StubVutuv.new(me: me, sections: sections('work_experiences' => [imported]))

    # When: the profile is planned with apply, and again
    sync(client, apply: true)
    second = sync(client, apply: true)

    # Then: exactly that entry is patched with the differing fields, its month removed, nothing created
    station_writes = client.writes.select { |_, path, _| path.include?('work_experiences') }
    assert_equal [['PATCH', '/me/work_experiences/w1',
                   { 'organization' => 'Beispiel GmbH', 'description' => "- Architektur\n- Beratung", 'start_year' => 2016,
                     'start_month' => nil }]], station_writes

    # And: no follower is told and no kind is sent
    refute(client.writes.any? { |_, _, body| body.key?('announce_to_followers?') || body.key?('kind') })

    # And: the next run sends nothing
    assert second.converged?
    assert_equal 1, client.writes.count { |_, path, _| path.include?('work_experiences') }
  end

  def test_a_plausible_unassigned_station_is_clarified_not_created
    # Given: a source station that only resembles an imported one (one name inside the other, no assignment)
    @local[:work_experiences] = [STATION.merge(start_year: 2015)]
    client = StubVutuv.new(me: me, sections: sections('work_experiences' => [imported]))

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: no POST and no PATCH of the station, and the run is not a success
    refute(client.writes.any? { |_, path, _| path.include?('work_experiences') })
    assert_includes error.message, 'Nicht vollständig abgeglichen: 1'
    assert_includes File.read(@plan), 'Berufsstationen: Kandidat, Zuordnung zu klären'
  end

  def test_a_new_station_is_created_with_years_and_description_only
    # Given: a source station vutuv does not have
    @local[:work_experiences] = [STATION]
    client = StubVutuv.new(me: me, sections: sections('work_experiences' => []))

    # When: the profile is planned with apply, and again
    sync(client, apply: true)
    second = sync(client, apply: true)

    # Then: it is created with role, organization, description and years, no month, kind or announcement
    assert_includes client.writes, ['POST', '/me/work_experiences',
                                    { 'title' => 'Architektin', 'organization' => 'Beispiel GmbH',
                                      'description' => "- Architektur\n- Beratung", 'start_year' => 2016, 'end_year' => nil }]
    assert second.converged?
  end

  def test_a_station_without_a_description_is_written_with_none
    # Given: a source station without a description, new on vutuv, and an assigned one vutuv holds with null (#192)
    @local[:work_experiences] = [STATION.merge(description: nil)]
    client = StubVutuv.new(me: me, sections: sections('work_experiences' => []))
    assigned = StubVutuv.new(me: me, sections: sections('work_experiences' => [imported('organization' => 'Beispiel GmbH', 'start' => '2016-03')]))

    # When: both are planned with apply, and again
    sync(client, apply: true)
    second = sync(client, apply: true)
    @local[:work_experiences] = [STATION.merge(description: nil, vutuv_id: 'w1')]
    sync(assigned, apply: true)

    # Then: the new one is created with description null, and the next run sends nothing
    assert_includes client.writes, ['POST', '/me/work_experiences',
                                    { 'title' => 'Architektin', 'organization' => 'Beispiel GmbH',
                                      'description' => nil, 'start_year' => 2016, 'end_year' => nil }]
    assert second.converged?

    # And: the assigned one only loses its month; null is no difference to no description
    assert_equal [['PATCH', '/me/work_experiences/w1', { 'start_month' => nil }]],
                 assigned.writes.select { |_, path, _| path.include?('work_experiences') }
  end

  def test_the_description_of_a_station_passes_the_privacy_gate
    # Given: an assigned station whose description carries a synthetic private phone number, its blocks split by a space, a tab or a narrow no-break space (#190)
    ["+49 170 5550123", "+49 170\t5550123", "+49\u202F170\u202F5550123"].each do |phone|
      @local[:work_experiences] = [STATION.merge(vutuv_id: 'w1', description: "- Rückruf unter #{phone}")]
      client = StubVutuv.new(me: me, sections: sections('work_experiences' => [imported]))

      # When: the profile is planned with apply
      error = assert_raises(VutuvProfile::Error, phone.inspect) { sync(client, apply: true) }

      # Then: the run fails naming the category, sends nothing and leaves no plan
      assert_includes error.message, 'Der Plan enthielte einen privaten Wert (phone'
      refute_includes error.message, '5550123'
      assert_empty client.writes
      refute File.exist?(@plan)
    end
  end

  def test_an_unassigned_station_is_only_the_entry_that_already_is_it
    # Given: unassigned source stations and imported entries that share only organization and start year, only role and organization, or are two
    cases = {
      'the same organization and start year, another role' => [STATION, [imported('title' => 'Teamleitung', 'organization' => 'Beispiel GmbH', 'start' => '2016')], 'Kandidat'],
      'the same role and organization, another start year' => [STATION, [imported('organization' => 'Beispiel GmbH', 'start' => '2012')], 'Kandidat'],
      'two entries of the organization' => [STATION, [imported('organization' => 'Beispiel GmbH'), imported('id' => 'w2', 'organization' => 'Beispiel GmbH', 'start' => '2019')], 'mehrdeutig']
    }

    cases.each do |name, (station, remote, label)|
      @local[:work_experiences] = [station]
      client = StubVutuv.new(me: me, sections: sections('work_experiences' => remote))

      # When: the profile is planned with apply
      error = assert_raises(VutuvProfile::Error, name) { sync(client, apply: true) }

      # Then: no station is patched or created, the entry is to clarify, and the run is not a success
      refute(client.writes.any? { |_, path, _| path.include?('work_experiences') }, name)
      assert_includes error.message, 'Nicht vollständig abgeglichen', name
      assert_includes File.read(@plan), "Berufsstationen: #{label}", name
    end

    # And: an entry that already is the source station in every field is a match, so a second run sends nothing
    @local[:work_experiences] = [STATION]
    client = StubVutuv.new(me: me, sections: sections('work_experiences' => [imported('organization' => 'Beispiel GmbH', 'start' => '2016', 'description' => "- Architektur\n- Beratung")]))
    sync(client, apply: true)
    refute(client.writes.any? { |_, path, _| path.include?('work_experiences') })
    assert sync(client, apply: true).converged?
  end

  def test_a_station_that_ends_before_it_starts_stops_before_the_first_write
    # Given: a plan whose headline write is valid, with a new station that ends before it starts, or an assigned one a new start year would make end before it starts
    remote = imported('organization' => 'Beispiel GmbH', 'start' => '2005', 'end' => '2010')
    cases = {
      'new' => [STATION.merge(start_year: 2024, end_year: 2020), []],
      'patched' => [STATION.merge(vutuv_id: 'w1', start_year: 2016, end_year: 2010), [remote]]
    }

    cases.each do |name, (station, stations)|
      @local[:work_experiences] = [station]
      client = StubVutuv.new(me: me, sections: sections('work_experiences' => stations))

      # When: the profile is planned with apply
      error = assert_raises(VutuvProfile::Error, name) { sync(client, apply: true) }

      # Then: the run stops before the first write, the valid headline included
      assert_includes error.message, 'der Zeitraum endet vor seinem Beginn', name
      assert_empty client.writes, name
    end
  end

  def test_a_release_is_confirmed_again_right_before_its_delete
    # Given: a released station, and a profile edited while the other writes run, so the entry has another title by then
    @local[:work_experiences] = [STATION.merge(vutuv_id: 'w1')]
    remote = [imported, imported('id' => 'w3', 'title' => 'Beraterin', 'organization' => 'Alt AG')]
    @config = @config.merge('delete_work_experiences' => [{ 'vutuv_id' => 'w3', 'title' => 'Beraterin', 'organization' => 'Alt AG' }])
    edit = ->(sections) { sections['work_experiences'].find { |entry| entry['id'] == 'w3' }['title'] = 'Beraterin (neu)' }
    client = StubVutuv.new(me: me, sections: sections('work_experiences' => remote), after_write: edit)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: the planned writes before it are sent, the DELETE is not
    refute_empty client.writes
    refute(client.writes.any? { |method, _| method == 'DELETE' })
    assert_includes error.message, '/me/work_experiences/w3: die Freigabe ist vor dem Löschen nicht mehr bestätigt'

    # And: the plan left shows the release to clarify
    assert_includes File.read(@plan), 'Berufsstationen: Freigabe zum Löschen zu klären'
  end

  def test_only_released_stations_confirmed_by_a_fresh_read_are_deleted
    # Given: three imported stations without a counterpart, two of them released, one released one changed since
    @local[:work_experiences] = [STATION.merge(vutuv_id: 'w1', organization: 'Beispiel', start_year: 2015,
                                               description: '- Beispielprojekt')]
    remote = [imported('start' => '2015', 'description' => '- Beispielprojekt'),
              imported('id' => 'w2', 'title' => 'Inhaberin', 'organization' => 'Lesekreis'),
              imported('id' => 'w3', 'title' => 'Beraterin', 'organization' => 'Alt AG'),
              imported('id' => 'w4', 'title' => 'Beraterin (neu)', 'organization' => 'Alt GmbH')]
    @config = @config.merge('delete_work_experiences' => [
                              { 'vutuv_id' => 'w3', 'title' => 'Beraterin', 'organization' => 'Alt AG' },
                              { 'vutuv_id' => 'w4', 'title' => 'Beraterin', 'organization' => 'Alt GmbH' },
                              { 'vutuv_id' => 'w9', 'title' => 'Weg', 'organization' => 'Längst gelöscht' }
                            ])
    client = StubVutuv.new(me: me, sections: sections('work_experiences' => remote))

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: exactly the released entry that still has its released title and organization is deleted, last
    assert_equal [['DELETE', '/me/work_experiences/w3', {}]], client.writes.select { |method, _| method == 'DELETE' }
    assert_equal 'DELETE', client.writes.last.first

    # And: the one changed since is to clarify, the unreleased one stays, the vanished one needs nothing
    assert_includes error.message, 'Nicht vollständig abgeglichen: 1'
    text = File.read(@plan)
    assert_includes text, 'Berufsstationen: Freigabe zum Löschen zu klären'
    assert_includes text, 'Berufsstationen: vutuv `Inhaberin | Lesekreis | 2015-03 [w2]`'
    refute_includes text, 'w9'

    # And: without a release nothing is deleted
    @config = @config.except('delete_work_experiences')
    client = StubVutuv.new(me: me, sections: sections('work_experiences' => remote.first(3)))
    sync(client, apply: true)
    refute(client.writes.any? { |method, _| method == 'DELETE' })

    # And: a release of an entry a station is assigned to stops the run before anything is sent
    @config = @config.merge('delete_work_experiences' => [{ 'vutuv_id' => 'w1', 'title' => 'Architektin', 'organization' => 'Beispiel' }])
    client = StubVutuv.new(me: me, sections: sections('work_experiences' => remote))
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }
    assert_includes error.message, 'gibt w1 zum Löschen frei, aber eine Station ist diesem Eintrag zugeordnet'
    assert_empty client.writes
  end

  def test_a_station_value_vutuv_would_refuse_stops_before_the_first_write
    # Given: station requests with a year before 1920, a month that is not removed, a description over 10 000 characters, and a kind
    cases = {
      { 'start_year' => 1919 } => 'start_year ist kein Jahr zwischen 1920',
      { 'start_month' => 3 } => 'start_month darf nur entfernt werden',
      { 'description' => 'x' * 10_001 } => 'description ist länger als 10000 Zeichen',
      { 'kind' => 'employment' } => 'mit nicht erlaubten Feldern kind'
    }
    cases.each do |body, message|
      op = VutuvProfile::Sync::Op.new(method: 'PATCH', path: '/me/work_experiences/w1', body: body)

      # When: the plan is validated
      error = assert_raises(VutuvProfile::Error, message) do
        VutuvProfile::Sync.validate!(VutuvProfile::Sync::Plan.new(ops: [op], open: [], untouched: []))
      end

      # Then: the run stops naming request and field
      assert_includes error.message, message
    end
  end

  def test_the_write_client_sends_a_delete_without_a_body
    # Given: a local server that answers a DELETE with 204 and records the request
    server = TCPServer.new('127.0.0.1', 0)
    seen = []
    thread = Thread.new do
      socket = server.accept
      while (line = socket.gets) && line != "\r\n"
        seen << line.strip
      end
      socket.write("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
      socket.close
    end
    client = VutuvProfile::WriteClient.new(api_base: "http://127.0.0.1:#{server.addr[1]}/api/2.0", token: 'vutuv_pat_SYNTHETIC', timeout: 5)

    # When: a released station is deleted
    client.write('DELETE', '/me/work_experiences/w3', {})
    thread.join
    server.close

    # Then: the request is a DELETE of exactly that path, with no body
    assert_equal 'DELETE /api/2.0/me/work_experiences/w3 HTTP/1.1', seen.first
    refute(seen.any? { |header| header.downcase.start_with?('content-type') })
    refute(seen.any? { |header| header.downcase.match?(/\Acontent-length: [1-9]/) })
  end

  def test_only_apply_asks_for_the_write_token
    # Given: an environment with only a write token, and one with only a read token
    config_path = File.join(@dir, 'vutuv.yaml')
    File.write(config_path, "account: #{ACCOUNT}\napi_base: #{VutuvProfile::PRODUCTION_API}\nlanguage: de\n")
    run = ->(env, apply) { VutuvProfile.sync_run(root: ROOT, config_path: config_path, plan_path: @plan, env: env, apply: apply) }

    # When: the profile is planned without apply, and with apply
    plan_error = assert_raises(VutuvProfile::Error) { run.call({ 'VUTUV_WRITE_TOKEN' => 'vutuv_pat_SYNTHETIC' }, false) }
    apply_error = assert_raises(VutuvProfile::Error) { run.call({ 'VUTUV_TOKEN' => 'vutuv_pat_SYNTHETIC' }, true) }

    # Then: the plan does not take the write token, and apply does not take the read token
    assert_includes plan_error.message, 'Kein Token: VUTUV_TOKEN'
    assert_includes apply_error.message, 'Kein Schreib-Token: VUTUV_WRITE_TOKEN'

    # And: the token the run does not use is dropped before anything else sees the environment
    seen = {}
    both = { 'VUTUV_TOKEN' => 'vutuv_pat_READ', 'VUTUV_WRITE_TOKEN' => 'vutuv_pat_WRITE' }
    capture = lambda do |env, _config, write:|
      seen[write] = env.keys.grep(/TOKEN/)
      raise VutuvProfile::Error, 'stop'
    end
    VutuvProfile::Token.stub(:fetch, capture) do
      [false, true].each { |apply| assert_raises(VutuvProfile::Error) { run.call(both, apply) } }
    end
    assert_equal({ false => ['VUTUV_TOKEN'], true => ['VUTUV_WRITE_TOKEN'] }, seen)
    refute_includes plan_error.message + apply_error.message, 'SYNTHETIC'
  end

  def test_a_source_address_that_is_no_network_handle_stops_the_run
    # Given: a LinkedIn address with a deeper path
    sources = VutuvProfile::Sources.new(root: ROOT, config: @config)
    item = { 'attribute' => 'linkedin_url', 'provider' => 'LinkedIn' }

    # When: the sources are read
    error = assert_raises(VutuvProfile::Error) { sources.send(:social_account, item, 'https://www.linkedin.com/in/erika/details/') }

    # Then: the run fails naming the attribute
    assert_includes error.message, 'linkedin_url: LinkedIn-Adresse lässt sich nicht als Handle abbilden'

    # And: a trailing slash or another host case is the same handle
    assert_equal 'erika', VutuvProfile::Handle.from_url('LinkedIn', 'https://WWW.linkedin.com/in/erika/')
    assert_nil VutuvProfile::Handle.from_url('Mastodon', 'https://social.example/@erika')
  end

  def test_apply_confirms_no_manual_field
    # Given: the confirmations of the manual targets
    confirmations = File.join(ROOT, 'src-content/socialnetwork/confirmations.yaml')
    before = Digest::SHA256.file(confirmations).hexdigest

    # When: the profile is planned with apply
    sync(StubVutuv.new(me: me, sections: sections), apply: true)

    # Then: the confirmations are unchanged
    assert_equal before, Digest::SHA256.file(confirmations).hexdigest
  end
  # --- tags (#186) --------------------------------------------------------------

  def remote_tag(id, name, slug: VutuvProfile::TagName.slug(name), endorsements: 0, honor: false)
    { 'id' => id, 'name' => name, 'slug' => slug, 'endorsements' => endorsements, 'honor' => honor }
  end

  def test_a_selected_skill_is_created_as_a_tag_and_a_second_run_changes_nothing
    # Given: selected skills vutuv does not have, one of them a name vutuv links to a global tag of its own spelling
    @local[:tags] = [{ skill: 'skill_architecture_1', name: 'Domain Driven Design' }, { skill: 'skill_integration_3', name: 'REST API' }]
    client = StubVutuv.new(me: me, sections: sections('tags' => []))

    # When: the profile is planned with apply, and again
    sync(client, apply: true)
    second = sync(client, apply: true)

    # Then: each is created by its name alone
    assert_equal [['POST', '/me/tags', { 'name' => 'Domain Driven Design' }], ['POST', '/me/tags', { 'name' => 'REST API' }]],
                 client.writes.select { |_, path, _| path.include?('tags') }

    # And: the tag vutuv shows as "rest api" is the same tag, so the next run sends nothing
    assert second.converged?
    assert_equal 2, client.writes.count { |_, path, _| path.include?('tags') }
  end

  def test_a_tag_with_endorsements_stays_untouched_while_its_source_is_unchanged
    # Given: a tag with endorsements that matches its skill, and one only on vutuv with endorsements and no release
    @local[:tags] = [{ skill: 'skill_architecture_1', name: 'Domain Driven Design' }]
    remote = [remote_tag('t1', 'domain-driven design', endorsements: 7), remote_tag('t2', 'Kritisches Denken', endorsements: 3)]
    client = StubVutuv.new(me: me, sections: sections('tags' => remote))

    # When: the profile is planned with apply
    sync(client, apply: true)

    # Then: neither is deleted, renamed or created again
    refute(client.writes.any? { |_, path, _| path.include?('tags') })
    assert_includes File.read(@plan), 'Skills (Tags): vutuv `Kritisches Denken | 3 Endorsement(s) [t2]`'
  end

  def test_a_tag_that_only_resembles_a_skill_is_clarified_not_created
    # Given: a skill whose name vutuv holds only with the separators left out
    @local[:tags] = [{ skill: 'skill_methods_docascode', name: 'Docs as Code' }]
    client = StubVutuv.new(me: me, sections: sections('tags' => [remote_tag('t1', 'Docsascode')]))

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: nothing is created or deleted, and the tag is to clarify
    refute(client.writes.any? { |_, path, _| path.include?('tags') })
    assert_includes error.message, 'Nicht vollständig abgeglichen: 1'
    assert_includes File.read(@plan), 'Skills (Tags): Kandidat, Zuordnung zu klären'
  end

  def test_a_tag_vutuv_links_by_its_slug_is_the_selected_skill
    # Given: a selected skill named as the slug of an endorsed tag vutuv shows by another name
    @local[:tags] = [{ skill: 'skill_development_9', name: 'cpp' }]
    client = StubVutuv.new(me: me, sections: sections('tags' => [remote_tag('t1', 'C++', slug: 'cpp', endorsements: 4)]))

    # When: the profile is planned with apply
    sync(client, apply: true)

    # Then: it is the same tag, nothing is created or deleted
    refute(client.writes.any? { |_, path, _| path.include?('tags') })

    # And: a release of that tag stops the run before anything is sent
    @config = @config.merge('delete_tags' => [{ 'vutuv_id' => 't1', 'name' => 'C++', 'endorsements' => 4 }])
    client = StubVutuv.new(me: me, sections: sections('tags' => [remote_tag('t1', 'C++', slug: 'cpp', endorsements: 4)]))
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }
    assert_includes error.message, 'gibt t1 zum Löschen frei, aber ein Skill ist diesem Eintrag zugeordnet'
    assert_empty client.writes
  end

  def test_a_skill_matching_one_tag_by_name_and_another_by_slug_is_ambiguous
    # Given: a selected skill whose key is the name of one tag and the slug of another
    @local[:tags] = [{ skill: 'skill_development_9', name: 'cpp' }]
    remote = [remote_tag('t1', 'CPP', slug: 'cpp_1a2b3c4d'), remote_tag('t2', 'C++', slug: 'cpp')]
    client = StubVutuv.new(me: me, sections: sections('tags' => remote))

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: nothing is created or deleted, and the skill is to clarify
    refute(client.writes.any? { |_, path, _| path.include?('tags') })
    assert_includes error.message, 'Nicht vollständig abgeglichen: 1'
    assert_includes File.read(@plan), 'Skills (Tags): mehrdeutig'
  end

  def test_only_released_tags_are_deleted_before_new_ones_are_created
    # Given: a full profile of 15 tags, 14 of them released with name and endorsements
    remote = (1..14).map { |n| remote_tag("t#{n}", "Alt #{n}") } + [remote_tag('t15', 'Domain Driven Design')]
    @config = @config.merge('delete_tags' => (1..14).map { |n| { 'vutuv_id' => "t#{n}", 'name' => "Alt #{n}", 'endorsements' => 0 } })
    @local[:tags] = [{ skill: 'skill_architecture_1', name: 'Domain Driven Design' },
                     { skill: 'skill_architecture_2', name: 'Clean Architecture' }]
    plan = sync(StubVutuv.new(me: me, sections: sections('tags' => remote.map(&:dup))), apply: false)
    client = StubVutuv.new(me: me, sections: sections('tags' => remote.map(&:dup)))

    # When: the profile is planned with apply
    after = sync(client, apply: true)

    # Then: the 14 released tags are deleted, each before the new tag is created
    tag_writes = client.writes.select { |_, path, _| path.include?('tags') }
    assert_equal (1..14).map { |n| ['DELETE', "/me/tags/t#{n}", {}] } + [['POST', '/me/tags', { 'name' => 'Clean Architecture' }]], tag_writes
    assert after.converged?

    # And: the plan named each deletion by id, name and endorsements
    assert_includes VutuvProfile::Sync.render(ACCOUNT, plan), '`DELETE /me/tags/t1` vutuv `Alt 1 | 0 Endorsement(s) [t1]` · vom Owner zum Löschen freigegeben'

    # And: a release of a tag a skill is matched with stops the run before anything is sent
    @config = @config.merge('delete_tags' => [{ 'vutuv_id' => 't15', 'name' => 'Domain Driven Design', 'endorsements' => 0 }])
    client = StubVutuv.new(me: me, sections: sections('tags' => remote.map(&:dup)))
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }
    assert_includes error.message, 'gibt t15 zum Löschen frei, aber ein Skill ist diesem Eintrag zugeordnet'
    assert_empty client.writes
  end

  def test_two_releases_of_one_entry_stop_the_run_whatever_their_order
    # Given: a released tag, released a second time with an endorsement it does not have, and a released station released twice
    @local[:tags] = [{ skill: 'skill_architecture_1', name: 'Domain Driven Design' }]
    remote = [remote_tag('t1', 'Domain Driven Design'), remote_tag('t9', 'Alt')]
    current = { 'vutuv_id' => 't9', 'name' => 'Alt', 'endorsements' => 0 }
    stale = current.merge('endorsements' => 1)
    station = { 'vutuv_id' => 'w9', 'title' => 'Alt', 'organization' => 'Früher' }
    configs = [{ 'delete_tags' => [current, stale] }, { 'delete_tags' => [stale, current] },
               { 'delete_work_experiences' => [station, station] }]

    configs.each do |releases|
      @config = @config.merge(releases)
      client = StubVutuv.new(me: me, sections: sections('tags' => remote.map(&:dup)))

      # When: the profile is planned with apply
      error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

      # Then: the run stops naming the list and positions, and nothing is sent
      assert_includes error.message, "gibt in #{releases.keys.first} denselben Eintrag mehrfach frei (Freigaben 1 und 2); nichts gesendet"
      assert_empty client.writes
      @config = @config.except(*releases.keys)
    end
  end

  def test_a_tag_release_to_clarify_stops_the_run_before_the_first_write
    # Given: released tags, one endorsed since its release and one an honor tag, and a new selected skill
    remote = (1..12).map { |n| remote_tag("t#{n}", "Alt #{n}") } +
             [remote_tag('t13', 'Gewachsen', endorsements: 1), remote_tag('t14', 'Ehrung', honor: true), remote_tag('t15', 'Domain Driven Design')]
    @config = @config.merge('delete_tags' => (1..14).map do |n|
      { 'vutuv_id' => "t#{n}", 'name' => { 13 => 'Gewachsen', 14 => 'Ehrung' }.fetch(n, "Alt #{n}"), 'endorsements' => 0 }
    end)
    @local[:tags] = [{ skill: 'skill_architecture_1', name: 'Domain Driven Design' },
                     { skill: 'skill_architecture_2', name: 'Clean Architecture' }]
    client = StubVutuv.new(me: me, sections: sections('tags' => remote.map(&:dup)))

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: nothing is sent, not even a request of another section
    assert_includes error.message, '2 Freigabe(n) in delete_tags zu klären; nichts gesendet'
    assert_empty client.writes

    # And: the plan shows both releases to clarify and that apply sends nothing
    text = File.read(@plan)
    assert_includes text, 'Skills (Tags): Freigabe zum Löschen zu klären: vutuv `Gewachsen | 1 Endorsement(s) [t13]`'
    assert_includes text, 'Honor-Tag, nur ein Admin von vutuv kann ihn entfernen'
    assert_includes text, 'Mit `-Papply` wird nichts gesendet, solange eine Freigabe in `delete_tags` zu klären ist (2).'
  end

  def test_a_tag_name_vutuv_refuses_stops_the_run_before_a_released_tag_is_deleted
    # Given: a released tag and a selected skill named as a web address
    @config = @config.merge('delete_tags' => [{ 'vutuv_id' => 't9', 'name' => 'Alt', 'endorsements' => 0 }])
    @local[:tags] = [{ skill: 'skill_architecture_1', name: 'Domain Driven Design' }, { skill: 'skill_architecture_2', name: 'https://erika.example' }]
    client = StubVutuv.new(me: me, sections: sections('tags' => [remote_tag('t1', 'Domain Driven Design'), remote_tag('t9', 'Alt')]))

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: the run stops naming the field, and nothing is deleted or created
    assert_includes error.message, 'Plan: POST /me/tags: name ist eine Web- oder E-Mail-Adresse, vutuv lehnt ihn ab; nichts geschrieben'
    assert_empty client.writes
  end

  def test_a_plan_with_more_tags_than_vutuv_allows_stops_before_the_first_write
    # Given: a full profile of 15 tags without a release and a new selected skill
    remote = (1..15).map { |n| remote_tag("t#{n}", "Alt #{n}") }
    @local[:tags] = [{ skill: 'skill_architecture_2', name: 'Clean Architecture' }]
    client = StubVutuv.new(me: me, sections: sections('tags' => remote))

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: the run stops naming the limit, and nothing is sent
    assert_includes error.message, 'das Profil hätte danach 16 Tags, vutuv erlaubt höchstens 15'
    assert_empty client.writes
  end

  def test_a_tag_release_is_confirmed_again_right_before_its_delete
    # Given: a released tag that is endorsed while the writes before it run
    @config = @config.merge('delete_tags' => [{ 'vutuv_id' => 't9', 'name' => 'Alt', 'endorsements' => 0 }])
    remote = [remote_tag('t1', 'Domain Driven Design'), remote_tag('t9', 'Alt')]
    endorse = ->(sections) { sections['tags'].find { |tag| tag['id'] == 't9' }['endorsements'] = 1 }
    client = StubVutuv.new(me: me, sections: sections('tags' => remote), after_write: endorse)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: the tag is not deleted, no tag is created, and the run stops naming it
    refute(client.writes.any? { |_, path, _| path.include?('tags') })
    assert_includes error.message, '/me/tags/t9: 1 Freigabe(n) in delete_tags sind vor dem Löschen nicht mehr bestätigt'
  end

  def test_a_missing_skill_source_deletes_no_tag
    # Given: released tags, and a skills matrix that yields no tag
    @config = @config.merge('delete_tags' => [{ 'vutuv_id' => 't1', 'name' => 'Domain Driven Design', 'endorsements' => 0 }])
    @local[:tags] = []
    client = StubVutuv.new(me: me, sections: sections)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: the run stops before anything is sent
    assert_includes error.message, 'Keine Quelleinträge für tags'
    assert_empty client.writes
  end

  # --- publications (#187) ------------------------------------------------------

  def test_a_selected_publication_is_created_and_a_second_run_changes_nothing
    # Given: a publication of the CV selection vutuv does not have
    client = StubVutuv.new(me: me, sections: sections('publications' => []))

    # When: the profile is planned with apply, and again
    sync(client, apply: true)
    second = sync(client, apply: true)

    # Then: it is created with title, address, publisher, year, month and description, and no follower is told
    assert_equal [['POST', '/me/publications', { 'title' => 'Ein Artikel', 'url' => 'https://erika.example/a.html', 'publisher' => 'erika.example',
                                                 'published_year' => 2026, 'published_month' => 2, 'description' => 'Worum es geht.' }]],
                 client.writes.select { |_, path, _| path.include?('publications') }
    refute(client.writes.any? { |_, _, body| body.key?('announce_to_followers?') })

    # And: the next run sends nothing
    assert second.converged?
    assert_equal 1, client.writes.count { |_, path, _| path.include?('publications') }
  end

  def test_an_assigned_publication_with_a_changed_address_and_title_is_patched
    # Given: a publication assigned by vutuv_id whose address and title changed in the sources
    @local[:publications] = [@local[:publications].first.merge(title: 'Ein neuer Titel', url: 'https://erika.example/neu.html', vutuv_id: 'p1')]
    client = StubVutuv.new(me: me, sections: sections)

    # When: the profile is planned with apply
    after = sync(client, apply: true)

    # Then: exactly that entry is patched with the fields that differ, and nothing is created
    assert_equal [['PATCH', '/me/publications/p1', { 'title' => 'Ein neuer Titel', 'url' => 'https://erika.example/neu.html' }]],
                 client.writes.select { |_, path, _| path.include?('publications') }
    assert after.converged?
  end

  def test_a_changed_address_without_an_assignment_is_clarified_not_created
    # Given: a publication whose address changed in the sources, without an assignment, under its title on vutuv
    @local[:publications] = [@local[:publications].first.merge(url: 'https://erika.example/neu.html')]
    client = StubVutuv.new(me: me, sections: sections)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: nothing is created or patched, and the entry is to clarify
    refute(client.writes.any? { |_, path, _| path.include?('publications') })
    assert_includes error.message, 'Nicht vollständig abgeglichen: 1'
    assert_includes File.read(@plan), 'Veröffentlichungen: Kandidat, Zuordnung zu klären'
  end

  def test_a_publication_several_entries_could_be_is_not_written
    # Given: two vutuv entries under the address of one source publication
    client = StubVutuv.new(me: me, sections: sections('publications' => [remote_publication('p1', title: 'Alt'), remote_publication('p2', title: 'Älter')]))

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: neither is patched, nothing is created, and the entry is ambiguous
    refute(client.writes.any? { |_, path, _| path.include?('publications') })
    assert_includes error.message, 'Nicht vollständig abgeglichen: 1'
    assert_includes File.read(@plan), 'Veröffentlichungen: mehrdeutig'
  end

  def test_an_entry_assigned_to_a_publication_that_left_the_selection_is_not_taken_over
    # Given: the entry p1 still assigned to a source the CV no longer selects, and a new publication under its address
    @local[:publications] = [@local[:publications].first.merge(source: 'ART-102-neu', title: 'Ein neuer Artikel', taken: ['p1'])]
    client = StubVutuv.new(me: me, sections: sections)

    # When: the profile is planned with apply
    error = assert_raises(VutuvProfile::Error) { sync(client, apply: true) }

    # Then: p1 is neither patched nor is a second entry created, and the new publication is to clarify
    refute(client.writes.any? { |_, path, _| path.include?('publications') })
    assert_includes error.message, 'Nicht vollständig abgeglichen: 1'
    assert_includes File.read(@plan), 'Veröffentlichungen: Kandidat, Zuordnung zu klären'
  end

  def test_a_publication_that_left_the_cv_selection_stays_on_vutuv
    # Given: a vutuv entry of a publication the CV no longer selects
    gone = remote_publication('p9', title: 'Ein älterer Artikel', url: 'https://erika.example/alt.html', published: '2025-05')
    client = StubVutuv.new(me: me, sections: sections('publications' => [remote_publication('p1'), gone]))

    # When: the profile is planned with apply
    sync(client, apply: true)

    # Then: it is neither deleted nor changed, and the plan names it as only on vutuv
    refute(client.writes.any? { |_, path, _| path.include?('publications') })
    assert_includes File.read(@plan), 'Veröffentlichungen: vutuv `Ein älterer Artikel | erika.example | 2025-05 | https://erika.example/alt.html [p9]`'
  end
end
