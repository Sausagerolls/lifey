#!/usr/bin/env python3
"""Build the offline rules database bundled with Lifey for the rules chat.

Sources:
  * Magic: The Gathering Comprehensive Rules (plain-text release from Wizards of the Coast)
  * Scryfall bulk data: "oracle_cards" (current Oracle text, i.e. all errata applied)
    and "rulings" (official Gatherer/WotC rulings plus Scryfall notes)

Usage:
  python3 Tools/build_rules_db.py                    # download everything, write Lifey/Rules/Data/rules.sqlite
  python3 Tools/build_rules_db.py --cache DIR              # keep downloads in DIR and reuse them
  python3 Tools/build_rules_db.py --rules-url URL          # pin a specific Comprehensive Rules .txt
  python3 Tools/build_rules_db.py --out path/to/db.sqlite

The script only needs the Python 3 standard library.
"""

import argparse
import gzip
import json
import os
import re
import sqlite3
import sys
import urllib.parse
import urllib.request

USER_AGENT = "LifeyRulesDBBuilder/1.0"
RULES_PAGE = "https://magic.wizards.com/en/rules"
SCRYFALL_BULK = "https://api.scryfall.com/bulk-data"

# Card layouts that are not real, playable game cards.
SKIP_LAYOUTS = {"art_series", "token", "double_faced_token", "emblem", "vanguard_token"}


# ---------------------------------------------------------------------------
# Downloading
# ---------------------------------------------------------------------------

def http_get(url):
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "*/*"})
    with urllib.request.urlopen(req, timeout=120) as resp:
        return resp.read()


def download(url, dest):
    if os.path.exists(dest) and os.path.getsize(dest) > 0:
        print("  using cached", dest)
        return dest
    print("  downloading", url)
    data = http_get(url)
    with open(dest, "wb") as f:
        f.write(data)
    return dest


def find_rules_url():
    html = http_get(RULES_PAGE).decode("utf-8", "replace")
    urls = sorted(set(re.findall(r'https://media\.wizards\.com[^"\']*?\.txt', html)))
    if not urls:
        raise SystemExit("Could not find a Comprehensive Rules .txt link on " + RULES_PAGE)
    # Newest file sorts last because the file name carries the date (YYYYMMDD).
    return urls[-1].replace(" ", "%20")


