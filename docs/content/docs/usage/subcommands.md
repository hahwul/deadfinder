+++
toc = true
title = "Subcommands"
description = "Scan a web page, URL list, or sitemap, or generate shell completions."
weight = 1
+++

## `url <URL>`

Check the links in the HTML of a single page.

```bash
deadfinder url https://www.example.com
```

## `file <FILE>`

Read one URL per line from a file. The report groups broken links by the page where they were found. Pass `-` as the filename to read from standard input.

```bash
deadfinder file urls.txt
```

DeadFinder skips blank lines, lines starting with `#`, and duplicate URLs.

## `pipe`

Read one URL per line from standard input. For example, filter and sort a list before passing it to DeadFinder.

```bash
grep '^https://' access.log | sort -u | deadfinder pipe
```

## `sitemap <SITEMAP-URL>`

Scan the pages listed in an XML sitemap. For a sitemap index, DeadFinder follows the listed sitemaps and any nested indexes.

```bash
deadfinder sitemap https://www.example.com/sitemap.xml
```

## `completion <SHELL>`

Generate a completion script for Bash, Zsh, or Fish.

```bash
# Bash
deadfinder completion bash > /etc/bash_completion.d/deadfinder

# Zsh
deadfinder completion zsh > ~/.zsh/completion/_deadfinder

# Fish
deadfinder completion fish > ~/.config/fish/completions/deadfinder.fish
```

## `version`

Print the DeadFinder version.

```bash
deadfinder version
```
