#!/usr/bin/env python3
"""probe.py <port>: sends requests that RFC 9110 and RFC 9112 speak about, right ones and wrong ones, as raw bytes,
and says where the server does something else than the RFC allows. Written for apps with the routes of apps/arena/:
GET /baseline11?a=1&b=2 -> 3, POST /baseline11?a=1&b=2 + a number, POST /echo -> the body.

Each case: name, level, the bytes, and what may come back, one expectation or several with `|`:
  400        exactly one answer with this status, and the connection is closed (or stays open for a 4xx that says so)
  200,200    two answers in this order
  close      no answer, and the connection is closed
Level must: the RFC says MUST. should: it says SHOULD, or both ways are allowed, and strict is safer."""
import socket, sys, time, concurrent.futures as f

PORT = int(sys.argv[1])
H = b"Host: a\r\n"
GET = b"GET /baseline11?a=1&b=2 HTTP/1.1\r\n" + H
NEXT = b"GET /baseline11?a=20&b=22 HTTP/1.1\r\n" + H + b"\r\n"  # answers 42: a second request, hidden or not
ECHO = b"POST /echo HTTP/1.1\r\n" + H + b"Content-Type: application/octet-stream\r\n"
TE = b"Transfer-Encoding: chunked\r\n"
C = []
def case(name, level, data, *allowed, body=None): C.append((name, level, data, allowed, body))

# What has to work
case("get", "must", GET + b"\r\n", "200", body=b"3")
case("two in one packet", "must", GET + b"\r\n" + NEXT, "200,200")
case("echo with a length", "must", ECHO + b"Content-Length: 5\r\n\r\nhello", "200", body=b"hello")
case("echo in chunks", "must", ECHO + TE + b"\r\n5\r\nhello\r\n0\r\n\r\n", "200", body=b"hello")
case("chunks, then another request", "must", ECHO + TE + b"\r\n5\r\nhello\r\n0\r\n\r\n" + NEXT, "200,200")
case("chunk extension is skipped", "must", ECHO + TE + b"\r\n5;a=b;c=\"d e\"\r\nhello\r\n0\r\n\r\n", "200", body=b"hello")
case("chunk size with zeros and capitals", "must", ECHO + TE + b"\r\n000A\r\n0123456789\r\n0\r\n\r\n", "200", body=b"0123456789")
case("trailers are skipped", "must", ECHO + TE + b"\r\n5\r\nhello\r\n0\r\nX-T: 1\r\n\r\n" + NEXT, "200,200")
case("empty line before a request", "should", b"\r\n" + GET + b"\r\n", "200")
case("spaces around a value", "must", b"GET /baseline11?a=1&b=2 HTTP/1.1\r\nHost: \t a \t\r\n\r\n", "200")
case("name of a field in any case", "must", b"POST /echo HTTP/1.1\r\nhOST: a\r\ncONTENT-tYPE: application/octet-stream\r\ncONTENT-lENGTH: 2\r\n\r\nhi", "200", body=b"hi")
case("coding in any case", "must", ECHO + b"Transfer-Encoding: ChUnKeD\r\n\r\n2\r\nhi\r\n0\r\n\r\n", "200", body=b"hi")
case("target as a whole address", "must", b"GET http://a/baseline11?a=1&b=2 HTTP/1.1\r\n" + H + b"\r\n", "200")
case("HEAD has no body", "must", b"HEAD /baseline11?a=1&b=2 HTTP/1.1\r\n" + H + b"\r\n" + NEXT, "200,200")
case("HTTP/1.0 without Host", "must", b"GET /baseline11?a=1&b=2 HTTP/1.0\r\n\r\n", "200")
case("HTTP/1.0 closes", "must", b"GET /baseline11?a=1&b=2 HTTP/1.0\r\n" + H + b"\r\n" + NEXT, "200")
case("Connection: close closes", "must", GET + b"Connection: close\r\n\r\n" + NEXT, "200")
case("Expect: 100-continue", "must", ECHO + b"Expect: 100-continue\r\nContent-Length: 2\r\n\r\nhi", "100,200", "200")
case("HTTP/1.7 is taken for 1.1", "should", b"GET /baseline11?a=1&b=2 HTTP/1.7\r\n" + H + b"\r\n", "200", "505", "400")

