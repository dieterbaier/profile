# frozen_string_literal: true

# Behaviour specification bridge for the public contact page.
#
# Bridged from features/contact-page.feature by the sanitized scenario title.
# The QR scenarios need scripts/BinaryArtifacts.java, whose classpath Gradle
# passes: run them through ./gradlew testContactPage.

require 'minitest/autorun'
require 'asciidoctor'
require 'fileutils'
require 'open3'
require 'pathname'
require 'tmpdir'
require 'yaml'

require_relative '../scripts/verify-contact-page'

class ContactPageTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  INCLUDES = File.join(ROOT, 'src-content/profile/includes')
  PROFILE_LINKS = File.join(INCLUDES, 'profileLinks.adoc')
  CHANNEL_NAMES = {
    'linkedin_url' => 'LinkedIn', 'fediverse_url' => 'Fediverse', 'threema_url' => 'Threema',
    'github_url' => 'GitHub', 'gitlab_url' => 'GitLab', 'sessionize_url' => 'Sessionize'
  }.freeze

  def links
    ContactPage.profile_links(PROFILE_LINKS)
  end

  # The page body the way contact.adoc renders it, with the interface terms of
  # the language and the profile links.
  def render(language)
    source = <<~ADOC
      = Kontakt
      :lang: #{language}
      include::#{INCLUDES}/i18n/cascade.adoc[]
      include::#{PROFILE_LINKS}[]
      :iconsdir: ./assets/icons
      :basedir: .

      include::#{INCLUDES}/contactpage.adoc[]
    ADOC
    Asciidoctor.convert(source, safe: :unsafe, base_dir: INCLUDES, standalone: false)
  end

  def reader
    classpath = ENV['BINARY_ARTIFACT_CLASSPATH'].to_s
    flunk 'BINARY_ARTIFACT_CLASSPATH is not set; run ./gradlew testContactPage' if classpath.empty?
    PrivateContactData::BinaryReader.new(classpath: classpath, java: ENV['PRIVACY_CHECK_JAVA'] || 'java')
  end

  def encode_qr(payload, path)
    _out, err, status = Open3.capture3(ENV['PRIVACY_CHECK_JAVA'] || 'java', '-Djava.awt.headless=true',
                                       '-cp', ENV['BINARY_ARTIFACT_CLASSPATH'].to_s,
                                       File.join(ROOT, 'scripts', 'BinaryArtifacts.java'), 'encode-qr', path.to_s,
                                       stdin_data: payload)
    assert status.success?, err
  end

  def test_the_contact_page_lists_every_released_channel_by_name
    %w[de en].each do |language|
      # Given: the contact page as it renders in German and in English
      html = render(language)

      # When: its links are read
      anchors = html.scan(%r{<a href="([^"]+)"[^>]*>(.*?)</a>}m).to_h

      # Then: LinkedIn, Fediverse, Threema, GitHub, GitLab and Sessionize are each linked and named in text
      CHANNEL_NAMES.each do |attribute, name|
        url = links.fetch(attribute)
        assert anchors.key?(url), "#{language}: #{name} is not linked"
        assert_includes anchors[url].gsub(/<[^>]+>/, ''), name, "#{language}: the #{name} link does not name it"
      end
      assert_equal 'https://threema.id/T7NKBU29', links.fetch('threema_url')
      assert_match(/href="#{Regexp.escape(links.fetch('fediverse_url'))}"[^>]*rel="me/, html)
      assert_includes anchors.keys, links.fetch('contact_url')
    end
  end

  def test_the_contact_page_carries_no_unreleased_contact_data
    %w[de en].each do |language|
      # Given: the contact page as it renders in German and in English
      html = render(language)

      # When: it is searched for contact data
      # Then: it has no e-mail link, no phone link and no contact card, and its source uses no private contact attribute
      assert_empty ContactPage.unreleased(html), "#{language} page"
      assert_empty ContactPage.unreleased_channels(html, links), "#{language} page"
      # And: a page with a synthetic e-mail address or phone number in its text, or with another channel in its list, is refused
      assert_equal ['an e-mail address in its text'], ContactPage.unreleased(html + '<p>erika.muster@example.org</p>')
      assert_equal ['an e-mail address in its text'], ContactPage.unreleased(html + '<p>erika [at] example.org</p>')
      assert_equal ['a phone number in its text'], ContactPage.unreleased(html + '<p>Telefon: +49 (0) 170 / 555 0123</p>')
      assert_equal ['a phone number in its text'], ContactPage.unreleased(html + '<p>0170-5550123</p>')
      assert_empty ContactPage.unreleased(html + '<p>@erika@hessen.example, Stand 01.02.2026</p>')
      extra = html.sub('</ul>', '<li><a href="https://wa.example/4917055501">Messenger</a></li></ul>')
      assert_equal ['lists a channel that is not released'], ContactPage.unreleased_channels(extra, links)
    end
    sources = %w[contactpage.adoc ../site/contact.adoc ../site/en/contact.adoc].map { |file| File.read(File.join(INCLUDES, file)) }
    sources.each { |source| refute_match(/\{(?:contact|site)-[a-z-]+\}|cvprint/, source) }
  end

  def test_public_contact_links_are_maintained_in_one_place
    # Given: the profile sources outside generated output
    sources = Dir.glob(File.join(ROOT, 'src-content/profile/**/*.adoc'))
                 .reject { |path| path.include?('/generated/') || path.include?('/articles/lists/') }
                 .to_h { |path| [path, File.read(path)] }

    # When: they are searched for each public contact address
    (CHANNEL_NAMES.keys + ['contact_url']).each do |attribute|
      url = links.fetch(attribute)
      writers = sources.select { |_path, text| text.match?(/#{Regexp.escape(url)}(?![\w\/])/) }.keys

      # Then: each address is written exactly once, in profileLinks.adoc
      assert_equal [PROFILE_LINKS], writers, "#{attribute} is written outside profileLinks.adoc"
      assert_equal 1, File.read(PROFILE_LINKS).scan(/#{Regexp.escape(url)}(?![\w\/])/).size
    end
  end

  def test_the_navigation_leads_to_the_contact_page_in_every_language
    # Given: the navigation, the interface terms and the page sources
    menu = File.read(File.join(INCLUDES, 'menue.adoc'))
    site = File.join(ROOT, 'src-content/profile/site')

    # When: the contact entry is read
    # Then: every page links the contact page of its language and the contact page marks itself active
    assert_includes menu, '<a data-nav="contact" href="{url_contact}">{ui_nav_contact}{url_contact_marker}</a>'
    %w[de en].each do |language|
      assert_match(/^:ui_nav_contact: \S/, File.read(File.join(INCLUDES, "i18n/ui-#{language}.adoc")))
    end
    { 'contact.adoc' => 'de', 'en/contact.adoc' => 'en' }.each do |page, language|
      source = File.read(File.join(site, page))
      assert_includes source, ':active: contact'
      metadata = YAML.safe_load(File.read(File.join(site, page.sub('.adoc', '.profile.yaml'))))
      assert_equal language, metadata.fetch('language')
      assert_equal 'published', metadata.fetch('status')
    end
    assert_includes File.read(File.join(ROOT, 'src-content/theme/menuactivation.css')),
                    '.mainnav[data-active="contact"] a[data-nav="contact"]'
  end

  def test_the_qr_code_encodes_the_stable_address_and_nothing_else
    Dir.mktmpdir('contact-qr') do |dir|
      root = Pathname.new(dir)
      image = root + ContactPage::QR_IMAGE
      image.dirname.mkpath

      # Given: a QR code generated the way the build generates it
      build = File.read(File.join(ROOT, 'build.gradle'))
      assert_match(/def contactUrl = \{ ->\n\s+def line = file\('src-content\/profile\/includes\/profileLinks\.adoc'\)/, build)
      encode_qr(links.fetch('contact_url'), image)

      # When: it is decoded
      # Then: it holds exactly the stable contact address, and a code holding anything else is refused
      assert_empty ContactPage.qr_violations(root, links.fetch('contact_url'), reader)
      encode_qr("BEGIN:VCARD\nVERSION:3.0\nFN:Erika\nEND:VCARD\n", image)
      assert_equal ["#{ContactPage::QR_IMAGE} encodes something other than the stable contact address"],
                   ContactPage.qr_violations(root, links.fetch('contact_url'), reader)
    end
  end

  # A rendered site reduced to what the check reads.
  def site_fixture(root)
    nav = '<nav id="mainnav" class="mainnav" data-active="%s"><a data-nav="contact" href="./contact.html">Kontakt</a></nav>'
    { 'de' => ['contact.html', 'index.html'], 'en' => ['en/contact.html', 'en/index.html'] }.each do |language, (page, home)|
      (root + page).dirname.mkpath
      (root + page).write(format(nav, 'contact') + render(language))
      (root + home).write(format(nav, 'home'))
    end
    FileUtils.cp(File.join(ROOT, 'src-content/theme/.htaccess'), root + '.htaccess')
    (root + ContactPage::QR_IMAGE).dirname.mkpath
    encode_qr(links.fetch('contact_url'), root + ContactPage::QR_IMAGE)
  end

  def test_the_built_site_is_checked_for_the_contact_page
    Dir.mktmpdir('contact-site') do |dir|
      root = Pathname.new(dir)
      # Given: a rendered site with a contact page in each language
      site_fixture(root)
      assert_empty ContactPage.violations(root, links, qr_reader: reader, base_url: 'https://dieterbaier.eu')

      # When: a channel, the navigation link or the QR code is wrong, or an e-mail link is added
      page = root + 'contact.html'
      page.write(page.read.sub(links.fetch('gitlab_url'), 'https://example.com/elsewhere') +
                 '<a href="mailto:someone@example.org">Mail</a>')
      (root + 'en/index.html').write('<nav></nav>')
      (root + 'en/contact.html').write((root + 'en/contact.html').read.sub('href="./contact.html"', 'href="../contact.html"'))
      encode_qr('https://example.com/other', root + ContactPage::QR_IMAGE)
      problems = ContactPage.violations(root, links, qr_reader: reader, base_url: 'https://example.net')

      # Then: the check names each problem, and the site build runs the check
      assert_includes problems, 'contact.html does not link gitlab_url'
      assert_includes problems, 'contact.html carries an e-mail link'
      assert_includes problems, 'en/index.html has no navigation link to the contact page'
      assert_includes problems, 'en/contact.html: the navigation link does not lead to en/contact.html'
      assert_includes problems, "#{ContactPage::QR_IMAGE} encodes something other than the stable contact address"
      assert_includes problems, "the stable contact address is not below the site's base URL https://example.net"
      build = File.read(File.join(ROOT, 'build.gradle'))
      assert_match(/tasks\.named\('buildSite'\) \{\n\s+finalizedBy tasks\.named\('verifySiteContactPage'\)\n\}/, build)
      assert_match(/\['buildSiteCopyAssets', 'buildSitePreviewCopyAssets'\]\.each/, build)
    end
  end

  def test_the_stable_address_redirects_to_the_page
    # Given: the server configuration and the deployment workflow
    Dir.mktmpdir('contact-redirect') do |dir|
      FileUtils.cp(File.join(ROOT, 'src-content/theme/.htaccess'), File.join(dir, '.htaccess'))
      jobs = YAML.safe_load(File.read(File.join(ROOT, '.github/workflows/update-profile.yml')), aliases: true).fetch('jobs')

      # When: the redirect and the deploy job are read
      redirects = ContactPage.redirect_violations(Pathname.new(dir))
      check = jobs.fetch('verify-contact-address')
      run = check.fetch('steps').map { |step| step['run'].to_s }.join("\n")

      # Then: /contact redirects to the page in each language, and a job after the site deploy requests the address
      assert_empty redirects
      assert_equal ['deploy-site'], Array(check.fetch('needs'))
      assert_includes run, 'ruby scripts/verify-contact-page.rb --live --profile-links src-content/profile/includes/profileLinks.adoc'
      assert_includes check.fetch('steps').first.dig('with', 'sparse-checkout'), 'src-content/profile/includes'
      url = links.fetch('contact_url')
      page = '<nav data-active="contact"></nav>'
      assert_nil ContactPage.live_violation(url, URI('https://dieterbaier.eu/contact.html'), 200, page)
      ['https://elsewhere.example/contact.html', 'https://dieterbaier.eu/old/contact.html', 'http://dieterbaier.eu/contact.html'].each do |final|
        refute_nil ContactPage.live_violation(url, URI(final), 200, page), final
      end
      refute_nil ContactPage.live_violation(url, URI('https://dieterbaier.eu/contact.html'), 404, page)
    end
  end
end
