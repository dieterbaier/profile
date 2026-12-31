#!/usr/bin/env ruby
# frozen_string_literal: true

# Writes the headline, the links, the network accounts and the messengers of
# the vutuv.de profile from the public profile sources (#181, slice #184,
# ADR-014).
#
# Every run reads the profile fresh, compares it with the sources the way
# checkVutuvProfile does (scripts/vutuv-profile.rb) and derives a plan from that
# comparison, never from an earlier report. Without --apply it writes the plan
# to --plan and stops. With --apply it sends the plan, one request at a time,
# and reads the profile again afterwards: an unchanged second run plans
# nothing.
#
#   plan   writes the plan to --plan (default build/vutuv/plan.md)
#   plan --apply   also sends it, with the write token
#
# It fails closed and writes only what it is sure of:
# * only proven identities are written; a candidate or an ambiguous entry is
#   listed to clarify and gets no request, an entry only on vutuv none at all;
# * every request must be one the allowlist names, with exactly its fields;
# * the whole plan passes the privacy gate (ADR-013) before the first write,
#   and so does every plan computed after a failure;
# * a write that fails, or whose outcome is unknown, stops the run. Nothing is
#   repeated: the profile is read again and the remaining plan is written for
#   the owner, who decides on the next run.
# No message carries the token, a response body or a private value.

require_relative 'vutuv-profile'

