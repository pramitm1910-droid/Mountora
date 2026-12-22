#!/usr/bin/env python3
"""Render the release policies as a portable, script-free set of HTML pages."""
from html import escape
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
PAGES = (
    "PRIVACY", "TERMS", "COOKIES", "BETA-DISCLAIMER", "DATA-SAFETY",
    "THIRD-PARTY-NOTICES", "SECURITY", "ACCEPTABLE-USE", "IP-NOTICES",
    "LEGAL-CONTACT",
)
LINK = re.compile(r"\[([^\]]+)\]\((https://[^\s)]+|mailto:[^\s)]+|[A-Z-]+\.md)\)")
STYLE = """
:root { color-scheme: light dark; font: 100%/1.6 system-ui, sans-serif; }
body { margin: 0 auto; padding: 1.5rem; max-width: 45rem; }
nav ul { display: flex; flex-wrap: wrap; gap: .5rem 1.25rem; padding: 0; list-style: none; }
h1, h2 { line-height: 1.2; }
a { text-underline-offset: .2em; }
a:focus-visible { outline: .15rem solid currentColor; outline-offset: .25rem; }
footer { border-top: 1px solid GrayText; margin-top: 2.5rem; padding-top: .75rem; }
"""


def inline(line):
    output = []
    offset = 0
    for match in LINK.finditer(line):
        output.append(escape(line[offset:match.start()]))
        label, url = match.groups()
        if url.endswith(".md") and ":" not in url:
            if url[:-3] not in PAGES:
                raise ValueError(f"Missing legal page: {url}")
            url = url[:-3].lower() + ".html"
        output.append(f'<a href="{escape(url)}">{escape(label)}</a>')
        offset = match.end()
    output.append(escape(line[offset:]))
    return "".join(output)


def page(title, content, breadcrumb):
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>{escape(title)} | Mountora</title>
<style>{STYLE}</style>
</head>
<body>
<header><a href="#main">Skip to content</a></header>
<main id="main" tabindex="-1">
<h1>{escape(title)}</h1>
{content}
</main>
<footer>{breadcrumb}<p>Mountora · © 2026 Pramit M</p></footer>
</body>
</html>
"""


def build(output, website):
    output.mkdir(parents=True, exist_ok=True)
    entries = []
    for name in PAGES:
        heading, *sections = (ROOT / "legal" / (name + ".md")).read_text().strip().split("\n\n")
        title = heading.removeprefix("# ")
        filename = name.lower() + ".html"
        entries.append(f'<li><a href="{filename}">{escape(title)}</a></li>')
        content = "\n".join(
            f"<h2>{escape(section[3:])}</h2>" if section.startswith("## ")
            else f"<p>{inline(section)}</p>"
            for section in sections
        )
        directory = '<nav aria-label="Legal"><a href="index.html">All legal documents</a></nav>'
        (output / filename).write_text(page(title, content, directory), encoding="utf-8")
    content = ('<p>Legal notices for Mountora and its project website.</p>'
               '<nav aria-label="Legal documents"><ul>' + "".join(entries) + "</ul></nav>")
    home = '<nav aria-label="Website"><a href="../index.html">Project home</a></nav>' if website else ""
    (output / "index.html").write_text(page("Mountora Legal Information", content, home), encoding="utf-8")


if __name__ == "__main__":
    build(Path(sys.argv[1]), website=sys.argv[2:] == ["--website"])
