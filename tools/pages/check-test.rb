require "tmpdir"
require_relative "check"

def rejects(message)
  yield
rescue ArgumentError => error
  raise unless error.message.include?(message)
else
  raise "Expected check to reject #{message}"
end

form_path = ".github/ISSUE_TEMPLATE/bug.yml"
markdown = read("docs/issue-templates/Bug.md")
verify_form("bug", read_mapping(form_path), markdown)

Dir.mktmpdir("forms-", ".tmp/pages") do |directory|
  FORMS.each_key { |name| File.write(File.join(directory, "#{name}.yml"), "{}\n") }
  config = File.join(directory, "config.yml")
  File.write(config, "blank_issues_enabled: false\n")
  issue_template_paths(directory)
  File.write(config, "nested:\n  label: first\n  'label': second\n")
  rejects('Duplicate YAML key "label"') { read_mapping(config) }
  File.write(File.join(directory, "undeclared.yaml"), "{}\n")
  rejects("Unexpected issue templates") { issue_template_paths(directory) }
end

form = read_mapping(form_path)
form.delete("description")
rejects("needs description") { verify_form("bug", form, markdown) }
form = read_mapping(form_path)
form.fetch("body")[1]["id"] = "area"
rejects("duplicate field IDs") { verify_form("bug", form, markdown) }
form = read_mapping(form_path)
form.fetch("body")[1].fetch("validations")["required"] = "true"
rejects("Wrong required flag") { verify_form("bug", form, markdown) }
rejects("Template drift") { verify_form("bug", read_mapping(form_path), markdown.sub("## Модуль", "## Другое")) }
rejects("Template description drift") { verify_form("bug", read_mapping(form_path), markdown.sub("Укажите ОС", "Укажите адрес")) }

Dir.mktmpdir("links-", ".tmp/pages") do |directory|
  root = File.expand_path(directory)
  source = File.join(root, "README.md")
  target = File.join(root, "target.md")
  File.write(target, "## A Heading\n\n## Кириллица\n")
  File.write(source, "[Good link](target.md#a-heading)\n\n[Unicode](target.md#кириллица)\n")
  check_links(root, source, parse_document(source))
  File.write(source, "[Missing fragment](target.md#wrong)\n")
  rejects("Broken anchor") { check_links(root, source, parse_document(source)) }
  File.write(source, "![Missing image](wrong.svg)\n")
  rejects("Broken local link") { check_links(root, source, parse_document(source)) }

  File.write(source, "[GitHub](https://github.com/SimpleUnion-Space/AI/blob/master/target.md#a-heading)\n")
  check_links(root, source, parse_document(source))
  File.write(source, "[GitHub source](https://github.com/simpleunion-space/ai/blob/master/target.md#L1-L2)\n")
  check_links(root, source, parse_document(source))
  File.write(source, "[GitHub source](https://github.com/simpleunion-space/ai/blob/master/target.md#L99)\n")
  rejects("Broken line anchor") { check_links(root, source, parse_document(source)) }
  File.write(source, "[Absent on master](https://github.com/simpleunion-space/ai/blob/master/missing.md)\n")
  rejects("Broken repository link") { check_links(root, source, parse_document(source)) }
  File.write(source, "![Absent raw asset](https://raw.githubusercontent.com/simpleunion-space/ai/master/absent.svg)\n")
  rejects("Broken repository link") { check_links(root, source, parse_document(source)) }

  system("git", "-C", root, "init", "--quiet", exception: true)
  File.write(File.join(root, ".gitignore"), ".env\n")
  File.write(File.join(root, ".env"), "TEST_VALUE=synthetic\n")
  system("git", "-C", root, "add", "--", ".gitignore", "target.md", exception: true)
  wrong_case = File.join(root, "Target.md")
  File.write(wrong_case, "## A Heading\n") unless File.exist?(wrong_case)
  index = tracked_paths(root)
  File.write(source, "[Tracked](https://github.com/simpleunion-space/ai/blob/master/target.md#a-heading)\n")
  check_links(root, source, parse_document(source), index: index)
  %w[.env Target.md].each do |untracked|
    File.write(source, "[Local copy](https://github.com/simpleunion-space/ai/blob/master/#{untracked})\n")
    rejects("Broken repository link") { check_links(root, source, parse_document(source), index: index) }
    File.write(source, "[Local copy](#{untracked})\n")
    rejects("Broken local link") { check_links(root, source, parse_document(source), index: index) }
  end

  page = File.join(root, "index.html")
  File.write(page, "<main id='content'><a href=#content>ok</a></main>")
  check_links(root, page, parse_document(page), prefix: "/ai")
  File.write(page, "<a href='#wrong'>bad</a>")
  rejects("Broken anchor") { check_links(root, page, parse_document(page), prefix: "/ai") }
  File.write(page, '<img src="/ai/assets/missing.svg">')
  rejects("Broken local link") { check_links(root, page, parse_document(page), prefix: "/ai") }
  File.write(File.join(root, "image.svg"), "<svg/>")
  File.write(page, '<picture><source srcset="data:image/svg+xml,%3Csvg/%3E 1x, /ai/image.svg 2x"></picture>')
  check_links(root, page, parse_document(page), prefix: "/ai")
  File.write(page, '<img srcset="/ai/image.svg 1x, /ai/missing.svg 2x">')
  rejects("Broken local link") { check_links(root, page, parse_document(page), prefix: "/ai") }
  File.write(page, '<link rel="stylesheet" href="/ai/assets/docs.css">')
  check_page_stylesheet(parse_document(page), "/ai", page)
  File.write(page, '<link href="/ai/assets/docs.css">')
  rejects("Expected one link to /ai/assets/docs.css") { check_page_stylesheet(parse_document(page), "/ai", page) }
  File.write(page, '<link rel="stylesheet" media="print" href="/ai/assets/docs.css">')
  rejects("Expected one link to /ai/assets/docs.css") { check_page_stylesheet(parse_document(page), "/ai", page) }
  File.write(page, "<a href='/elsewhere'>bad</a>")
  rejects("Link leaves the documentation") { check_links(root, page, parse_document(page), prefix: "/ai") }
  File.write(page, "<main id='content'><a href=#content>ok</a></main>")
  File.write(File.join(root, "unlisted.html"), "<img src='/ai/missing.svg'>")
  rejects("Broken local link in #{root}/unlisted.html") { check_generated_links(root, "/ai", root) }
end

puts "Verified that invalid forms and broken Markdown/HTML links are rejected."