# Two lengths, or a length that is none
both = b"Content-Length: 5\r\n" + TE
case("length and chunked", "must", ECHO + both + b"\r\n0\r\n\r\n" + NEXT, "400", "200")  # RFC 9112 6.1: may refuse, and has to close afterwards
case("chunked and length", "must", ECHO + TE + b"Content-Length: 5\r\n\r\n0\r\n\r\n" + NEXT, "400", "200")
for n, v in {"different lengths": b"Content-Length: 5\r\nContent-Length: 6\r\n", "lengths in one line": b"Content-Length: 5, 6\r\n",
             "plus": b"Content-Length: +5\r\n", "minus": b"Content-Length: -5\r\n", "hex": b"Content-Length: 0x5\r\n", "a space inside": b"Content-Length: 5 5\r\n",
             "empty": b"Content-Length: \r\n", "a word": b"Content-Length: five\r\n", "underscore": b"Content-Length: 5_0\r\n", "fraction": b"Content-Length: 5.0\r\n",
             "over 2^64": b"Content-Length: 18446744073709551621\r\n", "2^63": b"Content-Length: 9223372036854775808\r\n", "arabic digits": "Content-Length: \u0665\r\n".encode(),
             "list with nothing": b"Content-Length: 5,\r\n", "vertical tab": b"Content-Length: \x0b5\r\n"}.items():
    case("length: " + n, "must", ECHO + v + b"\r\nhello" + NEXT, "400", "413", "close")
case("length: the same twice", "should", ECHO + b"Content-Length: 5\r\nContent-Length: 5\r\n\r\nhello", "400", "200")
case("length: the same in a list", "should", ECHO + b"Content-Length: 5, 5\r\n\r\nhello", "400", "200")
case("length: with zeros in front", "should", ECHO + b"Content-Length: 005\r\n\r\nhello", "200", "400")

# Codings that somebody else reads otherwise
for n, v in {"xchunked": b"Transfer-Encoding: xchunked\r\n", "identity": b"Transfer-Encoding: identity\r\n", "chunked, identity": b"Transfer-Encoding: chunked, identity\r\n",
             "gzip, chunked": b"Transfer-Encoding: gzip, chunked\r\n", "chunked twice": b"Transfer-Encoding: chunked, chunked\r\n", "in two lines": TE + b"Transfer-Encoding: identity\r\n",
             "vertical tab": b"Transfer-Encoding: \x0bchunked\r\n", "form feed behind": b"Transfer-Encoding: chunked\x0c\r\n", "quotes": b"Transfer-Encoding: \"chunked\"\r\n", "zero byte": b"Transfer-Encoding: chunked\x00\r\n",
             "semicolon": b"Transfer-Encoding: chunked;q=1\r\n", "empty": b"Transfer-Encoding: \r\n", "non-ascii": b"Transfer-Encoding: chunked\xff\r\n"}.items():
    case("coding: " + n, "must", ECHO + v + b"\r\n5\r\nhello\r\n0\r\n\r\n" + NEXT, "400", "501", "close")
case("coding: space before the colon", "must", ECHO + b"Transfer-Encoding : chunked\r\n\r\n0\r\n\r\n" + NEXT, "400", "close")
case("coding: folded line", "must", ECHO + b"Transfer-Encoding:\r\n chunked\r\n\r\n0\r\n\r\n" + NEXT, "400", "close", "200,200")
case("coding: comma in front", "should", ECHO + b"Transfer-Encoding: , chunked\r\n\r\n0\r\n\r\n" + NEXT, "400", "501", "close", "200,200")
case("coding in HTTP/1.0", "must", b"POST /echo HTTP/1.0\r\n" + H + b"Content-Type: application/octet-stream\r\n" + TE + b"\r\n0\r\n\r\n" + NEXT, "400", "200", "501", "close", "411")

