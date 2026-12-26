#!/usr/bin/env python3
"""compare.py [forms] [seed]: sends many forms, right ones, spoiled ones and random ones, through the reader of Runik and
through those of Go, Node and Python, and shows each one that Runik takes and another reader sees something else in. Such a form
would be a way around a filter. It needs Go and Node, and is not a part of ./check:

    python3 -I tools/fuzz/form/compare/compare.py 200000

What is known to differ stands in `difference` and `known`. The exit code is 1 when something else does."""
import collections, email.parser, os, random, re, struct, subprocess, sys, urllib.parse

COUNT = int(sys.argv[1]) if len(sys.argv) > 1 else 200_000
SEED = int(sys.argv[2]) if len(sys.argv) > 2 else 1
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", "..", ".."))
WORK = os.path.join(ROOT, "build", "fuzz")
chance = random.Random(SEED)

# Forms to begin with: the content type, and the body.
def load(folder):
    for name in sorted(os.listdir(folder)):
        with open(os.path.join(folder, name), "rb") as file:
            yield tuple(file.read().split(b"\n", 1))

SEEDS = list(load(os.path.join(ROOT, "runik", "forms"))) + list(load(os.path.join(ROOT, "tools", "fuzz", "corpus", "form")))
WORDS = [
    b"\r\n", b"\n", b"\r", b"\r\n\r\n", b"--", b"-", b" ", b"\t", b";", b"; ", b'"', b"\\", b'\\"', b"'", b"=", b":", b": ", b"%", b"%22",
    b"%0D%0A", b"%0a", b"%25", b"%5C", b"&", b"+", b"\0", b"\x0b", b"\x0c", b"\x1c", b"\x7f", b"\x85", b"\xff", "ก".encode(), "\u0085".encode(),
    "\u2028".encode(), "\ufeff".encode(), b"a", b"b", b"1", b"name=", b'name="a"', b'; name="c"', b'; filename="d"', b"; filename=e", b"; filename*=UTF-8''f",
    b"; filename*0=g", b"; name*=UTF-8''h", b"Content-Disposition: form-data", b"content-disposition: form-data; name=\"i\"",
    b"Content-Type: text/plain", b"Content-Type: multipart/mixed; boundary=c", b"Content-Type: message/rfc822", b"text/plain; charset=utf-16",
    b"Content-Transfer-Encoding: ", b"base64", b"quoted-printable", b"binary", b"8bit", b"Content-Length: 1", b"X-Other: 1", b"form-data", b"attachment",
    b"=?utf-8?Q?a?=", b"boundary=", b"boundary=b", b"; boundary=c", b"; boundary*=c", b"; charset=utf-8", b"multipart/form-data", b"--b", b"--b--", b"--b\r\n",
    b"\r\n--b--\r\n", b"\r\n--b\r\nContent-Disposition: form-data; name=\"j\"\r\n\r\n2",
]

URLENCODED = b"application/x-www-form-urlencoded" # every other type is read as multipart
TYPES = [b"image/png", b"text/plain; charset=utf-16", b"message/rfc822", b"Message/Partial", b"multipart/related", b"Multipart/Mixed; boundary=c", b"application/json"]

def spoiled(kind, body):
    """One to three changes, mostly in the body. A boundary of the body can come again anywhere."""
    mark = body.split(b"\r\n", 1)[0][:80]
    own = [mark, b"\r\n" + mark, b"\n" + mark, mark + b"--", b"\r\n" + mark + b"\r\n", mark + b" ", mark.lower(), mark[:-1]]
    for _ in range(chance.choice((1, 1, 2, 3))):
        text = kind if chance.random() < 0.12 and kind != URLENCODED else body
        at = chance.randrange(len(text) + 1)
        if chance.random() < 0.5: # near something that counts
            places = [found.start() for found in re.finditer(rb'\r\n|--|"|; |: |=|&|%', text)]
            at = chance.choice(places) + chance.randrange(3) if places else at
        word = chance.choice(own) if chance.random() < 0.2 else chance.choice(WORDS)
        change = chance.randrange(6)
        if change < 2: new = text[:at] + word + text[at:]
        elif change == 2: new = text[:at] + word + text[at + len(word):]
        elif change == 3: new = text[:at] + text[at + chance.choice((1, 1, 2, 4, 20)):]
        elif change == 4:
            behind = at + chance.randrange(1, 80)
            other = chance.randrange(len(text) + 1)
            new = text[:other] + text[at:behind] + text[other:]
        else: new = text[:at] + bytes([chance.randrange(256)]) + text[at + 1:]
        if text is kind: kind = new
        else: body = new
    return kind, body

