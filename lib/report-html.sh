#!/usr/bin/env bash
# lib/report-html.sh - turns report.md (or fleet-summary.md) into a
# self-contained HTML file: no external stylesheets, fonts or scripts.
#
# Open the HTML in any browser and use Print -> Save as PDF to get a PDF.
# Page breaks, colours and table headers are set up for printing.
#
# Only the Markdown that lib/report.sh writes is handled:
#   # / ## / ### headings, | tables |, paragraphs, **bold**, `code`,
#   [text](link) and <br>.

md_to_html() {              # md_to_html IN.md OUT.html "Page title"
    local in=$1 out=$2 title=$3
    {
        cat <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>${title}</title>
<style>
  body { font-family: Arial, Helvetica, sans-serif; font-size: 11pt; color: #222;
         max-width: 1100px; margin: 24px auto; padding: 0 16px; line-height: 1.4; }
  h1 { font-size: 18pt; border-bottom: 2px solid #444; padding-bottom: 4px; }
  h2 { font-size: 14pt; margin-top: 28px; border-bottom: 1px solid #bbb; padding-bottom: 2px; }
  h3 { font-size: 12pt; margin-top: 18px; }
  table { border-collapse: collapse; width: 100%; margin: 8px 0 16px; font-size: 9.5pt; }
  th, td { border: 1px solid #bbb; padding: 4px 6px; text-align: left; vertical-align: top; }
  th { background: #eee; }
  td { word-break: break-word; }
  code { font-family: "Courier New", monospace; font-size: 9pt; background: #f4f4f4;
         padding: 0 2px; word-break: break-all; }
  .FAIL { background: #f8d7da; font-weight: bold; }
  .WARN { background: #fff3cd; font-weight: bold; }
  .PASS { background: #d4edda; }
  .INFO, .MANUAL { background: #e2e3e5; }
  .print-button { float: right; padding: 6px 12px; font-size: 10pt; cursor: pointer; }
  @media print {
    body { margin: 0; max-width: none; font-size: 10pt; }
    .print-button { display: none; }
    h2, h3 { page-break-after: avoid; }
    tr { page-break-inside: avoid; }
    thead { display: table-header-group; }
    a { color: #222; text-decoration: none; }
    .FAIL, .WARN, .PASS, .INFO, .MANUAL, th { -webkit-print-color-adjust: exact; print-color-adjust: exact; }
  }
</style>
</head>
<body>
<button class="print-button" onclick="window.print()">Print / Save as PDF</button>
EOF
        awk '
        function esc(s) {
            gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s); gsub(/>/, "\\&gt;", s)
            gsub(/&lt;br&gt;/, "<br>", s)
            return s
        }
        function inline(s,    out, pre, inner, rest) {
            s = esc(s)
            # `code` first, so ** and [ ] inside code are left alone.
            # Save the pieces before calling fmt(): fmt() also calls match(),
            # which resets RSTART/RLENGTH.
            out = ""
            while (match(s, /`[^`]*`/)) {
                pre = substr(s, 1, RSTART - 1); inner = substr(s, RSTART + 1, RLENGTH - 2)
                rest = substr(s, RSTART + RLENGTH)
                out = out fmt(pre) "<code>" inner "</code>"
                s = rest
            }
            return out fmt(s)
        }
        function fmt(s,    txt, url, out) {
            while (match(s, /\*\*[^*]+\*\*/)) {
                s = substr(s, 1, RSTART - 1) "<strong>" substr(s, RSTART + 2, RLENGTH - 4) "</strong>" substr(s, RSTART + RLENGTH)
            }
            out = ""
            while (match(s, /\[[^]]*\]\([^)]*\)/)) {
                txt = substr(s, RSTART + 1); txt = substr(txt, 1, index(txt, "]") - 1)
                url = substr(s, RSTART); url = substr(url, index(url, "](") + 2); url = substr(url, 1, index(url, ")") - 1)
                sub(/report\.md$/, "report.html", url)
                out = out substr(s, 1, RSTART - 1) "<a href=\"" url "\">" txt "</a>"
                s = substr(s, RSTART + RLENGTH)
            }
            return out s
        }
        function close_para() { if (in_para) { print "</p>"; in_para = 0 } }
        function close_table() { if (in_table) { print "</tbody></table>"; in_table = 0 } }
        function cells(line,    n, i, a, c, cls, tag) {
            sub(/^ *\| */, "", line); sub(/ *\| *$/, "", line)
            n = split(line, a, / *\| */)
            tag = (row == 0) ? "th" : "td"
            printf "<tr>"
            for (i = 1; i <= n; i++) {
                c = a[i]; cls = ""
                if (tag == "td" && c ~ /^(PASS|WARN|FAIL|INFO|MANUAL)$/) cls = " class=\"" c "\""
                printf "<%s%s>%s</%s>", tag, cls, inline(c), tag
            }
            print "</tr>"
        }
        /^\|/ {
            close_para()
            if ($0 ~ /^\|[-| :]+\|? *$/) { print "</thead><tbody>"; next }
            if (!in_table) { print "<table><thead>"; in_table = 1; row = 0 }
            cells($0); row++
            next
        }
        { close_table() }
        /^### / { close_para(); print "<h3>" inline(substr($0, 5)) "</h3>"; next }
        /^## /  { close_para(); print "<h2>" inline(substr($0, 4)) "</h2>"; next }
        /^# /   { close_para(); print "<h1>" inline(substr($0, 3)) "</h1>"; next }
        /^[ \t]*$/ { close_para(); next }
        {
            if (!in_para) { printf "<p>"; in_para = 1 } else { printf "<br>\n" }
            printf "%s", inline($0)
        }
        END { close_para(); close_table() }
        ' "$in"
        echo "</body>"
        echo "</html>"
    } > "$out"
}
