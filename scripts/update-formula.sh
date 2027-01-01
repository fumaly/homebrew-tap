#!/usr/bin/env bash
#
# update-formula.sh — update one formula in this tap from its upstream
# GitHub release. Works for any formula in Formula/ whose upstream publishes
# prebuilt release archives named <formula>-v<version>-<target>.tar.gz
# together with a SHA256SUMS asset (or per-archive .sha256 sidecars).
#
# Usage:
#   scripts/update-formula.sh <formula> [tag]
#
#     <formula>  formula name in Formula/ (e.g. harmus)
#     [tag]     release tag to update to; defaults to the latest stable release
#
# What it does:
#   1. Finds the upstream repository in the formula's existing url lines.
#   2. Fetches the release from the GitHub API (latest, or the given tag).
#   3. Derives the new version from the published archive names. The tag
#      alone is not trusted: the v1.0 tag shipped harmus-v1.0.0 archives.
#   4. Reads the published checksums from the release's SHA256SUMS asset,
#      falling back to per-archive "<name>.sha256" sidecars.
#   5. Downloads every archive the formula references and verifies the
#      computed SHA-256 against the published value. A formula is never
#      rewritten with an unverified checksum, and a release that is missing
#      an archive for a platform the formula covers is rejected outright.
#   6. Rewrites the version line and each url/sha256 pair, and prints a
#      summary (suitable for a commit message or PR body).
#
# Exit codes:
#   0  formula was updated
#   1  error (unknown formula, missing assets, checksum mismatch, ...)
#   2  formula already at the latest release (nothing to do)
#
# Requirements: git, curl, jq, perl, sha256sum.
# Optional environment: GITHUB_TOKEN (raises GitHub API rate limits).
#
# The script only rewrites Formula/<name>.rb; committing, pushing, and pull
# requests are handled by .github/workflows/update-formula.yml.

set -euo pipefail
shopt -s inherit_errexit

die()
{
  echo "update-formula.sh: error: $*" >&2
  exit 1
}

FORMULA="${1:-}"
TAG="${2:-}"

