require "kramdown"
require "kramdown-parser-gfm"
require "nokogiri"
require "open3"
require "set"
require "strscan"
require "uri"
require "yaml"

MODULES = %w[software ansible-setup ai-agents-test].freeze
ROUTES = (["/"] + MODULES.map { |name| "/#{name}/" }).freeze
FORMS = {
  "bug" => %w[area environment steps expected actual],
  "feature" => %w[area problem proposal acceptance alternatives]
}.freeze

def verify(condition, message)
  raise ArgumentError, message unless condition
end

def read(path)
  File.read(path, encoding: "UTF-8")
end

def reject_duplicate_keys(node, path)
  children = node.children || []
  if node.is_a?(Psych::Nodes::Mapping)
    keys = {}
    children.each_slice(2) do |key, _value|
      verify(key.is_a?(Psych::Nodes::Scalar), "Expected a scalar YAML key in #{path}:#{key.start_line + 1}")
      verify(!keys.key?(key.value), "Duplicate YAML key #{key.value.inspect} in #{path}:#{key.start_line + 1}")
      keys[key.value] = true
    end
  end
  children.each { |child| reject_duplicate_keys(child, path) }
end

def read_yaml(path)
  content = read(path)
  stream = YAML.parse_stream(content, filename: path)
  verify(stream.children.size == 1, "Expected one YAML document in #{path}")
  reject_duplicate_keys(stream, path)
  YAML.safe_load(content, filename: path)
end

def read_mapping(path)
  data = read_yaml(path)
  verify(data.is_a?(Hash), "Expected a YAML mapping in #{path}")
  data
end

def issue_template_paths(directory)
  paths = Dir[File.join(directory, "*.{yml,yaml,md}")].sort
  expected = (["config.yml"] + FORMS.keys.map { |name| "#{name}.yml" }).sort
  verify(paths.map { |path| File.basename(path) } == expected, "Unexpected issue templates in #{directory}")
  paths
end

def text_field?(value)
  value.is_a?(String) && !value.strip.empty?
end

