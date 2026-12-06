#!/usr/bin/env python3
"""Gera o HTML do manual (a partir de manual.md) para impressão em PDF.

Uso: python render.py [manual.md] [manual.html]
Requer: pip install markdown
"""

from pathlib import Path
import sys

import markdown

HERE = Path(__file__).resolve().parent
SRC = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "manual.md"
OUT = Path(sys.argv[2]) if len(sys.argv) > 2 else HERE / "manual.html"

CSS = """
@page { size: A4; margin: 20mm 17mm 18mm 17mm; }

* { box-sizing: border-box; }

html { -webkit-print-color-adjust: exact; print-color-adjust: exact; }

body {
  font-family: "Segoe UI", "Helvetica Neue", Arial, sans-serif;
  font-size: 9.7pt;
  line-height: 1.5;
  color: #1b2530;
  margin: 0;
}

p { margin: 0 0 7px; text-align: justify; }

h1, h2, h3 { font-weight: 600; color: #10314f; }

h1 {
  font-size: 15.5pt;
  margin: 0 0 12px;
  padding-bottom: 5px;
  border-bottom: 1.6px solid #10314f;
  page-break-before: always;
  page-break-after: avoid;
}

h2 {
  font-size: 11.4pt;
  margin: 16px 0 6px;
  page-break-after: avoid;
}

h3 { font-size: 10pt; margin: 12px 0 5px; page-break-after: avoid; }

a { color: #1f5f8b; text-decoration: none; }

code, pre, kbd {
  font-family: Consolas, "Cascadia Mono", "Courier New", monospace;
}

code {
  font-size: 8.8pt;
  background: #eef2f6;
  border: 1px solid #e0e7ee;
  border-radius: 2px;
  padding: 0 3px;
}

pre {
  font-size: 8.1pt;
  line-height: 1.42;
  background: #f6f8fa;
  border: 1px solid #e2e8ef;
  border-left: 3px solid #2f6f9f;
  border-radius: 2px;
  padding: 7px 10px;
  margin: 7px 0 9px;
  white-space: pre-wrap;
  word-wrap: break-word;
  page-break-inside: avoid;
}

pre code { background: none; border: 0; padding: 0; font-size: inherit; }

table {
  width: 100%;
  border-collapse: collapse;
  font-size: 8.7pt;
  margin: 6px 0 10px;
  page-break-inside: avoid;
}

th, td {
  border: 1px solid #cbd6e2;
  padding: 3px 6px;
  text-align: left;
  vertical-align: top;
}

th { background: #e9eff5; font-weight: 600; }

thead { display: table-header-group; }
tr { page-break-inside: avoid; }

td code, th code { font-size: 8.2pt; }

ul, ol { margin: 4px 0 9px; padding-left: 18px; }
li { margin-bottom: 3px; }

blockquote {
  margin: 8px 0;
  padding: 6px 10px;
  border-left: 3px solid #2f6f9f;
  background: #f2f6fa;
}

.note, .warn {
  font-size: 9.2pt;
  padding: 7px 11px;
  margin: 9px 0 10px;
  border-radius: 2px;
  page-break-inside: avoid;
}

.note { background: #f2f6fa; border-left: 3px solid #2f6f9f; }
.warn { background: #fdf1f0; border-left: 3px solid #b03a2e; }

/* --- capa ------------------------------------------------------------- */
.cover { page-break-after: always; padding-top: 34mm; }

.cover-kicker {
  font-size: 8.2pt;
  letter-spacing: 1.6px;
  text-transform: uppercase;
  color: #5a6b7d;
}

.cover h1.cover-title {
  page-break-before: avoid;
  border: 0;
  font-size: 26pt;
  line-height: 1.18;
  margin: 8px 0 6px;
  padding: 0;
  color: #0d2a44;
}

.cover-sub {
  font-size: 11pt;
  color: #2f6f9f;
  padding-bottom: 14px;
  margin-bottom: 18px;
  border-bottom: 1px solid #cbd6e2;
}

table.meta { font-size: 9pt; }
table.meta th { width: 26%; background: #f3f6f9; }

.cover-note {
  margin-top: 16px;
  padding: 12px 14px;
  background: #f6f8fa;
  border: 1px solid #e2e8ef;
  font-size: 9pt;
}
.cover-note p { margin: 0 0 5px; text-align: left; }
.cover-note p:last-child { margin: 0; }

/* --- sumário ---------------------------------------------------------- */
.toc-page { page-break-after: always; }
.toc-title { font-size: 15.5pt; margin: 0 0 12px; border-bottom: 1.6px solid #10314f;
             padding-bottom: 5px; }
.toc-page .toc { column-count: 2; column-gap: 11mm; }
.toc-page ul { list-style: none; padding-left: 0; margin: 0; }
.toc-page .toc > ul > li { margin-top: 7px; font-weight: 600; font-size: 9.4pt;
                           break-inside: avoid; }
.toc-page ul ul { padding-left: 11px; margin: 2px 0 0; }
.toc-page ul ul li { font-weight: 400; font-size: 8.7pt; margin: 1px 0; color: #33475b; }

/* evita viúvas em blocos curtos */
h2 + p, h2 + table, h2 + pre { page-break-before: avoid; }
"""

TEMPLATE = """<!DOCTYPE html>
<html lang="pt-BR">
<head>
<meta charset="utf-8">
<title>Manual de Homologação e Configuração da Infraestrutura — MeGusta</title>
<style>{css}</style>
</head>
<body>
{cover}
<div class="toc-page">
<h2 class="toc-title">Sumário</h2>
{toc}
</div>
{body}
</body>
</html>
"""


def main() -> None:
    text = SRC.read_text(encoding="utf-8")
    marker = "# 1. Escopo e convenções"
    if marker not in text:
        raise SystemExit(f"marcador de início do corpo não encontrado: {marker!r}")

    cover, body_md = text.split(marker, 1)
    body_md = marker + body_md

    md = markdown.Markdown(
        extensions=["extra", "toc", "sane_lists"],
        extension_configs={"toc": {"toc_depth": "2", "permalink": False}},
    )
    body = md.convert(body_md)
    toc = md.toc

    html = TEMPLATE.format(css=CSS, cover=cover.strip(), toc=toc, body=body)
    OUT.write_text(html, encoding="utf-8")
    print(f"HTML: {OUT}")


if __name__ == "__main__":
    main()
