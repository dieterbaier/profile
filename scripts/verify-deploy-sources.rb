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
#   appear in a job that transfers anything, and the job that publishes the
#   public site must check its source before the transfer. This runs on every
#   pipeline change, long before a deployment.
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

  Transfer = Struct.new(:job, :step, :source, :destination, keyword_init: true)

  module_function

  def workflow_files(root)
    Dir[File.join(root, '.github/workflows/*.{yml,yaml}')].sort
  end

  # Every problem found in the workflows below `root`, as messages naming the
  # workflow, the job, and the directory. `destinations` is the registry; a
  # test passes its own to show how a new destination behaves.
  def workflow_violations(root, destinations: DESTINATIONS)
    workflow_files(root).flat_map do |path|
      workflow = YAML.safe_load(File.read(path)) || {}
      label = Pathname.new(path).relative_path_from(Pathname.new(root)).to_s
      workflow_dir = workflow.dig('defaults', 'run', 'working-directory')
      workflow.fetch('jobs', {}).flat_map do |name, job|
        job_violations(label, name, job || {}, destinations: destinations, workflow_dir: workflow_dir)
      end
    end
  end

  def job_violations(workflow, name, job, destinations: DESTINATIONS, workflow_dir: nil)
    steps = job.fetch('steps', [])
    transfers = steps.each_with_index.flat_map { |step, index| transfers_in(name, index, step) }
    return [] if transfers.empty?

    where = "#{workflow}, job #{name}"
    transfers.flat_map { |transfer| transfer_violations(where, transfer, steps, destinations) } +
      directory_violations(where, job, steps, transfers, workflow_dir) +
      leaked_targets(where, steps, destinations)
  end

  def transfer_violations(where, transfer, steps, destinations)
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
    if step.key?('if')
      return ["#{where} publishes #{transfer.source} to #{transfer.destination} in step #{step_label(step)} " \
              "under its own condition `#{step['if']}`; the transfer must run only on the guard's success, so it takes no if"]
    end
    return [] if steps.first(transfer.step).any? { |earlier| guard_step?(earlier, transfer.source) }

    ["#{where} publishes #{transfer.source} to #{transfer.destination} without first running " \
     "`#{guard_command(transfer.source)}` as a step of its own, without if, continue-on-error, shell, " \
     'or working-directory']
  end

  def guard_command(source)
    "ruby #{GUARD_SCRIPT} --public-target #{source}"
  end

  # The one form of the guard the check accepts. Anything that could let the
  # step be skipped, let it fail without stopping the job, or resolve its
  # argument against another directory than the transfer does is not a guard:
  # an `if`, `continue-on-error`, another `shell`, a `working-directory`, or
  # a script that does more than run the check.
  def guard_step?(step, source)
    return false if %w[if continue-on-error shell working-directory].any? { |key| step.key?(key) }

    lines = step['run'].to_s.lines.map(&:strip).reject(&:empty?)
    return false unless lines.size == 1

    words = Shellwords.split(lines.first) rescue []
    words.size == 4 && words[0] == 'ruby' && normalize(words[1]) == GUARD_SCRIPT &&
      words[2] == '--public-target' && normalize(words[3]) == source
  end

  # A transfer and its guard name their directory relative to the workspace.
  # Anything that moves the directory either resolves against breaks that:
  # a default working directory for the workflow or the job, one on the
  # transfer step, or a `cd` or lftp `lcd` inside it.
  def directory_violations(where, job, steps, transfers, workflow_dir)
    found = []
    found << "#{where} runs in working directory #{workflow_dir} set for the workflow" if workflow_dir
    job_dir = job.dig('defaults', 'run', 'working-directory')
    found << "#{where} runs in working directory #{job_dir} set for the job" if job_dir
    transfers.map(&:step).uniq.each do |index|
      step = steps[index]
      found << "#{where} transfers in step #{step_label(step)} from working directory #{step['working-directory']}" if step['working-directory']
      if commands(step['run'].to_s).any? { |words| %w[cd lcd].include?(words.first) }
        found << "#{where} changes directory in step #{step_label(step)} before transferring"
      end
    end
    found.map { |message| "#{message}; a transfer must name its source relative to the workspace" }
  end

  # A non-public target named anywhere in a job that transfers to the webspace
  # can reach it by a way the transfer line does not show, for example a copy
  # into the public target. The one exception is a transfer of a target to the
  # destination registered for it, which the registry already allows.
  def leaked_targets(where, steps, destinations)
    steps.flat_map do |step|
      run = step['run'].to_s.lines.reject { |line| registered_transfer?(line, destinations) }.join
      text = [run, step.dig('with', 'path')].compact.join("\n")
      NON_PUBLIC_TARGETS.select { |target| mentions?(text, target) }
                        .map { |target| "#{where} reads #{target} in step #{step_label(step)}; a job that deploys must not touch a non-public target" }
    end.uniq
  end

  def registered_transfer?(line, destinations)
    transfers_in(nil, nil, { 'run' => line }).any? { |transfer| destinations[transfer.destination] == transfer.source }
  end

  def mentions?(text, target)
    text.match?(%r{(?<![\w/-])(?:\./)?#{Regexp.escape(target)}(?![\w-])})
  end

  def transfers_in(job, index, step)
    commands(step['run'].to_s).filter_map do |words|
      next unless words.first == 'mirror'

      options, arguments = words.drop(1).partition { |word| word.start_with?('-') }
      next unless options.include?('-R') || options.include?('--reverse')

      Transfer.new(job: job, step: index, source: normalize(arguments[0].to_s), destination: arguments[1].to_s)
    end
  end

  # Each line of a `run` script as words, including the lines of a heredoc
  # that feeds lftp, which is where its `mirror` commands are.
  def commands(script)
    script.lines.filter_map do |line|
      words = Shellwords.split(line) rescue line.split
      words unless words.empty?
    end
  end

  def normalize(path)
    path.sub(%r{\A\./}, '').sub(%r{/+\z}, '')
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
