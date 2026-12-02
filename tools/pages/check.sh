#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "$0")/../.." && pwd)"
cd "$root"

export BUNDLE_GEMFILE="$root/tools/pages/Gemfile"
export BUNDLE_PATH="$root/.tmp/pages/gems"
export BUNDLE_FROZEN=true
if [[ "${1:-}" == "--github-pages" ]]; then
    export BUNDLE_GEMFILE="$root/tools/pages/Gemfile.github-pages"
    export BUNDLE_PATH="$root/.tmp/pages/github-gems"
    export JEKYLL_ENV=production
fi
bundle check || bundle install --retry 2

if [[ "${1:-}" == "--serve" ]]; then
    bundle exec jekyll build --safe --source docs --destination .tmp/pages/preview/ai --baseurl /ai
    exec bundle exec ruby -run -e httpd .tmp/pages/preview -b 0.0.0.0 -p 8000
fi

mkdir -p .tmp/pages
bundle exec ruby tools/pages/check-test.rb
bundle exec ruby tools/pages/check.rb "$@"
