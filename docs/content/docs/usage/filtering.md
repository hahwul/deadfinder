+++
toc = true
title = "Filtering"
description = "Filter links by URL, report redirects, or limit the number of pages scanned."
weight = 3
+++

## `-m` / `--match=PATTERN` and `-i` / `--ignore=PATTERN`

`--match` keeps only discovered links that match the regular expression. `--ignore` skips links that match it. When both flags are set, DeadFinder applies `--match` first.

To guard against regular expression denial of service (ReDoS), DeadFinder limits patterns to 1,024 characters and rejects nested quantifiers such as `(a+)+`. If checking a URL hits the regex engine's match limit, DeadFinder skips that URL and logs the problem once per page.

```bash
# Only check internal links
deadfinder sitemap https://www.example.com/sitemap.xml \
  --match='^https://(www\.)?example\.com/'

# Skip media files
deadfinder url https://www.example.com \
  --ignore='\.(png|jpg|gif|webp|mp4)$'
```

## `-r` / `--include30x`

When checking a link, DeadFinder uses the redirect status without following it. It treats 3xx responses as healthy by default. Use `--include30x` to report them as broken links.

```bash
deadfinder url https://www.example.com --include30x
```

## `--limit=N`

Limit how many input URLs DeadFinder scans from a file, standard input, or sitemap. It still checks all eligible links on each selected page.

```bash
deadfinder sitemap https://www.example.com/sitemap.xml --limit=50
```

## `-c` / `--concurrency=N` and `-t` / `--timeout=N`

- `--concurrency=50` limits the total number of HTTP requests in progress at once. Lower it if a server rate-limits your scans.
- `--timeout=10` sets the connection and read timeouts in seconds.
