# frozen_string_literal: true

# Behaviour specification for the comparison of the two CV PDFs.
#
# Bridged to: features/cv-variants.feature. Each test method is named after the
# sanitized scenario title, with Given/When/Then comment anchors inside it.

require 'minitest/autorun'
require 'minitest/mock'
require 'tmpdir'
require 'pathname'

require_relative '../scripts/verify-cv-variants'

class CvVariantsTest < Minitest::Test
  # As the build passes them: the switch with its value, the contact value
  # replaced by a placeholder.
  PERSONAL = { 'cvprint' => 'true', 'contact-street' => nil }.freeze

  CONTACT = <<~ADOC
    [cols="1,2", role=contact]
    |===
    ifndef::cvprint[]
    a|Adresse
    a|Deutschland
    endif::[]
    ifdef::cvprint[]
    a|Adresse
    a|{contact-street}
    endif::[]
    |===
  ADOC

  def differences_for(body)
    Dir.mktmpdir('cv-variants-test') do |dir|
      cv = Pathname.new(dir) + 'cv.adoc'
      cv.write("= CV\nifndef::cvprint[]\n:title-logo-image: image::me.png[]\nendif::[]\n\n#{body}")
      CvVariants.differences(cv_file: cv.to_s, base_dir: dir, attributes: {}, personal_attributes: PERSONAL)
    end
  end

  def test_variants_that_differ_only_in_the_contact_block_are_accepted
    # Given: a CV whose contact block shows the address only in the personal variant
    body = "#{CONTACT}\n== Projekte\n\nEin Projekt.\n"

    # When: the variants are compared
    found = differences_for(body)

    # Then: nothing is reported
    assert_empty found
  end

  def test_content_that_depends_on_the_personal_variant_is_reported
    # Given: a CV that shows a paragraph only in the personal variant
    body = "#{CONTACT}\n== Projekte\n\nifdef::cvprint[]\nNur im Druck.\nendif::[]\n"

    # When: the variants are compared
    found = differences_for(body)

    # Then: that paragraph is reported with the variant that has it
    assert_equal ['only in the personal PDF: paragraph | Nur im Druck.'], found
  end

  def test_an_attribute_outside_the_allowed_set_is_reported
    # Given: a CV that sets a layout attribute only in the personal variant
    body = "ifdef::cvprint[]\n:compact: false\nendif::[]\n\n== Projekte\n\nEin Projekt.\n"

    # When: the variants are compared
    found = differences_for(body)

    # Then: that attribute is reported by its name
    assert_equal ['only in the personal PDF: attribute entry :compact: false'], found
  end

  def test_a_page_break_that_depends_on_the_variant_is_reported
    # Given: a CV with a page break only in the downloadable variant
    body = "== Projekte\n\nEin Projekt.\n\nifndef::cvprint[]\n<<<\nendif::[]\n\n== Kenntnisse\n\nViele.\n"

    # When: the variants are compared
    found = differences_for(body)

    # Then: the page break is reported
    assert_equal ['only in the download PDF: page_break'], found
  end

  def test_content_that_depends_on_the_value_of_the_switch_is_reported
    # Given: a CV that shows a paragraph only when cvprint is set to true
    body = "== Projekte\n\nifeval::[\"{cvprint}\" == \"true\"]\nNur im persönlichen PDF.\nendif::[]\n"

    # When: the variants are compared
    found = differences_for(body)

    # Then: that paragraph is reported with the variant that has it
    assert_equal ['only in the personal PDF: paragraph | Nur im persönlichen PDF.'], found
  end

  def test_images_that_differ_between_the_variants_are_reported
    # Given: a CV that shows a different image in each variant outside the cover
    body = "== Projekte\n\nifdef::cvprint[]\nimage::personal.png[]\nendif::[]\nifndef::cvprint[]\nimage::download.png[]\nendif::[]\n"

    # When: the variants are compared
    found = differences_for(body)

    # Then: both images are reported by their target
    assert_equal 1, found.count { |line| line.start_with?('only in the download PDF: image') && line.include?('target=download.png') }
    assert_equal 1, found.count { |line| line.start_with?('only in the personal PDF: image') && line.include?('target=personal.png') }
  end

  def test_a_second_boundary_between_the_two_loads_is_not_a_difference
    # Given: an unchanged CV and a clock that moves on by a second at every reading
    body = "== Projekte\n\nEin Projekt.\n"
    start = Time.new(2026, 12, 8, 19, 42, 11, '+01:00')
    readings = 0
    clock = lambda do
      readings += 1
      start + readings
    end

    # When: the variants are compared
    found = Time.stub(:now, clock) { differences_for(body) }

    # Then: nothing is reported
    assert_empty found
  end
end
