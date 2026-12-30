#!/usr/bin/env ruby
# frozen_string_literal: true

# Asks the rendered site whether the contact page (#173) is what its address
# promises: reachable from the navigation, listing every released channel, free
# of contact data that is not released, and with a QR code that encodes exactly
# the stable address and nothing else.
#
# Two modes:
#
#   --site-dir DIR --profile-links FILE [--base-url URL]
#       checks a rendered target; the QR code is decoded with
#       scripts/BinaryArtifacts.java (BINARY_ARTIFACT_CLASSPATH, PRIVACY_CHECK_JAVA)
#   --live --profile-links FILE
#       requests the stable address after a deploy and follows its redirect to
#       the page, so a server that ignores the redirect fails the deploy job
#       rather than a reader

require 'cgi'
require 'net/http'
require 'optparse'
require 'pathname'
require 'uri'

require_relative 'check-private-contact-data'

module ContactPage
  PAGES = { 'de' => 'contact.html', 'en' => 'en/contact.html' }.freeze
  HOME_PAGES = { 'de' => 'index.html', 'en' => 'en/index.html' }.freeze
  QR_IMAGE = 'assets/contact/dieterbaier-contact-qr.png'
  # The channels the page lists, by their attribute in profileLinks.adoc.
  CHANNELS = %w[linkedin_url fediverse_url threema_url github_url gitlab_url sessionize_url].freeze
  # Contact data a page must not carry, however it is linked (ADR-013).
  UNRELEASED = {
    'an e-mail link' => /href\s*=\s*["']mailto:/i,
    'a phone link' => /href\s*=\s*["']tel:/i,
    'a contact card' => /\.vcf\b|BEGIN:VCARD/i
  }.freeze
  # The same in the text a reader sees. A fediverse handle (@name@host) is no
  # e-mail address; a phone number starts with + or 0, and a date with dots
  # is no phone number. Known private values are the privacy gate's (#174).
  UNRELEASED_TEXT = {
    'an e-mail address in its text' => /(?<![@\w.+-])[\w.+-]+@[\w-]+(?:\.[\w-]+)+|\b[\w.+-]+\s*[\[(]\s*at\s*[\])]\s*[\w-]+/i,
    'a phone number in its text' => %r{(?:\+\d{1,3}|(?<!\d)0)(?:[\s/()-]*\d){7,}}
  }.freeze
  CHANNEL_SECTION = %r{<section class="contact-page".*?</section>}m

  module_function

  def profile_links(file)
    File.readlines(file, chomp: true).each_with_object({}) do |line, links|
      links[Regexp.last_match(1)] = Regexp.last_match(2).strip if line =~ /\A:([a-z_]+):\s*(\S.*)\z/
    end
  end

  def href?(html, url)
    html.include?(%(href="#{url}"))
  end

  def visible_text(html)
    CGI.unescapeHTML(html.gsub(%r{<(script|style)\b.*?</\1>}m, ' ').gsub(/<[^>]+>/, ' '))
  end

  # Contact data in the markup or the text of a page that is not released.
  def unreleased(html)
    text = visible_text(html)
    UNRELEASED.select { |_what, pattern| html.match?(pattern) }.keys +
      UNRELEASED_TEXT.select { |_what, pattern| text.match?(pattern) }.keys
  end

  # A link in the channel list that is not one of the released channels.
  def unreleased_channels(html, links)
    section = html[CHANNEL_SECTION]
    return ['has no channel list'] unless section

    released = CHANNELS.map { |channel| links[channel] }.compact
    section.scan(/href="([^"]*)"/).flatten.reject { |href| released.include?(href) }
           .map { |_href| 'lists a channel that is not released' }.uniq
  end

  # The navigation link of a page, resolved against the page, must be the
  # contact page of the same language.
  def navigation_violation(root, page, language)
    html = (root + page).read(encoding: 'UTF-8')
    href = html[/data-nav="contact" href="([^"]*)"/, 1]
    return "#{page} has no navigation link to the contact page" unless href

    target = (Pathname.new(page).dirname + href.sub(/[?#].*\z/, '')).cleanpath.to_s
    expected = PAGES.fetch(language)
    return nil if target == expected && (root + expected).file?

    "#{page}: the navigation link does not lead to #{expected}"
  end

  # The page the stable address ended at after its redirects: the contact
  # page itself, on the origin of the stable address.
  def live_violation(url, final, status, body)
    expected = URI(url)
    return nil if status == 200 && final.scheme == expected.scheme && final.host == expected.host &&
                  final.port == expected.port && final.path == '/contact.html' && body.include?('data-active="contact"')

    "#{url} does not lead to the contact page (ended at #{final} with status #{status})"
  end

  # Returns a list of problems; empty when the target holds.
  def violations(site_dir, links, qr_reader: nil, base_url: nil)
    root = Pathname.new(site_dir)
    problems = []
    contact_url = links['contact_url']
    return ['profileLinks.adoc sets no :contact_url:'] if contact_url.to_s.empty?

    if base_url && !contact_url.start_with?(base_url.chomp('/'))
      problems << "the stable contact address is not below the site's base URL #{base_url}"
    end

    PAGES.each do |language, page|
      path = root + page
      unless path.file?
        problems << "#{page} is missing"
        next
      end
      html = path.read(encoding: 'UTF-8')

      CHANNELS.each do |channel|
        url = links[channel]
        problems << "profileLinks.adoc sets no :#{channel}:" if url.to_s.empty?
        problems << "#{page} does not link #{channel}" unless url.to_s.empty? || href?(html, url)
      end
      problems << "#{page} does not link its own stable address" unless href?(html, contact_url)
      problems << "#{page} does not name the Threema contact" unless html =~ /href="#{Regexp.escape(links['threema_url'].to_s)}"[^>]*>\s*(?:<img[^>]*>\s*)?<span[^>]*>Threema</
      unreleased(html).each { |what| problems << "#{page} carries #{what}" }
      unreleased_channels(html, links).each { |what| problems << "#{page} #{what}" }
      problems << "#{page} does not show the QR code" unless html.include?(QR_IMAGE)
      problems << "#{page} is not marked as the active navigation entry" unless html.include?('data-active="contact"')

      [page, HOME_PAGES.fetch(language)].each do |navigating|
        if (root + navigating).file?
          problem = navigation_violation(root, navigating, language)
          problems << problem if problem
        else
          problems << "#{navigating} is missing"
        end
      end
    end

    problems.concat(qr_violations(root, contact_url, qr_reader))
    problems.concat(redirect_violations(root))
    problems
  end

  def qr_violations(root, contact_url, qr_reader)
    image = root + QR_IMAGE
    return ["#{QR_IMAGE} is missing"] unless image.file?
    return ["#{QR_IMAGE} cannot be decoded: no reader is configured"] unless qr_reader&.available?

    result = qr_reader.read('decode-qr', [image.to_s])[image.to_s]
    return ["#{QR_IMAGE} cannot be read"] if result == :unreadable

    content = result.find { |scope, _text| scope == 'qr' }&.last
    return ["#{QR_IMAGE} holds no QR code"] if content.nil?
    return ["#{QR_IMAGE} encodes something other than the stable contact address"] unless content == contact_url

    []
  end

  def redirect_violations(root)
    htaccess = root + '.htaccess'
    return ['.htaccess is missing, so /contact is not redirected'] unless htaccess.file?

    rules = htaccess.read(encoding: 'UTF-8')
    PAGES.values.each_with_object([]) do |page, problems|
      path = page.delete_suffix('.html')
      problems << ".htaccess does not redirect /#{path} to /#{page}" unless
        rules.match?(%r{^\s*RedirectMatch\s+301\s+\^/#{Regexp.escape(path)}/\?\$\s+/#{Regexp.escape(page)}\s*$})
    end
  end

  # Follows redirects from the stable address and returns [final URI, status].
  def resolve(url, limit = 5)
    uri = URI(url)
    limit.times do
      response = Net::HTTP.get_response(uri)
      return [uri, response.code.to_i, response.body.to_s] unless response.is_a?(Net::HTTPRedirection)

      uri = URI.join(uri, response['location'])
    end
    [uri, 0, '']
  end
end

if $PROGRAM_NAME == __FILE__
  options = {}
  OptionParser.new do |opts|
    opts.on('--site-dir DIR') { |value| options[:site_dir] = value }
    opts.on('--profile-links FILE') { |value| options[:links] = value }
    opts.on('--base-url URL') { |value| options[:base_url] = value unless value.to_s.empty? }
    opts.on('--live') { options[:live] = true }
  end.parse!

  abort('--profile-links is required') unless options[:links]
  if options[:live]
    url = ContactPage.profile_links(options[:links])['contact_url'] or abort('profileLinks.adoc sets no :contact_url:')
    final, status, body = ContactPage.resolve(url)
    problem = ContactPage.live_violation(url, final, status, body)
    if problem.nil?
      puts "#{url} leads to #{final}"
      exit 0
    end
    warn problem
    exit 1
  end

  abort('--site-dir is required') unless options[:site_dir]
  reader = PrivateContactData::BinaryReader.new(classpath: ENV['BINARY_ARTIFACT_CLASSPATH'],
                                                java: ENV['PRIVACY_CHECK_JAVA'] || 'java')
  problems = ContactPage.violations(options[:site_dir], ContactPage.profile_links(options[:links]),
                                    qr_reader: reader, base_url: options[:base_url])
  if problems.empty?
    puts 'Contact page: reachable, released channels only, QR code encodes the stable address'
    exit 0
  end
  warn 'The contact page does not hold what its address promises:'
  problems.each { |problem| warn "  - #{problem}" }
  exit 1
end
