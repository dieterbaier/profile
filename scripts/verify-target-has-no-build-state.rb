#!/usr/bin/env ruby
# frozen_string_literal: true

# Asks a rendered target whether it holds build state rather than site content.
#
# asciidoctor-diagram keeps a cache next to every diagram it renders, by default
# in a hidden `.asciidoctor` directory inside the output tree. The cache carries
# the diagram source and render metadata. Nothing fails over it, and since the
# upload step keeps hidden files so that `.htaccess` reaches the server, the
# cache was mirrored to the webspace along with the pages. Issue #139.
#
# The build now points the cache outside the target. This check is the other end
# of that guarantee: it asks the finished target, so a later change to the
# renderer configuration cannot bring the directory back unnoticed.

require 'optparse'
require 'pathname'

module TargetBuildState
  # Directory names that belong to a renderer, never to the site. A hidden file
  # the site needs, such as `.htaccess`, is not one of them.
  BUILD_STATE_DIRS = %w[.asciidoctor].freeze

  module_function

  # Every build-state directory below `root`, as paths relative to it. A
  # directory inside one that was already found is not listed again.
  def offending_dirs(root)
    root = Pathname.new(root)
    found = []
    Dir.glob('**/*', File::FNM_DOTMATCH, base: root.to_s).sort.each do |relative|
      path = Pathname.new(relative)
      next unless (root + path).directory?
      next unless BUILD_STATE_DIRS.include?(path.basename.to_s)
      next if found.any? { |parent| relative.start_with?("#{parent}/") }

      found << relative
    end
    found
  end
end

if $PROGRAM_NAME == __FILE__
  options = { label: nil, target_dir: nil }
  OptionParser.new do |opts|
    opts.on('--target-dir DIR') { |value| options[:target_dir] = value }
    opts.on('--label LABEL') { |value| options[:label] = value }
  end.parse!

  target = options[:target_dir] or abort('--target-dir is required')
  label = options[:label] || target
  abort("#{label}: target directory #{target} does not exist") unless File.directory?(target)

  offending = TargetBuildState.offending_dirs(target)
  if offending.empty?
    puts "#{label}: no build state in the target"
    exit 0
  end

  warn "#{label} contains build state that must not be deployed:"
  offending.each { |dir| warn "  - #{dir}" }
  warn '  Point the tool that wrote it outside the output tree (see diagram-cachedir in build.gradle).'
  exit 1
end
