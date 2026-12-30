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
    METHODS = { 'POST' => Net::HTTP::Post, 'PATCH' => Net::HTTP::Patch }.freeze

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
      request['Content-Type'] = 'application/json'
      request.body = JSON.generate(body)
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
    SECTIONS = %i[headline links social_media_accounts messengers].freeze

    # Every request a plan may hold, with exactly the fields it may carry
    # (vutuv.de/developers/reference; messengers from the vutuv source,
    # e85a67d, Vutuv.Profiles.Messenger). Anything else, such as
    # announce_to_followers?, stops the run.
    ALLOWED = [
      ['PATCH', %r{\A/me\z}, %w[headline]],
      ['POST', %r{\A/me/links\z}, %w[value description]],
      ['PATCH', %r{\A/me/links/[A-Za-z0-9-]+\z}, %w[value description]],
      ['POST', %r{\A/me/social_media_accounts\z}, %w[provider value]],
      ['PATCH', %r{\A/me/social_media_accounts/[A-Za-z0-9-]+\z}, %w[provider value]],
      ['POST', %r{\A/me/messengers\z}, %w[provider value]],
      ['PATCH', %r{\A/me/messengers/[A-Za-z0-9-]+\z}, %w[provider value]]
    ].freeze

    # The lengths vutuv accepts (Vutuv.Accounts.User, Vutuv.Profiles.Url,
    # Vutuv.Profiles.SocialMediaAccount, Vutuv.Profiles.Messenger, vutuv e85a67d). Checked here, so a
    # plan that would be refused halfway is refused before the first write.
    # A provider is a string column (varchar 255) checked against vutuv's own
    # list on write; every allowlisted field has a limit here.
    LIMITS = { 'headline' => 255, 'value' => 255, 'description' => 45, 'provider' => 255 }.freeze

    Op = Struct.new(:method, :path, :body, :section, :local, :remote, :note, keyword_init: true)
    # No request is not the same as reconciled: an entry to clarify is still
    # open, and a run that leaves one does not end as a success.
    Plan = Struct.new(:ops, :open, :untouched, keyword_init: true) do
      def no_requests? = ops.empty?
      def converged? = ops.empty? && open.empty?
    end

    module_function

    # Reads, compares and plans. Raises before anything is sent when a read is
    # incomplete, a request falls outside the allowlist or a limit, or the plan
    # would carry a private value.
    def plan(root:, config:, client:, env:, publications: nil)
      local = Sources.require_inventory!(Sources.new(root: root, config: config, publications: publications).read)
      remote = Remote.new(client, config.fetch('account')).read
      comparison = Compare.all(local, remote).slice(*SECTIONS)
      plan = build(comparison)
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

    def build(comparison)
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
      Plan.new(ops: ops, open: open, untouched: untouched)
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
      end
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
        raise Error, "Plan: #{op.method} #{op.path} ohne Felder; nichts geschrieben." if op.body.empty?

        extra = op.body.keys - allowed[2]
        unless extra.empty?
          names = extra.map { |field| field.to_s.match?(/\A[a-z_?]{1,40}\z/) ? field : '(unbekannt)' }
          raise Error, "Plan: #{op.method} #{op.path} mit nicht erlaubten Feldern #{names.join(', ')}; nichts geschrieben."
        end
        missing = op.method == 'POST' ? allowed[2] - op.body.keys : []
        raise Error, "Plan: #{op.method} #{op.path} ohne Pflichtfeld #{missing.join(', ')}; nichts geschrieben." unless missing.empty?

        op.body.each do |field, value|
          unless value.is_a?(String) && !value.strip.empty?
            raise Error, "Plan: #{op.method} #{op.path}: #{field} ist leer; nichts geschrieben."
          end
          if value.length > LIMITS.fetch(field)
            raise Error, "Plan: #{op.method} #{op.path}: #{field} ist länger als #{LIMITS.fetch(field)} Zeichen; nichts geschrieben."
          end
        end
      end
    end

    TITLES = { headline: 'Headline', links: 'Links', social_media_accounts: 'Netzwerkprofile', messengers: 'Messenger' }.freeze

    def render(account, plan, heading: 'Plan')
      lines = ["# vutuv-#{heading}: #{account}", '',
               'Erzeugt von `./gradlew syncVutuvProfile`. Ohne `-Papply` wird nichts geschrieben.',
               'Verwaltet werden Headline, Links, Netzwerkprofile und Messenger (`src-content/socialnetwork/vutuv.yaml`).', '',
               "## Requests: #{requests_heading(plan)}"]
      lines += list(plan.ops) { |op| "`#{op.method} #{op.path}` #{JSON.generate(op.body)}#{op.note ? " · #{op.note}" : ''}" }
      lines += ['', "## Zu klären, kein Request: #{plan.open.size}"]
      lines += list(plan.open) { |row| "#{TITLES.fetch(row[:section])}: #{STATUS_LABELS.fetch(row[:status])}: #{describe(row)}" }
      lines += ['', "## Nur auf vutuv, wird nicht angetastet: #{plan.untouched.size}"]
      lines += list(plan.untouched) { |row| "#{TITLES.fetch(row[:section])}: #{describe(row)}" }
      "#{lines.join("\n")}\n"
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
  def self.sync_run(root:, config_path:, plan_path:, env:, apply:)
    # .env is read as a whole; the token this run does not use is dropped
    # first, so a plan never holds the write token and an apply never the
    # read token.
    env = env.reject { |name, _| name == (apply ? 'VUTUV_TOKEN' : 'VUTUV_WRITE_TOKEN') }
    plan_path = Pathname.new(plan_path)
    plan_path.delete if plan_path.file?
    config = load_config(config_path)
    client_class = apply ? WriteClient : ReadOnlyClient
    client = client_class.production(api_base: config.fetch('api_base')) { Token.fetch(env, config, write: apply) }
    sync(root: root, config: config, client: client, plan_path: plan_path, env: env, apply: apply)
  end

  # Plans and, with apply, writes. Returns the plan that was written to
  # plan_path: the plan of this run, or after a successful apply the plan of
  # the read that follows it, which is empty.
  def self.sync(root:, config:, client:, plan_path:, env:, apply:, publications: nil)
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

    plan.ops.each_with_index do |op, index|
      client.write(op.method, op.path, op.body)
    rescue WriteError => e
      stop_after_failure(e, index, plan.ops.size, account, plan_path, replan)
    rescue StandardError => e
      # Whatever else went wrong, the request may have reached vutuv.
      uncertain = WriteError.new("#{op.method} #{op.path}: Ausgang unbekannt (#{e.class})", unknown: true)
      stop_after_failure(uncertain, index, plan.ops.size, account, plan_path, replan)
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
  usage = 'Usage: vutuv-sync.rb plan [--apply] [--plan FILE]'
  OptionParser.new do |parser|
    parser.banner = usage
    parser.on('--plan FILE') { |value| options[:plan] = value }
    parser.on('--config FILE') { |value| options[:config] = value }
    parser.on('--apply') { options[:apply] = true }
  end.parse!

  begin
    abort(usage) unless command == 'plan'
    env = PrivateContactData.env_with_file(ENV, options[:env_file])
    plan = VutuvProfile.sync_run(root: options[:root], config_path: options[:config], plan_path: options[:plan], env: env,
                                 apply: options[:apply])
    if options[:apply]
      puts "vutuv geschrieben; das Profil entspricht den Quellen. Stand: #{options[:plan]}"
    else
      open = plan.open.empty? ? '' : ", #{plan.open.size} zu klären"
      puts "vutuv-Plan geschrieben: #{options[:plan]} (#{plan.ops.size} Request(s)#{open}, nichts gesendet; mit -Papply anwenden)"
    end
  rescue VutuvProfile::Error => e
    warn "vutuv-Abgleich abgebrochen: #{e.message}"
    exit 1
  end
end
