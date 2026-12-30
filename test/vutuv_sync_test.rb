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
  class StubVutuv
    attr_reader :requests

    def initialize(me:, sections:, fail_on: nil, failure: nil, reads_fail_after_failure: false)
      @me = me
      @sections = sections
      @fail_on = fail_on
      @failure = failure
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

        apply(method, path, body)
        @reads_failing = @reads_fail_after_failure
        raise VutuvProfile::WriteError.new("#{method} #{path}: Ausgang unbekannt (Net::ReadTimeout)", unknown: true)
      end
      apply(method, path, body)
    end

    private

    def apply(method, path, body)
      case [method, path]
      in ['PATCH', '/me'] then @me['headline_markdown'] = body['headline']
      in ['POST', '/me/links'] then @sections['links'] << { 'id' => id, 'url' => body['value'], 'description' => body['description'] }
      in ['POST', '/me/social_media_accounts']
        @sections['social_media_accounts'] << { 'id' => id, 'provider' => body['provider'], 'url' => address(body) }
      in ['POST', '/me/messengers'] then @sections['messengers'] << { 'id' => id, 'provider' => body['provider'], 'contact' => body['value'] }
      in ['PATCH', %r{\A/me/messengers/(.+)\z}]
        entry = find('messengers', path)
        entry['provider'] = body['provider'] if body.key?('provider')
        entry['contact'] = body['value'] if body.key?('value')
      in ['PATCH', %r{\A/me/links/(.+)\z}]
        entry = find('links', path)
        entry['url'] = body['value'] if body.key?('value')
        entry['description'] = body['description'] if body.key?('description')
      in ['PATCH', %r{\A/me/social_media_accounts/(.+)\z}]
        entry = find('social_media_accounts', path)
        entry['provider'] = body['provider'] if body.key?('provider')
        entry['url'] = address(entry.merge(body)) if body.key?('value')
      end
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
      work_experiences: [{ title: 'Architektin', organization: 'Beispiel', start_year: 2015, end_year: nil }],
      links: [{ url: 'https://erika.example/kontakt', description: 'Kontakt' }],
      social_media_accounts: [{ provider: 'GitHub', handle: 'erika', url: 'https://github.com/erika' }],
      messengers: [{ provider: 'Threema', contact: 'ERIKA123' }],
      tags: [{ name: 'Domain Driven Design' }],
      publications: [{ title: 'Ein Artikel', url: 'https://erika.example/a.html', published_year: 2026 }]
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
      'work_experiences' => [{ 'id' => 'w1', 'title' => 'Architektin', 'organization' => 'Beispiel', 'start' => '2015-03', 'end' => nil }],
      'links' => [],
      'social_media_accounts' => [{ 'id' => 's1', 'provider' => 'GitHub', 'url' => 'https://github.com/erika-alt' }],
      'messengers' => [{ 'id' => 'm1', 'provider' => 'Threema', 'contact' => 'ERIKA123' }],
      'tags' => [{ 'id' => 't1', 'name' => 'Domain Driven Design' }],
      'publications' => []
    }.merge(overrides)
  end

  def sync(client, apply:, env: PRIVACY_ENV)
    local = @local
    sources = Object.new
    sources.define_singleton_method(:read) { local }
    VutuvProfile::Sources.stub(:new, sources) do
      VutuvProfile.sync(root: ROOT, config: @config, client: client, plan_path: @plan, env: env, apply: apply)
    end
  end

  def planned(plan) = plan.ops.map { |op| [op.method, op.path, op.body] }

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
    assert after.empty?
    assert_includes File.read(@plan), 'Stand nach dem Schreiben'

    # And: the network account is written as provider and handle
    assert_equal({ 'value' => 'erika' }, client.writes.last[2])

    # And: a second run with unchanged data sends no request
    written = client.writes.size
    assert sync(client, apply: true).empty?
    assert_equal written, client.writes.size
  end

  def test_a_messenger_is_written_as_provider_and_contact
    # Given: a profile without a messenger, and one whose Threema id differs from the source
    @local[:headline] = '🌱 Architektin'
    @local[:social_media_accounts] = [{ provider: 'GitHub', handle: 'erika-alt', url: 'https://github.com/erika-alt' }]
    @local[:links] = []
    empty = StubVutuv.new(me: me, sections: sections('messengers' => []))
    other = StubVutuv.new(me: me, sections: sections('messengers' => [{ 'id' => 'm1', 'provider' => 'Threema', 'contact' => 'ALT45678' }]))
    @local[:links] = [{ url: 'https://erika.example/kontakt', description: 'Kontakt' }]
    [empty, other].each { |client| client.instance_variable_get(:@sections)['links'] << { 'id' => 'l1', 'url' => 'https://erika.example/kontakt', 'description' => 'Kontakt' } }

    # When: the profile is planned with apply
    sync(empty, apply: true)
    sync(other, apply: true)

    # Then: the missing messenger is created and the differing one is patched, each with provider and contact only
    assert_equal [['POST', '/me/messengers', { 'provider' => 'Threema', 'value' => 'ERIKA123' }]], empty.writes
    assert_equal [['PATCH', '/me/messengers/m1', { 'value' => 'ERIKA123' }]], other.writes

    # And: a Threema address that is no contact id stops the run
    sources = VutuvProfile::Sources.new(root: ROOT, config: @config)
    error = assert_raises(VutuvProfile::Error) do
      sources.send(:messenger, { 'attribute' => 'threema_url', 'provider' => 'Threema' }, 'https://threema.example/ERIKA123')
    end
    assert_includes error.message, 'threema_url: Threema-Adresse lässt sich nicht als Kontakt abbilden'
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
    plan = sync(client, apply: true)

    # Then: neither gets a request, and the candidate is listed to clarify
    assert_empty client.writes
    assert plan.empty?
    text = File.read(@plan)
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
    assert_includes error.message, 'vutuv_id gone nennt keinen Eintrag'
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
    # Given: a request with a field the allowlist does not name, and a description longer than vutuv accepts
    op = ->(body, method: 'POST', path: '/me/links') { VutuvProfile::Sync::Op.new(method: method, path: path, body: body) }
    plan = ->(*ops) { VutuvProfile::Sync::Plan.new(ops: ops, open: [], untouched: []) }
    cases = {
      'announce_to_followers?' => plan.call(op.call({ 'value' => 'https://erika.example', 'announce_to_followers?' => 'true' })),
      'länger als 45 Zeichen' => plan.call(op.call({ 'value' => 'https://erika.example', 'description' => 'x' * 46 })),
      'provider ist länger als 255 Zeichen' => plan.call(op.call({ 'provider' => 'x' * 256, 'value' => 'erika' },
                                                                 path: '/me/social_media_accounts')),
      'nicht in der Allowlist' => plan.call(op.call({ 'value' => 'x' }, method: 'POST', path: '/me/tags'))
    }

    cases.each do |message, invalid|
      # When: the plan is validated
      error = assert_raises(VutuvProfile::Error, message) { VutuvProfile::Sync.validate!(invalid) }

      # Then: both stop the run naming request and field
      assert_includes error.message, message
      assert_includes error.message, 'nichts geschrieben'
    end

    # And: every field the allowlist names has a limit, so no field reaches vutuv unchecked
    allowed_fields = VutuvProfile::Sync::ALLOWED.flat_map(&:last).uniq
    assert_empty allowed_fields - VutuvProfile::Sync::LIMITS.keys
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
end
