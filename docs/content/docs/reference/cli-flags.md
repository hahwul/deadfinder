+++
toc = true
title = "CLI Flags"
description = "DeadFinder command-line options, defaults, and exit codes."
weight = 1
+++

Run `deadfinder --help` to see the options supported by your installed version.

## Synopsis

```
deadfinder <command> [options]

Commands:
  pipe                   Read target URLs from standard input
  file <FILE>            Read target URLs from a file (use - for standard input)
  url <URL>              Scan one page
  sitemap <SITEMAP-URL>  Scan the pages listed in a sitemap
  completion <SHELL>     Generate a completion script for Bash, Zsh, or Fish
  version                Print the DeadFinder version
```

## Options

| Short | Long | Default | Description |
|---|---|---|---|
| `-r` | `--include30x` | `false` | Treat 3xx responses as dead links. |
| `-c` | `--concurrency=N` | `50` | Maximum number of HTTP requests in progress across all targets. |
| | `--target-concurrency=N` | `10` | Maximum number of targets scanned at once. All targets share the request limit set by `-c`. |
| `-t` | `--timeout=N` | `10` | Connection and read timeouts in seconds. |
| | `--method=METHOD` | `auto` | Use `auto`, `head`, or `get` for link checks. In `auto` mode, DeadFinder sends HEAD first and confirms 4xx, 5xx, and other statuses treated as dead with GET. If HEAD cannot reach the host, DeadFinder ends that attempt without sending GET. Pages and sitemaps are always fetched with GET. |
| | `--retry=N` | `2` | Number of retries after a connection error, timeout, 429, or 5xx. Applies to link checks, pages, and sitemaps. The wait grows exponentially and includes a random delay. A 404 is never retried. |
| | `--delay=MS` | `0` | Minimum time in milliseconds between requests to the same host. Each host has its own delay. |
| | `--accept-status=LIST` | `""` | Treat these HTTP statuses as healthy. Use comma-separated codes or inclusive ranges such as `200,204,403,999` or `400-499`. This takes precedence over `--dead-status` and the default rule. |
| | `--dead-status=LIST` | `""` | Treat these HTTP statuses as broken. The list can include 2xx codes. `--accept-status` takes precedence. |
| | `--exclude-status=LIST` | `""` | Alias of `--dead-status`. |
| `-o` | `--output=FILE` | `""` | Write structured results to FILE. `-` writes to stdout. |
| `-f` | `--output_format=FORMAT` | `json` | `json` / `yaml` / `toml` / `csv` / `sarif`. |
| `-H` | `--headers=HEADER` | `[]` | Add a `"Name: Value"` header to the initial fetch. Repeat for each header. |
| | `--worker_headers=HEADER` | `[]` | Add a header to link-check requests. Repeat for each header. |
| | `--user_agent=UA` | `Mozilla/5.0 (compatible; DeadFinder/<VERSION>;)` | Override the User-Agent header for initial fetches and link checks. |
| `-p` | `--proxy=URL` | `""` | HTTP/HTTPS proxy (HTTPS uses CONNECT tunneling). |
| | `--proxy_auth=USER:PASS` | `""` | Proxy credentials (Basic). |
| `-k` | `--insecure` | `false` | Skip TLS certificate verification (not recommended). |
| `-m` | `--match=PATTERN` | `""` | Check only links that match this regular expression. |
| `-i` | `--ignore=PATTERN` | `""` | Skip links that match this regular expression. |
| `-s` | `--silent` | `false` | Suppress the scan log. |
| `-v` | `--verbose` | `false` | Log every checked URL. |
| | `--debug` | `false` | Log internal state and cache details. |
| | `--limit=N` | `0` | Limit the number of input URLs to scan. Use `0` for no limit. |
| | `--check-anchors` | `false` | Check `#fragment` links, including links to anchors on the same page. DeadFinder reads each linked document once per run and reports missing anchors as `[anchor-missing]`. It skips `#`, `#top`, text fragments such as `#:~:text=...`, and hash routes such as `#/quickstart` and `#!/home`. |
| | `--coverage` | `false` | Report link counts, status counts, and the percentage of broken links per target. |
| `-F` | `--fail-on-dead` | `false` | Exit with code `2` if any link or scan target is broken. |
| | `--visualize=PATH` | `""` | Write a PNG status-code chart (implies `--coverage`). |
| `-h` | `--help` | | Print this option list and exit. |

## Notes

- Use `-o -` to send the report to standard output and the scan log to standard error. [Output formats](/docs/usage/output-formats/)
- A completed scan exits with code `0` by default. A usage or I/O error exits with `1`. With `--fail-on-dead`, a scan that finds a broken link or target exits with `2`.
- JSON, YAML, and TOML reports include `dead_targets` when a page or sitemap was itself broken or unreachable. The `--accept-status`, `--dead-status`, and `--include30x` flags apply to both links and scan targets.
- Use `dead_link_percentage` for a target's percentage of broken links and `overall_dead_link_percentage` for the whole scan. `coverage_percentage` and `overall_coverage_percentage` are deprecated aliases.
- `--match` and `--ignore` accept patterns up to 1,024 characters and reject nested quantifiers such as `(a+)+`. [Filtering](/docs/usage/filtering/)
- `--insecure` disables certificate verification for HTTPS requests, including page fetches and link checks made through a proxy.
