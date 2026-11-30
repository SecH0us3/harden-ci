#!/usr/bin/env python3
"""harden-ci example: Tier 2 PII scan with Presidio. Optional. Source: https://harden-ci.secmy.app/

Betterleaks (Tier 1, betterleaks-pii-block.toml) finds IDs by regex, keywords and checksums.
It cannot find a name in free text, and it needs a keyword on the same line for short
numeric IDs. This script covers both cases for the lines that a pull request adds:

- names (PERSON) found by the spaCy NER model, reported as warnings
- national IDs and payment data without a keyword, accepted only when the checksum is
  valid. Card numbers (Luhn), IBANs (ISO 7064 mod 97), Spanish NIF and NIE, Italian
  codice fiscale, Swedish personnummer, German pension insurance number and French NIR
  fail the job
- Dutch BSN, German tax ID and Polish PESEL are only warnings. They are 9 or 11 plain
  digits, and about one random number in ten passes their checksum. Presidio gives a
  match with a valid checksum the score 1.0 even with no keyword next to it, so record
  IDs in data files and code would fail the job. Betterleaks blocks them with a keyword

What it reads
- the lines added between --base and --head (git diff base...head: only the changes of the
  branch since its merge base), or whole files given with --files
- data and config files (.csv .tsv .json .jsonl .ndjson .xml .sql .log .txt .yml .yaml
  .toml .ini .cfg .conf .properties .env .md .html): the whole line
- other text files: only string literals in quotes, so that code identifiers are not
  taken for names
- it skips authorship and license files, where names and emails are expected, and lines
  with the `betterleaks:allow` marker

Rules it keeps
- it never prints a found value: only the file, the line, the entity type and the score
- it runs offline. The spaCy model is installed from presidio-requirements.txt with
  hashes, and nothing is downloaded at run time
- run it with `python -I` (isolated mode), as any script that reads repository content

Usage
  python -I presidio_pii_scan.py --base "$BASE_SHA" --head HEAD
  python -I presidio_pii_scan.py --files tests/fixtures/customers.csv
  Options: --threshold (default 0.75), --min-name-words (default 2), --fail-on-warn

Exit codes: 0 - no blocking findings, 1 - blocking findings (or warnings with
--fail-on-warn), 2 - usage or git error

Presidio: https://github.com/data-privacy-stack/presidio (moved from microsoft/presidio)
Checked with presidio-analyzer 2.2.366 and en_core_web_md 3.8.0
"""

import argparse
import codecs
import os
import re
import subprocess
import sys

from presidio_analyzer import AnalyzerEngine, BatchAnalyzerEngine, Pattern, PatternRecognizer, RecognizerRegistry
from presidio_analyzer.nlp_engine import NlpEngineProvider
from presidio_analyzer.predefined_recognizers import (
    CreditCardRecognizer,
    DeSocialSecurityRecognizer,
    DeTaxIdRecognizer,
    EmailRecognizer,
    EsNieRecognizer,
    EsNifRecognizer,
    IbanRecognizer,
    ItFiscalCodeRecognizer,
    PhoneRecognizer,
    PlPeselRecognizer,
    SePersonnummerRecognizer,
    SpacyRecognizer,
    UkNinoRecognizer,
    UsItinRecognizer,
    UsSsnRecognizer,
)

LANGUAGE = "en"
SPACY_MODEL = os.environ.get("PRESIDIO_SPACY_MODEL", "en_core_web_md")

# A finding of these types fails the job. Their recognizers validate a checksum, and
# Presidio gives a validated match the score 1.0
BLOCK_ENTITIES = {
    "CREDIT_CARD", "IBAN_CODE", "ES_NIF", "ES_NIE", "IT_FISCAL_CODE",
    "SE_PERSONNUMMER", "DE_SOCIAL_SECURITY", "FR_NIR",
}
# These are reported as warnings: there is no checksum, the model can be wrong, or the ID
# is plain digits that a random number passes about once in ten (NL_BSN, DE_TAX_ID, PL_PESEL)
WARN_ENTITIES = {
    "PERSON", "EMAIL_ADDRESS", "PHONE_NUMBER", "US_SSN", "US_ITIN", "UK_NINO",
    "NL_BSN", "DE_TAX_ID", "PL_PESEL",
}

