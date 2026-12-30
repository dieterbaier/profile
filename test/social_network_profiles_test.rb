# frozen_string_literal: true

# Behaviour specification for the social network profile texts (#164).
#
# Bridged to: features/social-network-profiles.feature. Each test method is named
# after the sanitized scenario title, with Given/When/Then comment anchors inside
# it. Most scenarios run against a small fixture tree, so a text can change
# without touching the real profile; the first one runs against the real sources.

require 'minitest/autorun'
require 'fileutils'
require 'tmpdir'
require 'yaml'
require 'cgi'
require_relative '../scripts/generate-social-network-profiles'

class SocialNetworkProfilesTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  FIXTURE_CONFIG = {
    'contact_attributes' => 'contact/attributes.adoc',
    'languages' => %w[de en],
    'fields' => {
      'headline' => { 'source' => 'profile/{lang}/headline.adoc', 'attribute' => 'profile_headline' },
      'about' => { 'sources' => ['profile/{lang}/summary.adoc', 'profile/{lang}/work.adoc'] }
    },
    'targets' => {
      'linkedin' => { 'name' => 'LinkedIn', 'profile_link_attribute' => 'linkedin_url', 'languages' => %w[de en],
                      'fields' => { 'headline' => { 'label' => 'Headline' }, 'about' => { 'label' => 'About' } } },
      'sessionize' => { 'name' => 'Sessionize', 'profile_link_attribute' => 'sessionize_url', 'languages' => %w[de en],
                        'fields' => { 'headline' => { 'label' => 'Tagline' }, 'about' => { 'label' => 'Biography' } } }
    }
  }.freeze

  def setup
    @root = Dir.mktmpdir('social-network-profiles')
    write('contact/attributes.adoc', ":linkedin_url: https://linkedin.example/me\n:sessionize_url: https://sessionize.example/me\n")
    %w[de en].each do |language|
      write("profile/#{language}/headline.adoc", ":profile_headline: Slogan #{language} | A & B\n")
      write("profile/#{language}/lead.adoc", ":profile_lead: Lead #{language}.\n")
      write("profile/#{language}/summary.adoc",
            "include::lead.adoc[]\n\n{profile_lead}\nAbout *#{language}* with https://example.org/x[a link].\n")
      write("profile/#{language}/work.adoc", "[discrete]\n=== Work #{language}\n\n* *One*\n* Two\n\nClosing.\n")
    end
    write_config(FIXTURE_CONFIG)
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def write(relative, content)
    path = File.join(@root, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  def write_config(config)
    write('targets.yaml', YAML.dump(config))
  end

  def generator(root: @root, config: 'targets.yaml', confirmations: 'confirmations.yaml', output_dir: 'out')
    SocialNetworkProfiles.new(root: root, config: config, confirmations: confirmations, output_dir: output_dir)
  end

  def checklist
    File.read(File.join(@root, 'out', 'checklist.md'))
  end

  # The checklist line of one target field, found by its section and field.
  def line(target_name, language, field)
    section = checklist.split(/^## /).find { |part| part.start_with?(target_name) }
    section.lines.find { |entry| entry.include?("#{language} ·") && entry.include?("(`#{field}`)") }
  end

  def heading(target_name)
    checklist.lines.find { |entry| entry.start_with?("## #{target_name} ") }
  end

  def confirm_everything
    generator.generate
    generator.confirm(target: 'linkedin')
    generator.confirm(target: 'sessionize')
  end

  def output_snapshot
    Dir.glob(File.join(@root, 'out', '**', '*')).select { |path| File.file?(path) }.sort
       .to_h { |path| [path.delete_prefix(@root), File.binread(path)] }
  end

  def real_profiles(out)
    generator(root: ROOT, config: 'src-content/socialnetwork/targets.yaml',
              confirmations: File.join(out, 'none.yaml'), output_dir: out)
  end

  def generated(out, language, field)
    File.read(File.join(out, language, "#{field}.txt"), encoding: 'UTF-8')
  end

  # The slogan as the home page header shows it, with attributes resolved.
  def home_page_slogan(page)
    document = Asciidoctor.load_file(File.join(ROOT, page), safe: :safe, base_dir: ROOT, parse_header_only: true,
                                     attributes: { 'includesdir' => File.join(ROOT, 'src-content/profile/includes'),
                                                   'buildsite' => '' })
    CGI.unescapeHTML(document.attr('revremark').to_s)
  end

  def test_the_headline_is_the_slogan_the_website_shows_under_the_name
    # Given: the German and the English home page
    pages = { 'de' => 'src-content/profile/site/index.adoc', 'en' => 'src-content/profile/site/en/index.adoc' }

    Dir.mktmpdir do |out|
      # When: the social network profiles are generated
      real_profiles(out).generate

      # Then: each language's headline is the slogan under the name on that home page
      pages.each do |language, page|
        slogan = home_page_slogan(page)
        refute_empty slogan, "#{page} shows no slogan"
        assert_equal "#{slogan}\n", generated(out, language, 'headline'), "#{language} headline is not the home page slogan"
      end
      refute_equal generated(out, 'de', 'headline'), generated(out, 'en', 'headline')
    end
  end

  def test_the_about_text_is_the_professional_profile
    # Given: the public profile sources in German and English
    expected = {
      'de' => { present: ['Ich unterstütze Teams bei der Architektur', 'Seit 1989', 'Uniquare (damals Genesis)',
                          'iSAQB Certified Software Architect', "Arbeitsweise\n\nIch mache mir gern die Finger schmutzig", "• Verbindung von Architekturarbeit",
                          'genau an dieser Schnittstelle sehe ich meine Rolle.'],
                absent: ['Kenntnisse', 'Inklusion', 'Persönliches Engagement', 'Sempi', 'Kolleg:Innen über mich'] },
      'en' => { present: ['I help teams design and integrate', 'since 1989', 'Uniquare (then Genesis)',
                          'iSAQB Certified Software Architect', "How I work\n\nI like to get my hands dirty", "• Connecting architecture work",
                          'that intersection is where I see my role.'],
                absent: ['Skills', 'inclusion', 'Personal commitment', 'Sempi', 'What colleagues say'] }
    }

    Dir.mktmpdir do |out|
      # When: the social network profiles are generated
      real_profiles(out).generate

      expected.each do |language, phrases|
        about = generated(out, language, 'about')

        # Then: each language's about text holds the short profile, the career and the way of working as plain text
        phrases[:present].each { |phrase| assert_includes about, phrase, "#{language} about lacks: #{phrase}" }
        refute_match(/\*\w|\w\*|include::|\{[a-z_-]+\}|https?:\S+\[|^:\w|^\/\/|^=+ |\[discrete\]/, about,
                     "#{language} about carries markup")

        # And: it holds neither the skills matrix nor the personal commitment nor the quotes
        phrases[:absent].each { |phrase| refute_includes about, phrase, "#{language} about contains: #{phrase}" }
      end
    end
  end

  def test_vutuv_carries_the_german_slogan_three_biographies_and_a_pinned_post
    # Given: the real target configuration
    Dir.mktmpdir do |out|
      # When: the social network profiles are generated
      real_profiles(out).generate

      # Then: vutuv carries headline, short, medium and long biography and the pinned post, in German only
      checklist = File.read(File.join(out, 'checklist.md'), encoding: 'UTF-8')
      section = checklist.split(/^## /).find { |part| part.start_with?('vutuv ') }
      refute_nil section, 'no vutuv section in the checklist'
      assert_includes section, 'Profil: https://vutuv.de/brdietdidi'
      fields = section.lines.grep(/^- \[/)
      assert(fields.all? { |field| field.start_with?('- [ ] de · ') }, "vutuv carries German only: #{fields.inspect}")
      assert_equal %w[headline bio_short bio_medium about pinned], fields.map { |field| field[/\(`(\w+)`\)/, 1] }

      # And: the short and the medium biography open with the lead sentence and stay within 50 and 150 words
      lead = Asciidoctor.load_file(File.join(ROOT, 'src-content/profile/includes/i18n/de/profile/profile_lead.adoc'),
                                   safe: :safe).attr('profile_lead')
      { 'bio_short' => 50, 'bio_medium' => 150 }.each do |field, words|
        bio = generated(out, 'de', field).chomp
        assert bio.start_with?(lead), "#{field} does not open with the lead sentence"
        count = bio.split.count { |token| token.match?(/[\p{L}\p{N}]/) }
        assert_operator count, :<=, words, "#{field}: #{count} words"
        assert_match(%r{de · [^`]*\(`#{field}`\): .*\(#{bio.length}/20000 Zeichen, #{count}/#{words} Wörter\)}, section)
      end

      # And: the long biography is the about text, and every biography and the post are checked against 20,000 characters
      about = generated(out, 'de', 'about').chomp
      assert_match(%r{de · Lange Biografie \(Media Kit\) \(`about`\): .*\(#{about.length}/20000 Zeichen\)}, section)

      # And: the pinned post is the lead sentence, a link to the full profile and hashtags
      post = generated(out, 'de', 'pinned').chomp
      assert post.start_with?("#{lead}\n\n"), "pinned post does not open with the lead sentence: #{post}"
      assert_includes post, 'https://dieterbaier.eu'
      assert_match(%r{de · Angehefteter Beitrag \(`pinned`\): .*\(#{post.length}/20000 Zeichen\)}, section)
    end
  end

  def test_the_pinned_post_keeps_its_hashtags_as_typed
    # Given: the pinned post sources in German and English
    hashtags = { 'de' => '#Softwarearchitektur #DocsAsCode #KI #SpecDrivenDevelopment',
                 'en' => '#SoftwareArchitecture #DocsAsCode #AI #SpecDrivenDevelopment' }

    Dir.mktmpdir do |out|
      # When: the social network profiles are generated
      real_profiles(out).generate

      # Then: each language's pinned post ends with its hashtags, without AsciiDoc highlighting
      hashtags.each do |language, line|
        assert generated(out, language, 'pinned').end_with?("\n\n#{line}\n"), "#{language} pinned post lost its hashtags"
      end
    end
  end

  def test_a_first_run_without_confirmation_shows_every_field_as_not_yet_confirmed
    # Given: no target has ever been confirmed
    refute File.exist?(File.join(@root, 'confirmations.yaml'))

    # When: the social network profiles are generated
    generator.generate

    # Then: every field of every target is an open checkbox marked not yet confirmed
    %w[LinkedIn Sessionize].product(%w[de en], %w[headline about]).each do |target, language, field|
      assert_match(/^- \[ \] .*noch nicht bestätigt/, line(target, language, field))
    end
    assert_includes heading('LinkedIn'), '4 offen'
    assert_includes checklist, 'Profil: https://linkedin.example/me'
    assert_includes checklist, 'Profil: https://sessionize.example/me'
    refute File.exist?(File.join(@root, 'confirmations.yaml')), 'a build recorded a confirmation'
  end

  def test_confirming_one_target_leaves_the_other_one_open
    # Given: both targets are open
    generator.generate

    # When: only LinkedIn is confirmed
    generator.confirm(target: 'linkedin')
    generator.generate

    # Then: LinkedIn is shown as unchanged and Sessionize stays open
    assert_includes heading('LinkedIn'), 'unverändert'
    assert_includes heading('Sessionize'), '4 offen'
    assert_match(/^- \[x\] .*zuletzt bestätigt unverändert/, line('LinkedIn', 'de', 'about'))
    assert_match(/^- \[ \] .*noch nicht bestätigt/, line('Sessionize', 'de', 'about'))
  end

  def test_a_changed_about_text_confirmed_on_one_target_stays_open_on_the_other
    # Given: both targets were confirmed
    confirm_everything

    # When: the German about text changes and the profiles are generated again
    write('profile/de/work.adoc', "Neuer Abschluss.\n")
    generator.generate

    # Then: the German about field is open on LinkedIn and on Sessionize
    %w[LinkedIn Sessionize].each do |target|
      assert_match(/^- \[ \] .*Aktualisierung erforderlich/, line(target, 'de', 'about'))
      assert_includes heading(target), '1 offen'

      # And: the other fields and the English version stay confirmed
      [%w[de headline], %w[en headline], %w[en about]].each do |language, field|
        assert_match(/^- \[x\] .*zuletzt bestätigt unverändert/, line(target, language, field))
      end
    end

    # When: LinkedIn alone is confirmed afterwards
    generator.confirm(target: 'linkedin')
    generator.generate

    # Then: only the German about field on Sessionize stays open
    assert_includes heading('LinkedIn'), 'unverändert'
    assert_includes heading('Sessionize'), '1 offen'
    assert_match(/^- \[ \] .*Aktualisierung erforderlich/, line('Sessionize', 'de', 'about'))
  end

  def test_a_change_to_one_field_leaves_every_other_field_confirmed
    # Given: both targets were confirmed
    confirm_everything
    confirmed = File.read(File.join(@root, 'confirmations.yaml'))

    # When: only the English headline source changes and the profiles are generated once
    write('profile/en/headline.adoc', ":profile_headline: Another slogan\n")
    generator.generate

    %w[LinkedIn Sessionize].each do |target|
      # Then: the English headline is open on each target
      assert_match(/^- \[ \] .*Aktualisierung erforderlich/, line(target, 'en', 'headline'))
      assert_includes heading(target), '1 offen'

      # And: every other field stays confirmed without any new confirmation
      [%w[de headline], %w[de about], %w[en about]].each do |language, field|
        assert_match(/^- \[x\] .*zuletzt bestätigt unverändert/, line(target, language, field))
      end
    end
    assert_equal confirmed, File.read(File.join(@root, 'confirmations.yaml')), 'the build changed the confirmed state'
  end

  def test_repeated_and_clean_builds_produce_the_same_output
    # Given: the same sources and the same confirmed state
    generator.generate
    generator.confirm(target: 'sessionize', language: 'de')

    # When: the profiles are generated twice, the second time after removing the output
    generator.generate
    first = output_snapshot
    generator.generate
    repeated = output_snapshot
    FileUtils.rm_rf(File.join(@root, 'out'))
    generator.generate
    clean = output_snapshot

    # Then: the texts and the checklist are byte-identical
    assert_equal first, repeated
    assert_equal first, clean
    assert_includes heading('Sessionize'), '2 offen'
  end

  def assert_export_invalidated(cause)
    assert_empty Dir.glob(File.join(@root, 'out', '**', '*.txt')), 'a text of the earlier run is left'
    assert_match(/FEHLER, nichts übernehmen/, checklist)
    assert_includes checklist, cause
    refute_match(/^- \[/, checklist, 'the invalid export still lists fields to copy')
  end

  def test_a_confirmation_names_the_text_that_was_copied
    # Given: a generated text that no longer matches its source
    generator.generate
    write('profile/de/work.adoc', "Geändert nach dem Generieren.\n")

    # When: it is confirmed
    error = assert_raises(SocialNetworkProfiles::Error) { generator.confirm(target: 'linkedin') }

    # Then: the confirmation is refused and nothing is recorded
    assert_includes error.message, 'nichts bestätigt'
    assert_includes error.message, 'de/about.txt'
    refute File.exist?(File.join(@root, 'confirmations.yaml'))

    # And: the export is invalidated
    assert_export_invalidated('de/about.txt')
  end

  def test_a_partial_confirmation_is_refused_while_another_text_is_stale
    # Given: both targets were confirmed and the texts were generated
    confirm_everything
    generator.generate
    confirmed = File.binread(File.join(@root, 'confirmations.yaml'))

    # And: the German about source changed without generating again
    write('profile/de/work.adoc', "Geändert nach dem Generieren.\n")

    # When: only the German LinkedIn headline, which still matches, is confirmed
    error = assert_raises(SocialNetworkProfiles::Error) do
      generator.confirm(target: 'linkedin', language: 'de', field: 'headline')
    end

    # Then: the confirmation is refused and the confirmed state is unchanged
    assert_includes error.message, 'de/about.txt'
    assert_equal confirmed, File.binread(File.join(@root, 'confirmations.yaml'))

    # And: no checklist offers the old about text for copying
    assert_export_invalidated('de/about.txt')
  end

  def test_after_a_confirmation_the_checklist_and_the_texts_agree
    # Given: the texts were generated
    generator.generate

    # When: one field of one target is confirmed
    generator.confirm(target: 'linkedin', language: 'de', field: 'headline')

    # Then: every text and the checklist equal a fresh generation from the same sources and confirmed state
    after_confirm = output_snapshot.transform_keys { |key| key.delete_prefix('/out') }
    fresh = generator(output_dir: 'fresh')
    fresh.generate
    regenerated = Dir.glob(File.join(@root, 'fresh', '**', '*')).select { |path| File.file?(path) }.sort
                     .to_h { |path| [path.delete_prefix(File.join(@root, 'fresh')), File.binread(path)] }
    assert_equal regenerated, after_confirm
    assert_match(/^- \[x\] de · Headline/, line('LinkedIn', 'de', 'headline'))
  end

  def test_an_invalid_configuration_after_a_successful_build_leaves_nothing_to_copy
    { 'targets.yaml' => "targets: [unclosed\n", 'confirmations.yaml' => "linkedin: {de: [\n" }.each do |file, broken|
      setup_fresh = File.join(@root, file)
      original = File.exist?(setup_fresh) ? File.binread(setup_fresh) : nil

      # Given: the profiles were generated successfully
      generator.generate

      # When: the target configuration or the confirmed state is no valid YAML
      File.write(setup_fresh, broken)
      error = assert_raises(SocialNetworkProfiles::Error) { generator.generate }

      # Then: the error names the file and the export is invalidated
      assert_includes error.message, file
      assert_includes error.message, 'kein gültiges YAML'
      assert_export_invalidated(file)
      original ? File.binwrite(setup_fresh, original) : File.delete(setup_fresh)
    end
  end

  def test_a_confirmation_with_an_unknown_target_keeps_the_export
    # Given: the texts were generated
    generator.generate
    before = output_snapshot

    # When: a target that is not configured is confirmed
    error = assert_raises(SocialNetworkProfiles::Error) { generator.confirm(target: 'xing') }

    # Then: the error names the known targets and the export stays as it was
    assert_includes error.message, 'linkedin, sessionize'
    assert_equal before, output_snapshot
    refute File.exist?(File.join(@root, 'confirmations.yaml'))
  end

  def test_a_text_over_the_field_limit_is_reported_not_cut
    # Given: a target field with a character limit shorter than its text
    config = Marshal.load(Marshal.dump(FIXTURE_CONFIG))
    config['targets']['sessionize']['fields']['headline']['max_chars'] = 5
    write_config(config)

    # When: the profiles are generated
    error = assert_raises(SocialNetworkProfiles::Error) { generator.generate }

    # Then: the build fails naming target, language and field, and writes no text
    assert_includes error.message, 'Sessionize de Tagline (headline)'
    assert_includes error.message, 'nicht abgeschnitten'
    assert_empty Dir.glob(File.join(@root, 'out', '**', '*.txt'))
  end

  def test_a_text_over_its_word_count_is_reported_not_cut
    # Given: a target field with a word count shorter than its text
    config = Marshal.load(Marshal.dump(FIXTURE_CONFIG))
    config['targets']['sessionize']['fields']['headline']['max_words'] = 1
    write_config(config)

    # When: the profiles are generated
    error = assert_raises(SocialNetworkProfiles::Error) { generator.generate }

    # Then: the build fails naming target, language, field and the word count, and writes no text
    assert_includes error.message, 'Sessionize de Tagline (headline)'
    assert_match(/\d+ Wörter, vorgesehen sind höchstens 1/, error.message)
    assert_empty Dir.glob(File.join(@root, 'out', '**', '*.txt'))
  end

  def test_an_invalid_limit_after_a_successful_build_leaves_nothing_to_copy
    [['max_words', '50'], ['max_words', false], ['max_chars', 0], ['max_chars', nil]].each do |limit, invalid|
      write_config(FIXTURE_CONFIG)

      # Given: the profiles were generated successfully
      generator.generate

      # When: a target field declares a limit that is no positive whole number
      config = Marshal.load(Marshal.dump(FIXTURE_CONFIG))
      config['targets']['sessionize']['fields']['headline'][limit] = invalid
      write_config(config)
      error = assert_raises(SocialNetworkProfiles::Error) { generator.generate }

      # Then: the build fails naming target, field and limit, and the export is invalidated
      assert_includes error.message, "Ziel sessionize, Feld headline: #{limit}"
      assert_export_invalidated("#{limit} ist #{invalid.inspect}")
    end
  end

  def test_a_failure_after_a_successful_build_leaves_nothing_to_copy
    # Given: the profiles were generated successfully
    generator.generate
    refute_empty Dir.glob(File.join(@root, 'out', '**', '*.txt'))

    # When: a later run fails
    write('profile/de/work.adoc', "include::missing.adoc[]\n")
    assert_raises(SocialNetworkProfiles::Error) { generator.generate }

    # Then: no text of the earlier run is left and the checklist says not to copy anything
    assert_export_invalidated('missing.adoc')
    assert_raises(SocialNetworkProfiles::Error) { generator.confirm(target: 'linkedin') }
    refute File.exist?(File.join(@root, 'confirmations.yaml'))
  end

  def test_a_language_without_a_source_is_reported_not_translated
    # Given: a target that carries a language the profile has no source for
    config = Marshal.load(Marshal.dump(FIXTURE_CONFIG))
    config['targets']['linkedin']['languages'] = %w[de en fr]
    write_config(config)

    # When: the profiles are generated
    error = assert_raises(SocialNetworkProfiles::Error) { generator.generate }

    # Then: the build fails naming the missing language
    assert_includes error.message, 'fr'
    assert_includes error.message, 'keine Übersetzung'
  end

  def test_an_unresolved_include_fails_the_field
    # Given: a field source that includes a missing file
    write('profile/en/work.adoc', "include::missing.adoc[]\n\nText.\n")

    # When: the profiles are generated
    error = assert_raises(SocialNetworkProfiles::Error) { generator.generate }

    # Then: the build fails naming the source
    assert_includes error.message, 'profile/en/work.adoc'
    assert_includes error.message, 'missing.adoc'
  end

  def test_the_generated_texts_are_not_deployed
    # Given: the deployment workflows and the site build
    workflows = Dir.glob(File.join(ROOT, '.github/workflows/*.y{a,}ml'))
    gradle = File.read(File.join(ROOT, 'build.gradle'))

    # When: they are searched for the social network output
    readers = workflows.select { |path| File.read(path).include?('socialnetwork') }
    render_tasks = gradle.scan(/^asciidoctor\w*\(.*$/).select { |call| call.include?('socialnetwork') }

    # Then: none of them reads it
    assert_empty readers, 'a workflow touches the social network output'
    assert_empty render_tasks, 'a render task reads the social network output'
  end
end