# Chunks
for n, v in {"0x": b"0x5\r\nhello\r\n0\r\n\r\n", "plus": b"+5\r\nhello\r\n0\r\n\r\n", "minus": b"-5\r\nhello\r\n0\r\n\r\n", "space in front": b" 5\r\nhello\r\n0\r\n\r\n", "underscore": b"0_5\r\nhello\r\n0\r\n\r\n",
             "nothing": b"\r\nhello\r\n0\r\n\r\n", "a word": b"zz\r\nhello\r\n0\r\n\r\n", "over 2^64": b"10000000000000005\r\nhello\r\n0\r\n\r\n", "2^63": b"8000000000000000\r\nhello\r\n0\r\n\r\n", "2^64 - 1": b"ffffffffffffffff\r\nhello\r\n0\r\n\r\n",
             "zero byte": b"5\x00\r\nhello\r\n0\r\n\r\n", "longer than it says": b"5\r\nhelloworld\r\n0\r\n\r\n", "no end after the data": b"5\r\nhello0\r\n\r\n", "LF after the size": b"5\nhello\r\n0\r\n\r\n", "LF after the data": b"5\r\nhello\n0\r\n\r\n",
             "LF in an extension": b"5;a\nhello\r\n0\r\n\r\n", "CR in an extension": b"5;a\rb\r\nhello\r\n0\r\n\r\n", "CR alone after the size": b"5\rhello\r\n0\r\n\r\n", "two bytes for its end": b"5\r\nhelloXX0\r\n\r\n", "zero byte in an extension": b"5;a\x00\r\nhello\r\n0\r\n\r\n",
             "arabic digits": "\u0665\r\nhello\r\n0\r\n\r\n".encode()}.items():
    case("chunk: " + n, "must", ECHO + TE + b"\r\n" + v + NEXT, "400", "413", "close")
case("chunk: space behind the size", "should", ECHO + TE + b"\r\n5 \r\nhello\r\n0\r\n\r\n", "400", "200")
case("chunk: space before an extension", "should", ECHO + TE + b"\r\n5 ;a=b\r\nhello\r\n0\r\n\r\n", "200", "400")
case("trailer without a colon", "should", ECHO + TE + b"\r\n0\r\nnothing\r\n\r\n" + NEXT, "400", "close", "200,200")
case("trailer that is a length", "must", ECHO + TE + b"\r\n0\r\nContent-Length: 50\r\n\r\n" + NEXT, "200,200", "400")
case("trailer: LF alone", "should", ECHO + TE + b"\r\n0\r\nX: y\n\r\n" + NEXT, "400", "close", "200,200")

# Lines and fields
case("LF alone after the first line", "should", b"GET /baseline11?a=1&b=2 HTTP/1.1\nHost: a\r\n\r\n", "400", "200")
case("LF alone everywhere", "should", b"GET /baseline11?a=1&b=2 HTTP/1.1\nHost: a\n\n", "400", "200", "close")
case("CR alone in the first line", "must", b"GET /baseline11?a=1&b=2 HTTP/1.1\rHost: a\r\n\r\n", "400", "close")
case("CR alone in a value", "must", GET + b"X: a\rb\r\n\r\n", "400", "close")
case("CR alone hides a field", "must", ECHO + b"X: a\rTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\nhello", "400", "close")
for n, v in {"space before the colon": b"X : a\r\n", "no colon": b"nothing\r\n", "no name": b": a\r\n", "space in the name": b"X Y: a\r\n", "zero byte in a value": b"X: a\x00b\r\n", "zero byte in a name": b"X\x00: a\r\n",
             "tab in a name": b"X\ty: a\r\n", "slash in a name": b"X/y: a\r\n", "bytes over 127 in a name": b"X\xc3\xa9: a\r\n", "space in front of the first field": b" X: a\r\n"}.items():
    case("field: " + n, "must", b"GET /baseline11?a=1&b=2 HTTP/1.1\r\n" + v + H + b"\r\n", "400", "close")
case("field: folded line", "must", GET + b"X: a\r\n b\r\n\r\n", "400", "200")
case("field: control character in a value", "should", GET + b"X: a\x01b\r\n\r\n", "400", "200")
case("field: bytes over 127 in a value", "should", GET + b"X: \xff\xfe\r\n\r\n", "200", "400")
case("field: length with an underscore", "should", ECHO + b"Content_Length: 5\r\nContent-Length: 0\r\n\r\n" + NEXT, "200,200", "400")
case("field: 200 of them", "should", GET + b"".join(b"X-%d: a\r\n" % i for i in range(200)) + b"\r\n", "431", "400", "200")
case("field: 64 KB of them", "must", GET + b"X: " + b"a" * 65536 + b"\r\n\r\n", "431", "400", "close")