def written(size):
    """A right form whose names, types and contents are made of WORDS."""
    pick = lambda most: b"".join(chance.choice(WORDS) for _ in range(chance.randrange(most + 1)))
    name = lambda: re.sub(rb'[\x00-\x1f\x7f"\\]', b"", pick(4)) or b"a"
    parts = b""
    for _ in range(size):
        parts += b'--b\r\nContent-Disposition: form-data; name="' + name() + b'"'
        if chance.random() < 0.5: parts += b'; filename="' + name() + b'"'
        if chance.random() < 0.5: parts += b"\r\nContent-Type: " + chance.choice(TYPES + [re.sub(rb"[^ -~]", b"", pick(3)).strip() or b"a/b"] * 4)
        parts += b"\r\n\r\n" + pick(6) + b"\r\n"
    return b"multipart/form-data; boundary=b", parts + b"--b--" + chance.choice((b"\r\n", b""))

# What can stand in the headers of a part, right and wrong. Most of it is right, so that a form has one mistake or none.
NAMES = [b'; name="a"'] * 6 + [b'; name="b%22"', b'; name="c\\"d"', b'; name="e\\\\"', b'; name="f\\g"', b"; name=h", b';name="i"', b'; NAME="j"', b"; name*=UTF-8''k", b'; name=""', b'; name="l"; name="m"', b'; filename="n"; name="o"', b'; name="p" ', b"; name='q'", b""]
FILENAMES = [b""] * 6 + [b'; filename="a.png"'] * 4 + [b'; filename="b"; filename="c"', b'; filename="d\\"; name=\\"e"', b"; filename=f", b"; filename*=UTF-8''g", b'; filename="h"; filename*=UTF-8\'\'i', b'; FileName="j"', b'; filename="C:\\k"', b";"]
ENDS = [b"\r\n"] * 12 + [b"\n", b"\r", b"\r\n ", b" \r\n"]
LINES = [b"Content-Type: text/plain", b"content-type: image/png", b"Content-Type: multipart/mixed; boundary=c", b"Content-Transfer-Encoding: base64", b"Content-Transfer-Encoding: binary", b"Content-Length: 1",
    b"X-Other: 1", b'Content-Disposition: form-data; name="r"', b"Content-Disposition : form-data", b"Content-Type:text/html", b"Content-Type", b": a"]

def headed(size):
    """A form of parts with such headers."""
    parts = b""
    for _ in range(size):
        parts += b"--b" + chance.choice(ENDS) + b"Content-Disposition: " + chance.choice([b"form-data"] * 9 + [b"Form-Data", b"attachment"]) + chance.choice(NAMES) + chance.choice(FILENAMES) + chance.choice(ENDS)
        for _ in range(chance.choice((0, 0, 0, 1, 2))): parts += chance.choice(LINES) + chance.choice(ENDS)
        parts += chance.choice([b"\r\n"] * 9 + [b"\n"]) + chance.choice((b"", b"1", b"MQ==", b"=31", b"--c--")) + chance.choice([b"\r\n"] * 9 + [b"\n", b"\r", b""])
    return b"multipart/form-data; boundary=b", parts + b"--b--" + chance.choice((b"\r\n", b"", b"\r\n--b--", b" \r\n"))

def a_form():
    kind = chance.random()
    if kind < 0.4: return spoiled(*chance.choice(SEEDS))
    if kind < 0.7: return headed(chance.choice((1, 1, 2)))
    if kind < 0.9: return written(chance.randrange(4))
    if kind < 0.95: return URLENCODED, b"".join(chance.choice(WORDS + [b"&", b"=", b"%E0%B8%81"] * 8) for _ in range(chance.randrange(12)))
    return b"multipart/form-data; boundary=b", b"".join(chance.choice(WORDS + WORDS[-8:] * 4) for _ in range(chance.randrange(20)))

# What a reader saw: None when it refuses, or a list of name, filename or None, type and contents.
def seen_in(line):
    if line.startswith("no "): return None
    parts = []
    for part in line.split(" ")[1:]:
        name, filename, kind, contents = part.split("|")
        parts.append((bytes.fromhex(name), bytes.fromhex(filename[1:]) if filename else None, bytes.fromhex(kind), bytes.fromhex(contents)))
    return parts

def by_program(command, forms):
    blocks = b"".join(struct.pack("<I", len(block)) + block for form in forms for block in form)
    lines = subprocess.run(command, input=blocks, stdout=subprocess.PIPE, check=True).stdout.decode().split("\n")
    assert len(lines) == len(forms) + 1, f"{command[0]} read {len(lines) - 1} of {len(forms)} forms"
    return lines[:-1]

def by_python(kind, body):
    if kind == URLENCODED:
        return [(name.encode(), None, b"", text.encode()) for name, text in urllib.parse.parse_qsl(body.decode("utf-8", "replace"), keep_blank_values=True)]
    # A letter for each byte, so that nothing is lost on the way.
    form = email.parser.Parser().parsestr((b"Content-Type: " + kind + b"\r\n\r\n" + body).decode("latin-1"))
    raw = lambda text: (text if isinstance(text, str) else text[2]).encode("latin-1", "backslashreplace") # filename* comes as three
    if not form.is_multipart():
        return None
    parts = []
    for part in form.get_payload():
        about = dict(reversed(part.get_params([], "content-disposition"))) # of two names it takes the first
        if part.is_multipart(): contents = b"it was opened, and had more in it"
        else: contents = raw(part.get_payload())
        parts.append((raw(about.get("name", "")), raw(about["filename"]) if "filename" in about else None, raw(part.get("content-type", "")), contents))
    return parts

