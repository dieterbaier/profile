#!/usr/bin/env ruby
# frozen_string_literal: true

# Compares the two CV PDFs before they are rendered.
#
# The CV source is rendered twice: the downloadable PDF with a cover picture, and
# a personal PDF with postal address and phone number, selected by `cvprint`.
# Only that is meant to differ. A condition on `cvprint` in the project template
# had also switched the personal PDF to the long project format, and nobody had
# chosen that. Issue #160.
#
# The check loads the source once per variant with the PDF backend and compares
# the parsed documents, not the PDFs: the content and the page breaks are the
# same or they are not, and page layout is allowed to differ because the
# contact block is longer. Two things may differ, and both are named here rather
# than inferred:
#
# - every block inside an element with the role `contact`;
# - the attributes the personal build sets, plus the cover picture.
#
# Switches such as `cvprint=true` are compared with the value the build sets,
# because a condition may test the value and not only the presence. Private
# contact values never reach this script; they are replaced by a placeholder.

require 'asciidoctor'
require 'optparse'

module CvVariants
  CONTACT_ROLE = 'contact'
  # Set in cvheader.adoc only when cvprint is absent.
  COVER_ATTRIBUTES = %w[title-logo-image].freeze
  PLACEHOLDER = 'placeholder'

  # Parsing with backend 'pdf' needs a converter registered for it; nothing is
  # converted, so an empty one is enough and the check does not need
  # asciidoctor-pdf installed.
  class NullPdfConverter < Asciidoctor::Converter::Base
    register_for 'pdf'

    def convert(*)
      ''
    end
  end

  module_function

  # Differences between the two variants of `cv_file`, as readable lines. Empty
  # when the variants agree outside the contact block and the allowed attributes.
  #
  # `personal_attributes` maps each attribute of the personal build to the value
  # it sets, or to nil when the value is private and a placeholder stands in.
  #
  # Both variants are loaded with the same clock. Asciidoctor otherwise reads
  # the time per load, and a second boundary between the two loads made
  # localtime and localdatetime differ although the content did not.
  def differences(cv_file:, base_dir:, attributes:, personal_attributes:)
    personal_values = personal_attributes.to_h { |name, value| [name, value || PLACEHOLDER] }
    shared = clock_attributes(Time.now).merge(attributes)
    download = load(cv_file, base_dir, shared)
    personal = load(cv_file, base_dir, shared.merge(personal_values))

    block_differences(signature(download), signature(personal)) +
      attribute_differences(download.attributes, personal.attributes, personal_values.keys + COVER_ATTRIBUTES)
  end

  # The local time attributes as Asciidoctor derives them, including its
  # SOURCE_DATE_EPOCH rule, fixed once for both loads.
  def clock_attributes(now)
    now = Time.at(Integer(ENV['SOURCE_DATE_EPOCH'])).utc if ENV.key?('SOURCE_DATE_EPOCH')
    localdate = now.strftime('%F')
    localtime = now.strftime("%T #{now.utc_offset.zero? ? 'UTC' : '%z'}")
    { 'localdate' => localdate, 'localyear' => now.year.to_s,
      'localtime' => localtime, 'localdatetime' => "#{localdate} #{localtime}" }
  end

  def load(cv_file, base_dir, attributes)
    Asciidoctor.load_file(cv_file, safe: :unsafe, backend: 'pdf', base_dir: base_dir, attributes: attributes)
  end

  # The document as a flat list of block descriptions in reading order, with the
  # contact block left out. An AsciiDoc table cell is described by its content,
  # not by its source text, so a cell around the contact block compares equal.
  def signature(node, out = [])
    case node
    when Array
      node.each { |child| signature(child, out) }
    when Asciidoctor::Table
      return out if node.role?(CONTACT_ROLE)

      out << describe(node)
      node.rows.by_section.each { |_section, rows| rows.flatten.each { |cell| signature(cell, out) } }
    when Asciidoctor::Table::Cell
      if node.style == :asciidoc
        signature(node.inner_document, out)
      else
        out << "cell: #{node.instance_variable_get(:@text)}"
      end
    else
      return out if node.respond_to?(:role?) && node.role?(CONTACT_ROLE)

      unless node.is_a?(Asciidoctor::Document)
        # Attribute entries in the body are not left in the document's
        # attributes after parsing; each is kept on the block that follows it.
        Array(node.attributes[:attribute_entries]).each do |entry|
          out << "attribute entry :#{entry.name}: #{entry.negate ? '(unset)' : entry.value}"
        end
        out << describe(node)
      end
      node.blocks.each { |child| signature(child, out) } if node.respond_to?(:blocks)
    end
    out
  end

  # Context, title, text and every named block attribute: an image target, a
  # role, a width or an option changes what the reader sees just as text does.
  def describe(block)
    parts = [block.context.to_s]
    block.attributes.select { |name, _| name.is_a?(String) }.sort.each { |name, value| parts << "#{name}=#{value}" }
    parts << "title=#{block.title}" if block.title?
    text = block.context == :list_item ? block.instance_variable_get(:@text) : (block.lines.join(' ') if block.respond_to?(:lines))
    parts << text if text && !text.empty?
    parts.join(' | ')
  end

  def block_differences(download, personal)
    only_download = download - personal
    only_personal = personal - download
    lines = only_download.map { |block| "only in the download PDF: #{block}" } +
            only_personal.map { |block| "only in the personal PDF: #{block}" }
    if lines.empty? && download != personal
      lines << 'the same blocks appear in a different order'
    end
    lines
  end

  def attribute_differences(download, personal, allowed)
    (download.keys | personal.keys)
      .reject { |name| allowed.include?(name) || download[name] == personal[name] }
      .sort
      .map { |name| "attribute #{name}: download #{download[name].inspect}, personal #{personal[name].inspect}" }
  end
end

if $PROGRAM_NAME == __FILE__
  options = { cv: nil, base_dir: Dir.pwd, attributes: {}, personal: [] }
  OptionParser.new do |opts|
    opts.on('--cv FILE') { |value| options[:cv] = value }
    opts.on('--base-dir DIR') { |value| options[:base_dir] = value }
    opts.on('--attribute NAME=VALUE') do |value|
      name, attribute_value = value.split('=', 2)
      options[:attributes][name] = attribute_value.to_s
    end
    # NAME=VALUE for a switch the comparison must see, NAME alone for a private
    # value that a placeholder replaces.
    opts.on('--personal-attribute NAME[=VALUE]') do |value|
      name, attribute_value = value.split('=', 2)
      options[:personal] << [name, attribute_value]
    end
  end.parse!

  cv = options[:cv] or abort('--cv is required')
  abort("#{cv} does not exist") unless File.file?(cv)

  found = CvVariants.differences(cv_file: cv, base_dir: options[:base_dir],
                                 attributes: options[:attributes], personal_attributes: options[:personal])
  if found.empty?
    puts "#{cv}: the download and the personal PDF differ only in the contact block and the cover picture"
    exit 0
  end

  warn "#{cv}: the download and the personal PDF differ beyond the contact block:"
  found.each { |line| warn "  - #{line}" }
  warn '  Only the contact block (role contact) and the personal build attributes may depend on cvprint.'
  exit 1
end