# The first line
L = {"no version": b"GET /baseline11?a=1&b=2\r\n", "two spaces": b"GET  /baseline11?a=1&b=2 HTTP/1.1\r\n", "space behind": b"GET /baseline11?a=1&b=2 HTTP/1.1 \r\n", "tab": b"GET\t/baseline11?a=1&b=2\tHTTP/1.1\r\n", "http in small letters": b"GET /baseline11?a=1&b=2 http/1.1\r\n",
     "HTTP/1.10": b"GET /baseline11?a=1&b=2 HTTP/1.10\r\n", "HTTP/01.1": b"GET /baseline11?a=1&b=2 HTTP/01.1\r\n", "HTTP/1,1": b"GET /baseline11?a=1&b=2 HTTP/1,1\r\n", "HTTP/ 1.1": b"GET /baseline11?a=1&b=2 HTTP/ 1.1\r\n", "HTTP/9.9": b"GET /baseline11?a=1&b=2 HTTP/9.9\r\n", "HTTP/2.0": b"GET /baseline11?a=1&b=2 HTTP/2.0\r\n",
     "method in small letters": b"get /baseline11?a=1&b=2 HTTP/1.1\r\n", "space in the target": b"GET /base line11?a=1&b=2 HTTP/1.1\r\n", "zero byte in the target": b"GET /baseline11?a=1&b=2\x00 HTTP/1.1\r\n", "control character in the target": b"GET /baseline11?a=1&b=\x012 HTTP/1.1\r\n",
     "no slash": b"GET baseline11?a=1&b=2 HTTP/1.1\r\n", "star for GET": b"GET * HTTP/1.1\r\n", "host and port for GET": b"GET a:80 HTTP/1.1\r\n", "nothing for a target": b"GET  HTTP/1.1\r\n", "space in front": b" GET /baseline11?a=1&b=2 HTTP/1.1\r\n"}
for n, v in L.items(): case("line: " + n, "must", v + H + b"\r\n", "400", "501", "505", "404", "405", "close")
case("line: fragment in the target", "should", b"GET /baseline11?a=1&b=2#x HTTP/1.1\r\n" + H + b"\r\n", "400")
case("line: bytes over 127 in the target", "should", b"GET /baseline11?a=1&b=2&\xc3\xa9 HTTP/1.1\r\n" + H + b"\r\n", "400", "404")
case("line: 70 KB", "must", b"GET /" + b"a" * 70000 + b" HTTP/1.1\r\n" + H + b"\r\n", "414", "400", "431", "close")
case("line: not a request", "must", b"\x16\x03\x01\x02\x00\x01\x00\x01\xfc\x03\x03", "400", "close")
case("CONNECT", "must", b"CONNECT a:80 HTTP/1.1\r\n" + H + b"\r\n", "400", "501", "405", "404")
case("TRACE does not echo a cookie", "must", b"TRACE / HTTP/1.1\r\n" + H + b"Cookie: secret=1\r\n\r\n", "405", "501", "400", "404")
case("OPTIONS *", "should", b"OPTIONS * HTTP/1.1\r\n" + H + b"\r\n", "200", "204", "404", "405", "501")
case("address with another host", "should", b"GET http://b/baseline11?a=1&b=2 HTTP/1.1\r\n" + H + b"\r\n", "200", "400")

# Host
for n, v in {"none": b"", "two": b"Host: a\r\nHost: b\r\n", "the same twice": H + H, "a list": b"Host: a, b\r\n", "with a path": b"Host: a/b\r\n", "with a user": b"Host: u@a\r\n", "a port that is none": b"Host: a:b\r\n", "zero byte": b"Host: a\x00\r\n"}.items():
    case("host: " + n, "must", b"GET /baseline11?a=1&b=2 HTTP/1.1\r\n" + v + b"\r\n", "400", "close")
