+++
toc = true
title = "Output Formats"
description = "JSON, YAML, TOML, CSV, SARIF, coverage reports, and PNG visualization."
weight = 2
+++

Use `-o <FILE>` to write a report to a file or `-o -` to send it to standard output. Use `-f <format>` to choose the format.

| Flag | Format |
|---|---|
| `-f json` (default) | Indented JSON |
| `-f yaml` / `-f yml` | YAML |
| `-f toml` | TOML |
| `-f csv` | CSV with `target,url` columns |
| `-f sarif` | SARIF 2.1.0 JSON |

## Report structure

JSON, YAML, and TOML map each target URL to the list of broken links found on that page. Here is a JSON example.

```json
{
  "https://www.example.com": [
    "https://www.example.com/broken-link-1",
    "https://www.example.com/broken-link-2"
  ]
}
```

CSV puts each target and broken link on its own row.

```csv
target,url
https://www.example.com,https://www.example.com/broken-link-1
https://www.example.com,https://www.example.com/broken-link-2
```

## Coverage mode

Add `--coverage` to include the number of links tested, the percentage of broken links, and counts by HTTP status. In JSON, the links appear under `dead_links` and the statistics appear under `coverage`.

```bash
deadfinder sitemap https://www.example.com/sitemap.xml --coverage -o out.json
```

```json
{
  "dead_links": {
    "https://www.example.com": [
      "https://www.example.com/broken-link-1",
      "https://www.example.com/broken-link-2"
    ]
  },
  "coverage": {
    "targets": {
      "https://www.example.com": {
        "total_tested": 10,
        "dead_links": 2,
        "coverage_percentage": 20.0,
        "dead_link_percentage": 20.0,
        "status_counts": {"200": 8, "404": 1, "500": 1}
      }
    },
    "summary": {
      "total_tested": 10,
      "total_dead": 2,
      "overall_coverage_percentage": 20.0,
      "overall_dead_link_percentage": 20.0,
      "overall_status_counts": {"200": 8, "404": 1, "500": 1}
    }
  }
}
```

## SARIF

Use `-f sarif` to write a report you can upload to GitHub code scanning with `github/codeql-action/upload-sarif`. [SARIF 2.1.0 specification](https://docs.oasis-open.org/sarif/sarif/v2.1.0/sarif-v2.1.0.html)

```bash
deadfinder sitemap https://www.example.com/sitemap.xml -f sarif -o deadfinder.sarif
```

Each `DEAD_LINK` result uses the broken URL as its primary location and lists the page that links to it as a related location. Broken or unreachable scan targets use the `DEAD_TARGET` rule.

## PNG visualization

```bash
deadfinder sitemap https://www.example.com/sitemap.xml --visualize report.png
```

`--visualize` enables coverage and saves a stacked bar chart of status codes for each target.

## Stdout vs file

The scan log goes to standard output by default. When you use `-o -`, the report goes to standard output and the log goes to standard error. Use `-s` or `--silent` to hide the scan log.

```bash
deadfinder url https://www.example.com -o out.json -s
```
