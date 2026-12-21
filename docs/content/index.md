+++
title = "DeadFinder"
description = "Find broken links in web pages, URL lists, and sitemaps."
template = "index.html"

[extra]
examples = [
  { label = "URL", icon = "globe", command = "deadfinder url https://www.example.com", checked = 12 },
  { label = "Sitemap", icon = "network", command = "deadfinder sitemap https://www.example.com/sitemap.xml", checked = 48 },
  { label = "File", icon = "file-text", command = "deadfinder file urls.txt", checked = 24 },
  { label = "Pipe", icon = "terminal", command = "cat urls.txt | deadfinder pipe", checked = 24 }
]
+++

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
