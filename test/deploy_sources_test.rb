# frozen_string_literal: true

# Behaviour specification bridge for the deploy source check.
#
# Bridged from features/deploy-sources.feature by the sanitized scenario title.

require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require 'yaml'
require_relative '../scripts/verify-deploy-sources'

class DeploySourcesTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SCRIPT = File.join(ROOT, 'scripts/verify-deploy-sources.rb')
  GUARD = 'ruby scripts/verify-deploy-sources.rb --public-target build/site'

  def mirror(source, destination = '${SFTP_REMOTE_BASE}/site')
    <<~SH
      lftp -u "$SFTP_USER","$SFTP_PASSWORD" sftp://$SFTP_HOST:$SFTP_PORT <<EOF
      set sftp:auto-confirm yes
      mirror -R --delete --verbose ./#{source} #{destination}
      bye
      EOF
    SH
  end

  def deploy_job(*runs)
    steps = [{ 'uses' => 'actions/download-artifact@v8', 'with' => { 'name' => 'docs', 'path' => 'build' } }]
    runs.each_with_index do |run, index|
      steps << (run.is_a?(Hash) ? { 'name' => "Step #{index}" }.merge(run) : { 'name' => "Step #{index}", 'run' => run })
    end
    { 'runs-on' => 'ubuntu-latest', 'steps' => steps }
  end

  def write_workflow(root, job, workflow = {})
    FileUtils.mkdir_p(File.join(root, '.github/workflows'))
    File.write(File.join(root, '.github/workflows/deploy.yml'), YAML.dump(workflow.merge('jobs' => { 'deploy-site' => job })))
  end

  # Writes the job as the only workflow of a repository and runs the script's
  # CLI on it, so the failure message is the one CI prints.
  def check_workflow(job, workflow = {})
    Dir.mktmpdir do |root|
      write_workflow(root, job, workflow)
      _, err, status = Open3.capture3('ruby', SCRIPT, '--workflows', root)
      [status.success?, err]
    end
  end

  def check_target(dir)
    _, err, status = Open3.capture3('ruby', SCRIPT, '--public-target', dir)
    [status.success?, err]
  end

  def test_the_public_deployment_publishes_the_public_target
    # Given: the workflows of this repository
    refute_empty DeploySources.workflow_files(ROOT)

    # When: their deploy jobs are checked
    violations = DeploySources.workflow_violations(ROOT)

    # Then: no problem is reported
    assert_empty violations
  end

  def test_a_public_deployment_pointed_at_another_target_fails
    %w[build/site-private build/site-preview build].each do |source|
      # Given: a deploy job that mirrors <source> to the public site
      job = deploy_job("ruby scripts/verify-deploy-sources.rb --public-target #{source}", mirror(source))

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job and <source>
      refute passed, "#{source} was accepted"
      assert_includes err, 'job deploy-site'
      assert_includes err, "publishes #{source} to ${SFTP_REMOTE_BASE}/site"
    end
  end

  def test_a_transfer_to_an_unregistered_destination_fails
    # Given: a deploy job that mirrors build/site-preview to a destination nobody registered
    job = deploy_job(mirror('build/site-preview', '${SFTP_REMOTE_BASE}/drafts'))

    # When: its workflow is checked
    passed, err = check_workflow(job)

    # Then: the check fails naming the job and the destination
    refute passed
    assert_includes err, 'job deploy-site'
    assert_includes err, '${SFTP_REMOTE_BASE}/drafts, which is not a registered destination'
  end

  def test_a_non_public_target_copied_into_the_public_target_fails
    # Given: a deploy job that copies build/site-preview into build/site before mirroring build/site
    job = deploy_job('cp -r ./build/site-preview/. build/site/', GUARD, mirror('build/site'))

    # When: its workflow is checked
    passed, err = check_workflow(job)

    # Then: the check fails naming the job and build/site-preview
    refute passed
    assert_includes err, "job deploy-site reads build/site-preview in step 'Step 0'"
  end

  def test_the_public_deployment_checks_its_source_before_the_transfer
    # Given: a deploy job that mirrors build/site to the public site without checking it first
    job = deploy_job(mirror('build/site'), GUARD)

    # When: its workflow is checked
    passed, err = check_workflow(job)

    # Then: the check fails naming the job and build/site
    refute passed
    assert_includes err, 'job deploy-site publishes build/site to ${SFTP_REMOTE_BASE}/site without running'
  end

  def test_a_check_of_another_directory_does_not_count
    # Given: a deploy job that checks build/architecture and then mirrors build/site to the public site
    job = deploy_job('ruby scripts/verify-deploy-sources.rb --public-target build/architecture', mirror('build/site'))

    # When: its workflow is checked
    passed, err = check_workflow(job)

    # Then: the check fails naming the job and build/site
    refute passed
    assert_includes err, 'job deploy-site publishes build/site to ${SFTP_REMOTE_BASE}/site without running'
  end

  def test_a_guard_that_may_not_stop_the_transfer_does_not_count
    guards = {
      'a condition' => { 'run' => GUARD, 'if' => "github.ref != 'refs/heads/main'" },
      'continue-on-error' => { 'run' => GUARD, 'continue-on-error' => true },
      'its own working directory' => { 'run' => GUARD, 'working-directory' => 'other' },
      'another shell' => { 'run' => GUARD, 'shell' => 'bash {0}' },
      'an ignored exit status' => { 'run' => "#{GUARD} || true" }
    }
    guards.each do |guard, step|
      # Given: a deploy job whose check of build/site has <guard>
      job = deploy_job(step, mirror('build/site'))

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job and build/site
      refute passed, "a guard with #{guard} was accepted"
      assert_includes err, 'job deploy-site publishes build/site to ${SFTP_REMOTE_BASE}/site without running'
    end
  end

  def test_a_transfer_written_in_another_form_is_read_like_any_other
    forms = {
      'bundled options' => mirror('build/site').sub('mirror -R --delete --verbose ./build/site', 'mirror -Rev ./build/site-private'),
      'a command after a semicolon' => mirror('build/site').sub('mirror -R', 'set net:timeout 20; mirror -R').sub('./build/site ', './build/site-private '),
      'a continued line' => mirror('build/site').sub('--verbose ./build/site ', "--verbose \\\n./build/site-private ")
    }
    forms.each do |form, script|
      # Given: a deploy job whose transfer of build/site-private to the public site uses <form>
      job = deploy_job(GUARD.sub('build/site', 'build/site-private'), script)

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job and build/site-private
      refute passed, "#{form} was not read"
      assert_includes err, 'job deploy-site publishes build/site-private to ${SFTP_REMOTE_BASE}/site; only build/site may go there'
    end
  end

  def test_a_deploy_job_the_check_cannot_read_is_refused
    unreadable = {
      'lftp -e' => ['lftp -u "$U","$P" sftp://host -e "mirror -R ./build/site-private ${SFTP_REMOTE_BASE}/site; bye"', 'lftp is read only when it takes its commands from a heredoc'],
      'lftp -f' => ['lftp -f deploy.lftp', 'lftp is read only when it takes its commands from a heredoc'],
      'a piped script' => ['cat deploy.lftp | lftp -u "$U","$P" sftp://host', 'lftp is read only when it takes its commands from a heredoc'],
      'an lftp source' => [mirror('build/site').sub(/mirror -R .*\n/, "source deploy.lftp\n"), 'runs lftp command `source deploy.lftp`'],
      'an lftp put' => [mirror('build/site').sub(/mirror -R .*\n/, "mput -O site build/site-preview/*\n"), 'runs lftp command `mput'],
      'a target directory option' => [mirror('build/site').sub('--verbose', '-O elsewhere'), 'mirror option -O is not one this check reads'],
      'rsync' => ['rsync -a build/site-preview/ host:site', 'runs rsync'],
      'scp' => ['scp -r build/site host:site', 'runs scp']
    }
    unreadable.each do |form, (script, message)|
      # Given: a deploy job that transfers with <form>
      job = deploy_job(script).merge('env' => { 'SFTP_HOST' => '${{ vars.SFTP_HOST }}' })

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job and what it cannot read
      refute passed, "#{form} was accepted"
      assert_includes err, 'job deploy-site'
      assert_includes err, message
    end
  end

  def test_a_deploy_job_that_runs_a_program_outside_its_list_is_refused
    codes = {
      'a script file' => 'scripts/deploy-target.sh preview',
      'a shell reading a file' => 'bash deploy.sh',
      'an interpreter with a file' => 'python3 deploy.py build/site',
      'inline interpreter code' => %(ruby -e 'system("cp -r build/site-x/. build/site/")'),
      'a sourced file' => 'source deploy.env',
      'make' => 'make deploy-preview',
      'npm run' => 'npm run deploy:preview',
      'gradle' => 'gradle deployPreview',
      'a shell behind timeout' => 'timeout 600 bash scripts/deploy.sh preview',
      'a shell behind env' => 'env bash scripts/deploy.sh preview',
      'a shell behind sudo -E' => 'sudo -E bash scripts/deploy.sh preview'
    }
    codes.each do |code, command|
      # Given: a job with webspace credentials that runs <code>
      job = deploy_job(command).merge('env' => { 'SFTP_PASSWORD' => '${{ secrets.SFTP_PASSWORD }}' })

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job and the command
      refute passed, "#{code} was accepted"
      assert_includes err, "job deploy-site runs `#{command}` in step 'Step 0'; a job that deploys runs only lftp"
    end
  end

  def test_an_action_in_a_job_with_webspace_credentials_is_refused
    # Given: a job with webspace credentials that deploys through an action
    job = deploy_job({ 'uses' => 'SamKirkland/FTP-Deploy-Action@v4', 'with' => { 'local-dir' => 'build/site/' } })
          .merge('env' => { 'SFTP_PASSWORD' => '${{ secrets.SFTP_PASSWORD }}' })

    # When: its workflow is checked
    passed, err = check_workflow(job)

    # Then: the check fails naming the job and the action
    refute passed
    assert_includes err, 'job deploy-site uses SamKirkland/FTP-Deploy-Action@v4 in a job that holds webspace credentials'
  end

  def test_a_public_transfer_that_is_only_a_dry_run_fails
    # Given: a deploy job whose only mirror of build/site to the public site is a dry run
    job = deploy_job(GUARD, mirror('build/site').sub('--verbose', '--verbose --dry-run'))

    # When: its workflow is checked
    passed, err = check_workflow(job)

    # Then: the check fails naming the job and the dry run
    refute passed
    assert_includes err, 'job deploy-site runs `mirror -R --delete --verbose --dry-run ./build/site ${SFTP_REMOTE_BASE}/site` ' \
                         "in step 'Step 1'; mirror --dry-run transfers nothing"
    # And: it reports that nothing publishes build/site
    assert_includes err, 'no workflow publishes build/site to ${SFTP_REMOTE_BASE}/site in a form this check reads'
  end

  def test_a_public_transfer_that_publishes_only_part_of_the_site_fails
    line = 'mirror -R --delete --verbose ./build/site ${SFTP_REMOTE_BASE}/site'
    narrowed = lambda do |option, shown|
      [mirror('build/site').sub('--verbose', "--verbose #{option}"), "; #{shown} may send only part of build/site"]
    end
    forms = {
      'no recursion' => narrowed.call('-r', '-r'),
      'only existing files' => narrowed.call('--only-existing', '--only-existing'),
      'only missing files' => narrowed.call('--only-missing', '--only-missing'),
      'a time range' => narrowed.call('--newer-than=now', '--newer-than'),
      'an include filter' => narrowed.call('--include-glob *.css', '--include-glob'),
      'an exclusion of every name' => narrowed.call("--exclude-glob '*'", '--exclude-glob'),
      'an exclusion by expression' => narrowed.call('-x .', '-x'),
      'ignoring the time' => narrowed.call('--ignore-time', '--ignore-time'),
      'a bye before the mirror' =>
        [mirror('build/site').sub("#{line}\n", "bye\n#{line}\n"), "runs lftp command `#{line}` in step 'Step 1' after lftp exits"]
    }
    forms.each do |form, (transfer, message)|
      # Given: a deploy job whose only mirror of build/site to the public site has <form>
      job = deploy_job(GUARD, transfer)

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job and <form>
      refute passed, "#{form} was accepted"
      assert_includes err, 'job deploy-site'
      assert_includes err, message
      # And: it reports that nothing publishes build/site
      assert_includes err, 'no workflow publishes build/site to ${SFTP_REMOTE_BASE}/site in a form this check reads'
    end
  end

  def test_a_public_transfer_that_may_fail_quietly_fails
    # Given: a deploy job whose transfer of build/site has continue-on-error
    job = deploy_job(GUARD, { 'run' => mirror('build/site'), 'continue-on-error' => true })

    # When: its workflow is checked
    passed, err = check_workflow(job)

    # Then: the check fails naming the job and continue-on-error
    refute passed
    assert_includes err, "job deploy-site publishes build/site to ${SFTP_REMOTE_BASE}/site in step 'Step 1' with continue-on-error"
  end

  def test_a_second_lftp_call_after_a_bye_is_read_on_its_own
    Dir.mktmpdir do |root|
      # Given: a deploy job whose step lists the webspace with one lftp call and then mirrors build/architecture with another
      listing = mirror('build/site').sub(/mirror -R .*\n/, "cls -1 ${SFTP_REMOTE_BASE}\n")
      write_workflow(root, deploy_job(listing + mirror('build/architecture', '${SFTP_REMOTE_BASE}/architecture')))

      # When: its workflow is checked
      violations = DeploySources.workflow_violations(root, required: [])

      # Then: no problem is reported
      assert_empty violations
    end
  end

  def test_a_workflow_set_without_a_readable_public_transfer_fails
    # Given: workflows whose only deploy job transfers the architecture
    job = deploy_job(mirror('build/architecture', '${SFTP_REMOTE_BASE}/architecture'))

    # When: they are checked
    passed, err = check_workflow(job)

    # Then: the check fails, because nothing publishes build/site in a form it reads
    refute passed
    assert_includes err, 'no workflow publishes build/site to ${SFTP_REMOTE_BASE}/site in a form this check reads'
  end

  def test_a_step_between_the_guard_and_the_transfer_fails
    between = {
      'an artifact downloaded into build/site' => { 'uses' => 'actions/download-artifact@v8', 'with' => { 'name' => 'preview', 'path' => 'build/site' } },
      'a link that replaces build/site' => 'cd build && rm -rf site && ln -s site-private site',
      'the installation of lftp' => 'sudo apt-get install -y lftp'
    }
    between.each do |step, run|
      # Given: a deploy job with <step> between its guard and the transfer of build/site
      job = deploy_job(GUARD, run, mirror('build/site'))

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job and build/site
      refute passed, "#{step} between guard and transfer was accepted"
      assert_includes err, 'job deploy-site publishes build/site to ${SFTP_REMOTE_BASE}/site without running'
    end
  end

  def test_options_with_values_and_a_trailing_slash_are_read_correctly
    # Given: a deploy job that mirrors build/site with -P5 and --parallel=2 to the public site with a trailing slash
    site = mirror('build/site', '${SFTP_REMOTE_BASE}/site/').sub('--verbose', '--verbose -P5 --parallel=2')
    # And: mirrors build/architecture with --exclude-glob .git and -x a value
    architecture = mirror('build/architecture', '${SFTP_REMOTE_BASE}/architecture')
                   .sub('--verbose', '--exclude-glob .git -x \\.tmp$')
    job = deploy_job(GUARD, site, architecture)

    # When: its workflow is checked
    passed, err = check_workflow(job)

    # Then: no problem is reported
    assert passed, err
  end

  def test_a_glob_or_link_that_reaches_a_non_public_target_fails
    {
      'a glob' => ['cp -r build/site-pr*/. build/site/', 'build/site-preview'],
      'a link made inside build' => ['cd build && rm -rf site && ln -s site-private site', 'build/site-private']
    }.each do |form, (run, target)|
      # Given: a deploy job that reaches <target> through <form> before checking and mirroring build/site
      job = deploy_job(run, GUARD, mirror('build/site'))

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job and <target>
      refute passed, "#{form} was accepted"
      assert_includes err, "job deploy-site reads #{target} in step 'Step 0'"
    end
  end

  def test_an_environment_that_could_change_the_guard_fails
    {
      'RUBYOPT on the guard step' => [deploy_job({ 'run' => GUARD, 'env' => { 'RUBYOPT' => '-r./noop' } }, mirror('build/site')),
                                      "sets RUBYOPT in step 'Step 0'"],
      'PATH for the job' => [deploy_job(GUARD, mirror('build/site')).merge('env' => { 'PATH' => './bin' }),
                             'sets PATH in the job'],
      'a write to GITHUB_ENV' => [deploy_job('echo "RUBYLIB=./x" >> "$GITHUB_ENV"', GUARD, mirror('build/site')),
                                  "writes GITHUB_ENV or GITHUB_PATH in step 'Step 0'"]
    }.each do |form, (job, message)|
      # Given: a deploy job with <form>
      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job and the setting
      refute passed, "#{form} was accepted"
      assert_includes err, "job deploy-site #{message}"
    end
  end

  def test_an_lftp_call_with_a_prefix_is_read_as_lftp
    {
      'a variable assignment' => 'LFTP_PASSWORD="$SFTP_PASSWORD" lftp --env-password -u "$SFTP_USER" sftp://$SFTP_HOST',
      'sudo' => 'sudo lftp -u "$SFTP_USER","$SFTP_PASSWORD" sftp://$SFTP_HOST'
    }.each do |prefix, call|
      # Given: a deploy job that starts lftp with <prefix> and mirrors build/architecture to the public site
      script = mirror('build/architecture').sub(/\Alftp .*<<EOF/, "#{call} <<EOF")
      job = deploy_job(GUARD.sub('build/site', 'build/architecture'), script)

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job and build/architecture
      refute passed, "lftp after #{prefix} was not read"
      assert_includes err, 'job deploy-site publishes build/architecture to ${SFTP_REMOTE_BASE}/site; only build/site may go there'
    end
  end

  def test_lftp_fed_by_a_here_string_is_refused
    # Given: a deploy job that feeds lftp its commands from a here-string
    job = deploy_job(GUARD, 'lftp -u "$U","$P" sftp://host <<< "mirror -R ./build/site ${SFTP_REMOTE_BASE}/site"')

    # When: its workflow is checked
    passed, err = check_workflow(job)

    # Then: the check fails naming the job and the lftp call
    refute passed
    assert_includes err, 'lftp is read only when it takes its commands from a heredoc'
  end

  def test_a_workflow_with_yaml_anchors_is_read
    Dir.mktmpdir do |root|
      # Given: a workflow whose deploy job takes its environment from a YAML anchor
      FileUtils.mkdir_p(File.join(root, '.github/workflows'))
      File.write(File.join(root, '.github/workflows/deploy.yml'), <<~YAML)
        env: &webspace
          SFTP_HOST: host
        jobs:
          deploy-site:
            runs-on: ubuntu-latest
            env: *webspace
            steps:
              - name: Guard
                run: #{GUARD}
              - name: Deploy
                run: |
        #{mirror('build/site').gsub(/^/, ' ' * 10)}
      YAML

      # When: its workflow is checked
      _, err, status = Open3.capture3('ruby', SCRIPT, '--workflows', root)

      # Then: no problem is reported
      assert status.success?, err
    end
  end

  def test_a_workflow_that_is_not_valid_yaml_is_refused
    Dir.mktmpdir do |root|
      # Given: a workflow file that is not valid YAML
      FileUtils.mkdir_p(File.join(root, '.github/workflows'))
      File.write(File.join(root, '.github/workflows/deploy.yml'), "jobs: [\n")

      # When: its workflow is checked
      _, err, status = Open3.capture3('ruby', SCRIPT, '--workflows', root)

      # Then: the check fails naming the file, without a stack trace
      refute status.success?
      assert_includes err, '::error::.github/workflows/deploy.yml cannot be read as YAML'
      refute_includes err, '.rb:'
    end
  end

  def test_a_transfer_that_runs_after_a_failed_guard_fails
    ['always()', 'failure()', '${{ !cancelled() }}', 'success() || failure()', 'success()'].each do |condition|
      # Given: a deploy job whose transfer of build/site runs under <condition>
      job = deploy_job(GUARD, { 'run' => mirror('build/site'), 'if' => condition })

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job, build/site, and the condition
      refute passed, "a transfer under #{condition} was accepted"
      assert_includes err, "job deploy-site publishes build/site to ${SFTP_REMOTE_BASE}/site in step 'Step 1' " \
                           "under its own condition `#{condition}`"
    end
  end

  def test_a_transfer_that_resolves_its_source_elsewhere_fails
    cases = {
      'a working directory for the workflow' =>
        [deploy_job(GUARD, mirror('build/site')), { 'defaults' => { 'run' => { 'working-directory' => 'other' } } },
         'runs in working directory other set for the workflow'],
      'a working directory for the job' =>
        [deploy_job(GUARD, mirror('build/site')).merge('defaults' => { 'run' => { 'working-directory' => 'other' } }), {},
         'runs in working directory other set for the job'],
      'a working directory on the transfer step' =>
        [deploy_job(GUARD, { 'run' => mirror('build/site'), 'working-directory' => 'other' }), {},
         "transfers in step 'Step 1' from working directory other"],
      'a cd before the transfer' =>
        [deploy_job(GUARD, "cd other\n#{mirror('build/site')}"), {}, "changes directory in step 'Step 1'"],
      'an lftp lcd before the transfer' =>
        [deploy_job(GUARD, mirror('build/site').sub('set sftp:auto-confirm yes', 'lcd other')), {},
         "changes directory in step 'Step 1'"]
    }
    cases.each do |change, (job, workflow, message)|
      # Given: a deploy job that checks and mirrors build/site with <change>
      # When: its workflow is checked
      passed, err = check_workflow(job, workflow)

      # Then: the check fails naming the job and the directory change
      refute passed, "#{change} was accepted"
      assert_includes err, "job deploy-site #{message}"
    end
  end

  def test_a_transfer_step_that_runs_more_than_lftp_fails
    commands = {
      'a copy into build/site' => ["cp -r review-pages/. build/site/\n#{mirror('build/site')}", 'cp -r review-pages/. build/site/'],
      'a copy from a name built at run time' =>
        [{ 'run' => "cp -r build/site-$KIND/. build/site/\n#{mirror('build/site')}", 'env' => { 'KIND' => 'preview' } },
         'cp -r build/site-$KIND/. build/site/'],
      'a command after the lftp call' => ["#{mirror('build/site')}echo done", 'echo done']
    }
    commands.each do |command, (transfer, shown)|
      # Given: a deploy job whose transfer step of build/site also runs <command>
      job = deploy_job(GUARD, transfer)

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job, build/site, and the command
      refute passed, "#{command} was accepted"
      assert_includes err, "job deploy-site publishes build/site to ${SFTP_REMOTE_BASE}/site in step 'Step 1', which also runs `#{shown}`"
    end
  end

  def test_an_lftp_call_that_could_run_more_than_its_transfer_fails
    set_line = 'set sftp:auto-confirm yes'
    forms = {
      'a setting that runs a command at exit' =>
        ['set cmd:at-exit "bye"', 'runs lftp command `set cmd:at-exit "bye"`'],
      'a command substitution in the heredoc' =>
        ['set net:timeout $(cp -r build/site-x/. build/site/)20', 'expands `set net:timeout $(cp'],
      'a GitHub expression in the heredoc' =>
        ["set net:timeout ${{ 'x' }}20", "expands `set net:timeout ${{ 'x' }}20`"],
      'a variable other than SFTP_ in the heredoc' =>
        ['set net:timeout $KIND', 'expands `set net:timeout $KIND`'],
      'a substitution behind a comment sign' =>
        ['set net:timeout 20 # `cp -r build/site-x/. build/site/`', 'expands `set net:timeout 20 #']
    }
    cases = forms.transform_values { |(line, message)| [mirror('build/site').sub(set_line, line), message] }
    cases['a command substitution in the lftp line'] =
      [mirror('build/site').sub('sftp://$SFTP_HOST', 'sftp://$(cp -r build/site-x/. build/site/)$SFTP_HOST'), 'expands `lftp -u']
    cases.each do |form, (transfer, message)|
      # Given: a deploy job whose lftp call of build/site contains <form>
      job = deploy_job(GUARD, transfer)

      # When: its workflow is checked
      passed, err = check_workflow(job)

      # Then: the check fails naming the job and the line
      refute passed, "#{form} was accepted"
      assert_includes err, "job deploy-site #{message}"
    end
  end

  def test_a_shell_that_could_skip_the_guard_or_the_transfer_fails
    shell = 'true {0}'
    cases = {
      'a default shell for the workflow' =>
        [deploy_job(GUARD, mirror('build/site')), { 'defaults' => { 'run' => { 'shell' => shell } } },
         "runs under shell `#{shell}` set for the workflow"],
      'a default shell for the job' =>
        [deploy_job(GUARD, mirror('build/site')).merge('defaults' => { 'run' => { 'shell' => shell } }), {},
         "runs under shell `#{shell}` set for the job"],
      'a shell of its own on the transfer step' =>
        [deploy_job(GUARD, { 'run' => mirror('build/site'), 'shell' => shell }), {},
         "transfers in step 'Step 1' under shell `#{shell}`"]
    }
    cases.each do |form, (job, workflow, message)|
      # Given: a deploy job that checks and mirrors build/site under <shell>
      # When: its workflow is checked
      passed, err = check_workflow(job, workflow)

      # Then: the check fails naming the job and the shell
      refute passed, "#{form} was accepted"
      assert_includes err, "job deploy-site #{message}"
    end
  end

  def test_a_registered_preview_destination_takes_its_own_target_only
    registry = DeploySources::DESTINATIONS.merge('${SFTP_PREVIEW_REMOTE_BASE}' => 'build/site-preview')
    Dir.mktmpdir do |root|
      # Given: a registry that adds the preview destination for build/site-preview
      write_workflow(root, deploy_job(mirror('build/site-preview', '${SFTP_PREVIEW_REMOTE_BASE}')))

      # When: a job that mirrors build/site-preview to it is checked
      violations = DeploySources.workflow_violations(root, destinations: registry, required: [])

      # Then: no problem is reported
      assert_empty violations
    end
    Dir.mktmpdir do |root|
      # And: a job that mirrors build/site-preview to the public site still fails
      write_workflow(root, deploy_job(GUARD.sub('build/site', 'build/site-preview'), mirror('build/site-preview')))
      violations = DeploySources.workflow_violations(root, destinations: registry)
      assert_includes violations.join("\n"), 'publishes build/site-preview to ${SFTP_REMOTE_BASE}/site; only build/site may go there'
    end
  end

  def test_a_target_with_pages_of_a_non_public_target_is_refused
    pages = {
      'noindex' => '<head><meta name="robots" content="noindex, nofollow"></head>',
      'status notice' => '<aside class="status-notice status-notice-preview" role="note"></aside>'
    }
    pages.each do |mark, html|
      Dir.mktmpdir do |dir|
        # Given: a target whose page carries <mark>
        FileUtils.mkdir_p(File.join(dir, 'articles'))
        File.write(File.join(dir, 'index.html'), '<html><head></head><body></body></html>')
        File.write(File.join(dir, 'articles/draft.html'), "<html>#{html}</html>")

        # When: the target is checked before the transfer
        passed, err = check_target(dir)

        # Then: the check fails naming the page and <mark>
        refute passed, "a page with #{mark} was accepted"
        assert_includes err, "#{File.join(dir, 'articles/draft.html')} carries #{mark}"
        refute_includes err, 'index.html'
      end
    end
  end

  def test_the_public_target_passes_the_check_before_the_transfer
    Dir.mktmpdir do |dir|
      # Given: a target whose pages carry neither noindex nor a status notice
      File.write(File.join(dir, 'index.html'),
                 '<html><head><link rel="stylesheet" href="style.css"></head><body><p>status-notice</p></body></html>')

      # When: the target is checked before the transfer
      passed, err = check_target(dir)

      # Then: no problem is reported
      assert passed, err
    end
  end

  def test_a_missing_target_is_refused
    Dir.mktmpdir do |dir|
      # Given: a deploy job whose target directory does not exist
      missing = File.join(dir, 'site')

      # When: the target is checked before the transfer
      passed, err = check_target(missing)

      # Then: the check fails naming the directory
      refute passed
      assert_includes err, "#{missing} does not exist"
    end
  end

  def test_a_target_without_pages_is_refused
    Dir.mktmpdir do |dir|
      # Given: a target that holds assets but no page
      FileUtils.mkdir_p(File.join(dir, 'stylesheet'))
      File.write(File.join(dir, 'stylesheet/style.css'), 'body {}')
      File.write(File.join(dir, 'favicon.ico'), '')

      # When: the target is checked before the transfer
      passed, err = check_target(dir)

      # Then: the check fails naming the directory, because mirroring it would empty the public site
      refute passed
      assert_includes err, "#{dir} holds no page; mirroring it would empty the destination"
    end
  end

  def test_the_check_runs_on_every_pipeline_change
    # Given: the workflows of this repository
    jobs = YAML.safe_load(File.read(File.join(ROOT, '.github/workflows/update-profile.yml'))).fetch('jobs')

    # When: the pull request check and the build job are read
    runs = %w[pr-check build-docs].to_h do |name|
      [name, jobs.fetch(name).fetch('steps').map { |step| step['run'].to_s }.join("\n")]
    end

    # Then: both run the deploy source check, so it fails before any deploy job starts
    runs.each { |name, run| assert_match(/\bverifyDeploySources\b/, run, "#{name} does not run the check") }
    deploy_jobs = jobs.select { |_, job| job.fetch('steps', []).any? { |step| step['run'].to_s.include?('mirror -R') } }
    refute_empty deploy_jobs
    deploy_jobs.each do |name, job|
      assert_includes Array(job['needs']), 'build-docs', "#{name} could start without the check"
    end
  end
end