DATA_FILE = re.compile(
    r"(?i)\.(?:csv|tsv|json|jsonl|ndjson|xml|sql|log|txt|ya?ml|toml|ini|cfg|conf|properties|md|markdown|html?)$"
    r"|(?:^|/)\.env(?:\.[\w.-]+)?$"
)
SKIP_FILE = re.compile(
    r"(?i)(?:^|/)(?:LICEN[CS]E|COPYING|NOTICE|AUTHORS|CONTRIBUTORS|MAINTAINERS|CODEOWNERS|"
    r"\.mailmap|package\.json|pyproject\.toml)(?:\.[a-z]+)?$"
    # The Betterleaks configs in their folder: their rule tests hold synthetic values
    r"|(?:^|/)(?:ci|examples)/pii/betterleaks-pii-(?:block|warn)\.toml$"
    # Styles, images and lock files: their strings are font names, colors and hashes
    r"|\.(?:css|scss|sass|less|svg|lock|min\.js|map)$"
)
STRING_LITERAL = re.compile(r"\"((?:[^\"\\\n]|\\.){3,})\"|'((?:[^'\\\n]|\\.){3,})'")
HUNK = re.compile(r"^@@ -\d+(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
# The same line marker as in Betterleaks. The reviewer checks the reason next to it
ALLOW_MARKER = "betterleaks:allow"
# Role addresses and reserved test domains (RFC 2606, RFC 6761), as in betterleaks-pii-warn.toml
SKIP_EMAIL = re.compile(
    r"(?i)^(?:no-?reply|do-?not-?reply|support|admin|administrator|security|info|hello|contact|privacy|"
    r"abuse|postmaster|webmaster|hostmaster|root|git|sales|help|team|test|user|example|foo|bar)@"
    r"|(?:@|\.)(?:example\.(?:com|org|net)|example|test|invalid|localhost|local)$|noreply\.github\.com$"
)

# Values published for testing. Keep the list the same as in betterleaks-pii-block.toml
TEST_VALUES = {
    "4242424242424242", "4000056655665556", "4111111111111111", "4012888888881881",
    "4000000000000002", "4000000000009995", "4000000000000069", "4000002500003155",
    "5555555555554444", "2223003122003222", "5200828282828210", "5105105105105100",
    "378282246310005", "371449635398431", "6011111111111117", "6011000990139424",
    "3056930009020004", "36227206271667", "3566002020360505", "6200000000000005",
    "DE89370400440532013000", "GB82WEST12345698765432", "GB29NWBK60161331926819",
    "FR1420041010050500013M02606", "NL91ABNA0417164300", "ES9121000418450200051332",
    "IT60X0542811101000000123456", "BE68539007547034", "CH9300762011623852957",
    "AT611904300234573201", "PL61109010140000071219812874", "SE4550000000058398257466",
    "NO9386011117947", "DK5000400440116243", "FI2112345600000785",
    "078051120", "219099999", "123456789", "AB123456C", "12345678Z", "X1234567L",
    "RSSMRA85T10A562S", "44051401359", "111222333", "123456782", "1212121212",
    "121212121212",
}
PLACEHOLDER_NAMES = {
    "john doe", "jane doe", "john smith", "jane smith", "max mustermann", "erika mustermann",
    "mario rossi", "jan kowalski", "jean dupont", "juan perez", "ivan ivanov",
}


class FrNirRecognizer(PatternRecognizer):
    """French social security number (NIR). The key is 97 - (first 13 digits mod 97)"""

    def __init__(self):
        super().__init__(
            supported_entity="FR_NIR",
            supported_language=LANGUAGE,
            patterns=[Pattern("FR NIR", r"\b[12] ?\d{2} ?(?:0[1-9]|1[0-2]|[2-9]\d) ?(?:\d{2}|2[AB]) ?\d{3} ?\d{3} ?\d{2}\b", 0.3)],
            context=["nir", "insee", "securite sociale", "sécurité sociale", "secu"],
        )

    def validate_result(self, pattern_text):
        v = pattern_text.replace(" ", "").upper()
        dept = {"2A": "19", "2B": "18"}.get(v[5:7], v[5:7])
        return 97 - int(v[0:5] + dept + v[7:13]) % 97 == int(v[13:15])


class NlBsnRecognizer(PatternRecognizer):
    """Dutch citizen service number (BSN), checked with the 11-proof"""

    def __init__(self):
        super().__init__(
            supported_entity="NL_BSN",
            supported_language=LANGUAGE,
            patterns=[Pattern("NL BSN", r"\b\d{9}\b|\b\d{4}\.\d{2}\.\d{3}\b", 0.05)],
            context=["bsn", "burgerservicenummer", "sofinummer"],
        )

    def validate_result(self, pattern_text):
        v = pattern_text.replace(".", "")
        if int(v) == 0:
            return False
        total = sum(int(c) * w for c, w in zip(v[:8], range(9, 1, -1))) - int(v[8])
        return total % 11 == 0


def build_analyzer():
    provider = NlpEngineProvider(nlp_configuration={
        "nlp_engine_name": "spacy",
        "models": [{"lang_code": LANGUAGE, "model_name": SPACY_MODEL}],
    })
    nlp_engine = provider.create_engine()
    registry = RecognizerRegistry(supported_languages=[LANGUAGE])
    # Country recognizers are written for their own languages. Repository text is
    # mostly English, so all of them run with the English pipeline here
    for recognizer in (
        SpacyRecognizer(supported_language=LANGUAGE, supported_entities=["PERSON"]),
        CreditCardRecognizer(supported_language=LANGUAGE),
        IbanRecognizer(supported_language=LANGUAGE),
        EmailRecognizer(supported_language=LANGUAGE),
        PhoneRecognizer(supported_language=LANGUAGE),
        UsSsnRecognizer(supported_language=LANGUAGE),
        UsItinRecognizer(supported_language=LANGUAGE),
        UkNinoRecognizer(supported_language=LANGUAGE),
        EsNifRecognizer(supported_language=LANGUAGE),
        EsNieRecognizer(supported_language=LANGUAGE),
        ItFiscalCodeRecognizer(supported_language=LANGUAGE),
        PlPeselRecognizer(supported_language=LANGUAGE),
        SePersonnummerRecognizer(supported_language=LANGUAGE),
        DeTaxIdRecognizer(supported_language=LANGUAGE),
        DeSocialSecurityRecognizer(supported_language=LANGUAGE),
        FrNirRecognizer(),
        NlBsnRecognizer(),
    ):
        registry.add_recognizer(recognizer)
    return AnalyzerEngine(registry=registry, nlp_engine=nlp_engine, supported_languages=[LANGUAGE])


def git(*args):
    result = subprocess.run(["git", *args], capture_output=True, text=True, encoding="utf-8", errors="replace")
    if result.returncode != 0:
        print(f"git {' '.join(args)} failed: {result.stderr.strip()}", file=sys.stderr)
        sys.exit(2)
    return result.stdout


def diff_path(text):
    """The path from a `+++ ` line. Git puts a path with special characters in quotes, with C escapes"""
    if text == "/dev/null":
        return None
    if text.startswith('"') and text.endswith('"'):
        text = codecs.escape_decode(text[1:-1].encode("utf-8"))[0].decode("utf-8", errors="replace")
    return text[2:] if text.startswith("b/") else None


def added_lines(base, head):
    """Yield (path, line number, text) for every line added between base and head"""
    diff = git(
        "-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-textconv", "--no-color",
        "--unified=0", "--diff-filter=AMR", "--src-prefix=a/", "--dst-prefix=b/", f"{base}...{head}",
    )
    # Inside a hunk the lines are counted by its @@ header, so an added line that starts
    # with "++ " or "@@" is not taken for a header
    path, line, old_left, new_left = None, 0, 0, 0
    for raw in diff.split("\n"):
        if old_left > 0 or new_left > 0:
            if raw.startswith("+"):
                if path:
                    yield path, line, raw[1:]
                line += 1
                new_left -= 1
            elif raw.startswith("-"):
                old_left -= 1
            elif raw.startswith(" "):
                line += 1
                old_left -= 1
                new_left -= 1
            # "\ No newline at end of file" is not counted
            continue
        if raw.startswith("diff --git "):
            path = None
        elif raw.startswith("+++ "):
            path = diff_path(raw[4:])
        elif raw.startswith("@@"):
            match = HUNK.match(raw)
            if match:
                old_left = int(match.group(1) or 1)
                line = int(match.group(2))
                new_left = int(match.group(3) or 1)


def file_lines(paths):
    for path in paths:
        with open(path, encoding="utf-8", errors="replace") as handle:
            for number, text in enumerate(handle, start=1):
                yield path, number, text.rstrip("\n")


def texts_to_check(lines):
    """Pick what to analyze: whole lines of data files, string literals of other files"""
    for path, number, text in lines:
        if SKIP_FILE.search(path) or not text.strip() or ALLOW_MARKER in text:
            continue
        if DATA_FILE.search(path):
            yield path, number, text
        else:
            for match in STRING_LITERAL.finditer(text):
                yield path, number, match.group(1) or match.group(2)


def is_test_value(entity, value):
    normalized = re.sub(r"[\s.-]", "", value).upper()
    if normalized in TEST_VALUES:
        return True
    if entity == "PERSON":
        return value.strip().lower() in PLACEHOLDER_NAMES
    if entity == "EMAIL_ADDRESS":
        return bool(SKIP_EMAIL.search(value.strip()))
    return False


def escape_property(value):
    """Escaping for a property of a GitHub workflow command, such as file="""
    return (value.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
            .replace(":", "%3A").replace(",", "%2C"))


def report(level, path, line, entity, score, length):
    message = f"{entity} (score {score:.2f}, value redacted, {length} characters)"
    if os.environ.get("GITHUB_ACTIONS") == "true":
        kind = "error" if level == "BLOCK" else "warning"
        print(f"::{kind} file={escape_property(path)},line={line},title=Possible personal data::{message}")
    else:
        print(f"{level} {path}:{line} {message}")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--base", help="commit to compare with, for example the PR base SHA")
    source.add_argument("--files", nargs="+", help="scan whole files instead of a diff")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--threshold", type=float, default=0.75, help="minimum score for a warning")
    parser.add_argument("--min-name-words", type=int, default=2, help="ignore PERSON results shorter than this")
    parser.add_argument("--fail-on-warn", action="store_true", help="fail on warnings too")
    args = parser.parse_args()

    lines = added_lines(args.base, args.head) if args.base else file_lines(args.files)
    items = list(texts_to_check(lines))
    if not items:
        print("presidio: nothing to analyze")
        return 0

    batch = BatchAnalyzerEngine(analyzer_engine=build_analyzer())
    entities = sorted(BLOCK_ENTITIES | WARN_ENTITIES)
    results = batch.analyze_iterator(
        [text for _, _, text in items], language=LANGUAGE, entities=entities, batch_size=64,
    )

    blocking = warnings = 0
    for (path, number, text), found in zip(items, results):
        for result in found:
            value = text[result.start:result.end]
            if is_test_value(result.entity_type, value):
                continue
            if result.entity_type in BLOCK_ENTITIES and result.score >= 0.99:
                blocking += 1
                report("BLOCK", path, number, result.entity_type, result.score, len(value))
            elif result.score >= args.threshold:
                if result.entity_type == "PERSON" and len(value.split()) < args.min_name_words:
                    continue
                warnings += 1
                report("WARN", path, number, result.entity_type, result.score, len(value))

    print(f"presidio: {len(items)} texts analyzed, {blocking} blocking findings, {warnings} warnings")
    return 1 if blocking or (warnings and args.fail_on_warn) else 0


if __name__ == "__main__":
    sys.exit(main())
