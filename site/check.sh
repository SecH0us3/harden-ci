#!/bin/sh
# Checks the site built by site/build.sh. Run from the repository root: sh site/check.sh
set -eu

SITE='https://harden-ci.secmy.app/'

fail() { echo "check failed: $1" >&2; exit 1; }

# The HTML page links to the repository and keeps template braces from README.md
grep -qF 'href="https://github.com/SecH0us3/harden-ci"' _site/index.html || fail 'no repository link on the page'
grep -qF '{{.Digest}}' _site/index.html || fail 'braces {{.Digest}} lost'
grep -qF '${{ github.event.* }}' _site/index.html || fail 'braces ${{ github.event.* }} lost'

# The page has one title, and the table of contents lists the steps but not the title
[ "$(grep -c '<h1' _site/index.html)" = 1 ] || fail 'the page must have exactly one h1'

toc="$(sed -n '/<nav id="TOC"/,/<\/nav>/p' _site/index.html)"
echo "$toc" | grep -q 'Step 1\.' || fail 'table of contents has no steps'
if echo "$toc" | grep -q 'secure CI/CD instructions'; then fail 'table of contents repeats the document title'; fi

# The page has a description, a canonical address and a preview image for social networks
grep -q '<meta name="description" content="..*">' _site/index.html || fail 'no meta description'
grep -qF '<link rel="canonical" href="https://harden-ci.secmy.app/">' _site/index.html || fail 'no canonical link'
grep -qF '<meta property="og:image" content="https://harden-ci.secmy.app/social-preview.png">' _site/index.html || fail 'no og:image'
for f in favicon.svg favicon-32.png apple-touch-icon.png social-preview.png; do
  [ -s "_site/$f" ] || fail "missing file: $f"
done
# PNG stores width and height as two 4-byte numbers starting at byte 17
[ "$(od -An -tu1 -j16 -N8 _site/social-preview.png | tr -s ' \n' ' ' | sed 's/^ //; s/ $//')" = '0 0 4 176 0 0 2 118' ] || fail 'social-preview.png must be 1200x630'

# The Markdown copies are identical to their sources
cmp -s README.md _site/README.md || fail 'README.md copy differs'
cmp -s README.md _site/index.md || fail 'index.md differs from README.md'
cmp -s README.md _site/llms-full.txt || fail 'llms-full.txt differs from README.md'
cmp -s AGENTS.md _site/AGENTS.md || fail 'AGENTS.md copy differs'

# llms-full.txt starts with an H1 and has H2 sections
head -n 1 _site/llms-full.txt | grep -q '^# ' || fail 'llms-full.txt does not start with an H1'
grep -q '^## ' _site/llms-full.txt || fail 'llms-full.txt has no H2 sections'

# llms.txt: exactly one H1, a blockquote, a link list
[ "$(grep -c '^# ' _site/llms.txt)" = 1 ] || fail 'llms.txt must have exactly one H1'
grep -q '^> ' _site/llms.txt || fail 'llms.txt has no blockquote'
grep -q '^- \[' _site/llms.txt || fail 'llms.txt has no link list'

# Every link in llms.txt and sitemap.xml that points to this site exists in the build
for url in $(grep -ho "${SITE}[^)<\"]*" _site/llms.txt _site/sitemap.xml | sort -u); do
  path="${url#"$SITE"}"
  [ -n "$path" ] || path='index.html'
  [ -f "_site/$path" ] || fail "linked file is not in the build: $url"
done

# robots.txt: every group has a rule, and the sitemap line is absolute
grep -q "^Sitemap: ${SITE}sitemap.xml$" _site/robots.txt || fail 'robots.txt has no Sitemap line'
[ "$(grep -c '^User-agent: ' _site/robots.txt)" = "$(grep -c '^Allow: \|^Disallow: ' _site/robots.txt)" ] || fail 'robots.txt: a group has no rule'

# ai.txt agrees with robots.txt: neither file forbids anything
cmp -s site/ai.txt _site/ai.txt || fail 'ai.txt copy differs'
if grep -q '^Disallow:' _site/robots.txt _site/ai.txt; then fail 'robots.txt and ai.txt must not forbid anything: the policy is allow all'; fi

