#!/usr/bin/env ruby
# frozen_string_literal: true

# Keeps non-public targets away from the public deployment. Issue #95, ADR-012.
#
# Every other control on a target is about its content: the status selection,
# the result check, `noindex`, no canonical link. None of them is about which
# directory a deploy job reads, and a wrong directory in a workflow edit would
# publish drafts to the public site.
#
# Two checks, for the same reason the publication selection is checked both as
# a selection and as a result:
#
# * `--workflows` reads the pipeline. Every transfer to the webspace must send
#   the one target registered for its destination, a non-public target may not
#   appear in a job that deploys, and the job that publishes the public site
#   must check its source in the step right before the transfer. What the check
#   cannot read in a deploying job, it refuses rather than ignores. This runs
#   on every pipeline change, long before a deployment.
# * `--public-target` reads the directory a deploy job is about to transfer and
#   refuses it when a page carries a mark only a non-public target has. It
#   catches a mistake the workflow does not show, such as a build that writes
#   the wrong pages into the public directory.

require 'optparse'
require 'pathname'
require 'shellwords'
require 'yaml'

module DeploySources
  # Each destination on the webspace and the only target that may reach it. A
  # new destination is registered here before a job may transfer to it; the
  # preview deployment (#79) adds its own pair.
  DESTINATIONS = {
    '${SFTP_REMOTE_BASE}/site' => 'build/site',
    '${SFTP_REMOTE_BASE}/architecture' => 'build/architecture'
  }.freeze

  # Destinations whose job must check its source with `--public-target` before
  # the transfer, because the target is selected from articles of several
  # statuses.
  GUARDED_DESTINATIONS = ['${SFTP_REMOTE_BASE}/site'].freeze

  # Targets that must never reach a destination registered for another one.
  NON_PUBLIC_TARGETS = %w[build/site-private build/site-preview].freeze

  GUARD_SCRIPT = 'scripts/verify-deploy-sources.rb'

  # Marks only a non-public target carries: the robots tag the build sets on
  # the private and preview targets, and the notice on an unpublished article.
  NON_PUBLIC_MARKS = {
    'noindex' => %r{<meta\b[^>]*\bname\s*=\s*["']robots["'][^>]*\bnoindex\b[^>]*>}i,
    'status notice' => %r{<aside\b[^>]*\bclass\s*=\s*["'][^"']*\bstatus-notice\b}i
  }.freeze

  # The lftp commands a deploy script may use. Anything else, such as `put`,
  # `source`, or `!`, could transfer or redirect in a way this check does not
  # read, so it is refused rather than ignored.
  LFTP_COMMANDS = %w[set mirror bye exit quit cls ls].freeze

  # The lftp settings a deploy script may change. Others can run commands of
  # their own, such as `cmd:at-exit`, so they are refused.
  LFTP_SETTINGS = %w[sftp:auto-confirm net:max-retries net:timeout cmd:fail-exit].freeze

  # `mirror` options this check understands. Short flags may be bundled, as in
  # `-Rev`. An option that changes where files go, such as `-O`, or that is
  # simply unknown, is refused.
  MIRROR_FLAGS = %w[R e c s n r L p v].freeze
  MIRROR_VALUE_FLAGS = %w[x X i I N].freeze
  # `-P` takes an optional value attached to it, as in `-P5`, never the next word.
  MIRROR_OPTIONAL_VALUE_FLAGS = %w[P].freeze
  # `--dry-run` is not among them: a dry run transfers nothing, so it must not
  # count as the public transfer the check requires.
  MIRROR_LONG_FLAGS = %w[
    reverse delete delete-first continue allow-suid allow-chown only-newer only-missing only-existing
    no-recursion dereference no-perms no-umask no-empty-dirs verbose use-cache overwrite
    no-overwrite ignore-time ignore-size parallel
  ].freeze
  MIRROR_LONG_VALUES = %w[exclude exclude-glob include include-glob newer-than older-than parallel].freeze

  # The only mirror options a transfer to a guarded destination may carry: what
  # deploy-site uses, and parallel transfers, which leave nothing out. Any other
  # option could send only part of build/site, or nothing: an exclusion, an
  # include filter, a time range, only missing or only existing files, ignoring
  # time or size. So it is refused, and the transfer does not count as the
  # public one. Other destinations may use every option the check reads.
  GUARDED_MIRROR_OPTIONS = %w[-R --reverse -e --delete -v --verbose -P --parallel].freeze

  # lftp commands that end its script; a command after one of them never runs.
  LFTP_EXITS = %w[bye exit quit].freeze

  # Tools that move files to another host and that this check does not read.
  OTHER_TRANSFER_TOOLS = %w[sftp scp rsync ftp ncftpput].freeze

  # The programs a deploying job may run, past `sudo` and `VAR=`: what the real
  # deploy jobs use. Anything else could run code from a file, a task runner,
  # or a wrapper that this check does not read, so it is refused. `ruby` is
  # allowed only as the guard. A job that needs another program adds it here,
  # where the review of this list sees it.
  DEPLOY_JOB_PROGRAMS = %w[lftp apt-get apt git cp mkdir cd echo].freeze

  # Actions a job holding webspace credentials may use. Any other action could
  # transfer a directory this check never sees.
  CREDENTIAL_JOB_ACTIONS = %w[actions/checkout actions/download-artifact].freeze

  Transfer = Struct.new(:job, :step, :source, :destination, keyword_init: true)
  Command = Struct.new(:context, :words, :raw, :line, keyword_init: true)
  StepReading = Struct.new(:transfers, :problems, :directory_changes, :leak_text, :deploys, :shell_commands,
                           :lftp_exited, keyword_init: true)

  module_function

  def workflow_files(root)
    Dir[File.join(root, '.github/workflows/*.{yml,yaml}')].sort
  end

  # Every problem found in the workflows below `root`, as messages naming the
  # workflow, the job, and the directory. `destinations` is the registry and
  # `required` the destinations some job must transfer to in a form this check
  # reads; a test passes its own to show how a new destination behaves.
  def workflow_violations(root, destinations: DESTINATIONS, required: GUARDED_DESTINATIONS)
    transfers = []
    violations = workflow_files(root).flat_map do |path|
      label = Pathname.new(path).relative_path_from(Pathname.new(root)).to_s
      # GitHub Actions accepts anchors and aliases, so the check reads them
      # too. A file it still cannot parse is reported, not a stack trace.
      begin
        workflow = YAML.safe_load(File.read(path), aliases: true) || {}
      rescue Psych::Exception => e
        next ["#{label} cannot be read as YAML (#{e.message.lines.first.strip}); a workflow the check cannot read is refused"]
      end
      workflow_dir = workflow.dig('defaults', 'run', 'working-directory')
      workflow_env = workflow['env']
      workflow_shell = workflow.dig('defaults', 'run', 'shell')
      workflow.fetch('jobs', {}).flat_map do |name, job|
        found, job_transfers = job_violations(label, name, job || {}, destinations: destinations,
                                                                      workflow_dir: workflow_dir, workflow_env: workflow_env,
                                                                      workflow_shell: workflow_shell)
        transfers.concat(job_transfers)
        found
      end
    end
    violations + missing_transfers(transfers, destinations, required)
  end

  # The public deployment has to be there and readable. Without this, a
  # transfer rewritten into a form the check does not recognise, and that
  # slipped past every other rule, would leave nothing to check.
  def missing_transfers(transfers, destinations, required)
    required.reject { |destination| transfers.any? { |t| t.destination == destination && t.source == destinations[destination] } }
            .map { |destination| "no workflow publishes #{destinations[destination]} to #{destination} in a form this check reads" }
  end

  # Returns the violations of one job and the transfers it makes.
  def job_violations(workflow, name, job, destinations: DESTINATIONS, workflow_dir: nil, workflow_env: nil,
                     workflow_shell: nil)
    steps = job.fetch('steps', [])
    readings = steps.each_with_index.map { |step, index| read_step(name, index, step || {}, destinations) }
    transfers = readings.flat_map(&:transfers)
    credentials = holds_credentials?(job)
    return [[], transfers] unless credentials || readings.any?(&:deploys)

    where = "#{workflow}, job #{name}"
    violations = readings.flat_map(&:problems).map { |problem| "#{where} #{problem}" } +
                 transfers.flat_map { |transfer| transfer_violations(where, transfer, steps, readings, destinations) } +
                 directory_violations(where, job, steps, readings, workflow_dir) +
                 shell_violations(where, job, steps, readings, workflow_shell) +
                 script_violations(where, steps, readings) +
                 (credentials ? action_violations(where, steps) : []) +
                 environment_violations(where, job, steps, workflow_env) +
                 leaked_targets(where, steps, readings)
    [violations, transfers]
  end

  def holds_credentials?(job)
    YAML.dump(job.reject { |key, _| key == 'steps' }).include?('SFTP_') ||
      job.fetch('steps', []).any? { |step| YAML.dump(step.reject { |key, _| key == 'run' }).include?('SFTP_') }
  end

  def transfer_violations(where, transfer, steps, readings, destinations)
    allowed = destinations[transfer.destination]
    if allowed.nil?
      return ["#{where} transfers #{transfer.source} to #{transfer.destination}, which is not a registered " \
              "destination; register it with the one target it may receive in #{GUARD_SCRIPT}"]
    end
    if transfer.source != allowed
      return ["#{where} publishes #{transfer.source} to #{transfer.destination}; only #{allowed} may go there"]
    end
    return [] unless GUARDED_DESTINATIONS.include?(transfer.destination)

    # A guard only protects a transfer that runs on its success. Any `if` on
    # the transfer step can override that: `always()`, `failure()`, or
    # `!cancelled()` run it after the guard failed. Without one, GitHub Actions
    # applies `success()`.
    step = steps[transfer.step]
    if step.key?('continue-on-error')
      return ["#{where} publishes #{transfer.source} to #{transfer.destination} in step #{step_label(step)} " \
              'with continue-on-error; a failed transfer must fail the job']
    end
    if step.key?('if')
      return ["#{where} publishes #{transfer.source} to #{transfer.destination} in step #{step_label(step)} " \
              "under its own condition `#{step['if']}`; the transfer must run only on the guard's success, so it takes no if"]
    end
    # The guard checks the directory as it is when the guard runs. Anything the
    # transfer step runs before lftp could still change it, under a name built
    # at run time that no reading of the text resolves. So the step runs lftp
    # and nothing else.
    others = readings[transfer.step].shell_commands.reject { |command| program_of(command.words) == 'lftp' }
    unless others.empty?
      return ["#{where} publishes #{transfer.source} to #{transfer.destination} in step #{step_label(step)}, which also runs " \
              "#{others.map { |command| "`#{command.raw.strip}`" }.join(', ')}; the transfer is a step that runs lftp " \
              'and nothing else, so nothing changes its source after the guard']
    end
    # The guard is the step right before the transfer, so no step can change
    # the directory between the check and the transfer.
    return [] if transfer.step.positive? && guard_step?(steps[transfer.step - 1], transfer.source)

    ["#{where} publishes #{transfer.source} to #{transfer.destination} without running " \
     "`#{guard_command(transfer.source)}` in the step right before it, as a step of its own, without if, " \
     'continue-on-error, shell, working-directory, or env']
  end

  def guard_command(source)
    "ruby #{GUARD_SCRIPT} --public-target #{source}"
  end

  # The one form of the guard the check accepts. Anything that could let the
  # step be skipped, let it fail without stopping the job, or resolve its
  # argument against another directory than the transfer does is not a guard:
  # an `if`, `continue-on-error`, another `shell`, a `working-directory`, an
  # `env` that could change what `ruby` loads, or a script that does more than
  # run the check.
  def guard_step?(step, source)
    return false if %w[if continue-on-error shell working-directory env].any? { |key| step.key?(key) }

    lines = step['run'].to_s.lines.map(&:strip).reject(&:empty?)
    return false unless lines.size == 1

    words = Shellwords.split(lines.first) rescue []
    guard_words?(words) && normalize(words[3]) == source
  end

  def guard_words?(words)
    words.size == 4 && words[0] == 'ruby' && normalize(words[1]) == GUARD_SCRIPT && words[2] == '--public-target'
  end

  # A transfer and its guard name their directory relative to the workspace.
  # Anything that moves the directory either resolves against breaks that:
  # a default working directory for the workflow or the job, one on the
  # transfer step, or a `cd` or lftp `lcd` inside it.
  def directory_violations(where, job, steps, readings, workflow_dir)
    found = []
    found << "#{where} runs in working directory #{workflow_dir} set for the workflow" if workflow_dir
    job_dir = job.dig('defaults', 'run', 'working-directory')
    found << "#{where} runs in working directory #{job_dir} set for the job" if job_dir
    readings.each_with_index do |reading, index|
      next unless reading.deploys

      step = steps[index]
      found << "#{where} transfers in step #{step_label(step)} from working directory #{step['working-directory']}" if step['working-directory']
      found << "#{where} changes directory in step #{step_label(step)} before transferring" if reading.directory_changes
    end
    found.map { |message| "#{message}; a transfer must name its source relative to the workspace" }
  end

  # The guard and the transfer run under the shell GitHub Actions picks. A
  # `shell` decides how their script runs at all: `true {0}` skips it. So a job
  # that deploys takes no default shell for the workflow or the job, and its
  # transfer steps take none of their own; the guard is checked for it in
  # `guard_step?`.
  def shell_violations(where, job, steps, readings, workflow_shell)
    found = []
    found << "#{where} runs under shell `#{workflow_shell}` set for the workflow" if workflow_shell
    job_shell = job.dig('defaults', 'run', 'shell')
    found << "#{where} runs under shell `#{job_shell}` set for the job" if job_shell
    readings.each_with_index do |reading, index|
      step = steps[index]
      next unless reading.deploys && step['shell']

      found << "#{where} transfers in step #{step_label(step)} under shell `#{step['shell']}`"
    end
    found.map { |message| "#{message}; the guard and the transfer run under the default shell" }
  end

  # A deploying job is read from its `run` text. A script file, a task runner,
  # an interpreter, or a wrapper around one runs code that text does not show,
  # so a deploying job runs only the programs of DEPLOY_JOB_PROGRAMS, and ruby
  # in the one form of the guard.
  def script_violations(where, steps, readings)
    readings.each_with_index.flat_map do |reading, index|
      reading.shell_commands.filter_map do |command|
        program = program_of(command.words)
        next if DEPLOY_JOB_PROGRAMS.include?(program) || OTHER_TRANSFER_TOOLS.include?(program)
        next if guard_words?(command.words)

        "#{where} runs `#{command.raw.strip}` in step #{step_label(steps[index])}; a job that deploys runs only " \
          "#{DEPLOY_JOB_PROGRAMS.join(', ')}, and ruby as the guard, because this check reads only the run text; " \
          "add a program to DEPLOY_JOB_PROGRAMS in #{GUARD_SCRIPT} when a deploy job needs it"
      end
    end
  end

  # The guard is `ruby` reading a script. An environment that changes which
  # `ruby` runs or what it loads first can make it pass without checking: a
  # `PATH`, `RUBYOPT`, `RUBYLIB`, or gem setting in the workflow, the job, or a
  # step, or a step that writes `GITHUB_ENV` or `GITHUB_PATH` for the steps
  # after it.
  def environment_violations(where, job, steps, workflow_env)
    scopes = { 'the workflow' => workflow_env, 'the job' => job['env'] }
    steps.each { |step| scopes["step #{step_label(step)}"] = step['env'] }
    found = scopes.flat_map do |scope, env|
      next [] unless env.is_a?(Hash)

      env.keys.map(&:to_s).select { |key| key == 'PATH' || key.match?(/\A(RUBY|GEM_|BUNDLE)/) }
         .map { |key| "#{where} sets #{key} in #{scope}; it could change what the guard runs" }
    end
    found + steps.filter_map do |step|
      next unless step['run'].to_s.match?(/\bGITHUB_(ENV|PATH)\b/)

      "#{where} writes GITHUB_ENV or GITHUB_PATH in step #{step_label(step)}; it could change what the guard runs"
    end
  end

  def action_violations(where, steps)
    steps.filter_map do |step|
      action = step['uses'].to_s.split('@').first
      next if action.nil? || action.empty? || CREDENTIAL_JOB_ACTIONS.include?(action)

      "#{where} uses #{step['uses']} in a job that holds webspace credentials; the check cannot read what it transfers"
    end
  end

  # A non-public target named anywhere in a job that deploys can reach the
  # webspace by a way the transfer line does not show, for example a copy into
  # the public target or an artifact downloaded into it. The one exception is
  # a transfer of a target to the destination registered for it, which the
  # registry already allows.
  def leaked_targets(where, steps, readings)
    steps.each_with_index.flat_map do |step, index|
      text = ([readings[index].leak_text] + with_values(step['with'])).join("\n")
      NON_PUBLIC_TARGETS.select { |target| mentions?(text, target) }
                        .map { |target| "#{where} reads #{target} in step #{step_label(step)}; a job that deploys must not touch a non-public target" }
    end.uniq
  end

  def with_values(with)
    with.is_a?(Hash) ? with.values.map(&:to_s) : []
  end

  # A target is mentioned by its path, by its directory name alone, as in a
  # link made from inside `build`, or by a glob that could match it, such as
  # `build/site-pr*`.
  def mentions?(text, target)
    name = File.basename(target)
    stem = name.sub(/-.*/, '')
    text.match?(%r{(?<![\w-])#{Regexp.escape(name)}(?![\w-])}) ||
      text.match?(%r{(?<![\w-])#{Regexp.escape(stem)}(?:-[\w-]*)?[*?\[\{]})
  end

  # Reads one step's script: the transfers it makes, what it does that this
  # check cannot read, whether it changes directory, and its text without the
  # transfers the registry allows.
  def read_step(job, index, step, destinations)
    reading = StepReading.new(transfers: [], problems: [], directory_changes: false, leak_text: +'', deploys: false,
                              shell_commands: [])
    label = step_label(step)
    commands(step['run'].to_s).each do |command|
      read_command(job, index, label, command, reading, destinations)
    end
    reading
  end

  def read_command(job, index, label, command, reading, destinations)
    words = command.words
    expansion = expansion_problem(label, command)
    reading.problems << expansion if expansion
    if command.context == :lftp
      reading.deploys = true
      read_lftp_command(job, index, label, command, reading, destinations)
      return
    end

    reading.leak_text << command.raw << "\n"
    reading.shell_commands << command
    program = program_of(words)
    reading.lftp_exited = false if program == 'lftp'
    reading.directory_changes = true if program == 'cd'
    if words.include?('lftp')
      reading.deploys = true
      reading.problems << lftp_invocation_problem(label, command, program)
    end
    if OTHER_TRANSFER_TOOLS.include?(program) ||
       (program == 'curl' && words.any? { |word| %w[-T --upload-file].include?(word) || word.start_with?('--upload-file=') })
      reading.deploys = true
      reading.problems << "runs #{program} in step #{label}; only lftp mirror -R in a heredoc is read by this check"
    end
    reading.problems.compact!
  end

  # The shell expands an unquoted heredoc and the line that starts lftp before
  # lftp reads them. A command substitution or an expression there runs, or
  # builds a name, that no reading of the text sees. So these lines may expand
  # only the webspace variables, `$SFTP_…` or `${SFTP_…}`. The whole line is
  # read, as the shell sees it, including what looks like a comment.
  def expansion_problem(label, command)
    return nil unless command.context == :lftp || program_of(command.words) == 'lftp'

    rest = command.line.to_s.gsub(/\$SFTP_\w+|\$\{SFTP_\w+\}/, '')
    # A `$` the shell expands starts a name, a parameter, `{`, or `(`; one at
    # the end of a word, as in the regex `\.tmp$`, stays literal.
    return nil unless rest.match?(/(?<!\\)\$[\w{(@*#?$!-]/) || rest.include?('`')

    "expands `#{command.line.strip}` in step #{label}; an lftp call and its heredoc may expand only $SFTP_ variables"
  end

  def lftp_invocation_problem(label, command, program)
    words = command.words
    return nil if %w[apt-get apt].include?(program) && words.include?('install')

    heredoc = words.any? { |word| heredoc_start?(word) }
    scripted = words.any? { |word| %w[-e -c -f < --].include?(word) || word.match?(/\A-[ecf]./) }
    return nil if program == 'lftp' && heredoc && !scripted

    "runs `#{command.raw.strip}` in step #{label}; lftp is read only when it takes its commands from a heredoc"
  end

  def read_lftp_command(job, index, label, command, reading, destinations)
    name = command.words.first
    if reading.lftp_exited
      reading.problems << "runs lftp command `#{command.raw.strip}` in step #{label} after lftp exits; it never runs"
      reading.leak_text << command.raw << "\n"
      return
    end
    reading.lftp_exited = true if LFTP_EXITS.include?(name)
    if %w[cd lcd].include?(name)
      reading.directory_changes = true
      reading.leak_text << command.raw << "\n"
      return
    end
    unless LFTP_COMMANDS.include?(name)
      reading.problems << "runs lftp command `#{command.raw.strip}` in step #{label}; only #{LFTP_COMMANDS.join(', ')} are read by this check"
      reading.leak_text << command.raw << "\n"
      return
    end
    if name == 'set' && !LFTP_SETTINGS.include?(command.words[1])
      reading.problems << "runs lftp command `#{command.raw.strip}` in step #{label}; only the settings " \
                          "#{LFTP_SETTINGS.join(', ')} may be set"
    end
    unless name == 'mirror'
      reading.leak_text << command.raw << "\n"
      return
    end

    source, destination, problem, options = parse_mirror(command.words.drop(1))
    extra = problem.nil? && GUARDED_DESTINATIONS.include?(destination) ? (options - GUARDED_MIRROR_OPTIONS).uniq : []
    unless extra.empty?
      problem = "#{extra.join(', ')} may send only part of #{source}; the transfer to #{destination} publishes all of it, " \
                "with no option but #{GUARDED_MIRROR_OPTIONS.join(' ')}"
    end
    if problem
      reading.problems << "runs `#{command.raw.strip}` in step #{label}; #{problem}"
      reading.leak_text << command.raw << "\n"
      return
    end
    transfer = Transfer.new(job: job, step: index, source: source, destination: destination)
    reading.transfers << transfer
    reading.leak_text << command.raw << "\n" unless destinations[destination] == source
  end

  # Returns [source, destination, nil, the options it carries] for
  # `mirror -R SOURCE DESTINATION`, or [nil, nil, problem] for anything this
  # check does not fully understand.
  def parse_mirror(args)
    reverse = false
    positional = []
    options = []
    until args.empty?
      word = args.shift
      if word == '--'
        positional.concat(args)
        break
      elsif word.start_with?('--')
        option, value = word.delete_prefix('--').split('=', 2)
        options << "--#{option}"
        return [nil, nil, 'mirror --dry-run transfers nothing; a deploy job transfers'] if option == 'dry-run'
        if MIRROR_LONG_VALUES.include?(option) && value.nil? && option != 'parallel'
          return [nil, nil, "option --#{option} has no value"] if args.empty?

          args.shift
        elsif !(MIRROR_LONG_FLAGS.include?(option) || (value && MIRROR_LONG_VALUES.include?(option)))
          return [nil, nil, "mirror option --#{option} is not one this check reads"]
        end
        reverse = true if option == 'reverse'
      elsif word.start_with?('-') && word.size > 1
        flags = word.delete_prefix('-').chars
        until flags.empty?
          flag = flags.shift
          options << "-#{flag}"
          if MIRROR_VALUE_FLAGS.include?(flag)
            if flags.empty?
              return [nil, nil, "option -#{flag} has no value"] if args.empty?

              args.shift
            end
            break
          end
          break if MIRROR_OPTIONAL_VALUE_FLAGS.include?(flag)
          return [nil, nil, "mirror option -#{flag} is not one this check reads"] unless MIRROR_FLAGS.include?(flag)

          reverse = true if flag == 'R'
        end
      else
        positional << word
      end
    end
    return [nil, nil, 'only mirror -R, which uploads, is read by this check'] unless reverse
    return [nil, nil, 'mirror -R needs exactly a source and a destination'] unless positional.size == 2

    [normalize(positional[0]), normalize(positional[1]), nil, options]
  end

  # Every command of a `run` script, with the context it runs in: the shell,
  # or lftp for the lines of a heredoc an lftp invocation reads. A line is
  # split at `;`, `&&`, `||`, and `|`, so a command after one of them is read
  # like any other, and a backslash at the end of a line joins the next.
  def commands(script)
    found = []
    heredoc = nil
    script.gsub(/\\\n/, ' ').each_line do |line|
      if heredoc
        if line.strip == heredoc[:tag]
          heredoc = nil
          next
        end
        context = heredoc[:lftp] ? :lftp : :shell
        split_commands(line).each { |raw, words| found << Command.new(context: context, words: words, raw: raw, line: line) }
        next
      end
      split_commands(line).each do |raw, words|
        found << Command.new(context: :shell, words: words, raw: raw, line: line)
        index = words.index { |word| heredoc_start?(word) }
        next unless index

        tag = words[index].sub(/\A<<-?/, '')
        tag = words[index + 1].to_s if tag.empty?
        heredoc = { tag: tag, lftp: program_of(words) == 'lftp' }
      end
    end
    found
  end

  # The program a shell command runs, past `sudo` and variable assignments,
  # so `LFTP_PASSWORD=... lftp` and `sudo lftp` are read as lftp everywhere.
  def program_of(words)
    words.drop_while { |word| word == 'sudo' || word.match?(/\A\w+=/) }.first.to_s
  end

  # `<<TAG` and `<<-TAG` start a heredoc; `<<<` is a here-string, whose
  # commands this check does not read, so lftp fed by one is refused.
  def heredoc_start?(word)
    word.start_with?('<<') && !word.start_with?('<<<')
  end

  # Splits a line into commands at unquoted `;`, `&&`, `||`, and `|`, drops
  # an unquoted comment, and returns each command's text with its words.
  def split_commands(line)
    pieces = [+'']
    quote = nil
    chars = line.chomp.chars
    i = 0
    while i < chars.size
      char = chars[i]
      if quote
        quote = nil if char == quote
        pieces.last << char
      elsif ["'", '"'].include?(char)
        quote = char
        pieces.last << char
      elsif char == '#' && (i.zero? || chars[i - 1].match?(/\s/))
        break
      elsif char == ';' || (char == '|' && chars[i + 1] != '|')
        pieces << +''
      elsif (char == '&' && chars[i + 1] == '&') || (char == '|' && chars[i + 1] == '|')
        pieces << +''
        i += 1
      else
        pieces.last << char
      end
      i += 1
    end
    pieces.filter_map do |raw|
      words = Shellwords.split(raw) rescue raw.split
      [raw, words] unless words.empty?
    end
  end

  def normalize(path)
    path.sub(%r{\A\./}, '').sub(%r{(?<=.)/+\z}, '')
  end

  def step_label(step)
    step['name'] ? "'#{step['name']}'" : "using #{step['uses']}"
  end

  # Every page below `dir` that carries a mark of a non-public target, as
  # messages naming the page and the mark.
  def target_violations(dir)
    root = Pathname.new(dir)
    return ["#{dir} does not exist; there is nothing to publish"] unless root.directory?

    pages = Pathname.glob(root.join('**/*.html')).sort
    # The transfer mirrors with --delete, so a target without pages would not
    # publish nothing: it would empty the public site.
    return ["#{dir} holds no page; mirroring it would empty the destination"] if pages.empty?

    pages.flat_map do |page|
      content = page.read(encoding: 'UTF-8')
      NON_PUBLIC_MARKS.filter_map do |mark, pattern|
        "#{File.join(dir, page.relative_path_from(root).to_s)} carries #{mark}" if content.match?(pattern)
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  options = {}
  OptionParser.new do |parser|
    parser.banner = 'Usage: verify-deploy-sources.rb (--workflows ROOT | --public-target DIR)'
    parser.on('--workflows ROOT', 'Check every deploy job in ROOT/.github/workflows') { |value| options[:workflows] = value }
    parser.on('--public-target DIR', 'Check that DIR holds no page of a non-public target') { |value| options[:target] = value }
  end.parse!

  if options.size != 1
    warn 'Pass exactly one of --workflows or --public-target.'
    exit 2
  end

  if options[:workflows]
    files = DeploySources.workflow_files(options[:workflows])
    abort "No workflow found below #{options[:workflows]}/.github/workflows." if files.empty?
    violations = DeploySources.workflow_violations(options[:workflows])
    subject = "#{files.size} workflow(s)"
  else
    violations = DeploySources.target_violations(options[:target])
    subject = options[:target]
  end

  unless violations.empty?
    violations.each { |message| warn "::error::#{message}" }
    abort "Deploy source check failed for #{subject}; nothing may be transferred."
  end
  puts "Deploy source check passed for #{subject}."
end
