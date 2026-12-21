+++
toc = true
title = "Quick Start"
description = "Run your first DeadFinder scan and read its output."
weight = 2
+++

## Scan a single URL

```bash
deadfinder url https://www.example.com
```

The terminal shows how many links DeadFinder found and lists any broken links with their status. Add `-v` to log every checked link.

```output
▶ Fetching https://www.example.com
  ● Discovered 12 URLs, currently checking them. [anchor:8 / link:4]
  ├── ✘ [404] https://www.example.com/old-page
  └── ● Task completed
```

> A completed scan exits with code `0` by default. Add `--fail-on-dead` to exit with code `2` when a link or a scan target is broken.

## Structured output

Use `-o` to write the report to a file. The default format is JSON.

```bash
deadfinder url https://www.example.com -o output.json
cat output.json
```

```json
{
  "https://www.example.com": [
    "https://www.example.com/old-page"
  ]
}
```

Use `-f <format>` to select YAML, TOML, CSV, or SARIF. [Output formats](/docs/usage/output-formats/)

## Scan a sitemap

```bash
deadfinder sitemap https://www.example.com/sitemap.xml -o results.json
```

## Scan many URLs

Put one URL per line in a file and pass the file to `deadfinder file`.

```bash
cat > urls.txt <<'EOF'
https://www.example.com
https://docs.example.com
EOF

deadfinder file urls.txt -o results.json
```

Use `deadfinder pipe` to read URLs from standard input.

```bash
printf 'https://www.example.com\nhttps://docs.example.com\n' \
  | deadfinder pipe -o results.json
```

## Coverage report

`--coverage` adds statistics for each scanned page, including the percentage of broken links.

```bash
deadfinder sitemap https://www.example.com/sitemap.xml --coverage -o results.json
```

Use `--visualize` to save a PNG chart of the HTTP status codes.

```bash
deadfinder sitemap https://www.example.com/sitemap.xml --coverage --visualize report.png
```

## Next

- [Subcommands](/docs/usage/subcommands/)
- [Output formats](/docs/usage/output-formats/)
- [CLI flags reference](/docs/reference/cli-flags/)
