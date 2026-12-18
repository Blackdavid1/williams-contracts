#!/usr/bin/env ruby
# frozen_string_literal: true

require 'yaml'

# Validates that every issue template under .github/ISSUE_TEMPLATE declares
# a `labels` frontmatter entry as a string or an array of strings.

template_dir = File.expand_path('../.github/ISSUE_TEMPLATE', __dir__)
errors = []

Dir.glob(File.join(template_dir, '*.md')).sort.each do |path|
  filename = File.basename(path)
  content = File.read(path)

  match = content.match(/\A---\s*\n(.*?)\n---\s*\n/m)
  unless match
    errors << "#{filename}: missing YAML frontmatter"
    next
  end

  begin
    frontmatter = YAML.safe_load(match[1])
  rescue Psych::SyntaxError => e
    errors << "#{filename}: invalid YAML frontmatter (#{e.message})"
    next
  end

  unless frontmatter.is_a?(Hash)
    errors << "#{filename}: frontmatter must be a mapping, got #{frontmatter.class}"
    next
  end

  next unless frontmatter.key?('labels')

  labels = frontmatter['labels']

  case labels
  when String
    # valid scalar label
  when Array
    unless labels.all? { |label| label.is_a?(String) }
      errors << "#{filename}: labels must be a string or an array of strings"
    end
  else
    errors << "#{filename}: labels must be a string or an array of strings, got #{labels.class}"
  end
end

if errors.empty?
  puts 'All issue template labels are valid.'
else
  errors.each { |error| warn error }
  exit 1
end
