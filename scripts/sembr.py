"""Reflow Markdown prose to semantic line breaks with a maximum line width.

Usage: python3 -I scripts/sembr.py [--width N] FILE...   (rewrites files in place)

Used for the repository's Markdown files; .markdownlint.json checks the result.

- One sentence per line; a sentence longer than the width is broken after a
  clause (, ; : —) when that keeps lines reasonably full, else between words.
- Never breaks inside `code spans`, or after abbreviations such as "e.g.".
- Leaves fenced code blocks, tables, headings and blank lines untouched.
- Keeps list markers, indentation, blockquote prefixes and hard breaks.
"""
import re
import sys

WIDTH = 80
ABBREVIATIONS = {"e.g.", "i.e.", "etc.", "vs.", "approx.", "cf.", "(e.g.", "(i.e."}
MARKER = re.compile(r"^(\s*)([-*+]|\d+[.)])(\s+)(.*)$")
QUOTE = re.compile(r"^(\s*>\s?)(.*)$")


def tokenize(text):
    """Split on spaces, keeping `code spans` (which may contain spaces) whole."""
    tokens, cur, i = [], "", 0
    while i < len(text):
        ch = text[i]
        if ch == "`":
            n = len(text[i:]) - len(text[i:].lstrip("`"))
            fence = "`" * n
            end = text.find(fence, i + n)
            if end == -1:
                cur += text[i:]
                break
            cur += text[i:end + n]
            i = end + n
            continue
        if ch == " ":
            if cur:
                tokens.append(cur)
            cur = ""
        else:
            cur += ch
        i += 1
    if cur:
        tokens.append(cur)
    return tokens


def ends_sentence(token):
    if token.lower() in ABBREVIATIONS:
        return False
    stripped = token.rstrip(")\"'*_]")
    return stripped.endswith((".", "?", "!")) and not stripped.endswith("..")


def ends_clause(token):
    return token.endswith((",", ";", ":")) or token in ("—", "–")


def wrap(tokens, first_prefix, rest_prefix, width):
    """Greedy fill; on overflow prefer the last clause boundary if it keeps the line full enough."""
    lines, cur = [], []
    prefix = first_prefix

    def length(toks, pre):
        return len(pre) + len(" ".join(toks))

    for tok in tokens:
        if cur and length(cur + [tok], prefix) > width:
            cut = None
            for k in range(len(cur) - 1, 0, -1):
                inside_quotes = " ".join(cur[:k]).count('"') % 2 == 1
                if (ends_clause(cur[k - 1]) and not inside_quotes
                        and length(cur[:k], prefix) >= width * 0.45):
                    cut = k
                    break
            if cut is None:
                cut = len(cur)
            lines.append(prefix + " ".join(cur[:cut]))
            cur = cur[cut:]
            prefix = rest_prefix
        cur.append(tok)
    if cur:
        lines.append(prefix + " ".join(cur))
    return lines


def reflow_block(first_prefix, rest_prefix, text, width, hard_break):
    tokens = tokenize(text.strip())
    sentences, cur = [], []
    for i, tok in enumerate(tokens):
        cur.append(tok)
        if ends_sentence(tok) and i + 1 < len(tokens):
            sentences.append(cur)
            cur = []
    if cur:
        sentences.append(cur)
    out = []
    for j, sentence in enumerate(sentences):
        out += wrap(sentence, first_prefix if j == 0 else rest_prefix, rest_prefix, width)
    if hard_break and out:
        out[-1] += "  "
    return out


def reflow(lines, width):
    out, i, in_fence = [], 0, False
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        if stripped.startswith(("```", "~~~")):
            in_fence = not in_fence
            out.append(line)
            i += 1
            continue
        if in_fence or not stripped or stripped.startswith(("#", "|", "<")) or re.match(r"^\s*([-*_])\s*\1\s*\1", line):
            out.append(line)
            i += 1
            continue

        quote = QUOTE.match(line)
        qprefix = quote.group(1) if quote else ""
        body = quote.group(2) if quote else line
        m = MARKER.match(body)
        if m:
            indent, marker, space, rest = m.groups()
            first = qprefix + indent + marker + space
            cont = qprefix + indent + " " * (len(marker) + len(space))
            text = rest
        else:
            lead = re.match(r"^\s*", body).group(0)
            first = cont = qprefix + lead
            text = body.strip()

        hard = line.endswith("  ")
        i += 1
        # Gather continuation lines of this paragraph or list item.
        while not hard and i < len(lines):
            nxt = lines[i]
            ns = nxt.strip()
            nq = QUOTE.match(nxt)
            if (not ns or ns.startswith(("```", "~~~", "#", "|", "<"))
                    or bool(nq) != bool(quote)):
                break
            nbody = nq.group(2) if nq else nxt
            if MARKER.match(nbody):
                break
            if not m and len(re.match(r"^\s*", nbody).group(0)) != len(re.match(r"^\s*", body).group(0)):
                break
            text += " " + nbody.strip()
            hard = nxt.endswith("  ")
            i += 1
        out += reflow_block(first, cont, text, width, hard)
    return out


def main(argv):
    width = WIDTH
    if argv[:1] == ["--width"]:
        width = int(argv[1])
        argv = argv[2:]
    for path in argv:
        with open(path, encoding="utf-8") as f:
            original = f.read()
        lines = original.split("\n")
        result = "\n".join(reflow(lines, width))
        if result != original:
            with open(path, "w", encoding="utf-8") as f:
                f.write(result)
            print(f"reflowed {path}")


if __name__ == "__main__":
    main(sys.argv[1:])