def scryfall_bulk_urls():
    req = urllib.request.Request(SCRYFALL_BULK, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        payload = json.load(resp)
    out = {}
    for item in payload["data"]:
        url = item.get("jsonl_download_uri") or item.get("download_uri")
        out[item["type"]] = (url, item.get("updated_at", ""))
    return out


def read_jsonl(path):
    opener = gzip.open if path.endswith(".gz") else open
    with opener(path, "rt", encoding="utf-8") as f:
        first = f.read(1)
        f.seek(0)
        if first == "[":  # Older Scryfall files are one big JSON array.
            for obj in json.load(f):
                yield obj
        else:
            for line in f:
                line = line.strip()
                if line:
                    yield json.loads(line)


# ---------------------------------------------------------------------------
# Comprehensive Rules parsing
# ---------------------------------------------------------------------------

SECTION_RE = re.compile(r"^(\d)\.\s+(.+)$")
CHAPTER_RE = re.compile(r"^(\d{3})\.\s+(.+)$")
RULE_RE = re.compile(r"^(\d{3}\.\d+)\.\s+(.+)$")
SUBRULE_RE = re.compile(r"^(\d{3}\.\d+[a-z])\s+(.+)$")


def parse_rules(path):
    with open(path, "r", encoding="utf-8-sig") as f:
        lines = [l.rstrip("\r\n").strip() for l in f]

    effective = ""
    for l in lines[:20]:
        m = re.search(r"effective as of (.+?)\.", l)
        if m:
            effective = m.group(1)
            break

    # The table of contents repeats the section titles; the body starts at the
    # second "1. Game Concepts", the glossary at the second "Glossary" and the
    # credits at the second "Credits".
    def nth_index(value, n):
        count = 0
        for i, l in enumerate(lines):
            if l == value:
                count += 1
                if count == n:
                    return i
        raise SystemExit("Could not find occurrence %d of %r in rules text" % (n, value))

    body_start = nth_index("1. Game Concepts", 2)
    glossary_start = nth_index("Glossary", 2)
    credits_start = nth_index("Credits", 2)

    rules = []  # dicts: number, parent, title, text, examples(list)
    sort = 0
    for l in lines[body_start:glossary_start]:
        if not l:
            continue
        m = SECTION_RE.match(l)
        if m and len(l) < 80:
            rules.append(dict(number=m.group(1), parent="", title=m.group(2), text="", examples=[]))
            continue
        m = CHAPTER_RE.match(l)
        if m:
            rules.append(dict(number=m.group(1), parent=m.group(1)[0], title=m.group(2), text="", examples=[]))
            continue
        m = RULE_RE.match(l)
        if m:
            num = m.group(1)
            text = m.group(2)
            title = ""
            # Keyword/action rules such as "702.19. Trample" are headings only.
            if len(text) < 60 and not text.endswith("."):
                title, text = text, ""
            rules.append(dict(number=num, parent=num.split(".")[0], title=title, text=text, examples=[]))
            continue
        m = SUBRULE_RE.match(l)
        if m:
            num = m.group(1)
            rules.append(dict(number=num, parent=num[:-1], title="", text=m.group(2), examples=[]))
            continue
        if l.startswith("Example:") and rules:
            rules[-1]["examples"].append(l[len("Example:"):].strip())
            continue
        if rules:  # Continuation line.
            target = rules[-1]
            if target["examples"]:
                target["examples"][-1] += "\n" + l
            else:
                target["text"] = (target["text"] + "\n" + l).strip()

    glossary = []
    block = []
    for l in lines[glossary_start + 1:credits_start] + [""]:
        if l:
            block.append(l)
        elif block:
            glossary.append((block[0], "\n".join(block[1:])))
            block = []

    return effective, rules, glossary


# ---------------------------------------------------------------------------
# Cards
# ---------------------------------------------------------------------------

def face_text(face):
    parts = [face.get("name", "")]
    if face.get("mana_cost"):
        parts[0] += "  " + face["mana_cost"]
    if face.get("type_line"):
        parts.append(face["type_line"])
    if face.get("oracle_text"):
        parts.append(face["oracle_text"])
    stats = []
    if face.get("power") is not None:
        stats.append("%s/%s" % (face.get("power"), face.get("toughness")))
    if face.get("loyalty") is not None:
        stats.append("Loyalty " + face["loyalty"])
    if face.get("defense") is not None:
        stats.append("Defense " + face["defense"])
    if stats:
        parts.append(", ".join(stats))
    return "\n".join(parts)


def card_full_text(card):
    faces = card.get("card_faces")
    if faces and not card.get("oracle_text"):
        return "\n//\n".join(face_text(f) for f in faces)
    if faces:  # e.g. adventure/split cards with combined oracle text on the card
        return "\n//\n".join(face_text(f) for f in faces)
    return face_text(card)


# ---------------------------------------------------------------------------
# Database
# ---------------------------------------------------------------------------

SCHEMA = """
PRAGMA journal_mode = OFF;
PRAGMA synchronous = OFF;

CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);

CREATE TABLE rules (
    id       INTEGER PRIMARY KEY,
    number   TEXT NOT NULL UNIQUE,
    parent   TEXT NOT NULL,
    title    TEXT NOT NULL,
    body     TEXT NOT NULL,
    examples TEXT NOT NULL
);
CREATE INDEX rules_parent ON rules(parent, id);
CREATE VIRTUAL TABLE rules_fts USING fts5(
    number UNINDEXED, title, body, examples,
    content='rules', content_rowid='id', tokenize='porter unicode61 remove_diacritics 2'
);

CREATE TABLE glossary (
    id         INTEGER PRIMARY KEY,
    term       TEXT NOT NULL,
    definition TEXT NOT NULL
);
CREATE VIRTUAL TABLE glossary_fts USING fts5(
    term, definition,
    content='glossary', content_rowid='id', tokenize='porter unicode61 remove_diacritics 2'
);

CREATE TABLE cards (
    id          INTEGER PRIMARY KEY,
    oracle_id   TEXT NOT NULL UNIQUE,
    name        TEXT NOT NULL,
    mana_cost   TEXT NOT NULL,
    type_line   TEXT NOT NULL,
    full_text   TEXT NOT NULL,
    keywords    TEXT NOT NULL,
    legalities  TEXT NOT NULL,
    released_at TEXT NOT NULL,
    is_funny    INTEGER NOT NULL,
    is_digital  INTEGER NOT NULL
);
CREATE VIRTUAL TABLE cards_fts USING fts5(
    name, full_text,
    content='cards', content_rowid='id', tokenize='porter unicode61 remove_diacritics 2'
);

-- Every name a card can be referred to by: full name and each face name, lowercased.
CREATE TABLE card_names (
    name    TEXT NOT NULL,
    card_id INTEGER NOT NULL REFERENCES cards(id)
);
CREATE INDEX card_names_name ON card_names(name);

CREATE TABLE rulings (
    id           INTEGER PRIMARY KEY,
    oracle_id    TEXT NOT NULL,
    published_at TEXT NOT NULL,
    source       TEXT NOT NULL,
    comment      TEXT NOT NULL
);
CREATE INDEX rulings_oracle ON rulings(oracle_id, published_at);
"""


def build(out_path, rules_path, oracle_path, rulings_path, meta):
    tmp = out_path + ".tmp"
    if os.path.exists(tmp):
        os.remove(tmp)
    db = sqlite3.connect(tmp)
    db.executescript(SCHEMA)

    print("Parsing Comprehensive Rules")
    effective, rules, glossary = parse_rules(rules_path)
    meta["rules_effective"] = effective
    db.executemany(
        "INSERT INTO rules(number, parent, title, body, examples) VALUES (?,?,?,?,?)",
        [(r["number"], r["parent"], r["title"], r["text"], "\n\n".join(r["examples"])) for r in rules],
    )
    db.executemany("INSERT INTO glossary(term, definition) VALUES (?,?)", glossary)
    print("  %d rules, %d glossary entries (effective %s)" % (len(rules), len(glossary), effective))

    print("Loading cards")
    count = 0
    seen = set()
    for card in read_jsonl(oracle_path):
        oid = card.get("oracle_id") or (card.get("card_faces") or [{}])[0].get("oracle_id")
        if not oid or oid in seen or card.get("layout") in SKIP_LAYOUTS:
            continue
        if card.get("set_type") in ("token", "memorabilia") and card.get("layout") != "normal":
            continue
        seen.add(oid)
        faces = card.get("card_faces") or []
        cur = db.execute(
            "INSERT INTO cards(oracle_id, name, mana_cost, type_line, full_text, keywords, legalities,"
            " released_at, is_funny, is_digital) VALUES (?,?,?,?,?,?,?,?,?,?)",
            (
                oid,
                card["name"],
                card.get("mana_cost") or " // ".join(f.get("mana_cost", "") for f in faces),
                card.get("type_line", ""),
                card_full_text(card),
                ", ".join(card.get("keywords", [])),
                json.dumps({k: v for k, v in card.get("legalities", {}).items() if v != "not_legal"}),
                card.get("released_at", ""),
                1 if card.get("set_type") == "funny" else 0,
                1 if card.get("digital") else 0,
            ),
        )
        cid = cur.lastrowid
        names = {card["name"].lower()}
        for f in faces:
            if f.get("name"):
                names.add(f["name"].lower())
        db.executemany("INSERT INTO card_names(name, card_id) VALUES (?,?)", [(n, cid) for n in names])
        count += 1
    print("  %d cards" % count)

    print("Loading rulings")
    n = 0
    batch = []
    for r in read_jsonl(rulings_path):
        if r.get("oracle_id") in seen and r.get("comment"):
            batch.append((r["oracle_id"], r.get("published_at", ""), r.get("source", ""), r["comment"]))
            n += 1
    db.executemany("INSERT INTO rulings(oracle_id, published_at, source, comment) VALUES (?,?,?,?)", batch)
    print("  %d rulings" % n)

    print("Indexing")
    for t in ("rules_fts", "glossary_fts", "cards_fts"):
        db.execute("INSERT INTO %s(%s) VALUES('rebuild')" % (t, t))
        db.execute("INSERT INTO %s(%s) VALUES('optimize')" % (t, t))
    db.executemany("INSERT INTO meta(key, value) VALUES (?,?)", sorted(meta.items()))
    db.commit()
    db.execute("VACUUM")
    db.close()
    os.replace(tmp, out_path)
    print("Wrote %s (%.1f MB)" % (out_path, os.path.getsize(out_path) / 1e6))


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cache", default=os.path.join(here, ".cache"), help="download directory")
    ap.add_argument("--out", default=os.path.join(here, "..", "Lifey", "Rules", "Data", "rules.sqlite"))
    ap.add_argument("--rules-url", help="Comprehensive Rules .txt URL (default: newest on the rules page)")
    args = ap.parse_args()

    os.makedirs(args.cache, exist_ok=True)
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)

    rules_url = args.rules_url or find_rules_url()
    rules_name = os.path.basename(urllib.parse.unquote(urllib.parse.urlparse(rules_url).path))
    rules_path = download(rules_url, os.path.join(args.cache, rules_name.replace(" ", "_")))

    bulk = scryfall_bulk_urls()
    oracle_url, oracle_date = bulk["oracle_cards"]
    rulings_url, rulings_date = bulk["rulings"]
    oracle_path = download(oracle_url, os.path.join(args.cache, os.path.basename(oracle_url)))
    rulings_path = download(rulings_url, os.path.join(args.cache, os.path.basename(rulings_url)))

    meta = {
        "rules_source": rules_name,
        "cards_updated": oracle_date[:10],
        "rulings_updated": rulings_date[:10],
    }
    build(os.path.abspath(args.out), rules_path, oracle_path, rulings_path, meta)


if __name__ == "__main__":
    sys.exit(main())
