# harden-ci example: keep only the safe fields of a Betterleaks JSONL report
# Source: https://harden-ci.secmy.app/ (step 8, "Personal data (PII) and payment data")
#
# Why
#   --redact replaces the found value, but the rest of a finding still holds personal data:
#   - attributes."git.message" is the full commit message of every finding in a commit,
#     not redacted unless the finding is in the message itself
#   - the author and committer names and emails
#   - match.fingerprint is an unsalted SHA-256 of the value. A card number has a known
#     prefix and a Luhn digit, so its hash can be reversed by brute force
#   This filter is a list of allowed fields: a field that a new Betterleaks version adds
#   does not get into the log
#
# What it prints
#   - one line per finding: rule_id, confidence, resource, git.sha, path, start_line, end_line
#   - for the summary line: state, betterleaks_version, num_findings
#   - a note for a line of an unknown type, never the line itself
#
# Usage. The exit code of Betterleaks must survive the pipe: use `set -o pipefail`, or
# write the report to a file first
#   betterleaks git . --config ci/pii/betterleaks-pii-block.toml --redact --jsonl --output - \
#     | awk -f ci/pii/pii-report-filter.awk
#
# Works with POSIX awk, gawk, mawk and busybox awk. A JSON string cannot hold a raw quote,
# so a pattern such as "path":"..." cannot match text inside another string

# A regex literal passed to a function is evaluated as `$0 ~ /re/`, so every match() is
# written out in place
function add(text) {
  out = out (out == "" ? "" : ",") text
}

/"finding":\{/ {
  out = ""
  if (match($0, /"rule_id":"[^"\\]*"/)) add(substr($0, RSTART, RLENGTH))
  if (match($0, /"confidence":"[^"\\]*"/)) add(substr($0, RSTART, RLENGTH))
  if (match($0, /"resource":"[^"\\]*"/)) add(substr($0, RSTART, RLENGTH))
  if (match($0, /"git\.sha":"[0-9a-f]*"/)) add(substr($0, RSTART, RLENGTH))
  if (match($0, /"path":"([^"\\]|\\.)*"/)) add(substr($0, RSTART, RLENGTH))
  if (match($0, /"start_line":[0-9]+/)) add(substr($0, RSTART, RLENGTH))
  if (match($0, /"end_line":[0-9]+/)) add(substr($0, RSTART, RLENGTH))
  print "{" out "}"
  next
}

/"scan":\{/ {
  out = ""
  if (match($0, /"state":"[^"\\]*"/)) add(substr($0, RSTART, RLENGTH))
  if (match($0, /"betterleaks_version":"[^"\\]*"/)) add(substr($0, RSTART, RLENGTH))
  if (match($0, /"num_findings":[0-9]+/)) add(substr($0, RSTART, RLENGTH))
  print "{" out "}"
  next
}

NF > 0 {
  print "{\"note\":\"a report line of an unknown type was removed\"}"
}
