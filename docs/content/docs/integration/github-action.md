+++
toc = true
title = "GitHub Action"
description = "Run DeadFinder in GitHub Actions and use the scan report in later steps."
weight = 1
+++

The `hahwul/deadfinder` composite action runs on Linux (x86_64 and ARM64) and Apple Silicon macOS runners such as `macos-latest`. It downloads the DeadFinder binary for the runner, verifies the SHA-256 checksum, and runs the scan.

## Pin a version

Use a release tag in `uses`. The `@v2` tag follows 2.x releases. A specific release tag pins the action itself.

```yaml
- uses: hahwul/deadfinder@v2
# or
- uses: hahwul/deadfinder@2.1.0
```

The action downloads the latest DeadFinder binary by default. Set `version` to pin the binary separately.

```yaml
- uses: hahwul/deadfinder@v2
  with:
    version: "2.1.0"
```

## Scan a sitemap

```yaml
steps:
  - name: Run DeadFinder
    uses: hahwul/deadfinder@v2
    id: scan
    with:
      command: sitemap
      target: https://www.example.com/sitemap.xml

  - name: Print the JSON report
    env:
      SCAN_REPORT: ${{ steps.scan.outputs.output }}
    run: printf '%s\n' "$SCAN_REPORT" | jq '.'
```

## Inputs

| Input | Required | Default | Notes |
|---|---|---|---|
| `command` | ✓ | — | `url`, `file`, or `sitemap`. The action passes `target` as a command-line argument. |
| `target` | ✓ | — | URL, file path, or sitemap URL |
| `version` | | `latest` | Release tag for the DeadFinder binary |
| `timeout` | | `10` | Request timeout in seconds |
| `concurrency` | | `50` | Maximum number of HTTP requests in progress at once |
| `silent` | | `false` | Suppress scan logs |
| `verbose` | | `false` | Log every checked link |
| `include30x` | | `false` | Report 3xx responses as broken links |
| `headers` | | `""` | Comma-separated `"Key: Value"` pairs for the initial fetch |
| `worker_headers` | | `""` | Comma-separated `"Key: Value"` pairs for link checks |
| `user_agent` | | `""` | Override the default User-Agent |
| `proxy` | | `""` | HTTP/HTTPS proxy URL |
| `proxy_auth` | | `""` | `user:pass` |
| `insecure` | | `false` | Skip TLS certificate verification |
| `match` | | `""` | Check only links that match this regular expression |
| `ignore` | | `""` | Skip links that match this regular expression |
| `limit` | | `""` | Maximum number of input URLs to scan. Leave empty or set to `0` for no limit. |
| `output_format` | | `json` | `json`, `yaml`, `toml`, `csv`, or `sarif` |
| `coverage` | | `false` | Include per-target coverage statistics |
| `visualize` | | `""` | Path for the PNG chart. Also enables coverage. |

## Outputs

| Output | Shape |
|---|---|
| `output` | The scan report in the selected `output_format`. JSON is returned on one line. The other formats can span multiple lines. |

The JSON report maps each target URL to its broken links. When the report includes coverage statistics, that map appears under `dead_links`. A `dead_targets` entry lists scan targets that were themselves broken or unreachable. To fail the job when any of these findings are present, add the following step after the scan.

```yaml
- name: Fail on dead links or targets
  env:
    SCAN_REPORT: ${{ steps.scan.outputs.output }}
  run: |
    printf '%s\n' "$SCAN_REPORT" | jq -e '
      ((.dead_targets // {}) | length == 0) and
      ((.dead_links // del(.dead_targets, .coverage)) | all(.[]; length == 0))
    '
```

## Migrating from v1

The v1 action runs the Ruby gem in Docker. The v2 action downloads the Crystal binary and runs it directly on the runner. Existing inputs still work, including `worker_headers`, which v2 declares explicitly. The v2 action also adds `version`, `insecure`, `limit`, and `output_format`.

Use `@1.10.0` to stay on v1. To migrate, update `uses` to `@v2` or a specific 2.x release tag.
