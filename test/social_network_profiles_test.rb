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
require_relative '../scripts/generate-social-network-profiles'

class SocialNetworkProfilesTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  FIXTURE_CONFIG = {
    'contact_attributes' => 'contact/attributes.adoc',
    'languages' => %w[de en],
    'fields' => {
      'headline' => { 'source' => 'profile/{lang}/lead.adoc', 'attribute' => 'profile_lead' },
      'about' => { 'source' => 'profile/{lang}/summary.adoc' }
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
      write("profile/#{language}/lead.adoc", ":profile_lead: Lead #{language}.\n")
      write("profile/#{language}/summary.adoc",
            "include::lead.adoc[]\n\n{profile_lead}\nAbout *#{language}* with https://example.org/x[a link].\n")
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

  def test_the_texts_are_plain_text_from_the_public_profile_sources
    # Given: the public headline and about sources of the profile
    Dir.mktmpdir do |out|
      profiles = generator(root: ROOT, config: 'src-content/socialnetwork/targets.yaml',
                           confirmations: File.join(out, 'none.yaml'), output_dir: out)

      # When: the social network profiles are generated
      profiles.generate

      # Then: each language has a headline and an about text without AsciiDoc markup
      %w[de en].product(%w[headline about]).each do |language, field|
        text = File.read(File.join(out, language, "#{field}.txt"), encoding: 'UTF-8')
        refute_empty text.strip, "#{language}/#{field}.txt is empty"
        refute_match(/\*\w|\w\*|include::|\{[a-z_-]+\}|https?:\S+\[|^:\w|^\/\//, text, "#{language}/#{field}.txt carries markup")
      end
      lead = File.read(File.join(out, 'de', 'headline.txt'), encoding: 'UTF-8').strip
      assert File.read(File.join(out, 'de', 'about.txt'), encoding: 'UTF-8').start_with?(lead),
             'the about text no longer starts with the profile lead'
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

  def test_a_change_to_a_shared_text_opens_that_field_on_every_target
    # Given: both targets were confirmed
    confirm_everything

    # When: the German about text changes and the profiles are generated again
    write('profile/de/summary.adoc', "include::lead.adoc[]\n\n{profile_lead}\nNeuer Text.\n")
    generator.generate

    # Then: the German about field is open on LinkedIn and on Sessionize
    %w[LinkedIn Sessionize].each do |target|
      assert_match(/^- \[ \] .*Aktualisierung erforderlich/, line(target, 'de', 'about'))
      assert_includes heading(target), '1 offen'

      # And: the other fields and the English version stay confirmed
      [%w[de headline], %w[en headline], %w[en about]].each do |language, field|
        assert_match(/^- \[x\] /, line(target, language, field))
      end
    end
  end

  def test_a_change_to_one_field_leaves_the_other_field_confirmed
    # Given: both targets were confirmed
    confirm_everything

    # When: only the English headline changes
    write('profile/en/lead.adoc', ":profile_lead: Another lead.\n")
    write('profile/en/summary.adoc', "Fixed about en.\n")
    generator.generate
    generator.confirm(target: 'linkedin', language: 'en', field: 'about')
    generator.confirm(target: 'sessionize', language: 'en', field: 'about')
    generator.generate

    # Then: only the English headline is open on each target
    %w[LinkedIn Sessionize].each do |target|
      assert_match(/^- \[ \] .*Aktualisierung erforderlich/, line(target, 'en', 'headline'))
      assert_includes heading(target), '1 offen'
    end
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

  def test_a_confirmation_names_the_text_that_was_copied
    # Given: a generated text that no longer matches its source
    generator.generate
    write('profile/de/summary.adoc', "Geändert nach dem Generieren.\n")

    # When: it is confirmed
    error = assert_raises(SocialNetworkProfiles::Error) { generator.confirm(target: 'linkedin') }

    # Then: the confirmation is refused and nothing is recorded
    assert_includes error.message, 'entspricht nicht mehr den Quellen'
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
    refute Dir.exist?(File.join(@root, 'out'))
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
    write('profile/en/summary.adoc', "include::missing.adoc[]\n\nText.\n")

    # When: the profiles are generated
    error = assert_raises(SocialNetworkProfiles::Error) { generator.generate }

    # Then: the build fails naming the source
    assert_includes error.message, 'profile/en/summary.adoc'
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
