+++
toc = true
title = "Docker"
description = "Run DeadFinder in Docker on x86_64 or ARM64."
weight = 2
+++

The Alpine-based image includes the DeadFinder binary and supports `linux/amd64` and `linux/arm64`. [Container registry](https://github.com/hahwul/deadfinder/pkgs/container/deadfinder)

## Run

Pass the full DeadFinder command after the image name, starting with `deadfinder`.

```bash
docker run ghcr.io/hahwul/deadfinder:latest deadfinder url https://www.example.com
docker run ghcr.io/hahwul/deadfinder:latest deadfinder sitemap https://www.example.com/sitemap.xml
```

To save a report on the host, mount a directory and write the report inside it.

```bash
docker run --rm -v "$PWD":/out \
  ghcr.io/hahwul/deadfinder:latest \
  deadfinder url https://www.example.com -o /out/results.json -s
```

## Pin a version

Use a full version tag to pin a release. The `<MAJOR>.<MINOR>` tag follows patch releases in that series. Use `latest` to follow the most recently published image.

```bash
docker pull ghcr.io/hahwul/deadfinder:2.0.0
docker pull ghcr.io/hahwul/deadfinder:2.0
docker pull ghcr.io/hahwul/deadfinder:latest
```
