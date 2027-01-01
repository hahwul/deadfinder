require "yaml"

# Bump the version string across every tracked file in one pass. Run:
#
#   crystal run scripts/version_update.cr -- 2.1.0
#
# or via `ruto version-update -- 2.1.0`.
#
# Files that don't exist yet are skipped silently so the script works
# on branches that haven't landed the snap/aur packaging.

SHARD_YML  = "shard.yml"
VERSION_CR = "src/deadfinder/version.cr"
SPEC_TOP   = "spec/deadfinder_spec.cr"
SPEC_CLI   = "spec/deadfinder/cli_spec.cr"
SNAPCRAFT  = "snap/snapcraft.yaml"
PKGBUILD   = "packaging/aur/PKGBUILD"
FLAKE_NIX  = "flake.nix"

SEMVER = /\A\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?\z/

def usage(code = 1)
  STDERR.puts "usage: crystal run scripts/version_update.cr -- <NEW_VERSION>"
  exit code
end

new_version = ARGV[0]?
usage unless new_version
unless new_version.as(String).matches?(SEMVER)
  STDERR.puts "invalid semver: #{new_version}"
  usage
end

nv = new_version.as(String)

def replace_in_file(path : String, pattern : Regex, replacement : String) : Bool
  return true unless File.exists?(path)
  src = File.read(path)
  updated = src.sub(pattern, replacement)
  if updated == src
    STDERR.puts "#{path}: pattern not found"
    return false
  end
  File.write(path, updated)
  puts "#{path}: updated"
  true
end

ok = true
# Crystal's `m` flag enables both line-anchor and DOTALL semantics, so a
# bare `.+$/m` swallows everything from the match start to end of file.
# Constrain to single-line content with `[^\n]+`.
ok &= replace_in_file(SHARD_YML, /^version:\s*[^\n]+$/m, "version: #{nv}")
ok &= replace_in_file(VERSION_CR, /VERSION\s*=\s*"[^"]+"/, %(VERSION = "#{nv}"))
ok &= replace_in_file(SPEC_TOP, /VERSION\.should\s+eq\s+"[^"]+"/, %(VERSION.should eq "#{nv}"))
ok &= replace_in_file(SPEC_CLI, /VERSION\.should\s+eq\s+"[^"]+"/, %(VERSION.should eq "#{nv}"))
ok &= replace_in_file(SNAPCRAFT, /^version:\s*[^\n]+$/m, "version: #{nv}")
ok &= replace_in_file(PKGBUILD, /^pkgver=[^\n]+$/m, "pkgver=#{nv}")
ok &= replace_in_file(FLAKE_NIX, /^( +version = )"[^"]+";$/m, %(\\1"#{nv}";))

exit(ok ? 0 : 1)