module VutuvProfile
  # A write the server refused, or one that may or may not have happened.
  class WriteError < Error
    def initialize(message, unknown:)
      super(message)
      @unknown = unknown
    end

    def unknown? = @unknown
  end

  # The client of a run that writes. It reads like the read-only client and
  # sends the requests of a plan; it never retries one.
  class WriteClient < ReadOnlyClient
    METHODS = { 'POST' => Net::HTTP::Post, 'PATCH' => Net::HTTP::Patch, 'DELETE' => Net::HTTP::Delete }.freeze

    # Sends one planned request. A 4xx is a refusal: vutuv changed nothing,
    # and the message names the status and, of the fields vutuv objected to,
    # only those the request carried. A 5xx, a lost connection after the
    # request left, or an answer that cannot be read makes the outcome
    # unknown: the write may have happened. No message carries a value.
    def write(method, path, body)
      uri = URI("#{@api_base}#{path}")
      request = METHODS.fetch(method).new(uri)
      request['Authorization'] = "Bearer #{@token}"
      request['Accept'] = 'application/json'
      unless method == 'DELETE'
        request['Content-Type'] = 'application/json'
        request.body = JSON.generate(body)
      end
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                                     open_timeout: @timeout, read_timeout: @timeout) do |http|
        http.max_retries = 0
        http.request(request)
      end
      return if response.is_a?(Net::HTTPSuccess)

      code = response.code.to_s
      if code.start_with?('4')
        raise WriteError.new("#{method} #{path}: HTTP #{code}#{refused_fields(response, body.keys)}", unknown: false)
      end

      raise WriteError.new("#{method} #{path}: HTTP #{code}, Ausgang unbekannt", unknown: true)
    rescue WriteError
      raise
    rescue Net::OpenTimeout, SocketError, Errno::ECONNREFUSED => e
      raise WriteError.new("#{method} #{path}: nicht gesendet (#{e.class})", unknown: false)
    rescue StandardError => e
      raise WriteError.new("#{method} #{path}: Ausgang unbekannt (#{e.class})", unknown: true)
    end

    private

    # The field names of a problem document, as far as the request carried
    # them; any other key, and any body that is not the documented shape,
    # adds nothing.
    def refused_fields(response, sent)
      errors = JSON.parse(response.body.to_s)
      errors = errors.is_a?(Hash) ? errors['errors'] : nil
      named = errors.is_a?(Hash) ? errors.keys.map(&:to_s) & sent : []
      named.empty? ? '' : " (Felder: #{named.sort.join(', ')})"
    rescue JSON::ParserError
      ''
    end
  end

  module Sync
    SECTIONS = %i[headline links social_media_accounts messengers work_experiences tags publications].freeze

    # The value a field may carry: text up to a length, a year vutuv accepts
    # (1920 up to the current year, Vutuv.ChangesetHelpers.validate_period), a
    # year or null for an open end, text or null for a station without a
    # description (#192), or null only. A month is only ever
    # removed (owner decision, #185), so null is all it may carry.
    TEXT = ->(max) { [:text, max] }
    TEXT_OR_NULL = ->(max) { [:text_or_null, max] }
    YEAR = [:year].freeze
    YEAR_OR_NULL = [:year_or_null].freeze
    NULL = [:null].freeze
    TAG_NAME = [:tag_name].freeze
    # A publication's year runs one ahead ("in press"), from 1900; its month
    # is 1 to 12 or null, and only with a year (Vutuv.Profiles.Publication).
    PUBLISHED_YEAR = [:published_year].freeze
    MONTH_OR_NULL = [:month_or_null].freeze
    ADDRESS = ->(max) { [:address, max] }
    STATION_ID = '[A-Za-z0-9-]+'

    # Every request a plan may hold, with exactly the fields it may carry and
    # the value each may have (vutuv.de/developers/reference; messengers and
    # stations from the vutuv source, e85a67d: Vutuv.Accounts.User,
    # Vutuv.Profiles.Url, SocialMediaAccount, Messenger, WorkExperience).
    # Checked here, so a plan that would be refused halfway is refused before
    # the first write. A POST carries every field of its endpoint, a PATCH at
    # least one, a DELETE none. Anything else, such as announce_to_followers?
    # or a station's kind, stops the run.
    STATION_FIELDS = { 'title' => TEXT.call(255), 'organization' => TEXT.call(255), 'description' => TEXT_OR_NULL.call(10_000),
                       'start_year' => YEAR, 'end_year' => YEAR_OR_NULL }.freeze
    # Authors stay empty (owner decision, #187); announce_to_followers? is never sent.
    PUBLICATION_FIELDS = { 'title' => TEXT.call(255), 'url' => ADDRESS.call(2048), 'publisher' => TEXT_OR_NULL.call(255),
                           'published_year' => PUBLISHED_YEAR, 'published_month' => MONTH_OR_NULL,
                           'description' => TEXT_OR_NULL.call(10_000) }.freeze
    ALLOWED = [
      ['PATCH', %r{\A/me\z}, { 'headline' => TEXT.call(255) }],
      ['POST', %r{\A/me/links\z}, { 'value' => TEXT.call(255), 'description' => TEXT.call(45) }],
      ['PATCH', %r{\A/me/links/#{STATION_ID}\z}, { 'value' => TEXT.call(255), 'description' => TEXT.call(45) }],
      ['POST', %r{\A/me/social_media_accounts\z}, { 'provider' => TEXT.call(255), 'value' => TEXT.call(255) }],
      ['PATCH', %r{\A/me/social_media_accounts/#{STATION_ID}\z}, { 'provider' => TEXT.call(255), 'value' => TEXT.call(255) }],
      ['POST', %r{\A/me/messengers\z}, { 'provider' => TEXT.call(255), 'value' => TEXT.call(255) }],
      ['PATCH', %r{\A/me/messengers/#{STATION_ID}\z}, { 'provider' => TEXT.call(255), 'value' => TEXT.call(255) }],
      ['POST', %r{\A/me/work_experiences\z}, STATION_FIELDS],
      ['PATCH', %r{\A/me/work_experiences/#{STATION_ID}\z}, STATION_FIELDS.merge('start_month' => NULL, 'end_month' => NULL)],
      ['DELETE', %r{\A/me/work_experiences/#{STATION_ID}\z}, {}],
      # A tag is created or linked by its name alone (VutuvWeb.ApiV2.TagController).
      ['POST', %r{\A/me/tags\z}, { 'name' => TAG_NAME }],
      ['DELETE', %r{\A/me/tags/#{STATION_ID}\z}, {}],
      ['POST', %r{\A/me/publications\z}, PUBLICATION_FIELDS],
      ['PATCH', %r{\A/me/publications/#{STATION_ID}\z}, PUBLICATION_FIELDS]
    ].freeze

    Op = Struct.new(:method, :path, :body, :section, :local, :remote, :note, keyword_init: true)
    # No request is not the same as reconciled: an entry to clarify is still
    # open, and a run that leaves one does not end as a success.
    # A tag release that is to clarify holds back the whole run (owner
    # decision, #186): the tags are replaced as one set, deleted before they
    # are created, and a release that no longer holds means the set is not
    # the one the owner released.
    Plan = Struct.new(:ops, :open, :untouched, keyword_init: true) do
      def no_requests? = ops.empty?
      def converged? = ops.empty? && open.empty?
      def held_tag_releases = open.select { |row| row[:section] == :tags && row[:status] == :release_changed }
    end

    module_function

    # Reads, compares and plans. Raises before anything is sent when a read is
    # incomplete, a request falls outside the allowlist or a limit, or the plan
    # would carry a private value.
    def plan(root:, config:, client:, env:, publications: nil)
      local = Sources.require_inventory!(Sources.new(root: root, config: config, publications: publications).read)
      remote = Remote.new(client, config.fetch('account')).read
      comparison = Compare.all(local, remote).slice(*SECTIONS)
      plan = build(comparison, deletions: deletions(config), tag_count: remote[:tags].size)
      validate!(plan)
      # The gate reads text. The rendered plan holds the bodies as JSON, where
      # a tab or a line break is an escape and could hide a value; the values
      # as they are sent are checked on their own.
      Privacy.check!(payload_values(plan), env, what: 'Der Plan', consequence: 'nichts geschrieben')
      Privacy.check!(render(config.fetch('account'), plan), env, what: 'Der Plan', consequence: 'nichts geschrieben')
      plan
    end

    def payload_values(plan)
      plan.ops.flat_map { |op| [op.path, *op.body.values] }.join("\n")
    end

    # What the owner releases for deletion, per section: the id and what the
    # entry showed when released, a station its title and organization (#185),
    # a tag its name and the number of its endorsements (#186), because tags
    # carry endorsements.
    RELEASES = {
      work_experiences: { key: 'delete_work_experiences', fields: %w[title organization], path: '/me/work_experiences',
                          claimant: 'eine Station' },
      tags: { key: 'delete_tags', fields: %w[name endorsements], path: '/me/tags', claimant: 'ein Skill' }
    }.freeze

    # One release per entry: of two for the same id the first would be
    # planned and the second, maybe no longer true, never looked at, so a
    # second release stops the run whatever their order.
    def deletions(config)
      RELEASES.flat_map do |section, rule|
        released = Array(config[rule[:key]]).map do |item|
          fields = item.is_a?(Hash) ? item.slice('vutuv_id', *rule[:fields]) : {}
          fields = fields.transform_values { |value| value.is_a?(Integer) ? value : value.to_s.strip }
          valid = fields.size == rule[:fields].size + 1 && fields.values.none?('') && fields['vutuv_id'].to_s.match?(ID_FORMAT)
          valid &&= fields['endorsements'].is_a?(Integer) if section == :tags
          raise Error, "vutuv.yaml: jede Freigabe in #{rule[:key]} braucht vutuv_id, #{rule[:fields].join(' und ')}." unless valid

          fields.merge('section' => section)
        end
        ids = released.map { |fields| fields['vutuv_id'] }
        twice = ids.tally.find { |_, count| count > 1 }&.first
        if twice
          at = ids.each_index.select { |index| ids[index] == twice }.map(&:next)
          raise Error, "vutuv.yaml gibt in #{rule[:key]} denselben Eintrag mehrfach frei (Freigaben #{at.join(' und ')}); nichts gesendet."
        end
        released
      end
    end

    # Requests for what is new or changed, then the released deletions. A
    # deletion is planned only for an entry that a fresh read shows unclaimed
    # with what was released; one that changed since, or an honor tag, is to
    # clarify, one vutuv no longer has needs nothing. Order: released tags are
    # deleted before new ones are created, since a profile holds MAX_TAGS at
    # most; released stations go last. A plan that would leave more tags than
    # vutuv allows stops here.
    def build(comparison, deletions: [], tag_count: nil)
      ops = []
      open = []
      untouched = []
      comparison.each do |section, rows|
        rows.each do |row|
          case row.status
          when :new, :changed then ops << operation(section, row)
          when :candidate, :ambiguous then open << row.to_h.merge(section: section)
          when :remote_only then untouched << row.to_h.merge(section: section)
          end
        end
      end
      deletions.each { |released| plan_deletion(comparison, released, ops, open, untouched) }
      check_tag_count!(ops, tag_count) if tag_count
      order = ->(op) { { ['DELETE', :tags] => 1, ['POST', :tags] => 2, ['DELETE', :work_experiences] => 3 }.fetch([op.method, op.section], 0) }
      Plan.new(ops: ops.each_with_index.sort_by { |op, index| [order.call(op), index] }.map(&:first), open: open, untouched: untouched)
    end

    def plan_deletion(comparison, released, ops, open, untouched)
      section = released['section']
      rule = RELEASES.fetch(section)
      id = released['vutuv_id']
      claimed = comparison.fetch(section, []).flat_map { |row| row.status == :remote_only ? [] : [row.remote&.dig(:id), *row.candidates] }
      if claimed.include?(id)
        raise Error, "vutuv.yaml gibt #{id} zum Löschen frei, aber #{rule[:claimant]} ist diesem Eintrag zugeordnet oder ähnlich."
      end

      row = untouched.find { |item| item[:section] == section && item[:remote][:id] == id }
      return unless row

      untouched.delete(row)
      remote = row[:remote]
      if remote[:honor]
        open << row.merge(status: :release_changed, note: 'Honor-Tag, nur ein Admin von vutuv kann ihn entfernen')
      elsif rule[:fields].all? { |field| remote[field.to_sym] == released[field] }
        ops << Op.new(method: 'DELETE', path: "#{rule[:path]}/#{id}", body: {}, section: section, remote: remote,
                      note: 'vom Owner zum Löschen freigegeben')
      else
        open << row.merge(status: :release_changed, note: 'zum Löschen freigegeben, seither auf vutuv verändert')
      end
    end

    def check_tag_count!(ops, tag_count)
      count = tag_count + ops.count { |op| op.section == :tags && op.method == 'POST' } -
              ops.count { |op| op.section == :tags && op.method == 'DELETE' }
      return if count <= MAX_TAGS

      raise Error, "Plan: das Profil hätte danach #{count} Tags, vutuv erlaubt höchstens #{MAX_TAGS}; nichts geschrieben."
    end

    def operation(section, row)
      case section
      when :headline
        Op.new(method: 'PATCH', path: '/me', body: { 'headline' => row.local[:headline] }, section: section,
               local: row.local, remote: row.remote)
      when :links
        body = { 'value' => row.local[:url], 'description' => row.local[:description] }
        entry(section, '/me/links', row, body, url_field: 'value')
      when :social_media_accounts
        body = { 'provider' => row.local[:provider], 'value' => row.local[:handle] }
        entry(section, '/me/social_media_accounts', row, body, url_field: 'value')
      when :messengers
        body = { 'provider' => row.local[:provider], 'value' => row.local[:contact] }
        entry(section, '/me/messengers', row, body, url_field: 'value')
      when :work_experiences
        station(row)
      when :tags
        Op.new(method: 'POST', path: '/me/tags', body: { 'name' => row.local[:name] }, section: section, local: row.local)
      when :publications
        publication(row)
      end
    end

    # A new station carries role, organization, description and years; kind
    # stays vutuv's default (employment) and no follower is told. A changed
    # one is patched with the fields that differ, a month on vutuv set to
    # null.
    def station(row)
      local = row.local
      body = { 'title' => local[:title], 'organization' => local[:organization], 'description' => local[:description],
               'start_year' => local[:start_year], 'end_year' => local[:end_year] }
      if row.status == :new
        return Op.new(method: 'POST', path: '/me/work_experiences', body: body, section: :work_experiences, local: local)
      end

      remote = row.remote
      body = body.merge('start_month' => nil, 'end_month' => nil).reject { |field, value| remote[field.to_sym] == value }
      Op.new(method: 'PATCH', path: "/me/work_experiences/#{remote[:id]}", body: body, section: :work_experiences,
             local: local, remote: remote)
    end

    # A new publication carries title, address, publisher, year, month and
    # description, and no follower is told; a changed one is patched with the
    # fields that differ, the address compared as a link is.
    def publication(row)
      local = row.local
      body = { 'title' => local[:title], 'url' => local[:url], 'publisher' => local[:publisher],
               'published_year' => local[:published_year], 'published_month' => local[:published_month],
               'description' => local[:description] }
      return Op.new(method: 'POST', path: '/me/publications', body: body, section: :publications, local: local) if row.status == :new

      remote = row.remote
      body = body.reject { |field, value| Compare.same_link_field?(field.to_sym, value, remote[field.to_sym]) }
      Op.new(method: 'PATCH', path: "/me/publications/#{remote[:id]}", body: body, section: :publications, local: local, remote: remote)
    end

    # A new entry is created with all its fields; a changed one is patched
    # with the fields that differ. Changing the address of a verified entry
    # drops vutuv's verification mark, so the plan says so.
    def entry(section, collection, row, body, url_field:)
      return Op.new(method: 'POST', path: collection, body: body, section: section, local: row.local) if row.status == :new

      remote = row.remote
      changed = body.reject { |field, value| field == url_field ? same_value?(section, row) : remote_value(remote, field) == value }
      note = remote[:verified] && changed.key?(url_field) ? 'vutuv entfernt dabei die Verifizierung dieses Eintrags' : nil
      Op.new(method: 'PATCH', path: "#{collection}/#{remote[:id]}", body: changed, section: section,
             local: row.local, remote: remote, note: note)
    end

    def same_value?(section, row)
      case section
      when :social_media_accounts then row.local[:handle] == row.remote[:handle]
      when :messengers then row.local[:contact] == row.remote[:contact]
      else
        Compare.url_key(row.local[:url]) == Compare.url_key(row.remote[:url])
      end
    end

    def remote_value(remote, field)
      { 'description' => remote[:description], 'provider' => remote[:provider] }[field]
    end

    # A request outside the allowlist is named by its method only: its path
    # may hold an id the allowlist did not vouch for. A POST carries every
    # field of its endpoint, a PATCH at least one.
    def validate!(plan)
      plan.ops.each do |op|
        allowed = ALLOWED.find { |method, path, _| method == op.method && op.path.match?(path) }
        raise Error, "Plan: ein #{op.method} steht nicht in der Allowlist; nichts geschrieben." unless allowed
        raise Error, "Plan: #{op.method} #{op.path} ohne Felder; nichts geschrieben." if op.body.empty? && op.method != 'DELETE'

        extra = op.body.keys - allowed[2].keys
        unless extra.empty?
          names = extra.map { |field| field.to_s.match?(/\A[a-z_?]{1,40}\z/) ? field : '(unbekannt)' }
          raise Error, "Plan: #{op.method} #{op.path} mit nicht erlaubten Feldern #{names.join(', ')}; nichts geschrieben."
        end
        missing = op.method == 'POST' ? allowed[2].keys - op.body.keys : []
        raise Error, "Plan: #{op.method} #{op.path} ohne Pflichtfeld #{missing.join(', ')}; nichts geschrieben." unless missing.empty?

        op.body.each { |field, value| check_value!(op, field, value, allowed[2].fetch(field)) }
        check_period!(op) if op.section == :work_experiences && op.method != 'DELETE'
        check_published!(op) if op.path.start_with?('/me/publications')
      end
    end

    # vutuv refuses a station that ends before it starts
    # (Vutuv.ChangesetHelpers.validate_dates, e85a67d). A PATCH carries only
    # the years that change, so the period checked is the one the entry has
    # once the patch is applied. An open end is a period.
    def check_period!(op)
      start_year = op.body.key?('start_year') ? op.body['start_year'] : op.remote&.fetch(:start_year, nil)
      end_year = op.body.key?('end_year') ? op.body['end_year'] : op.remote&.fetch(:end_year, nil)
      return if start_year.nil? || end_year.nil? || start_year <= end_year

      raise Error, "Plan: #{op.method} #{op.path}: der Zeitraum endet vor seinem Beginn; nichts geschrieben."
    end

    # vutuv refuses a month without a year (Publication.validate_dates). A
    # PATCH carries only what changes, so the date checked is the one the
    # entry has once the patch is applied.
    def check_published!(op)
      year = op.body.key?('published_year') ? op.body['published_year'] : op.remote&.fetch(:published_year, nil)
      month = op.body.key?('published_month') ? op.body['published_month'] : op.remote&.fetch(:published_month, nil)
      return if month.nil? || year

      raise Error, "Plan: #{op.method} #{op.path}: ein Monat ohne Jahr; nichts geschrieben."
    end

    def check_value!(op, field, value, (kind, max))
      where = "Plan: #{op.method} #{op.path}: #{field}"
      case kind
      when :text, :text_or_null
        return if kind == :text_or_null && value.nil?

        raise Error, "#{where} ist leer; nichts geschrieben." unless value.is_a?(String) && !value.strip.empty?
        raise Error, "#{where} ist länger als #{max} Zeichen; nichts geschrieben." if value.length > max
      when :year, :year_or_null
        return if kind == :year_or_null && value.nil?

        unless value.is_a?(Integer) && value.between?(1920, Time.now.year)
          raise Error, "#{where} ist kein Jahr zwischen 1920 und #{Time.now.year}; nichts geschrieben."
        end
      when :null
        raise Error, "#{where} darf nur entfernt werden; nichts geschrieben." unless value.nil?
      when :published_year
        unless value.is_a?(Integer) && value.between?(1900, Time.now.year + 1)
          raise Error, "#{where} ist kein Jahr zwischen 1900 und #{Time.now.year + 1}; nichts geschrieben."
        end
      when :month_or_null
        raise Error, "#{where} ist kein Monat von 1 bis 12; nichts geschrieben." unless value.nil? || (value.is_a?(Integer) && value.between?(1, 12))
      when :address
        raise Error, "#{where} ist keine absolute http(s)-Adresse; nichts geschrieben." unless value.is_a?(String) && Compare.absolute_url?(value)
        raise Error, "#{where} ist länger als #{max} Zeichen; nichts geschrieben." if value.length > max
      when :tag_name
        raise Error, "#{where} ist leer; nichts geschrieben." unless value.is_a?(String) && !value.strip.empty?
        raise Error, "#{where} ist nicht in der Form, die vutuv speichert; nichts geschrieben." unless value == TagName.normalize(value)

        problem = TagName.problem(value)
        raise Error, "#{where} #{problem}, vutuv lehnt ihn ab; nichts geschrieben." if problem
      end
    end

    TITLES = { headline: 'Headline', links: 'Links', social_media_accounts: 'Netzwerkprofile', messengers: 'Messenger',
               work_experiences: 'Berufsstationen', tags: 'Skills (Tags)', publications: 'Veröffentlichungen' }.freeze
    OPEN_LABELS = STATUS_LABELS.merge(release_changed: 'Freigabe zum Löschen zu klären').freeze

    def render(account, plan, heading: 'Plan')
      lines = ["# vutuv-#{heading}: #{account}", '',
               'Erzeugt von `./gradlew syncVutuvProfile`. Ohne `-Papply` wird nichts geschrieben.',
               'Verwaltet werden Headline, Links, Netzwerkprofile, Messenger, Berufsstationen, Skills als Tags und Veröffentlichungen (`src-content/socialnetwork/vutuv.yaml`).', '',
               "## Requests: #{requests_heading(plan)}"]
      lines += list(plan.ops) { |op| request_line(op) }
      unless plan.held_tag_releases.empty?
        lines += ['', "Mit `-Papply` wird nichts gesendet, solange eine Freigabe in `delete_tags` zu klären ist (#{plan.held_tag_releases.size})."]
      end
      lines += ['', "## Zu klären, kein Request: #{plan.open.size}"]
      lines += list(plan.open) { |row| "#{TITLES.fetch(row[:section])}: #{OPEN_LABELS.fetch(row[:status])}: #{describe(row)}" }
      lines += ['', "## Nur auf vutuv, wird nicht angetastet: #{plan.untouched.size}"]
      lines += list(plan.untouched) { |row| "#{TITLES.fetch(row[:section])}: #{describe(row)}" }
      "#{lines.join("\n")}\n"
    end

    # A DELETE names the entry it removes; the others show their body.
    def request_line(op)
      what = op.method == 'DELETE' ? "vutuv `#{Report.summary(op.remote)}`" : JSON.generate(op.body)
      "`#{op.method} #{op.path}` #{what}#{op.note ? " · #{op.note}" : ''}"
    end

    def requests_heading(plan)
      return 'keine, das Profil entspricht den Quellen' if plan.converged?
      return "keine ausführbaren; #{plan.open.size} Eintrag/Einträge zu klären, nicht vollständig abgeglichen" if plan.no_requests?

      plan.ops.size.to_s
    end

    def list(items, &block) = items.empty? ? [] : [''] + items.map { |item| "- #{block.call(item)}" }
    def describe(row) = Report.describe(Row.new(**row.except(:section)))
  end

  # The command line run. The plan of an earlier run is removed first, so a run
  # that fails at any step leaves none to act on. Only --apply uses the write
  # token.
  def self.sync_run(root:, config_path:, plan_path:, env:, apply:, report: nil)
    # .env is read as a whole; the token this run does not use is dropped
    # first, so a plan never holds the write token and an apply never the
    # read token.
    env = env.reject { |name, _| name == (apply ? 'VUTUV_TOKEN' : 'VUTUV_WRITE_TOKEN') }
    plan_path = Pathname.new(plan_path)
    plan_path.delete if plan_path.file?
    # An apply removes the report of an earlier run before anything can fail,
    # the configuration included, so none outlives the state it showed.
    Pathname.new(report).then { |path| path.delete if path.file? } if apply && report
    config = load_config(config_path)
    client_class = apply ? WriteClient : ReadOnlyClient
    client = client_class.production(api_base: config.fetch('api_base')) { Token.fetch(env, config, write: apply) }
    sync(root: root, config: config, client: client, plan_path: plan_path, env: env, apply: apply, report: report)
  end

  # Plans and, with apply, writes. Returns the plan that was written to
  # plan_path: the plan of this run, or after a successful apply the plan of
  # the read that follows it, which is empty. With apply and a report path,
  # the report of checkVutuvProfile is written afresh at the end, whether the
  # writes succeeded or not, so it shows the profile as the run left it,
  # with the ids of the entries just created; the report of an earlier run is
  # removed first, so a run that stops early leaves none that is stale.
  def self.sync(root:, config:, client:, plan_path:, env:, apply:, publications: nil, report: nil)
    sync_and_report(root: root, config: config, client: client, plan_path: plan_path, env: env, apply: apply,
                    publications: publications, report: report)
  rescue Error => e
    # No message of the run shows a private value, whatever its source.
    raise Privacy.safe_error(e, env)
  end

  def self.sync_and_report(root:, config:, client:, plan_path:, env:, apply:, publications:, report:)
    report = report && apply ? Pathname.new(report) : nil
    report&.delete if report&.file?
    refresh = -> { check(root: root, config: config, client: client, report: report, env: env, publications: publications) }
    begin
      after = send_plan(root: root, config: config, client: client, plan_path: plan_path, env: env, apply: apply,
                        publications: publications)
    rescue Error => e
      raise unless report

      note = begin
        refresh.call
        " Bericht erneuert: #{report}."
      rescue Error => r
        " Der Bericht wurde nicht erneuert (#{r.message})."
      end
      raise Error, "#{e.message}#{note}"
    end
    return after unless report

    begin
      refresh.call
    rescue Error => e
      raise Error, "vutuv geschrieben, aber der Bericht wurde nicht erneuert: #{e.message}"
    end
    after
  end

  def self.send_plan(root:, config:, client:, plan_path:, env:, apply:, publications:)
    plan_path = Pathname.new(plan_path)
    plan_path.delete if plan_path.file?
    account = config.fetch('account')
    # Every plan replaces the one before; a read that fails leaves none, so no
    # stale plan outlives the state it described.
    replan = lambda do
      plan_path.delete if plan_path.file?
      Sync.plan(root: root, config: config, client: client, env: env, publications: publications)
    end
    plan = replan.call
    write_plan(plan_path, Sync.render(account, plan))
    return plan unless apply

    held = plan.held_tag_releases
    unless held.empty?
      raise Error, "#{held.size} Freigabe(n) in delete_tags zu klären; nichts gesendet. Plan in #{plan_path}."
    end

    plan.ops.each_with_index do |op, index|
      confirm_release!(op, index, plan.ops.size, account, plan_path, replan) if op.method == 'DELETE'
      write_one(client, op, index, plan.ops.size, account, plan_path, replan)
    end

    after = plan.no_requests? ? plan : replan.call
    unless plan.no_requests?
      write_plan(plan_path, Sync.render(account, after, heading: 'Stand nach dem Schreiben'))
    end
    raise Error, "Nach dem Schreiben weicht das Profil noch in #{after.ops.size} Request(s) ab; siehe #{plan_path}." unless after.no_requests?
    unless after.converged?
      raise Error, "Nicht vollständig abgeglichen: #{after.open.size} Eintrag/Einträge zu klären, kein Request dafür; siehe #{plan_path}."
    end

    after
  end

  def self.write_one(client, op, index, total, account, plan_path, replan)
    client.write(op.method, op.path, op.body)
  rescue WriteError => e
    stop_after_failure(e, index, total, account, plan_path, replan)
  rescue StandardError => e
    # Whatever else went wrong, the request may have reached vutuv.
    uncertain = WriteError.new("#{op.method} #{op.path}: Ausgang unbekannt (#{e.class})", unknown: true)
    stop_after_failure(uncertain, index, total, account, plan_path, replan)
  end

  # A DELETE cannot be undone, and the writes before it take time. So right
  # before each one the profile is read and planned again; only when that
  # fresh plan still deletes the entry, its release confirmed by title and
  # organization, is it sent. Otherwise the run stops and nothing more is
  # deleted. A tag release that is to clarify by then stops the run as well,
  # before any further write. What is left is the moment between that read
  # and the DELETE.
  def self.confirm_release!(op, index, total, account, plan_path, replan)
    fresh = replan.call
    return if fresh.held_tag_releases.empty? && fresh.ops.any? { |other| other.method == 'DELETE' && other.path == op.path }

    write_plan(plan_path, Sync.render(account, fresh, heading: 'Rest-Plan vor dem Löschen'))
    reason = fresh.held_tag_releases.empty? ? 'die Freigabe ist' : "#{fresh.held_tag_releases.size} Freigabe(n) in delete_tags sind"
    raise Error, "#{op.path}: #{reason} vor dem Löschen nicht mehr bestätigt; nach #{index} von #{total} " \
                 "Request(s) abgebrochen, nichts gelöscht. Neu berechneter Rest-Plan in #{plan_path}."
  end

  # A failed or uncertain write ends the run. The profile is read again and
  # the remaining plan is written, so the owner sees what happened, including
  # whether an uncertain POST did create its entry. Nothing is sent again.
  def self.stop_after_failure(error, index, total, account, plan_path, replan)
    summary = "#{error.message}; nach #{index} von #{total} Request(s) abgebrochen, nichts wiederholt"
    begin
      rest = replan.call
    rescue Error => e
      raise Error, "#{summary}. Der erneute Abgleich ist unvollständig (#{e.message}); kein neuer Plan, erst klären."
    end
    write_plan(plan_path, Sync.render(account, rest, heading: 'Rest-Plan nach Abbruch'))
    raise Error, "#{summary}. Neu berechneter Rest-Plan in #{plan_path}."
  end

  def self.write_plan(path, text)
    path.dirname.mkpath
    path.write(text, encoding: 'UTF-8')
  end
end

if $PROGRAM_NAME == __FILE__
  command = ARGV.shift
  options = { root: Dir.pwd, config: 'src-content/socialnetwork/vutuv.yaml', plan: 'build/vutuv/plan.md', env_file: '.env',
              apply: false }
  usage = 'Usage: vutuv-sync.rb plan [--apply] [--plan FILE] [--report FILE]'
  OptionParser.new do |parser|
    parser.banner = usage
    parser.on('--plan FILE') { |value| options[:plan] = value }
    parser.on('--config FILE') { |value| options[:config] = value }
    parser.on('--apply') { options[:apply] = true }
    parser.on('--report FILE') { |value| options[:report] = value }
  end.parse!

  # An apply leaves no report of an earlier run, whatever stops it.
  File.delete(options[:report]) if options[:apply] && options[:report] && File.file?(options[:report])
  env = nil
  begin
    abort(usage) unless command == 'plan'
    env = PrivateContactData.env_with_file(ENV, options[:env_file])
    plan = VutuvProfile.sync_run(root: options[:root], config_path: options[:config], plan_path: options[:plan], env: env,
                                 apply: options[:apply], report: options[:report])
    if options[:apply]
      report = options[:report] ? ", Bericht: #{options[:report]}" : ''
      puts "vutuv geschrieben; das Profil entspricht den Quellen. Stand: #{options[:plan]}#{report}"
    else
      open = plan.open.empty? ? '' : ", #{plan.open.size} zu klären"
      puts "vutuv-Plan geschrieben: #{options[:plan]} (#{plan.ops.size} Request(s)#{open}, nichts gesendet; mit -Papply anwenden)"
    end
  rescue VutuvProfile::Error => e
    warn "vutuv-Abgleich abgebrochen: #{VutuvProfile::Privacy.safe_message(e.message, env || ENV)}"
    exit 1
  rescue StandardError => e
    # A failure no check of this run foresaw: its text is not checked, so only its class is shown.
    warn "vutuv-Abgleich abgebrochen: unerwarteter Fehler (#{e.class}); sein Text wird nicht ausgegeben."
    exit 1
  end
end
