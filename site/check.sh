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
if grep -noE '(image|name|BETTERLEAKS_IMAGE): [^[:space:]"]+' examples/pii/*.yml | grep -E ': [a-z0-9.-]+[/:]' | grep -vE '@sha256:[0-9a-f]{64}$'; then fail 'an image in examples/pii is not pinned by digest'; fi

# The example configs compile and their rule tests pass, with the Betterleaks image that the examples pin
BETTERLEAKS_IMAGE="$(sed -n 's/^  BETTERLEAKS_IMAGE: //p' examples/pii/github-pii-scan.yml)"
[ -n "$BETTERLEAKS_IMAGE" ] || fail 'no BETTERLEAKS_IMAGE in examples/pii/github-pii-scan.yml'
grep -qF "name: $BETTERLEAKS_IMAGE" examples/pii/gitlab-pii-scan.yml || fail 'the GitHub and GitLab examples pin different Betterleaks images'
docker run --rm --network none -v "$PWD:/repo:ro" "$BETTERLEAKS_IMAGE" \
  config check /repo/examples/pii || fail 'betterleaks config check failed for examples/pii'

# The repository and the built site hold no personal data by the block profile. The examples use synthetic values only
# The report goes through the filter, as in the CI examples, so that a finding does not put
# personal data into the log of this check
SELF_SCAN="$(mktemp)"
set +e
docker run --rm --network none -v "$PWD:/repo:ro" "$BETTERLEAKS_IMAGE" \
  fs /repo --config /repo/examples/pii/betterleaks-pii-block.toml --redact --jsonl --output - --no-banner \
  > "$SELF_SCAN"
rc=$?
set -e
awk -f examples/pii/pii-report-filter.awk "$SELF_SCAN"
rm -f "$SELF_SCAN"
[ "$rc" = 0 ] || fail 'the PII block profile found something in the repository or in _site'

# The list of database file extensions is the same in the rule, in both prefilters and in both history audits
DB_EXTENSIONS='sqlite3?|db3?|s3db|sl3|dump|dmp|bak|backup|pgdump|mdb|accdb|mdf|ldf|ibd|realm'
[ "$(grep -cF "$DB_EXTENSIONS" examples/pii/betterleaks-pii-block.toml)" = 2 ] || fail 'pii-database-file and the prefilter of the block profile list different database file extensions'
for path in examples/pii/betterleaks-pii-warn.toml examples/pii/github-pii-scan.yml examples/pii/gitlab-pii-scan.yml; do
  grep -qF "$DB_EXTENSIONS" "$path" || fail "$path lists other database file extensions than pii-database-file"
done

# The report filter removes the commit message, the author and the hash of the value. A temporary
# repository gets a commit with a card number in its message and another one in a file. The numbers
# are put together at run time, so that this file holds no card number itself
PII_TEST="$(mktemp -d)"
git init -q "$PII_TEST/repo"
printf 'card = "4916 1948 7574 %s"\n' 9117 > "$PII_TEST/repo/pay.txt"
git -C "$PII_TEST/repo" add pay.txt
git -C "$PII_TEST/repo" -c user.name='Pii Author' -c user.email=pii-author@example.invalid -c commit.gpgsign=false \
  commit -q -m "refund 4532 0151 1283 $(printf 0366) for Pii Customer"
set +e
docker run --rm --network none -v "$PII_TEST/repo:/t:ro" -v "$PWD/examples/pii:/cfg:ro" "$BETTERLEAKS_IMAGE" \
  git /t --config /cfg/betterleaks-pii-block.toml --include=commit-messages --redact --jsonl --output - --no-banner \
  2>/dev/null > "$PII_TEST/raw.jsonl"
rc=$?
set -e
[ "$rc" = 1 ] || fail "the report filter test expected exit code 1 from Betterleaks, got $rc"
awk -f examples/pii/pii-report-filter.awk "$PII_TEST/raw.jsonl" > "$PII_TEST/filtered.jsonl"
[ "$(grep -c '"rule_id":"pci-card-number"' "$PII_TEST/filtered.jsonl")" = 2 ] || fail 'the report filter test expected two card number findings'
grep -q '"path":"pay.txt"' "$PII_TEST/filtered.jsonl" || fail 'the report filter dropped the path of a finding'
if grep -qE '4532 0151|1283 0366|7574 9117|Pii |pii-author|author|fingerprint|git\.message' "$PII_TEST/filtered.jsonl"; then
  fail 'the report filter lets a commit message, an author or a hash through'
fi
rm -rf "$PII_TEST"

echo 'all checks passed'