# Every file in examples/pii is published as an exact copy
for path in examples/pii/*; do
  cmp -s "$path" "_site/$path" || fail "$path is not published or its copy differs: add it to EXAMPLE_FILES in site/build.sh"
done

# In the examples every action is pinned by a full commit SHA with the version in a comment, and every image by digest
if grep -nE '^[[:space:]-]*uses: ' examples/pii/*.yml | grep -vE 'uses: [^[:space:]]+@[0-9a-f]{40} # v'; then fail 'an action in examples/pii is not pinned by a commit SHA'; fi
if grep -noE '(image|name): [^[:space:]"]+' examples/pii/*.yml | grep -E ': [a-z0-9.-]+[/:]' | grep -vE '@sha256:[0-9a-f]{64}$'; then fail 'an image in examples/pii is not pinned by digest'; fi

# Both examples pin the same veripii release
pin() { sed -n "s/^ *$1: *//p" "examples/pii/$2-pii-scan.yml"; }
VERIPII_VERSION="$(pin VERIPII_VERSION github)"
VERIPII_SHA256="$(pin VERIPII_SHA256 github)"
GIT_IMAGE="$(pin name gitlab)"
[ -n "$VERIPII_VERSION" ] && [ -n "$VERIPII_SHA256" ] && [ -n "$GIT_IMAGE" ] || fail 'a pin is missing in examples/pii'
[ "$(pin VERIPII_VERSION gitlab)" = "$VERIPII_VERSION" ] && [ "$(pin VERIPII_SHA256 gitlab)" = "$VERIPII_SHA256" ] \
  || fail 'the GitHub and GitLab examples pin different veripii releases'

# The pinned release is downloaded and checked as in the examples. Then
# - the repository and the built site hold no personal data that veripii blocks
# - a card number in a commit message and in a removed file is found, and the output holds
#   neither the number, nor the message, nor the author
# - a veripii.toml in the repository does not apply when --config names another file
# The numbers are put together at run time, so that this file holds no card number itself
docker run --rm --platform linux/amd64 -v "$PWD:/repo:ro" \
  -e VERIPII_VERSION="$VERIPII_VERSION" -e VERIPII_SHA256="$VERIPII_SHA256" \
  --entrypoint sh "$GIT_IMAGE" -euc '
  fail() { echo "check failed: $1" >&2; exit 1; }
  pkg="veripii-$VERIPII_VERSION-x86_64-unknown-linux-musl"
  cd /tmp
  wget -q "https://github.com/SecH0us3/veripii/releases/download/$VERIPII_VERSION/$pkg.tar.gz"
  echo "$VERIPII_SHA256  $pkg.tar.gz" | sha256sum -c -
  tar -xzf "$pkg.tar.gz"
  v="/tmp/$pkg/veripii"
  : > empty.toml

  "$v" --config empty.toml --quiet --no-ai scan fs /repo || fail "veripii found personal data in the repository"
  "$v" --config empty.toml --quiet --no-ai scan fs /repo/_site || fail "veripii found personal data in _site"

  git init -q t
  cd t
  git config user.name "Pii Author"
  git config user.email pii-author@example.invalid
  git commit -q --allow-empty -m base
  base="$(git rev-parse HEAD)"
  printf "card = \"4916 1948 7574 %s\"\n" 9117 > pay.txt
  git add pay.txt
  git commit -q -m "refund 4532 0151 1283 $(printf 0366) for Pii Customer"
  git rm -q pay.txt
  git commit -q -m remove
  printf "[scan]\nexclude_paths = [\"**\"]\n" > veripii.toml
  rc=0
  "$v" --config /tmp/empty.toml --quiet --no-ai scan git --base "$base" --head HEAD > /tmp/out || rc=$?
  [ "$rc" = 1 ] || fail "expected exit code 1 from veripii, got $rc"
  [ "$(grep -c "pci.pan" /tmp/out)" = 2 ] || fail "expected two card number findings"
  if grep -qE "4532 0151|1283 0366|7574 9117|Pii |pii-author|refund" /tmp/out; then
    fail "the veripii output holds a value, a commit message or an author"
  fi
' || fail 'the veripii checks failed'

echo 'all checks passed'