def verify_form(name, form, markdown)
  allowed = %w[name description title body assignees labels projects type]
  verify((form.keys - allowed).empty?, "Unsupported top-level property for #{name}")
  %w[name description title].each do |attribute|
    verify(text_field?(form[attribute]), "#{name} form needs #{attribute}")
  end
  optional = %w[assignees labels projects]
  optional.each do |attribute|
    next unless form.key?(attribute)

    value = form[attribute]
    verify(text_field?(value) || (value.is_a?(Array) && value.all? { |entry| text_field?(entry) }),
           "Invalid #{attribute} for #{name}")
  end
  verify(!form.key?("type") || text_field?(form["type"]), "Invalid issue type for #{name}")
  fields = form["body"]
  verify(fields.is_a?(Array) && fields.all? { |field| field.is_a?(Hash) }, "#{name} needs a body with fields")
  ids = fields.map { |field| field["id"] }
  verify(ids == FORMS.fetch(name), "Unexpected or duplicate field IDs for #{name}")
  labels = fields.map do |field|
    id = field.fetch("id")
    verify((field.keys - %w[id type attributes validations]).empty?, "Unsupported field property for #{name}/#{id}")
    expected_type = id == "area" ? "dropdown" : "textarea"
    verify(field["type"] == expected_type, "Invalid field type for #{name}/#{id}")
    attributes = field["attributes"]
    verify(attributes.is_a?(Hash) && text_field?(attributes["label"]), "Missing label for #{name}/#{id}")
    expected_attributes = %w[label description]
    expected_attributes << "options" if id == "area"
    verify((attributes.keys - expected_attributes).empty?, "Unsupported attributes for #{name}/#{id}")
    verify(!attributes.key?("description") || text_field?(attributes["description"]), "Invalid description for #{name}/#{id}")
    validations = field.fetch("validations", {})
    required = id != "alternatives"
    verify(validations.is_a?(Hash) && (validations.keys - ["required"]).empty? && validations.fetch("required", false) == required,
           "Wrong required flag for #{name}/#{id}")
    if id == "area"
      verify(attributes["options"] == MODULES + ["Документация и репозиторий"], "Wrong module choices for #{name}")
    end
    attributes.fetch("label")
  end
  verify(labels.uniq == labels, "Duplicate labels for #{name}")
  sections = markdown.split(/^## /).drop(1)
  verify(sections.map { |section| section.lines.first.chomp } == labels, "Template drift for #{name}")
  area_options = fields.first.fetch("attributes").fetch("options")
  verify(area_options.all? { |option| sections.first.include?(option) }, "Module choices drift for #{name}")
  sections.drop(1).zip(fields.drop(1)).each do |section, field|
    description = section[/<!--\s*(.*?)\s*-->/m, 1]
    verify(description == field.fetch("attributes")["description"], "Template description drift for #{name}/#{field['id']}")
  end
end

def parse_document(path)
  markup = read(path)
  if File.extname(path).downcase == ".md"
    markup = markup.sub(/\A---\r?\n.*?\r?\n---\r?\n/m, "")
    markup = Kramdown::Document.new(markup, input: "GFM").to_html
  end
  Nokogiri::HTML5(markup)
end

def document_links(page)
  links = page.css("[href], [src]").flat_map { |element| [element["href"], element["src"]].compact }
  page.css("[srcset]").each do |element|
    scanner = StringScanner.new(element["srcset"])
    until scanner.eos?
      scanner.skip(/[\t\n\f\r ,]+/)
      url = scanner.scan(/[^\t\n\f\r ]+/)
      break unless url

      links << url.sub(/,+\z/, "")
      # Commas within URLs (including data URLs) are legal. A trailing comma
      # terminates a candidate without descriptors.
      scanner.skip(/[^,]*,?/) unless url.end_with?(",")
    end
  end
  links
end

def repository_link(uri)
  url_path = URI::DEFAULT_PARSER.unescape(uri.path)
  case uri.host&.downcase
  when "github.com"
    match = url_path.match(%r{\A/(?i:simpleunion-space/ai)/(blob|tree|raw)/(?:refs/heads/)?master(?:/(.*))?\z})
    [match[2].to_s, match[1] == "tree"] if match
  when "raw.githubusercontent.com"
    match = url_path.match(%r{\A/(?i:simpleunion-space/ai)/(?:refs/heads/)?master/(.+)\z})
    [match[1], false] if match
  end
end

def tracked_paths(root)
  output, error, status = Open3.capture3("git", "-C", root, "ls-files", "--cached", "-z")
  verify(status.success?, "Could not read the Git index: #{error.strip}")
  verify(!output.empty?, "The Git index has no tracked paths")
  files = output.force_encoding(Encoding::UTF_8).split("\0").to_set
  directories = Set["."]
  files.each do |file|
    directory = File.dirname(file)
    while directories.add?(directory)
      directory = File.dirname(directory)
    end
  end
  [files, directories]
end

def verify_link_target(root, relative, anchor, source, link, directory_allowed:, repository: false, index: nil)
  target = File.expand_path(relative, root)
  message = "#{source}: #{link}"
  in_root = ->(path) { path == root || path.start_with?("#{root}/") }
  verify(in_root.call(target), "Link leaves the documentation in #{message}")
  exists = File.file?(target) || (directory_allowed && File.directory?(target))
  if index
    files, directories = index
    git_path = target == root ? "." : target.delete_prefix("#{root}/")
    exists &&= files.include?(git_path) || (directory_allowed && directories.include?(git_path))
  end
  verify(exists, "Broken #{repository ? 'repository' : 'local'} link in #{message}")
  verify(in_root.call(File.realpath(target)), "Link leaves the documentation in #{message}")
  return if anchor.to_s.empty?

  fragment = URI::DEFAULT_PARSER.unescape(anchor)
  if repository && File.file?(target) && (lines = fragment.match(/\AL([1-9]\d*)(?:-L([1-9]\d*))?\z/))
    first = lines[1].to_i
    last = (lines[2] || lines[1]).to_i
    verify(first <= last && last <= File.foreach(target).count, "Broken line anchor in #{message}")
    return
  end

  target = File.join(target, "README.md") if File.directory?(target)
  verify(index.nil? || index.first.include?(target.delete_prefix("#{root}/")), "Broken anchor in #{message}")
  verify(File.file?(target) && in_root.call(File.realpath(target)), "Broken anchor in #{message}")
  page = parse_document(target)
  anchors = page.css("[id]").map { |node| node["id"] } + page.css("a[name]").map { |node| node["name"] }
  verify(anchors.include?(fragment), "Broken anchor in #{message}")
end

def check_links(root, path, page, prefix: nil, repository_root: root, index: nil)
  route = path.delete_prefix("#{root}/")
  route = route.delete_suffix("index.html") if prefix && route.end_with?("/index.html")
  route = "" if prefix && route == "index.html"
  base = URI::DEFAULT_PARSER.escape("https://pages.invalid#{prefix}/#{route}", /[^\x21-\x7e]/)

  document_links(page).each do |link|
    uri = URI.parse(URI::DEFAULT_PARSER.escape(link, /[^\x21-\x7e]/))
    if uri.host && (repository = repository_link(uri))
      relative, directory_allowed = repository
      verify_link_target(repository_root, relative, uri.fragment, path, link,
                         directory_allowed: directory_allowed, repository: true, index: index)
      next
    end
    next if uri.scheme || uri.host

    url = URI.join(base, uri)
    url_path = URI::DEFAULT_PARSER.unescape(url.path)
    scope = "#{prefix}/"
    verify(url_path.start_with?(scope), "Link leaves the documentation in #{path}: #{link}")
    relative = url_path.delete_prefix(scope)
    relative += "index.html" if prefix && (relative.empty? || relative.end_with?("/"))
    verify_link_target(root, relative, url.fragment, path, link, directory_allowed: prefix.nil?, index: prefix.nil? ? index : nil)
  rescue URI::InvalidURIError
    raise ArgumentError, "Invalid link in #{path}: #{link}"
  end
end

def check_generated_links(output, prefix, repository_root, index: nil)
  Dir[File.join(output, "**", "*.html")].each do |path|
    check_links(output, path, parse_document(path), prefix: prefix, repository_root: repository_root, index: index)
  end
end

def check_page_stylesheet(page, prefix, path)
  expected = "#{prefix}/assets/docs.css"
  stylesheets = page.css("link[href][rel]").select do |element|
    relations = element["rel"].downcase.split
    media = element["media"].to_s.strip.downcase
    type = element["type"].to_s.strip.downcase
    relations.include?("stylesheet") && !relations.include?("alternate") && !element.key?("disabled") &&
      ["", "all", "screen"].include?(media) && ["", "text/css"].include?(type)
  end
  verify(stylesheets.count { |element| element["href"] == expected } == 1, "Expected one link to #{expected} on #{path}")
end

def check_repository(output_root: ".tmp/pages")
  root = Dir.pwd
  index = tracked_paths(root)
  navigation = read_yaml("docs/_data/navigation.yml")
  verify(navigation.map { |item| item.fetch("url") } == ROUTES, "Unexpected documentation navigation")

  yaml_files = issue_template_paths(".github/ISSUE_TEMPLATE") + Dir[".github/workflows/*.{yml,yaml}"] + %w[docs/_config.yml]
  yaml_files.each { |path| read_mapping(path) }
  config = read_mapping(".github/ISSUE_TEMPLATE/config.yml")
  verify(config["blank_issues_enabled"] == false, "Expected GitHub to offer the issue templates")
  forms = FORMS.keys.to_h { |name| [name, read_mapping(".github/ISSUE_TEMPLATE/#{name}.yml")] }
  forms.each { |name, form| verify_form(name, form, read("docs/issue-templates/#{name.capitalize}.md")) }
  verify(forms.values.map { |form| form["name"].downcase }.uniq.size == forms.size, "Duplicate Issue Form names")

  root_readme_links = document_links(parse_document("README.md"))
  required_links = MODULES.map { |name| "docs/#{name}.md" } +
    %w[docs/issue-templates/Bug.md docs/issue-templates/Feature.md .github/PULL_REQUEST_TEMPLATE.md]
  required_links.each { |link| verify(root_readme_links.include?(link), "Missing README link #{link}") }
  source_documents = index.first.select { |path| path.start_with?("docs/") && path.end_with?(".md") } +
    %w[README.md .github/PULL_REQUEST_TEMPLATE.md] + MODULES.map { |name| "#{name}/README.md" }
  source_documents.each do |relative|
    path = File.join(root, relative)
    check_links(root, path, parse_document(path), index: index)
  end

  { "#{output_root}/site" => "", "#{output_root}/preview/ai" => "/ai" }.each do |destination, prefix|
    system("jekyll", "build", "--safe", "--source", "docs", "--destination", destination, "--baseurl", prefix, exception: true)
    output = File.expand_path(destination)
    verify(File.size?("#{output}/assets/docs.css"), "Missing stylesheet in #{output}")
    ROUTES.each do |route|
      path = File.join(output, route, "index.html")
      page = parse_document(path)
      check_page_stylesheet(page, prefix, path)
      verify(page.css('nav a[aria-current="page"]').map { |node| node["href"] } == ["#{prefix}#{route}"],
             "Wrong active navigation on #{path}")
      ROUTES.each do |target|
        verify(page.css("nav a[href]").any? { |node| node["href"] == "#{prefix}#{target}" }, "Missing navigation to #{target} on #{path}")
      end
    end
    check_generated_links(output, prefix, root, index: index)
  end

  puts "Verified templates, source links and four Pages routes at / and /ai/."
end

if $PROGRAM_NAME == __FILE__
  begin
    check_repository(output_root: ARGV.include?("--github-pages") ? ".tmp/pages/github-pages" : ".tmp/pages")
  rescue ArgumentError => error
    abort(error.message)
  end
end