[[ -n "${FORMULA}" ]] || die "usage: scripts/update-formula.sh <formula> [tag]"
[[ "${FORMULA}" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid formula name: ${FORMULA}"
[[ -z "${TAG}" ]] || [[ "${TAG}" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid release tag: ${TAG}"

TAP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FORMULA_FILE="${TAP_ROOT}/Formula/${FORMULA}.rb"
[[ -f "${FORMULA_FILE}" ]] || die "no such formula: Formula/${FORMULA}.rb"

for tool in curl jq perl sha256sum
do
  command -v "${tool}" >/dev/null 2>&1 || die "${tool} is required but not installed"
done

api()
{
  # GET a GitHub API path and print the response body; die on any error.
  local args=(--silent --show-error --fail --location)
  if [[ -n "${GITHUB_TOKEN:-}" ]]
  then
    args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  fi
  curl "${args[@]}" "https://api.github.com/$1" || die "cannot reach the GitHub API ($1)"
}

# --- 1. Upstream repository and current version ------------------------------

REPO="$(grep -m1 -oE 'https://github.com/[^/" ]+/[^/" ]+/releases/download' "${FORMULA_FILE}" |
  sed -E 's#https://github.com/([^/]+)/([^/]+)/releases/download#\1/\2#')"
[[ -n "${REPO}" ]] || die "no GitHub release url found in Formula/${FORMULA}.rb"

CURRENT_VERSION="$(sed -n -E 's/^[[:space:]]*version "([^"]+)".*/\1/p' "${FORMULA_FILE}" | head -1)"
if [[ -z "${CURRENT_VERSION}" ]]
then
  CURRENT_VERSION="$(grep -m1 -oE "${FORMULA}-v?[0-9][^-]*-[a-z0-9]+-[a-z0-9]+\.tar\.gz" "${FORMULA_FILE}" |
    sed -E "s/^${FORMULA}-v?([0-9][^-]*)-.*/\1/")"
fi
[[ -n "${CURRENT_VERSION}" ]] || die "cannot determine the current version in Formula/${FORMULA}.rb"

# --- 2. The release to update to ----------------------------------------------

if [[ -n "${TAG}" ]]
then
  RELEASE="$(api "repos/${REPO}/releases/tags/${TAG}")"
else
  RELEASE="$(api "repos/${REPO}/releases/latest")"
fi
TAG="$(jq -r '.tag_name' <<<"${RELEASE}")"
[[ -n "${TAG}" ]] && [[ "${TAG}" != "null" ]] || die "release has no tag_name"
echo "Upstream: ${REPO}, release ${TAG} (formula currently at ${CURRENT_VERSION})"

# --- 3. New version, derived from the published archive names ------------------

ASSET_NAMES="$(jq -r '.assets[].name' <<<"${RELEASE}")"
ARCHIVES="$(grep -E '\.tar\.gz$' <<<"${ASSET_NAMES}" | grep -vE '\.sha256$' | sort -u || true)"
[[ -n "${ARCHIVES}" ]] || die "release ${TAG} publishes no .tar.gz archives"

NEW_VERSION=""
while IFS= read -r archive
do
  if [[ "${archive}" =~ ^${FORMULA}-v?([0-9][^-]*)-[a-z0-9]+-[a-z0-9]+\.tar\.gz$ ]]
  then
    NEW_VERSION="${BASH_REMATCH[1]}"
    break
  fi
done <<<"${ARCHIVES}"
[[ -n "${NEW_VERSION}" ]] || die "cannot derive the version from the archive names of ${TAG}"
echo "New version: ${NEW_VERSION}"

if [[ "${NEW_VERSION}" == "${CURRENT_VERSION}" ]]
then
  echo "Formula/${FORMULA}.rb is already at ${CURRENT_VERSION}; nothing to do."
  exit 2
fi

# --- 4. Published checksums ------------------------------------------------------

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SUMS_FILE=""
if grep -qx 'SHA256SUMS' <<<"${ASSET_NAMES}"
then
  SUMS_URL="$(jq -r '.assets[] | select(.name == "SHA256SUMS") | .browser_download_url' <<<"${RELEASE}")"
  curl -fsSL -o "${WORK}/SHA256SUMS" "${SUMS_URL}" || die "cannot download SHA256SUMS"
  SUMS_FILE="${WORK}/SHA256SUMS"
fi

published_sha()
{
  # Print the published SHA-256 for an archive, from SHA256SUMS or its sidecar.
  local asset="$1"
  if [[ -n "${SUMS_FILE}" ]] && grep -Eq "^[0-9a-f]{64}[[:space:]]+${asset}$" "${SUMS_FILE}"
  then
    grep -E "^[0-9a-f]{64}[[:space:]]+${asset}$" "${SUMS_FILE}" | head -1 | awk '{print $1}'
    return 0
  fi
  if grep -qx "${asset}.sha256" <<<"${ASSET_NAMES}"
  then
    local url
    url="$(jq -r --arg n "${asset}.sha256" '.assets[] | select(.name == $n) | .browser_download_url' <<<"${RELEASE}")"
    curl -fsSL "${url}" | awk 'NR==1 {print $1}'
    return 0
  fi
  die "no published checksum for ${asset} (no SHA256SUMS entry, no ${asset}.sha256 sidecar)"
}

# --- 5. Verify every archive the formula references ------------------------------

# Targets are taken from the formula's current url lines, e.g. the
# ...-macos-arm64.tar.gz suffix identifies the macos-arm64 target.
TARGETS="$(grep -oE 'https://github\.com/[^" ]+-[a-z0-9]+-[a-z0-9]+\.tar\.gz' "${FORMULA_FILE}" |
  sed -E 's/.*-([a-z0-9]+-[a-z0-9]+)\.tar\.gz$/\1/' | sort -u)"
[[ -n "${TARGETS}" ]] || die "Formula/${FORMULA}.rb has no per-target url lines to update"

# Resolve every target to a release archive first, and refuse to touch the
# formula if the release does not ship one of them.
declare -A ASSET_FOR URL_FOR
MISSING=()
while IFS= read -r target
do
  asset="$(jq -r --arg f "${FORMULA}" --arg v "${NEW_VERSION}" --arg t "${target}" \
    '.assets[] | select(.name == $f + "-v" + $v + "-" + $t + ".tar.gz").name' <<<"${RELEASE}")"
  if [[ -z "${asset}" ]] || [[ "${asset}" == "null" ]]
  then
    asset="$(jq -r --arg f "${FORMULA}" --arg v "${NEW_VERSION}" --arg t "${target}" \
      '.assets[] | select(.name == $f + "-" + $v + "-" + $t + ".tar.gz").name' <<<"${RELEASE}")"
  fi
  if [[ -z "${asset}" ]] || [[ "${asset}" == "null" ]]
  then
    MISSING+=("${target}")
    continue
  fi
  ASSET_FOR["${target}"]="${asset}"
  URL_FOR["${target}"]="$(jq -r --arg n "${asset}" '.assets[] | select(.name == $n) | .browser_download_url' <<<"${RELEASE}")"
done <<<"${TARGETS}"

if [[ "${#MISSING[@]}" -gt 0 ]]
then
  die "release ${TAG} has no archive for: ${MISSING[*]} — refusing to update Formula/${FORMULA}.rb"
fi

MAP_FILE="${WORK}/map.tsv"
: >"${MAP_FILE}"
while IFS= read -r target
do
  asset="${ASSET_FOR["${target}"]}"
  url="${URL_FOR["${target}"]}"

  sha="$(published_sha "${asset}")"
  [[ -n "${sha}" ]] || die "no published checksum for ${asset} in release ${TAG}"
  [[ "${sha}" =~ ^[0-9a-f]{64}$ ]] || die "malformed checksum for ${asset}: ${sha}"

  echo "Verifying ${asset} ..."
  curl -fsSL -o "${WORK}/${asset}" "${url}" || die "cannot download ${asset}"
  computed="$(sha256sum "${WORK}/${asset}" | awk '{print $1}')"
  rm -f "${WORK}/${asset}"
  if [[ "${computed}" != "${sha}" ]]
  then
    die "checksum mismatch for ${asset}: published ${sha}, computed ${computed}"
  fi

  printf '%s\t%s\t%s\n' "${target}" "${url}" "${sha}" >>"${MAP_FILE}"
done <<<"${TARGETS}"

# --- 6. Rewrite the formula --------------------------------------------------------

NEW_VERSION="${NEW_VERSION}" TAG="${TAG}" perl - "${FORMULA_FILE}" "${MAP_FILE}" <<'PERL'
my ($file, $map_file) = @ARGV;
open my $map, '<', $map_file or die "cannot open $map_file: $!";
my (%url, %sha);
while (my $line = <$map>) {
    chomp $line;
    my ($target, $u, $s) = split /\t/, $line;
    $url{$target} = $u;
    $sha{$target} = $s;
}
close $map;

open my $in, '<', $file or die "cannot open $file: $!";
my @lines = <$in>;
close $in;

my $tag_version = $ENV{TAG};
$tag_version =~ s/^v//;
my $write_version = $tag_version ne $ENV{NEW_VERSION};
my $has_version = grep { /^\s*version "[^"]*"\s*$/ } @lines;
if ($write_version && !$has_version) {
    for my $i (0..$#lines) {
        if ($lines[$i] =~ /^\s*license /) {
            splice @lines, $i + 1, 0, "  version \"$ENV{NEW_VERSION}\"\n";
            last;
        }
    }
}

my $pending;
for my $line (@lines) {
    if ($write_version && $line =~ /^(\s*)version "[^"]*"\s*$/) {
        $line = "$1version \"$ENV{NEW_VERSION}\"\n";
    }
    elsif ($line =~ /^(\s*)url "https:\/\/github\.com\/[^"]+-([a-z0-9]+-[a-z0-9]+)\.tar\.gz"\s*$/) {
        my ($indent, $target) = ($1, $2);
        if (exists $url{$target}) {
            $line = "$indent" . "url \"$url{$target}\"\n";
            $pending = $target;
        }
    }
    elsif (defined $pending && $line =~ /^(\s*)sha256 "[0-9a-f]{64}"\s*$/) {
        $line = "$1" . "sha256 \"$sha{$pending}\"\n";
        undef $pending;
    }
}

@lines = grep { !/^\s*version "[^"]*"\s*$/ } @lines if !$write_version;

open my $out, '>', $file or die "cannot write $file: $!";
print {$out} @lines;
close $out;
PERL

# --- 7. Summary ----------------------------------------------------------------------

echo
echo "Updated Formula/${FORMULA}.rb to ${NEW_VERSION} (release ${TAG})."
echo "Every referenced archive was downloaded and verified against the published checksum:"
while IFS=$'\t' read -r target url sha
do
  echo "  ${target}: ${sha}"
done <"${MAP_FILE}"
echo "Release: https://github.com/${REPO}/releases/tag/${TAG}"