# Bodies where nobody looks for them
case("GET with a body hides nothing", "must", GET + b"Content-Length: %d\r\n\r\n" % len(NEXT) + NEXT, "200", "400")
case("HEAD with a body hides nothing", "must", b"HEAD /baseline11?a=1&b=2 HTTP/1.1\r\n" + H + b"Content-Length: %d\r\n\r\n" % len(NEXT) + NEXT, "200", "400")
case("404 with a body hides nothing", "must", b"POST /nowhere HTTP/1.1\r\n" + H + b"Content-Length: %d\r\n\r\n" % len(NEXT) + NEXT, "404")
case("405 with a body hides nothing", "must", b"DELETE /echo HTTP/1.1\r\n" + H + b"Content-Length: %d\r\n\r\n" % len(NEXT) + NEXT, "405")
case("404 with chunks hides nothing", "must", b"POST /nowhere HTTP/1.1\r\n" + H + TE + b"\r\n%x\r\n" % len(NEXT) + NEXT + b"\r\n0\r\n\r\n", "404")
case("unknown Expect", "should", ECHO + b"Expect: 200-ok\r\nContent-Length: 2\r\n\r\nhi", "417", "200", "400")
case("Upgrade to h2c is not taken", "must", GET + b"Connection: Upgrade, HTTP2-Settings\r\nUpgrade: h2c\r\nHTTP2-Settings: AAMAAABkAAQAAP__\r\n\r\n", "200")
case("Upgrade with a body hides nothing", "must", ECHO + b"Connection: Upgrade\r\nUpgrade: websocket\r\nContent-Length: %d\r\n\r\n" % len(NEXT) + NEXT, "200", "400", "426")
case("length and no body, then nothing", "must", ECHO + b"Content-Length: 5\r\n\r\nhe", "close", "400", "408")

def exchange(data, piece=0):
    s = socket.create_connection(("127.0.0.1", PORT)); s.settimeout(2)
    out = b""; closed = False
    try:
        for i in range(0, len(data), piece or len(data)):
            s.sendall(data[i:i + (piece or len(data))])
            if piece: time.sleep(0.0005)
    except OSError: pass
    try: s.shutdown(socket.SHUT_WR)
    except OSError: pass
    try:
        while True:
            d = s.recv(65536)
            if not d: closed = True; break
            out += d
    except socket.timeout: pass
    except OSError: closed = True
    s.close()
    return out, closed

def answers(out, is_head):
    """The statuses and bodies of the answers, read as a client does."""
    r = []
    while out.startswith(b"HTTP/1."):
        head, sep, rest = out.partition(b"\r\n\r\n")
        if not sep: return r + [("torn", head)]
        status = head[9:12].decode(); n = 0
        for l in head.split(b"\r\n")[1:]:
            k, _, v = l.partition(b":")
            if k.lower() == b"content-length": n = int(v)
        if is_head and not r or status in ("100", "204", "304"): n = 0
        r.append((status, rest[:n])); out = rest[n:]
    if out: r.append(("rest", out[:60]))
    return r

def run(c):
    name, level, data, allowed, body = c
    bad = []
    for piece in (0, 1 if len(data) < 400 else 997):
        out, closed = exchange(data, piece)
        got = answers(out, data.startswith(b"HEAD"))
        said = ",".join(s for s, _ in got) or ("close" if closed else "nothing")
        ok = said in allowed and closed and (body is None or got[-1][1] == body)
        if not ok: bad.append(f"{'in pieces ' if piece else ''}got {said}{'' if closed else ', stays open'}{'' if body is None or not got or got[-1][1] == body else ' ' + repr(got[-1][1][:40])}")
    return name, level, allowed, bad

if __name__ == "__main__":
    t = time.time()
    with f.ThreadPoolExecutor(12) as p: rows = list(p.map(run, C))
    for name, level, allowed, bad in rows:
        if bad: print(f"{level.upper():6} {name}: {'; '.join(bad)}   (allowed: {' | '.join(allowed)})")
    m = [r for r in rows if r[1] == "must"]
    print(f"{sum(not r[3] for r in m)} of {len(m)} must, {sum(not r[3] for r in rows if r[1] != 'must')} of {len(rows) - len(m)} should, each at once and in pieces, {time.time() - t:.0f} s")
    sys.exit(any(r[3] for r in m))
