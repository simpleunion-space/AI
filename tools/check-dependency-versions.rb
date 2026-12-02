require "json"
require "shellwords"
require "uri"
require "yaml"

VERSION = /\Av?\d+(?:\.\d+){0,3}(?:[-+][a-zA-Z0-9][a-zA-Z0-9.+-]*)?\z/
HASH = /(?:\A|[-+.])(?:[a-fA-F0-9]{32}|[a-fA-F0-9]{40}|[a-fA-F0-9]{64}|[a-fA-F0-9]{96}|[a-fA-F0-9]{128})(?:\z|[-+.])/
PACKAGE = /\A[a-z0-9][a-z0-9+.-]*(?::[a-z0-9-]+)?=\d[a-zA-Z0-9.+:~_-]*\z/
EXACT_VERSION = /\A\d+\.\d+\.\d+(?:[-+][a-zA-Z0-9.+-]+)?\z/
GEM_VERSION = /\A\d+(?:\.[a-zA-Z0-9]+)*(?:-[a-zA-Z0-9_-]+)?\z/
RUBYGEMS = "https://rubygems.org"
APT_LOCK_INPUT = '/opt/ansible-test-apt/${VERSION_CODENAME}.packages'
PYTHON_REQUIREMENT_COPIES = {
  "ai-agents-test/Dockerfile" => ["ansible-setup/requirements.txt", "/opt/ansible-requirements.txt"],
  "ansible-setup/tests/Dockerfile" => ["requirements.txt", "./"]
}.freeze
APT_SNAPSHOTS = {
  %r{\Ahttps://snapshot\.debian\.org/archive/debian(?:-security)?/\d{8}T\d{6}Z/\z} =>
    "/usr/share/keyrings/debian-archive-keyring.gpg",
  %r{\Ahttps://snapshot\.ubuntu\.com/ubuntu/\d{8}T\d{6}Z/\z} =>
    "/usr/share/keyrings/ubuntu-archive-keyring.gpg"
}.freeze

def versioned!(version, location, pattern: VERSION)
  return if version.is_a?(String) && pattern.match?(version) &&
            !HASH.match?(version) && !version.match?(/(?:\A|[-+.])latest(?:\z|[-+.])/i)

  raise ArgumentError, "#{location}: expected a version, got #{version.inspect}"
end

def image!(reference, location)
  if !reference.is_a?(String) || reference.match?(/[@$\s]/) || reference.end_with?("/")
    raise ArgumentError, "#{location}: expected an image with a version tag, got #{reference.inspect}"
  end

  image, tag = reference.split("/").last.to_s.split(":", 2)
  raise ArgumentError, "#{location}: missing image name" if image.to_s.empty?

  return if tag == "latest"

  versioned!(tag, location)
end

def action!(reference, location)
  return image!(reference.delete_prefix("docker://"), location) if reference.start_with?("docker://")

  action, version = reference.split("@", 2)
  raise ArgumentError, "#{location}: invalid action #{action.inspect}" unless action.include?("/")

  versioned!(version, location)
end

def yaml(path)
  YAML.safe_load_file(path)
end

def load_local_action(reference)
  root = File.realpath(".")
  path = File.expand_path(reference, root)
  manifests = %w[action.yml action.yaml].map { |file| File.join(path, file) }.select { |file| File.file?(file) }
  if manifests.size != 1 || !File.realpath(manifests.first).start_with?("#{root}/")
    raise ArgumentError, "#{reference}: expected one action manifest inside the repository"
  end

  yaml(manifests.first)
end

def check_dockerfile_reference(directory, filename)
  root = File.realpath(".")
  path = File.realpath(File.expand_path(filename, directory))
  unless path.start_with?("#{root}/") && File.file?(path)
    raise ArgumentError, "#{filename}: expected a Dockerfile inside the repository"
  end

  check_dockerfile(path.delete_prefix("#{root}/"))
rescue Errno::ENOENT
  raise ArgumentError, "#{directory}: missing Dockerfile #{filename}"
end

def check_steps(steps, location, load_action, active = [])
  steps.each do |step|
    next unless step.key?("uses")

    reference = step.fetch("uses")
    if reference.start_with?("./")
      raise ArgumentError, "#{location}: circular local action #{reference}" if active.include?(reference)

      runs = load_action.call(reference).fetch("runs")
      case runs.fetch("using")
      when "composite"
        check_steps(runs.fetch("steps"), reference, load_action, active + [reference])
      when "docker"
        image = runs.fetch("image")
        if image.start_with?("docker://")
          image!(image.delete_prefix("docker://"), reference)
        else
          check_dockerfile_reference(reference, image)
        end
      end
    else
      action!(reference, location)
      if reference.start_with?("actions/setup-node@")
        versioned!(step.fetch("with", {})["node-version"], "#{location} node-version")
      end
    end
  end
end

def check_runner(runner, matrix, location)
  if runner.is_a?(Array)
    runner.each { |label| check_runner(label, matrix, location) }
  elsif !runner.is_a?(String)
    raise ArgumentError, "#{location}: expected a runner label"
  elsif runner.include?('${{')
    match = runner.match(/\A\$\{\{\s*matrix\.([\w-]+)((?:\.[\w-]+)*)\s*\}\}\z/)
    unless match && matrix.is_a?(Hash)
      raise ArgumentError, "#{location}: runner labels must come from a static matrix"
    end

    key, fields = match.captures
    values = matrix.fetch(key, [])
    includes = matrix.fetch("include", [])
    unless values.is_a?(Array) && includes.is_a?(Array) && includes.all? { |entry| entry.is_a?(Hash) }
      raise ArgumentError, "#{location}: runner labels must come from a static matrix"
    end

    values += includes.filter_map { |entry| entry[key] }
    raise ArgumentError, "#{location}: no labels for matrix.#{key}" if values.empty?

    fields = fields.split(".").reject(&:empty?)
    values.each do |value|
      label = fields.reduce(value) { |entry, field| entry.is_a?(Hash) ? entry[field] : nil }
      if Array(label).any? { |entry| entry.to_s.include?('${{') }
        raise ArgumentError, "#{location}: use literal labels in the runner matrix"
      end
      check_runner(label, {}, location)
    end
  elsif runner.match?(/(?:\A|[-_.])latest\z/i)
    raise ArgumentError, "#{location}: use a specific runner version"
  end
end

def check_workflow(path, workflow: yaml(path), load_action: method(:load_local_action))
  workflow.fetch("jobs").each do |name, job|
    location = "#{path} (#{name})"
    if job.key?("runs-on")
      runners = job.fetch("runs-on")
      runners = runners.fetch("labels", []) if runners.is_a?(Hash)
      check_runner(runners, job.dig("strategy", "matrix"), location)
    end
    if job.key?("uses")
      reference = job.fetch("uses")
      unless reference.match?(%r{\A\./\.(?:github|gitverse)/workflows/[^/]+\.ya?ml\z})
        action!(reference, location)
      end
    end
    containers = [job["container"], *job.fetch("services", {}).values].compact
    containers.each { |container| image!(container.is_a?(Hash) ? container["image"] : container, location) }
    check_steps(job.fetch("steps", []), location, load_action)
  end
end

def check_apt_packages(packages, location)
  if packages.empty? || packages.any? { |package| !PACKAGE.match?(package) }
    raise ArgumentError, "#{location}: expected APT dependencies as package=version, got #{packages.inspect}"
  end
end

def check_apt_install(invocation, path)
  arguments = Shellwords.split(invocation)
  if arguments.any? { |argument| argument.match?(/\A--allow-unauthenticated\z|allow[-a-z:]*(?:unauthenticated|insecure|weak)=(?:yes|true|1)\z/i) }
    raise ArgumentError, "#{path}: APT must verify repository signatures"
  end
  install = arguments.index("install")
  return unless install

  arguments = arguments.drop(install + 1)
  redirect = arguments.index("<")
  if redirect
    inputs = arguments.slice!(redirect..)
    unless inputs == ["<", APT_LOCK_INPUT] && path == "ansible-setup/tests/Dockerfile"
      raise ArgumentError, "#{path}: expected the versioned APT package list"
    end
  end

  packages = []
  until arguments.empty?
    argument = arguments.shift
    if %w[-o --option].include?(argument)
      raise ArgumentError, "#{path}: missing APT option value" unless arguments.shift
    elsif !argument.start_with?("-")
      packages << argument
    end
  end
  check_apt_packages(packages, path) unless packages.empty? && redirect
end

def expand_docker_variables(value, variables)
  value.gsub(/\$\{(\w+)\}|\$(\w+)\b/) { |token| variables.fetch(Regexp.last_match(1) || Regexp.last_match(2), token) }
end

def check_docker_source(reference, stages, path)
  return if stages.include?(reference.downcase) || reference.match?(/\A\d+\z/)

  image!(reference, path)
end

def check_release_downloads(line, variables, path)
  urls = line.scan(%r{https?://[^\s"'<>]+})
  raise ArgumentError, "#{path}: expected a literal, versioned release URL" if urls.empty?

  urls.each do |url|
    resolved = expand_docker_variables(url, variables)
    version = case resolved
              when %r{\Ahttps://github\.com/[^/]+/[^/]+/releases/download/([^/]+)/[^?\#]+\z}
                Regexp.last_match(1)
              when %r{\Ahttps://galaxy\.ansible\.com/api/v3/plugin/ansible/content/published/collections/artifacts/[\w-]+-(\d+[\w.+-]*)\.tar\.gz\z}
                Regexp.last_match(1)
              end
    versioned!(version, "#{path} release archive #{url}")
  end
end

def check_pip_install(invocation, path, lock_file, workdir)
  arguments = Shellwords.split(invocation)
  install = arguments.index("install")
  return unless install

  arguments = arguments.drop(install + 1)
  unless arguments.delete("--no-deps")
    raise ArgumentError, "#{path}: pip must install only explicitly versioned packages (--no-deps)"
  end

  arguments -= %w[--no-cache-dir --disable-pip-version-check --require-hashes]
  if lock_file
    input = if arguments.size == 2 && %w[-r --requirement].include?(arguments.first)
              arguments.last
            elsif arguments.size == 1
              arguments.first[/\A--requirement=(.+)\z/, 1]
            end
    return if input && File.expand_path(input, workdir) == lock_file
  end

  if arguments.empty? || arguments.any? { |argument| !argument.match?(/\A[a-zA-Z0-9_.-]+==\d[a-zA-Z0-9.+!-]*\z/) }
    raise ArgumentError, "#{path}: expected exact pip package versions or the repository requirements lock"
  end
end

def check_docker_run(command, args, path, lock_file, workdir)
  if command.match?(/\A\s*\[\s*(?:"|\])/)
    arguments = JSON.parse(command)
    unless arguments.is_a?(Array) && arguments.all? { |argument| argument.is_a?(String) }
      raise ArgumentError, "#{path}: expected an array of Docker RUN arguments"
    end

    command = Shellwords.join(arguments)
  end

  command.scan(/\bapt-get[ \t]+([^&|;\n]+)/).flatten.each { |invocation| check_apt_install(invocation, path) }
  command.scan(/(?<![\w-])pip(?:3(?:\.\d+)?)?[ \t]+([^&|;\n]+)/).flatten.each do |invocation|
    check_pip_install(invocation, path, lock_file, workdir)
  end
  variables = args.dup
  command.scan(/(?:'[^']*'|"(?:\\.|[^"\\])*"|\\.|[^;&|'"\\\r\n])+/).each do |part|
    if (assignment = part.match(/\A\s*(\w+)="([^"]+)"\s*;?\z/))
      variables[assignment[1]] = expand_docker_variables(assignment[2], variables)
    elsif part.match?(%r{\A\s*(?:(?:exec|command)\s+)*(?:[\w./-]+/)?(?:curl|wget)\s}) ||
          part.match?(%r{https?://(?:github\.com/[^/]+/[^/]+/releases/|galaxy\.ansible\.com/.+/artifacts/)})
      check_release_downloads(part, variables, path)
    end
  end
end

def dockerfile_instructions(content, path)
  marker = nil
  script = nil
  strip_tabs = false
  content.gsub(/\\\r?\n/, " ").each_line do |line|
    if marker
      terminator = strip_tabs ? line.chomp.sub(/\A\t+/, "") : line.chomp
      if terminator == marker
        yield script if script
        marker = script = nil
      elsif script
        script << line
      end
    elsif (heredoc = line.match(/\A\s*(RUN|COPY|ADD)\s+.*?<<(-?)(['"]?)([A-Za-z_]\w*)\3(?=\s|\z)/i))
      marker = heredoc[4]
      strip_tabs = heredoc[2] == "-"
      if heredoc[1].casecmp?("RUN")
        script = line
      else
        yield line
      end
    else
      yield line
    end
  end
  raise ArgumentError, "#{path}: unterminated Dockerfile heredoc #{marker}" if marker
end

def check_dockerfile(path, content: File.read(path))
  stages = ["scratch"]
  args = {}
  lock_file = nil
  workdir = "/"
  dockerfile_instructions(content, path) do |line|
    if (match = line.match(/\A\s*#\s*syntax=(\S+)/i))
      image!(match[1], path)
    elsif (match = line.match(/\A\s*ARG\s+(\w+)=(\S+)/i))
      args[match[1]] = match[2]
      versioned!(match[2], path) if match[1].end_with?("_VERSION")
    elsif (match = line.match(/\A\s*FROM\s+(?:--\S+\s+)*(\S+)(?:\s+AS\s+(\S+))?/i))
      reference = expand_docker_variables(match[1], args)
      image!(reference, path) unless stages.include?(reference.downcase)
      stages << match[2].downcase if match[2]
      lock_file = nil
      workdir = "/"
    elsif (match = line.match(/\A\s*WORKDIR\s+(\S+)/i))
      workdir = File.expand_path(expand_docker_variables(match[1], args), workdir)
    elsif (match = line.match(/\A\s*(COPY|ADD)((?:\s+--\S+)*)(\s+.+)/i))
      from = match[2].split.find { |option| option.start_with?("--from=") }
      check_docker_source(expand_docker_variables(from.delete_prefix("--from="), args), stages, path) if from
      operands = match[3].lstrip
      transfer = operands.start_with?("[") ? JSON.parse(operands) : Shellwords.split(operands)
      if match[1].casecmp?("ADD") && line.match?(%r{https?://})
        check_release_downloads(line, args, path)
      end
      copy = PYTHON_REQUIREMENT_COPIES[path]
      if match[1].casecmp?("COPY") && !from && transfer == copy
        destination = copy.last.end_with?("/") ? File.join(copy.last, File.basename(copy.first)) : copy.last
        lock_file = File.expand_path(destination, workdir)
      elsif lock_file && transfer.last
        destination = File.expand_path(expand_docker_variables(transfer.last, args), workdir)
        lock_file = nil if destination == lock_file || lock_file.start_with?("#{destination.delete_suffix('/')}/")
      end
    elsif (match = line.match(/\A\s*RUN((?:\s+--\S+)*)(\s+.+)/im))
      match[1].split.grep(/\A--mount=/).each do |mount|
        reference = mount.split(",").map { |field| field.delete_prefix("--mount=") }.find { |field| field.start_with?("from=") }
        check_docker_source(expand_docker_variables(reference.delete_prefix("from="), args), stages, path) if reference
      end
      check_docker_run(match[2], args, path, lock_file, workdir)
    end
  end
end

def check_apt_sources(path, content: File.read(path))
  stanzas = content.each_line.reject { |line| line.lstrip.start_with?("#") }.join.split(/\r?\n[ \t]*\r?\n/)
  raise ArgumentError, "#{path}: missing APT snapshots" if stanzas.empty?

  stanzas.each do |stanza|
    fields = {}
    stanza.each_line do |line|
      key, value = line.strip.split(/:[ \t]*/, 2)
      next if key.to_s.empty?

      key = key.downcase
      raise ArgumentError, "#{path}: malformed or duplicate APT field #{key}" if !value || fields.key?(key)

      fields[key] = value
    end
    urls = fields.fetch("uris", "").split
    insecure = %w[trusted allow-insecure allow-weak allow-downgrade-to-insecure].any? do |option|
      fields.key?(option) && fields[option] != "no"
    end
    signed_snapshots = !urls.empty? && urls.all? do |url|
      APT_SNAPSHOTS.any? { |pattern, keyring| pattern.match?(url) && fields["signed-by"] == keyring }
    end
    raise ArgumentError, "#{path}: expected signed, dated official APT snapshots" unless signed_snapshots && !insecure
  end
end

def check_bundle(path, gemfile: File.read(path), lockfile: File.read("#{path}.lock"))
  declared = {}
  sources = []
  gemfile.each_line do |line|
    line = line.strip
    next if line.empty? || line.start_with?("#")

    if (match = line.match(/\Asource\s+(['"])([^'"]+)\1\z/))
      sources << match[2].delete_suffix("/")
    elsif (match = line.match(/\Agem\s+(['"])([a-zA-Z0-9_.-]+)\1\s*,\s*(['"])([^'"]+)\3\z/))
      name, version = match.values_at(2, 4)
      versioned!(version, "#{path} #{name}", pattern: GEM_VERSION)
      raise ArgumentError, "#{path}: duplicate gem #{name}" if declared.key?(name)

      declared[name] = version
    else
      raise ArgumentError, "#{path}: expected literal, exactly versioned gems from RubyGems"
    end
  end
  raise ArgumentError, "#{path}: expected RubyGems as the sole source" unless sources == [RUBYGEMS] && !declared.empty?

  blocks = lockfile.split(/\r?\n(?=[A-Z][A-Z ]+\r?\n)/)
  sections = blocks.to_h { |section| [section.lines.first.to_s.strip, section] }
  supported = ["GEM", "PLATFORMS", "DEPENDENCIES", "BUNDLED WITH", "CHECKSUMS", "RUBY VERSION"]
  unless sections.length == blocks.length && (sections.keys - supported).empty? &&
         sections.fetch("GEM", "").scan(/^  remote: (\S+)/).flatten.map { |url| url.delete_suffix("/") } == [RUBYGEMS]
    raise ArgumentError, "#{path}.lock: expected a RubyGems lockfile without Git or path sources"
  end

  versioned!(sections.fetch("BUNDLED WITH", "").lines.drop(1).join.strip, "#{path}.lock Bundler", pattern: GEM_VERSION)
  resolved = sections.fetch("GEM").scan(/^    ([a-zA-Z0-9_.-]+) \(([^)]+)\)/)
  resolved.each { |name, version| versioned!(version, "#{path}.lock #{name}", pattern: GEM_VERSION) }
  locked = sections.fetch("DEPENDENCIES", "").lines.drop(1).filter_map do |line|
    next if line.strip.empty?

    match = line.strip.match(/\A([a-zA-Z0-9_.-]+) \(= ([^)]+)\)\z/)
    raise ArgumentError, "#{path}.lock: expected exact dependency versions" unless match

    match.captures
  end
  pinned = declared.all? do |name, version|
    resolved.any? { |gem_name, release| gem_name == name && (release == version || release.start_with?("#{version}-")) }
  end
  raise ArgumentError, "#{path}.lock: declared and locked gem versions differ" unless locked.sort == declared.sort && pinned
end

def check_npm
  root = "ai-agents-test"
  lock = JSON.parse(File.read("#{root}/package-lock.json")).fetch("packages")
  manifest = JSON.parse(File.read("#{root}/package.json"))
  %w[dependencies devDependencies optionalDependencies].each do |kind|
    manifest.fetch(kind, {}).each do |name, version|
      versioned!(version, "#{root}/package.json #{name}", pattern: EXACT_VERSION)
      unless lock.fetch("node_modules/#{name}", {})["version"] == version
        raise ArgumentError, "#{root}/package-lock.json: wrong resolved version for #{name}"
      end
    end
  end
  lock.each do |name, entry|
    next if name.empty?

    versioned!(entry["version"], "#{root}/package-lock.json #{name}", pattern: EXACT_VERSION)
    url = entry["resolved"].to_s
    unless url.start_with?("https://registry.npmjs.org/") && url.end_with?("-#{entry.fetch('version')}.tgz")
      raise ArgumentError, "#{root}/package-lock.json: expected a versioned registry tarball for #{name}"
    end
  end
end

def check_build_context(context, services, path)
  unless context.is_a?(String) && !context.empty? && !context.include?("$")
    raise ArgumentError, "#{path}: expected an explicit build context"
  end

  case context
  when %r{\Adocker-image://}
    image!(context.delete_prefix("docker-image://"), path)
  when /\Aservice:(.+)\z/
    raise ArgumentError, "#{path}: unknown build context #{context}" unless services.key?(Regexp.last_match(1))
  when %r{://|\Agit@}
    url = URI.parse(context)
    tag = if url.query
            query = URI.decode_www_form(url.query).group_by(&:first)
            query["tag"].first.last if (query.keys - %w[tag subdir]).empty? && query.fetch("tag", []).size == 1 && !url.fragment
          else
            url.fragment&.split(":", 2)&.first
          end
    versioned!(tag&.delete_prefix("refs/tags/"), "#{path} remote build context")
  end
rescue URI::InvalidURIError
  raise ArgumentError, "#{path}: invalid build context #{context.inspect}"
end

def check_compose(path, compose: yaml(path))
  services = compose.fetch("services")
  services.each_value do |service|
    build = service["build"]
    if service.key?("image")
      if build
        unless service["pull_policy"] == "build"
          raise ArgumentError, "#{path}: a locally built image must declare pull_policy: build"
        end
      else
        image!(service["image"], path)
      end
    end
    if build.is_a?(Hash)
      context = build.fetch("context", ".")
      check_build_context(context, services, path)
      contexts = build.fetch("additional_contexts", {})
      if contexts.is_a?(Array)
        contexts = contexts.to_h { |entry| entry.split("=", 2) }
      end
      contexts.each_value { |context| check_build_context(context, services, path) }
      if build.key?("dockerfile_inline")
        check_dockerfile(path, content: build.fetch("dockerfile_inline"))
      elsif build.key?("dockerfile") && !context.match?(%r{://|\Agit@})
        check_dockerfile_reference(File.expand_path(context, File.dirname(path)), build.fetch("dockerfile"))
      end
    elsif build
      check_build_context(build, services, path)
    end
  end
end

def check_dependency_versions
  Dir["{.github,.gitverse}/workflows/*.{yml,yaml}"].sort.each { |path| check_workflow(path) }
  Dir["**/Dockerfile", "**/Dockerfile.*"].reject { |path| path.end_with?(".dockerignore") }.sort.each { |path| check_dockerfile(path) }
  Dir["**/compose.{yml,yaml}", "**/docker-compose.{yml,yaml}"].sort.each do |path|
    check_compose(path)
  end
  path = "ansible-setup/tests/run.sh"
  images = File.read(path)[/^\s*images=\(([^$()]+)\)\s*$/, 1]
  raise ArgumentError, "#{path}: expected an explicit list of versioned test images" unless images

  Shellwords.split(images).each { |image| image!(image, path) }
  path = "tools/pages/preview.ps1"
  image!(File.read(path)[/^\$image\s*=\s*['"]([^'"]+)['"]/, 1], path)
  %w[bookworm noble].each do |distribution|
    path = "ansible-setup/tests/apt/#{distribution}.packages"
    packages = File.readlines(path, chomp: true).reject { |line| line.empty? || line.start_with?("#") }
    check_apt_packages(packages, path)
    check_apt_sources("ansible-setup/tests/apt/#{distribution}.sources")
  end
  check_apt_sources("ai-agents-test/debian.sources")
  path = "ansible-setup/requirements.txt"
  File.foreach(path).with_index(1) do |line, number|
    entry = line.strip
    next if entry.empty? || entry.start_with?("#")
    next if entry.match?(/\A[a-zA-Z0-9_.-]+==\d[a-zA-Z0-9.+!-]*\z/)

    raise ArgumentError, "#{path}:#{number}: expected an exact package version"
  end
  check_npm
  %w[tools/pages/Gemfile tools/pages/Gemfile.github-pages].each { |bundle| check_bundle(bundle) }
end

def test_dependency_versions
  %w[node:22-bookworm ruby:3.3-bookworm ubuntu:24.04 rhysd/actionlint:1.7.12 node:latest].each { |image| image!(image, "test") }
  action!("actions/checkout@v4", "test")
  action!("actions/checkout@v6", "test")
  action!("actions/checkout@v4.0.8", "test")
  action!("docker://rhysd/actionlint:latest", "test")
  check_dockerfile("test", content: "FROM node:latest\nCOPY --chown=0:0 --from=alpine:latest /file /file")
  check_dockerfile("test", content: "RUN apt-get -o Acquire::Retries=3 install -y jq=1.6-2")
  check_dockerfile("test", content: "RUN --network=none --mount=type=bind,from=alpine:latest,target=/fixture true")
  check_dockerfile("test", content: "RUN python -m pip install --no-deps PyYAML==6.0.3")
  archive = <<~DOCKERFILE
    ARG FIXTURE_VERSION=1.2.3
    RUN set -eu; curl -fsSL "https://github.com/example/example/releases/download/v${FIXTURE_VERSION}/fixture.tar.gz"
  DOCKERFILE
  check_dockerfile("test", content: archive)
  check_dockerfile("test", content: "RUN <<SH\ncommand curl https://github.com/x/y/releases/download/v1.2.3/asset\nSH\n")
  locked_python = <<~DOCKERFILE
    COPY ansible-setup/requirements.txt /opt/ansible-requirements.txt
    RUN pip install --no-deps -r /opt/ansible-requirements.txt
  DOCKERFILE
  check_dockerfile("ai-agents-test/Dockerfile", content: locked_python)
  workflow = {
    "jobs" => {"build" => {
      "runs-on" => '${{ matrix.os }}',
      "strategy" => {"matrix" => {"os" => %w[ubuntu-24.04 windows-2025], "include" => [{"os" => "ubuntu-22.04"}]}},
      "steps" => [{"uses" => "./local-action"}]
    }}
  }
  local_action = lambda do |version|
    metadata = {"runs" => {"using" => "composite", "steps" => [{"uses" => "actions/checkout@#{version}"}]}}
    ->(_path) { metadata }
  end
  check_workflow("test", workflow: workflow, load_action: local_action.call("v4"))
  compose = ->(contexts, policy) {
    {"services" => {"benchmark" => {
      "build" => {"context" => ".", "additional_contexts" => contexts}, "image" => "benchmark:locked", "pull_policy" => policy
    }}}
  }
  check_compose("test", compose: compose.call({"base" => "docker-image://alpine:latest"}, "build"))
  check_compose("test", compose: compose.call(["base=docker-image://alpine:3.23"], "build"))
  check_apt_packages(%w[git=1:2.39.5-0+deb12u3 jq=1.6-2.1], "test")
  apt_source = <<~SOURCE
    Types: deb
    URIs: https://snapshot.debian.org/archive/debian/20261203T000000Z/
    Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
  SOURCE
  check_apt_sources("test", content: apt_source)
  gemfile = "source \"https://rubygems.org\"\ngem \"jekyll\", \"3.10.0\"\n"
  gemlock = <<~LOCK
    GEM
      remote: https://rubygems.org/
      specs:
        jekyll (3.10.0)

    PLATFORMS
      ruby

    DEPENDENCIES
      jekyll (= 3.10.0)

    BUNDLED WITH
       2.5.22
  LOCK
  check_bundle("test", gemfile: gemfile, lockfile: gemlock)
  bad_checks = [
    -> { action!("actions/checkout@main", "test") },
    -> { action!("actions/checkout@latest", "test") },
    -> { action!("actions/checkout@#{"a" * 40}", "test") },
    -> { image!("node:22-bookworm@sha256:#{"b" * 64}", "test") },
    -> { image!("node:#{"c" * 32}", "test") },
    -> { image!("node", "test") },
    -> { check_workflow("test", workflow: {"jobs" => {"build" => {"runs-on" => "ubuntu-latest"}}}) },
    -> { check_workflow("test", workflow: workflow, load_action: local_action.call("main")) },
    -> {
      yaml_text = YAML.dump(workflow).sub("ubuntu-22.04", "ubuntu-latest")
      check_workflow("test", workflow: YAML.safe_load(yaml_text), load_action: local_action.call("v4"))
    },
    -> { check_dockerfile("test", content: "FROM node:latest\nCOPY --chown=0:0 --from=alpine:main /file /file") },
    -> { check_dockerfile("test", content: "RUN --mount=type=bind,from=alpine:main,target=/fixture true") },
    -> { check_compose("test", compose: compose.call({"base" => "docker-image://alpine:main"}, "build")) },
    -> { check_compose("test", compose: compose.call(["base=docker-image://alpine"], "build")) },
    -> { check_compose("test", compose: compose.call({}, nil)) },
    -> { check_dockerfile("test", content: archive.sub('download/v${FIXTURE_VERSION}', 'latest/download')) },
    -> { check_dockerfile("test", content: "RUN <<SH\n/usr/bin/curl https://github.com/x/y/releases/latest/download/asset\nSH\n") },
    -> { check_dockerfile("test", content: "RUN true&&command curl https://github.com/x/y/releases/latest/download/asset") },
    -> { check_dockerfile("test", content: "RUN python -m pip install PyYAML") },
    -> { check_dockerfile("test", content: 'RUN ["python3", "-m", "pip", "install", "--no-deps", "PyYAML"]') },
    -> { check_dockerfile("test", content: "RUN pip install --no-deps -r unchecked.txt") },
    -> { check_dockerfile("ai-agents-test/Dockerfile", content: locked_python.sub("RUN", "COPY other.txt /opt/ansible-requirements.txt\nRUN")) },
    -> { check_dockerfile("test", content: "RUN apt-get -o Acquire::Retries=3 install -y jq") },
    -> { check_dockerfile("test", content: "RUN apt-get install --allow-unauthenticated -y jq=1.6-2") },
    -> { check_apt_packages(%w[git jq=1.6-2], "test") },
    -> { check_apt_sources("test", content: apt_source.sub(%r{https://\S+}, "https://deb.debian.org/debian")) },
    -> { check_apt_sources("test", content: apt_source + "Trusted: yes\n") },
    -> { check_bundle("test", gemfile: gemfile.sub('"3.10.0"', 'git: "https://github.com/jekyll/jekyll", branch: "main"'), lockfile: gemlock) },
    -> { check_bundle("test", gemfile: gemfile, lockfile: gemlock.sub("GEM\n", "GIT\n")) }
  ]
  bad_checks.each do |check|
    begin
      check.call
    rescue ArgumentError
      next
    end
    raise "Dependency policy accepted an invalid reference"
  end
end

begin
  test_dependency_versions
  check_dependency_versions
  puts "Verified external dependency references and versions."
rescue ArgumentError, JSON::ParserError, KeyError => error
  abort(error.message)
end
