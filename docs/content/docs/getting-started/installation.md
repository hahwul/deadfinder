+++
toc = true
title = "Installation"
description = "Install DeadFinder with a package manager, run it in Docker, download a binary, or build from source."
weight = 1
+++

## Homebrew (macOS / Linux)

```bash
brew install deadfinder
```

## Chocolatey (Windows)

```powershell
choco install deadfinder
```

Chocolatey packages require a release newer than 2.1.0 with a Windows x86_64 build. Upgrade an existing install with `choco upgrade deadfinder -y`.

## Docker

The Docker image supports `linux/amd64` and `linux/arm64`. [Container registry](https://github.com/hahwul/deadfinder/pkgs/container/deadfinder)

```bash
docker run ghcr.io/hahwul/deadfinder:latest deadfinder url https://example.com
```

## Prebuilt binary

Download the archive for your platform and its `.sha256` checksum file. [Latest release](https://github.com/hahwul/deadfinder/releases/latest)

| OS | Arch | Asset |
|---|---|---|
| Linux | x86_64 | `deadfinder-linux-x86_64.tar.gz` |
| Linux | aarch64 | `deadfinder-linux-aarch64.tar.gz` |
| macOS | arm64 | `deadfinder-macos-arm64.tar.gz` |
| Windows | x86_64 | `deadfinder-windows-x86_64.zip` (after 2.1.0) |

On an Intel Mac, use `brew install deadfinder` to build from source.

Extract the archive and move the executable to a directory on your `PATH`. For example, on x86_64 Linux, run the following.

```bash
curl -fsSL https://github.com/hahwul/deadfinder/releases/latest/download/deadfinder-linux-x86_64.tar.gz \
  | tar xz
sudo mv deadfinder /usr/local/bin/
```

## Linux package managers

| Distro | Package |
|---|---|
| Debian / Ubuntu | `deadfinder_X.Y.Z_{amd64,arm64}.deb` from Releases |
| RHEL / Fedora | `deadfinder-X.Y.Z.{x86_64,aarch64}.rpm` from Releases |
| Alpine | `deadfinder-X.Y.Z-{x86_64,aarch64}.apk` from Releases |
| Arch Linux | `yay -S deadfinder` (AUR) |
| Snap | `sudo snap install deadfinder` |

## Nix

```bash
nix run github:hahwul/deadfinder
nix profile install github:hahwul/deadfinder
nix develop github:hahwul/deadfinder
```

## Build from source

Install these prerequisites before building.

- Crystal 1.19.1 or later
- `cmake` to build the `lexbor` HTML parser during `shards install`

```bash
# macOS
brew install crystal cmake

# Debian / Ubuntu
sudo apt install crystal cmake

# Arch Linux
sudo pacman -S crystal cmake
```

Clone the repository, install the dependencies, and build the binary.

```bash
git clone https://github.com/hahwul/deadfinder
cd deadfinder
shards install
crystal build src/cli_main.cr -o deadfinder --release --no-debug
```

With [Ruto](https://github.com/hahwul/ruto), run these [tasks](https://github.com/hahwul/deadfinder/blob/main/Rutofile) from the repository root.

```bash
ruto build        # release binary
ruto build-debug  # fast debug build
ruto test         # run specs
```
