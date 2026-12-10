+++
title = "DeadFinder"
description = "Find broken links in web pages, URL lists, and sitemaps."
+++

DeadFinder checks the links on a web page or across the pages in a URL list or sitemap.

## Scan results

- Save results as JSON, YAML, TOML, CSV, or SARIF.
- Add `--coverage` to see the percentage of broken links on each page.

## Install

```bash
# Homebrew
brew install deadfinder

# Docker
docker run ghcr.io/hahwul/deadfinder:latest deadfinder url https://example.com

# Prebuilt binaries are available on the Releases page
# https://github.com/hahwul/deadfinder/releases/latest
```

For platform-specific packages, Nix, and source builds, see [Installation](/docs/getting-started/installation/).

## First scan

```bash
deadfinder url https://your-site.example
deadfinder sitemap https://your-site.example/sitemap.xml
cat urls.txt | deadfinder pipe
```

See [Quick Start](/docs/getting-started/quickstart/) for sample output and report commands.

## Continuous integration

Add this step to a GitHub Actions workflow to scan a sitemap.

```yaml
- uses: hahwul/deadfinder@v2
  with:
    command: sitemap
    target: https://www.example.com/sitemap.xml
```

See [GitHub Action](/docs/integration/github-action/) for inputs and how to read the scan results in another step.

---

DeadFinder 2.x is written in Crystal. The 1.x Ruby gem receives bug fixes on the [`legacy/v1`](https://github.com/hahwul/deadfinder/tree/legacy/v1) branch.
