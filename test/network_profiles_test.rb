# frozen_string_literal: true

# Behaviour specification for the network profiles in the contact block.
#
# Bridged to: features/network-profiles.feature. Each test method is named after
# the sanitized scenario title, with Given/When/Then comment anchors inside it.

require 'minitest/autorun'
require 'asciidoctor'
require 'tmpdir'

# Registers an empty converter for the PDF backend, so a PDF variant can be
# parsed without asciidoctor-pdf.
require_relative '../scripts/verify-cv-variants'

class NetworkProfilesTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  CONTACT_DIR = File.join(ROOT, 'src-content/profile/includes/i18n/de/contact')
  LINKEDIN = 'https://www.linkedin.com/in/brdietdidi/'
  SESSIONIZE = 'https://sessionize.com/dieter-baier'
  FEDIVERSE = 'https://vutuv.de/brdietdidi'
  FEDIVERSE_HANDLE = '@brdietdidi@vutuv.de'
  INCLUDES = File.join(ROOT, 'src-content/profile/includes')

  # The variants the build renders, by the attributes that select them.
  VARIANTS = {
    'website CV' => { backend: 'html5', type: 'cv' },
    'downloadable CV PDF' => { backend: 'pdf', type: 'cv' },
    'personal CV PDF' => { backend: 'pdf', type: 'cv', extra: { 'cvprint' => 'true' } },
    'README' => { backend: 'docbook', type: 'readme' },
    'README HTML' => { backend: 'html5', type: 'readme' }
  }.freeze

  # The contact block wrapped the way cv.adoc and README.adoc wrap it.
  def wrapper(type)
    <<~ADOC
      = Kontakt
      :type: #{type}
      include::#{CONTACT_DIR}/setContactAttributes.adoc[]
      ifeval::["{backend}" == "html5"]
      [subs="attributes"]
      ++++
      include::#{CONTACT_DIR}/contact.adoc[]
      ++++
      endif::[]
      ifeval::["{backend}" != "html5"]
      [cols="1", frame=none, grid=none]
      |===
      a|
      include::#{CONTACT_DIR}/contact.adoc[]
      |===
      endif::[]
    ADOC
  end

  def options(backend, extra)
    { safe: :unsafe, backend: backend, base_dir: ROOT,
      attributes: { 'iconsdir' => 'icons' }.merge(extra || {}) }
  end

  # The variant as text a link can be found in. The PDF converter is empty, so a
  # PDF variant is read from its parsed source with attributes resolved.
  def rendered(variant)
    spec = VARIANTS.fetch(variant)
    source = wrapper(spec[:type])
    return Asciidoctor.convert(source, **options(spec[:backend], spec[:extra])) unless spec[:backend] == 'pdf'

    document = Asciidoctor.load(source, **options('pdf', spec[:extra]))
    document.find_by(traverse_documents: true) { |block| block.respond_to?(:lines) }
            .flat_map { |block| block.lines.map { |line| block.apply_subs(line, [:attributes]) } }
            .join("\n")
  end

  def test_every_contact_variant_that_links_linkedin_also_links_sessionize
    # Given: the contact block as the website CV, both CV PDFs and the README render it
    variants = VARIANTS.keys

    # When: each variant is rendered
    outputs = variants.to_h { |variant| [variant, rendered(variant)] }

    # Then: each variant that links LinkedIn also links the Sessionize profile
    outputs.each do |variant, output|
      assert_includes output, LINKEDIN, "#{variant} no longer shows the network row"
      assert_includes output, SESSIONIZE, "#{variant} links LinkedIn but not Sessionize"
    end
  end

  def test_the_sessionize_url_is_maintained_in_one_place
    # Given: the profile sources outside generated output
    sources = Dir.glob(File.join(ROOT, 'src-content/profile/**/*.adoc')).reject { |path| path.include?('/generated/') }

    # When: they are searched for the Sessionize address
    count = sources.sum { |path| File.read(path).scan('sessionize.com').size }

    # Then: it is written exactly once
    assert_equal 1, count
  end

  def test_the_sessionize_link_in_html_has_an_accessible_name
    # Given: the contact block as the website CV renders it
    output = rendered('website CV')

    # When: the Sessionize link is read
    link = output[%r{<a href="#{Regexp.escape(SESSIONIZE)}"[^>]*>.*?</a>}m]

    # Then: it is a link with an address and its image names the speaker profile
    refute_nil link, 'no anchor with the Sessionize address'
    assert_match(/<img [^>]*alt="Sessionize – Speaker-Profil"/, link)
  end

  def test_in_the_pdf_every_network_icon_is_named_in_text
    # Given: the contact block as both CV PDFs render it
    variants = ['downloadable CV PDF', 'personal CV PDF']

    # When: the network row is read
    outputs = variants.map { |variant| rendered(variant) }

    # Then: LinkedIn, Fediverse, GitHub, Sessionize and GitLab each appear as a named link
    outputs.each do |output|
      %w[LinkedIn Fediverse GitHub Sessionize GitLab].each do |name|
        assert_match(/link:\S+\[(&#160;)?#{name}\^\]/, output, "#{name} has no text label in the PDF")
      end
    end
  end

  def test_every_contact_variant_that_links_linkedin_also_links_the_fediverse_profile
    # Given: the contact block as the website CV, both CV PDFs and the README render it
    variants = VARIANTS.keys

    # When: each variant is rendered
    outputs = variants.to_h { |variant| [variant, rendered(variant)] }

    # Then: each variant that links LinkedIn also links the fediverse profile
    outputs.each do |variant, output|
      assert_includes output, LINKEDIN, "#{variant} no longer shows the network row"
      assert_includes output, FEDIVERSE, "#{variant} links LinkedIn but not the fediverse profile"
    end
  end

  def test_the_fediverse_url_is_maintained_in_one_place
    # Given: the profile sources outside generated output
    sources = Dir.glob(File.join(ROOT, 'src-content/profile/**/*.adoc')).reject { |path| path.include?('/generated/') }

    # When: they are searched for the fediverse address
    count = sources.sum { |path| File.read(path).scan('vutuv.de/brdietdidi').size }

    # Then: it is written exactly once
    assert_equal 1, count
  end

  def test_the_fediverse_link_in_html_offers_a_verification_link
    # Given: the contact block as the website CV renders it
    output = rendered('website CV')

    # When: the fediverse link is read
    link = output[%r{<a href="#{Regexp.escape(FEDIVERSE)}"[^>]*>.*?</a>}m]

    # Then: it carries rel="me" and its image names the fediverse
    refute_nil link, 'no anchor with the fediverse address'
    assert_match(/\A<a [^>]*rel="me"/, link)
    assert_match(/<img [^>]*alt="Fediverse"/, link)
  end

  # Prawn wraps a line by pulling the last word of the preceding text fragment
  # onto the next line, and only of that one. The icon is a fragment, the link
  # text another; a non-breaking space between them would be a third, which
  # moves alone and leaves the icon behind. Inside the link text it joins the
  # name, so the icon is the preceding fragment and moves with it.
  def test_in_the_pdf_every_network_icon_stays_on_the_line_of_its_name
    # Given: the contact block as both CV PDFs render it
    variants = ['downloadable CV PDF', 'personal CV PDF']

    # When: the network row wraps
    outputs = variants.map { |variant| rendered(variant) }

    # Then: no network icon is separated from its name by a breakable space
    outputs.each do |output|
      %w[LinkedIn Fediverse GitHub Sessionize GitLab].each do |name|
        pair = output[/icon:\S+\[[^\]]*\]\s*link:\S+\[\S*#{name}\^\]/]
        refute_nil pair, "#{name}: icon and name not found side by side"
        assert_match(/\[&#160;#{name}\^\]\z/, pair, "#{name}: icon and name may break apart")
      end
    end
  end

  # A page as the site build renders it: the shared header, the shared head.
  def site_page_head(language)
    Dir.mktmpdir('network-profiles-head') do |dir|
      source = File.join(dir, 'page.adoc')
      File.write(source, "= Page\n:lang: #{language}\ninclude::{includesdir}/docheader.adoc[]\n\nBody.\n")
      html = Asciidoctor.convert_file(source, safe: :unsafe, to_file: false, standalone: true,
                                              attributes: { 'includesdir' => INCLUDES, 'buildsite' => '' })
      html[%r{<head>.*?</head>}m]
    end
  end

  def test_every_site_pages_head_offers_a_verification_link_and_credits_the_author
    %w[de en].each do |language|
      # Given: a German and an English page rendered with the site's header and head
      # When: the head is read
      head = site_page_head(language)
      refute_nil head, "#{language} page has no head"

      # Then: it links the fediverse profile with rel="me"
      assert_includes head, %(<link rel="me" href="#{FEDIVERSE}">)

      # And: it names the fediverse account as fediverse:creator
      assert_includes head, %(<meta name="fediverse:creator" content="#{FEDIVERSE_HANDLE}">)
    end
  end
end
