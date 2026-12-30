# frozen_string_literal: true

# Behaviour specification bridge for the privacy gate.
#
# Bridged from features/privacy-gate.feature by the sanitized scenario title.
# Every contact value here is synthetic. The PDF and QR scenarios need the
# reader of scripts/BinaryArtifacts.java, whose classpath Gradle passes:
# run them through ./gradlew testPrivacyGate.

require 'minitest/autorun'
require 'fileutils'
require 'open3'
require 'pathname'
require 'tmpdir'
require 'yaml'

require_relative '../scripts/check-private-contact-data'

class PrivacyGateTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SCRIPT = File.join(ROOT, 'scripts', 'check-private-contact-data.rb')

  EMAIL = 'erika.private@example.org'
  PHONE = '+49 170 5550123'
  STREET = 'Beispielstraße 17a'
  CONFIG = <<~TEXT
    # synthetic values
    email: #{EMAIL}
    phone: #{PHONE}
    address: #{STREET}
  TEXT
  RAW_VALUES = [EMAIL, PHONE, STREET, '1705550123', 'Beispielstr'].freeze

  # The environment of a run: nothing from the developer's own configuration.
  def clean_env(extra = {})
    names = %w[PRIVACY_CHECK_VALUES REQUIRE_PRIVACY_CHECK CONTACT_EMAIL CONTACT_TEL
                                                 CONTACT_TEL_PRINT CONTACT_STREET CONTACT_PLZ CONTACT_CITY SITE_EMAIL
                                                 SITE_STREET SITE_PLZ SITE_CITY]
    names.to_h { |name| [name, nil] }.merge(
      'BINARY_ARTIFACT_CLASSPATH' => ENV['BINARY_ARTIFACT_CLASSPATH'],
      'PRIVACY_CHECK_JAVA' => ENV['PRIVACY_CHECK_JAVA']
    ).merge(extra)
  end

  def values(config = CONFIG)
    PrivateContactData.build_values(PrivateContactData.parse_config(config))
  end

  def reader
    classpath = ENV['BINARY_ARTIFACT_CLASSPATH'].to_s
    flunk 'BINARY_ARTIFACT_CLASSPATH is not set; run ./gradlew testPrivacyGate' if classpath.empty?
    PrivateContactData::BinaryReader.new(classpath: classpath, java: ENV['PRIVACY_CHECK_JAVA'] || 'java')
  end

  def with_target(files)
    Dir.mktmpdir('privacy-gate-test') do |dir|
      root = Pathname.new(dir) + 'site'
      files.each do |relative, content|
        path = root + relative
        path.dirname.mkpath
        path.binwrite(content)
      end
      yield root
    end
  end

  def scan(root, scanner_values = values, binary = nil)
    scanner = PrivateContactData::TargetScanner.new(scanner_values, binary)
    scanner.scan(root.to_s, 'build/site')
    scanner
  end

  # A PDF small enough to write by hand: one page in a standard font, an Info
  # dictionary and a link annotation. PDFBox reads it like any other.
  def minimal_pdf(text:, author:, uri:)
    objects = [
      '<< /Type /Catalog /Pages 2 0 R >>',
      '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> ' \
      '/Contents 4 0 R /Annots [6 0 R] >>',
      nil,
      '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
      "<< /Type /Annot /Subtype /Link /Rect [72 600 300 620] /A << /S /URI /URI (#{uri}) >> >>",
      "<< /Author (#{author}) /Title (Synthetic) >>"
    ]
    stream = "BT /F1 12 Tf 72 720 Td (#{text}) Tj ET"
    objects[3] = "<< /Length #{stream.bytesize} >>\nstream\n#{stream}\nendstream"
    pdf = +"%PDF-1.4\n"
    offsets = objects.each_with_index.map do |body, index|
      offset = pdf.bytesize
      pdf << "#{index + 1} 0 obj\n#{body}\nendobj\n"
      offset
    end
    xref = pdf.bytesize
    pdf << "xref\n0 #{objects.size + 1}\n0000000000 65535 f \n"
    offsets.each { |offset| pdf << format("%010d 00000 n \n", offset) }
    pdf << "trailer\n<< /Size #{objects.size + 1} /Root 1 0 R /Info 7 0 R >>\nstartxref\n#{xref}\n%%EOF\n"
    pdf
  end

  def qr_png(payload, dir)
    path = File.join(dir, 'code.png')
    _out, err, status = Open3.capture3(ENV['PRIVACY_CHECK_JAVA'] || 'java', '-Djava.awt.headless=true',
                                       '-cp', ENV['BINARY_ARTIFACT_CLASSPATH'].to_s,
                                       File.join(ROOT, 'scripts', 'BinaryArtifacts.java'), 'encode-qr', path,
                                       stdin_data: payload)
    assert status.success?, err
    File.binread(path)
  end

  def categories(scanner)
    scanner.findings.map { |finding| finding.label.split.first }.uniq.sort
  end

  def test_a_private_value_is_found_in_the_forms_a_page_writes_it_in
    # Given: private values for e-mail, phone and address
    pages = {
      'entities.html' => '<a href="mailto:erika.private&#64;example.org">Mail</a>',
      'percent.html' => '<a href="mailto:erika.private%40EXAMPLE.org">Mail</a>',
      'spelled.html' => '<p>Erika.Private [at] example [dot] org</p>',
      'separators.html' => '<p>Telefon: 0170 / 555-01 23</p>',
      'country.html' => '<a href="tel:+491705550123">Anrufen</a>',
      'tab.html' => "<p>Telefon: +49 170\t5550123</p>",
      'narrow.html' => "<p>Telefon: +49\u202F170\u202F555\u200901\u202F23</p>",
      'dash.html' => "<p>Telefon: 0170\u2013555\u20110123</p>",
      'wrapped.html' => "<p>Telefon: 0170\n5550123</p>",
      'street.html' => '<p>Beispielstr. 17 a<br>12345 Irgendwo</p>',
      'split.html' => '<p>Beispiel<span>strasse</span> 17a</p>'
    }

    with_target(pages) do |root|
      # When: pages carry them as entities, percent-encoded, in another case, ...
      scanner = scan(root)

      # Then: each of them is reported with its category
      found = scanner.findings.to_h { |finding| [File.basename(finding.path), finding.label.split.first] }
      assert_equal 'email', found['entities.html']
      assert_equal 'email', found['percent.html']
      assert_equal 'email', found['spelled.html']
      assert_equal 'phone', found['separators.html']
      assert_equal 'phone', found['country.html']
      # And: a tab, a narrow no-break space, a thin space, a dash or a line break hides no number (#190)
      %w[tab.html narrow.html dash.html wrapped.html].each { |page| assert_equal 'phone', found[page], page }
      assert_equal 'address', found['street.html']
      assert_equal 'address', found['split.html']
      assert_empty scanner.unreadable
    end
  end

  def test_released_data_is_not_a_finding
    # Given: private values for e-mail, phone and address
    page = <<~HTML
      <p>Geburtsdatum 16.12.1971, Kontakt: impressum@example.net, Threema T7NKBU29</p>
      <p>Musterweg 1, 54321 Anderswo, Telefon über E-Mail</p>
      <p>Build 2026-12-23, Version 1.705.550, Artikel 170 und 5550 Wörter</p>
      <a href="https://example.com/erika.private">Profil</a>
    HTML

    with_target('index.html' => page, 'style.css' => 'a { margin: 0 170px 5550px; }') do |root|
      # When: a page carries other e-mail addresses, dates, numbers and the address of the legal notice
      scanner = scan(root)

      # Then: nothing is reported
      assert_empty scanner.findings
      assert_empty scanner.unreadable
    end
  end

  def test_a_private_value_in_a_pdf_is_found_in_its_text_metadata_and_links
    # Given: a PDF carrying one private value in its text, one in its metadata and one in a link
    pdf = minimal_pdf(text: 'Beispielstrasse 17a', author: EMAIL, uri: 'tel:+491705550123')

    with_target('cv.pdf' => pdf) do |root|
      # When: the target is checked
      scanner = scan(root, values, reader)

      # Then: each is reported with the part of the PDF it is in
      reported = scanner.findings.map { |finding| [finding.scope, finding.label.split.first] }
      assert_includes reported, ['PDF text', 'address']
      assert_includes reported, ['PDF metadata', 'email']
      assert_includes reported, ['PDF links and annotations', 'phone']
      assert_empty scanner.unreadable
    end
  end

  def test_a_private_value_in_a_qr_code_is_found
    # Given: a PNG with a QR code that encodes a private value
    Dir.mktmpdir('privacy-gate-qr') do |dir|
      png = qr_png("BEGIN:VCARD\nVERSION:3.0\nFN:Erika\nTEL:+491705550123\nEND:VCARD\n", dir)

      with_target('assets/contact-qr.png' => png, 'assets/plain.png' => qr_png('https://example.com/contact', dir)) do |root|
        # When: the target is checked
        scanner = scan(root, values, reader)

        # Then: the QR code content is reported
        assert_equal [['build/site/assets/contact-qr.png', 'QR code content', 'phone']],
                     scanner.findings.map { |finding| [finding.path, finding.scope, finding.label.split.first] }
        assert_empty scanner.unreadable
      end
    end
  end

  def test_the_report_names_file_scope_and_category_but_never_the_value
    # Given: a target with private values in a page and a PDF
    pdf = minimal_pdf(text: 'Telefon 0170 5550123', author: 'Erika', uri: "mailto:#{EMAIL}")

    with_target('cv.html' => "<p>#{STREET}</p>", 'cv.pdf' => pdf) do |root|
      # When: the check runs from the command line
      out, err, status = Open3.capture3(clean_env('PRIVACY_CHECK_VALUES' => CONFIG),
                                        'ruby', SCRIPT, '--target-dir', root.to_s, '--label', 'build/site')

      # Then: it fails, and its output names the files, scopes and categories and contains none of the values
      refute status.success?
      output = out + err
      assert_includes output, 'build/site/cv.html: HTML contains a private address'
      assert_includes output, 'build/site/cv.pdf: PDF text contains a private phone'
      assert_includes output, 'build/site/cv.pdf: PDF links and annotations contains a private email'
      RAW_VALUES.each { |value| refute_includes output.downcase, value.downcase }
      refute_includes output, 'example.org'
    end
  end

  def test_a_file_name_that_holds_a_private_value_is_reported_without_the_name
    # Given: a target and a commit with a file whose name or extension holds a private value, in a target directory whose name holds one
    named = "anruf-0170-5550123.html"
    with_target(named => '<p>public</p>', "#{EMAIL}/index.html" => '<p>public</p>', 'card.vcf' => '') do |root|
      FileUtils.mv(root + 'card.vcf', root + "#{STREET}.vcf")

      # When: the target and the push are checked from the command line, with and without a label, and a file cannot be read
      out, err, status = Open3.capture3(clean_env('PRIVACY_CHECK_VALUES' => CONFIG),
                                        'ruby', SCRIPT, '--target-dir', root.to_s, '--label', 'build/site')

      # Then: the file is reported under a placeholder, and no output contains the value or the error message of the failed read
      refute status.success?
      output = out + err
      assert_match %r{build/site/\[redacted name \d\]: file name contains a private phone}, output
      assert_match %r{build/site/\[redacted name \d\]/index\.html: file name contains a private email}, output
      assert_match %r{build/site/\[redacted name \d\]: a contact card must not be part of a public target}, output
      (RAW_VALUES + ['5550123', 'erika.private', 'Beispielstra']).each { |value| refute_includes output.downcase, value.downcase }
    end

    with_repository do |dir|
      sha = commit(dir, named, "public\n", 'Add page')
      out, err, status = pre_push(dir, sha)
      refute status.success?
      output = out + err
      assert_includes output, "[redacted name 1]: file name contains a private phone"
      %w[5550123 0170].each { |value| refute_includes output, value }
    end

    # An unknown extension that holds the value, and a target directory named after one, without --label.
    Dir.mktmpdir('privacy-gate-test') do |dir|
      root = Pathname.new(dir) + EMAIL
      root.mkpath
      (root + 'note.01705550123').write('public')
      out, err, status = Open3.capture3(clean_env('PRIVACY_CHECK_VALUES' => CONFIG), 'ruby', SCRIPT, '--target-dir', root.to_s)
      refute status.success?
      output = out + err
      assert_match(/file type \[redacted name \d\] cannot be checked/, output)
      (RAW_VALUES + %w[5550123 erika.private]).each { |value| refute_includes output.downcase, value.downcase }
    end

    # A file that cannot be read is reported, without the message of the failed read, which names the path.
    refusing_path = Struct.new(:path) do
      def binread
        raise Errno::EACCES, path.to_s
      end
    end
    unreadable = Class.new(PrivateContactData::TargetScanner) do
      define_method(:read_bytes) { |path| super(refusing_path.new(path)) }
    end
    with_target("#{STREET}.html" => '<p>public</p>') do |root|
      scanner = unreadable.new(values, nil)
      scanner.scan(root.to_s, 'build/site')
      report = (scanner.findings.map(&:to_s) + scanner.unreadable).join("\n")
      assert_match %r{build/site/\[redacted name \d\]: file could not be read}, report
      refute_includes report, 'Beispielstra'
      refute_includes report, 'Permission denied'
    end
  end

  def test_an_artifact_the_check_cannot_read_stops_the_publication
    # Given: a target with a file of an unknown type, an unreadable PDF and a contact card
    files = { 'data.bin' => "\x00\x01", 'broken.pdf' => 'not a pdf', 'card.vcf' => "BEGIN:VCARD\nEND:VCARD\n" }

    with_target(files) do |root|
      # When: the target is checked
      scanner = scan(root, values, reader)

      # Then: each is reported as not checkable and the check fails
      reported = scanner.unreadable.join("\n")
      assert_includes reported, 'build/site/data.bin: file type .bin cannot be checked'
      assert_includes reported, 'build/site/broken.pdf: PDF could not be read'
      assert_includes reported, 'build/site/card.vcf: a contact card must not be part of a public target'
    end

    with_target('cv.pdf' => minimal_pdf(text: 'x', author: 'y', uri: 'https://example.com')) do |root|
      # A PDF with no reader configured cannot be checked either.
      assert_includes scan(root, values, nil).unreadable.join, 'no reader for PDF files is configured'
    end
  end

  def test_a_missing_configuration_fails_where_it_is_required
    # Given: no private values are configured
    with_target('index.html' => '<p>Hallo</p>') do |root|
      # When: the check runs with and without REQUIRE_PRIVACY_CHECK
      required_out, required_err, required = Open3.capture3(clean_env('REQUIRE_PRIVACY_CHECK' => 'true'),
                                                             'ruby', SCRIPT, '--target-dir', root.to_s)
      local_out, _local_err, local = Open3.capture3(clean_env, 'ruby', SCRIPT, '--target-dir', root.to_s)
      partial_out, partial_err, partial = Open3.capture3(clean_env('REQUIRE_PRIVACY_CHECK' => 'true',
                                                                   'PRIVACY_CHECK_VALUES' => "email: #{EMAIL}\n"),
                                                         'ruby', SCRIPT, '--target-dir', root.to_s)

      # Then: it fails in the publication pipeline and reports itself skipped elsewhere
      refute required.success?
      assert_includes required_out + required_err, 'fails closed'
      assert local.success?
      assert_includes local_out, 'skipped'
      refute partial.success?
      assert_includes partial_out + partial_err, 'no phone, address value'
    end
  end

  def test_a_private_value_that_is_also_released_is_refused_as_configuration
    # Given: a private address equal to the address of the legal notice
    env = clean_env('PRIVACY_CHECK_VALUES' => CONFIG, 'SITE_STREET' => 'Beispielstr. 17a')

    with_target('index.html' => '<p>Hallo</p>') do |root|
      # When: the check runs
      out, err, status = Open3.capture3(env, 'ruby', SCRIPT, '--target-dir', root.to_s)

      # Then: it fails on the configuration without printing the value
      refute status.success?
      assert_includes out + err, 'address (value 1) matches a released value of the legal notice'
      refute_includes out + err, 'Beispiel'
    end
  end

  def read(path)
    File.read(File.join(ROOT, path))
  end

  def workflow
    YAML.safe_load(read('.github/workflows/update-profile.yml'), aliases: true)
  end

  def test_every_published_target_is_checked_before_it_is_deployed
    # Given: the build and the deployment workflow
    build = read('build.gradle')
    job = workflow.fetch('jobs').fetch('build-docs')

    # When: the tasks that render a published target and the job that builds them are read
    checks = {
      'buildSite' => 'verifySitePrivacy',
      'buildArchitecture' => 'verifyArchitecturePrivacy',
      'buildReadme' => 'verifyReadmePrivacy',
      'buildSitePreview' => 'verifySitePreviewPrivacy'
    }

    # Then: each target is finalized by its privacy check, and the job requires the check and holds the values
    checks.each do |task, check|
      blocks = build.scan(/^tasks\.named\('#{task}'\) \{\n.*?^\}$/m)
      assert blocks.any? { |block| block.include?("finalizedBy tasks.named('#{check}')") },
             "#{task} is not finalized by #{check}"
    end
    assert_match(/verifyPrivacy\('verifySitePrivacy', \['build\/site', 'build\/article-comments'\]/, build)
    assert_equal 'true', job.fetch('env').fetch('REQUIRE_PRIVACY_CHECK')
    assert_equal '${{ secrets.PRIVACY_CHECK_VALUES }}', job.fetch('env').fetch('PRIVACY_CHECK_VALUES')
    assert_includes read('build.sh'), 'PRIVACY_CHECK_VALUES REQUIRE_PRIVACY_CHECK'
  end

  def test_private_values_are_not_available_to_pull_request_code
    # Given: the deployment workflow
    jobs = workflow.fetch('jobs')

    # When: the jobs that run for a pull request are read
    pull_request_jobs = jobs.reject { |_name, job| job['if'].to_s.include?("github.event_name != 'pull_request'") }
                            .reject { |_name, job| Array(job['needs']).include?('build-docs') }

    # Then: none of them references the privacy values, and the job that holds them never runs for a pull request
    refute_empty pull_request_jobs
    pull_request_jobs.each do |name, job|
      refute_includes job.to_yaml, 'PRIVACY_CHECK', "#{name} runs for pull requests and references the privacy values"
    end
    assert_includes jobs.fetch('build-docs').fetch('if'), "github.event_name != 'pull_request'"
    jobs.each do |name, job|
      next if name == 'build-docs'

      refute_includes job.to_yaml, 'secrets.PRIVACY_CHECK', "#{name} holds the privacy values"
    end
  end

  def test_the_ci_artifact_holds_only_the_published_targets
    # Given: the deployment workflow
    steps = workflow.fetch('jobs').fetch('build-docs').fetch('steps')

    # When: the uploaded paths are read
    upload = steps.find { |step| step['uses'].to_s.start_with?('actions/upload-artifact@') }
    paths = upload.fetch('with').fetch('path').split("\n").map(&:strip).reject(&:empty?)

    # Then: they are exactly the targets the deploy jobs publish
    assert_equal %w[build/site/ build/architecture/ build/readme/ build/article-comments/], paths
  end

  def git(dir, *args, env: {})
    out, err, status = Open3.capture3({ 'GIT_CONFIG_GLOBAL' => File::NULL, 'GIT_CONFIG_SYSTEM' => File::NULL }.merge(env),
                                      'git', *args, chdir: dir)
    assert status.success?, err
    out
  end

  def with_repository
    Dir.mktmpdir('privacy-gate-git') do |dir|
      git(dir, 'init', '-q', '-b', 'main')
      git(dir, 'config', 'user.name', 'Synthetic Owner')
      git(dir, 'config', 'user.email', 'released@example.net')
      git(dir, 'config', 'commit.gpgsign', 'false')
      git(dir, 'config', 'profile.allowedCommitEmail', 'released@example.net')
      git(dir, 'config', '--add', 'profile.allowedCommitEmail', 'noreply@example.com')
      yield dir
    end
  end

  def commit(dir, file, content, message)
    File.write(File.join(dir, file), content)
    git(dir, 'add', file)
    git(dir, 'commit', '-q', '-m', message)
    git(dir, 'rev-parse', 'HEAD').strip
  end

  def pre_push(dir, sha, remote: 'origin')
    Open3.capture3(clean_env('PRIVACY_CHECK_VALUES' => CONFIG, 'GIT_CONFIG_GLOBAL' => File::NULL),
                   'ruby', SCRIPT, '--git-pre-push', '--remote', remote,
                   stdin_data: "refs/heads/main #{sha} refs/heads/main #{'0' * 40}\n", chdir: dir)
  end

  def test_a_push_with_a_private_value_or_an_unreleased_address_is_refused
    # Given: a repository with a commit whose file holds a private value, and one whose co-author address is not released
    with_repository do |dir|
      leaking = commit(dir, 'notes.adoc', "Ruf an: 0170 555 0123\n", 'Add notes')
      coauthored = commit(dir, 'other.adoc', "nothing private\n",
                          "Add other\n\nCo-authored-by: Helper <helper@unreleased.example>")

      # When: the pre-push check runs for them
      out, err, status = pre_push(dir, coauthored)

      # Then: the push is refused, naming the commits and categories but not the values
      refute status.success?
      output = out + err
      assert_includes output, "commit #{leaking[0, 12]}: notes.adoc: changed file contains a private phone"
      assert_includes output, "commit #{coauthored[0, 12]}: a Co-authored-by trailer uses an e-mail address not released"
      refute_includes output, '555'
      refute_includes output, 'unreleased.example'
    end
  end

  def test_a_push_with_released_addresses_and_no_private_value_passes
    # Given: a repository whose commits use released addresses only
    with_repository do |dir|
      commit(dir, 'a.adoc', "public text\n", 'Add a')
      sha = commit(dir, 'b.adoc', "more public text\n", "Add b\n\nCo-authored-by: Assistant <noreply@example.com>")

      # When: the pre-push check runs for them
      out, err, status = pre_push(dir, sha)

      # Then: the push is accepted
      assert status.success?, out + err
      assert_includes out, '2 commit(s) checked'
    end
  end

  def test_content_that_first_appears_in_a_merge_commit_is_checked
    # Given: a merge commit that adds a private value which neither parent holds
    with_repository do |dir|
      commit(dir, 'a.adoc', "base\n", 'Base')
      git(dir, 'checkout', '-q', '-b', 'side')
      commit(dir, 'side.adoc', "side\n", 'Side')
      git(dir, 'checkout', '-q', 'main')
      commit(dir, 'main.adoc', "main\n", 'Main')
      git(dir, 'merge', '-q', '--no-ff', '--no-commit', 'side')
      File.write(File.join(dir, 'resolved.adoc'), "Telefon 0170 5550123\n")
      git(dir, 'add', 'resolved.adoc')
      git(dir, 'commit', '-q', '-m', 'Merge side')
      merge = git(dir, 'rev-parse', 'HEAD').strip

      # When: the pre-push check runs for it
      out, err, status = pre_push(dir, merge)

      # Then: the push is refused, naming the merge commit
      refute status.success?
      assert_includes out + err, "commit #{merge[0, 12]}: resolved.adoc: changed file contains a private phone"
    end
  end

  def test_a_new_branch_is_checked_against_the_remote_it_is_pushed_to
    # Given: a commit with a private value that another remote already holds, but not the target remote
    with_repository do |dir|
      public_base = commit(dir, 'a.adoc', "Telefon 0170 5550123\n", 'Old, already public at origin')
      git(dir, 'update-ref', 'refs/remotes/origin/main', public_base)
      leaking = commit(dir, 'b.adoc', "Mail: #{EMAIL}\n", 'Known to the mirror only')
      git(dir, 'update-ref', 'refs/remotes/mirror/main', leaking)
      head = commit(dir, 'c.adoc', "public\n", 'New')

      # When: a new branch with it is pushed to the target remote
      out, err, status = pre_push(dir, head, remote: 'origin')

      # Then: the commit is checked and the push is refused, while history the target remote holds is not checked again
      refute status.success?
      output = out + err
      assert_includes output, "commit #{leaking[0, 12]}: b.adoc: changed file contains a private email"
      refute_includes output, public_base[0, 12]
      out, err, status = pre_push(dir, head, remote: 'mirror')
      assert status.success?, out + err
      assert_includes out, '1 commit(s) checked'
    end
  end
end