# A browser writes three characters of a name in another way, and the others read them as they stand.
def as_sent(parts):
    write = lambda name: name.replace(b'"', b"%22").replace(b"\r", b"%0D").replace(b"\n", b"%0A") if name is not None else None
    return [(write(name), write(filename), kind, contents) for name, filename, kind, contents in parts]

def by_name(parts):
    fields = collections.defaultdict(list)
    for name, _, _, contents in parts: fields[name].append(contents)
    return fields

def difference(who, kind, parts, theirs):
    """Why the other reader sees something else, or None when it does not."""
    is_multipart = kind != URLENCODED
    ours = as_sent(parts) if is_multipart else parts
    if theirs is None: return "it refuses it, so it lets nothing past" + ("" if parts else ": a form without a field")
    if who == "Go" and not is_multipart: ours, theirs = by_name(ours), by_name(theirs)
    if who == "Node" and is_multipart: ours = as_node(parts)
    if ours == theirs: return None
    if who == "Node" and not is_multipart and [(b"?" + theirs[0][0], *theirs[0][1:]), *theirs[1:]] == ours: return "it takes away a ? in front of the first name. No field of a contract is called so"
    if len(ours) != len(theirs): return "NOT EXPLAINED"
    whys = {known(who, our, their) for our, their in zip(ours, theirs) if our != their} if is_multipart else {None}
    return "NOT EXPLAINED" if None in whys else ", and ".join(sorted(whys))

# In Node a field is a text without a type, and a file has always one, in small letters.
def as_node(parts):
    text = lambda contents: contents.decode("utf-8", "replace").encode()
    return [(name, filename, b"", text(contents)) if filename is None else (name, filename, kind.lower() or b"text/plain", contents) for name, filename, kind, contents in parts]

def known(who, ours, theirs):
    """What is known of a part. It is always the same one, between the same boundaries."""
    kind, contents = ours[2].lower(), ours[3]
    if who == "Python" and ours[:3] == theirs[:3]:
        if kind.startswith(b"message/"): return "it opens a mail that somebody sends as a file"
        if kind.startswith(b"multipart/") and theirs[3] == contents + b"\r\n": return "in a multipart/ without a boundary it counts the \\r\\n behind it as well"
    if who == "Node" and ours[2:] == theirs[2:]:
        broken = lambda name: name and re.sub(rb"(?i)%0a", b"\n", re.sub(rb"(?i)%0d", b"\r", name))
        if (broken(ours[0]), broken(ours[1])) == theirs[:2]: return "%0d and %0a are a line break to it in small letters as well, which no browser writes"

def main():
    subprocess.run([os.path.join(ROOT, "tools", "fuzz", "build.sh"), "form"], check=True)
    ours = os.path.join(WORK, "read_forms")
    subprocess.run([os.path.join(ROOT, ".odin", "odin"), "build", HERE, "-collection:fuzz_root=" + WORK, "-o:speed", "-out:" + ours], check=True)
    go = os.path.join(WORK, "read_forms_go")
    subprocess.run(["go", "build", "-o", go, os.path.join(HERE, "read.go")], check=True)

    node = ["node", os.path.join(HERE, "read.mjs")]

    forms = SEEDS + [a_form() for _ in range(COUNT)]
    forms = [(kind.replace(b"\n", b""), body) for kind, body in forms]
    taken, other_takes = 0, 0
    refused, differ, shown = collections.Counter(), collections.Counter(), collections.Counter()
    for form, line, *others in zip(forms, by_program([ours], forms), by_program([go], forms), by_program(node, forms)):
        parts, of_go, of_node = seen_in(line), *map(seen_in, others)
        if parts is None:
            refused[line[3:]] += 1
            other_takes += of_go is not None
            continue
        taken += 1
        for who, theirs in ("Go", of_go), ("Node", of_node), ("Python", by_python(*form)):
            why = difference(who, form[0], parts, theirs)
            if why is None: continue
            differ[who, why] += 1
            shown[who, why] += 1
            if shown[who, why] <= (10 if why.isupper() else 1):
                print(f"\n{who}: {why}\n  {form[0]!r}\n  {form[1]!r}\n  Runik  {parts}\n  {who:6} {theirs}")
    print(f"\nseed {SEED}: {len(forms)} forms. Runik took {taken}, and refused {len(forms) - taken}, of which Go took {other_takes}")
    for (who, why), count in differ.most_common(): print(f"{count:7} {who}: {why}")
    print("\nrefused:")
    for problem, count in refused.most_common(): print(f"{count:7} {problem}")
    sys.exit(any(why.isupper() for _, why in differ))

main()
