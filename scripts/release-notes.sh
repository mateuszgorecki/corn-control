# shellcheck shell=bash
# Release notes for scripts/release.sh, sourced by it (and by scripts/tests/release-test.sh, which tests them
# alone): the pull requests merged since the previous release, one `- <title> (#N)` line each. No authors, no
# mentions and no contributor section: an `@` in a title becomes a fullwidth `＠`, which GitHub doesn't link.

# format_release_notes RANGE: reads `<merge commit SHA>\t<number>\t<title>` lines on stdin and prints the notes
# for the pull requests whose merge commit is one of the SHAs in RANGE (one per line), by number.
format_release_notes() {
  local range=$'\n'"$1"$'\n' oid number title lines=()
  while IFS=$'\t' read -r oid number title; do
    [[ "$number" =~ ^[0-9]+$ && -n "$oid" && "$range" == *$'\n'"$oid"$'\n'* ]] || continue
    lines+=("$number"$'\t'"- ${title//@/＠} (#$number)")
  done
  echo "## Changes"
  echo
  if (( ${#lines[@]} )); then
    printf '%s\n' "${lines[@]}" | sort -t $'\t' -k1,1n | cut -f2-
  else
    echo "- No pull requests merged since the previous release."
  fi
}

# release_notes HEAD: the notes for a release made at commit HEAD, asked from GitHub with `gh`: the latest
# release's tag and commit, then every merged pull request whose merge commit is in that commit..HEAD (all of
# HEAD's history when there is no release yet). Fails, saying why on stderr, when GitHub can't be asked or the
# latest release's commit isn't in HEAD's history.
release_notes() {
  local head="$1" answer prev_sha="" range prs
  if answer="$(gh api 'repos/{owner}/{repo}/releases/latest' --jq .tag_name 2>&1)"; then
    [[ -n "$answer" ]] || { echo "GitHub named no tag for the latest release" >&2; return 1; }
    prev_sha="$(gh api "repos/{owner}/{repo}/commits/$answer" --jq .sha 2>&1)" \
      || { echo "can't ask GitHub for the commit of $answer: $prev_sha" >&2; return 1; }
    git merge-base --is-ancestor "$prev_sha" "$head" 2>/dev/null \
      || { echo "the latest release $answer ($prev_sha) isn't in the history of $head" >&2; return 1; }
  elif [[ "$answer" != *"HTTP 404"* ]]; then
    echo "can't ask GitHub for the latest release: $answer" >&2
    return 1
  fi
  range="$(git rev-list "$head" ${prev_sha:+"^$prev_sha"})" || { echo "can't list the commits up to $head" >&2; return 1; }
  prs="$(gh pr list --state merged --limit 1000 --json number,title,mergeCommit \
    --jq '.[] | [(.mergeCommit.oid // ""), (.number | tostring), .title] | @tsv' 2>&1)" \
    || { echo "can't list the merged pull requests: $prs" >&2; return 1; }
  format_release_notes "$range" <<<"$prs"
}
