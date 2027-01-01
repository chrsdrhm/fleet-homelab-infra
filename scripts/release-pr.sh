#!/usr/bin/env bash
# Keeps one open pull request that upgrades Fleet (plan Task 39): fleet.Dockerfile set to
# the newest release, on a branch named for it (fleet-release-<version>), with Claude's
# review in its body. The daily release check runs it. To complete the upgrade, merge that
# pull request (docs/upgrading-fleet.md). A newer release gets a new pull request, and the
# older one is closed, so each pull request is one release.
#
#   release-pr.sh open  <version> <title> <body-file>   the version's pull request: new,
#                                                       or its body updated; then close
#                                                       any other release's
#   release-pr.sh close "<comment>"                     close every open one
#   release-pr.sh show  [version]                       print the open ones' bodies (only
#                                                       that version's, if given)
#   release-pr.sh declined <version>                    print the number of that version's
#                                                       pull request if it was closed
#                                                       without merging (declined)
#   release-pr.sh earlier <from> <to> [--links]         print the reviews of the release
#                                                       pull requests after <from> and
#                                                       before <to> that never merged, as
#                                                       Markdown for the new one's body
#                                                       (--links: only a line per pull
#                                                       request, for a body too long)
#
# A newer release closes the older pull request, and its review is of the older range
# only. The new review reads every release in between, but it's a fresh, one-shot review
# that can leave out what the older one found, so the new pull request carries the older
# reviews (earlier), each folded, under its own. They're read from GitHub each time, so a
# body rebuilt later (after a failed review) still has them. checks/tests/test_release_pr.py
# runs this mode against a stubbed gh.
#
# Closing a pull request deletes its branch, unless someone other than a bot pushed to it:
# then the branch is kept, so that work isn't lost.
#
# With RELEASE_KIND=aurora, open, close, show and declined do the same for the Aurora MySQL
# version in fleet.tf (engine_version), on aurora-release-<version> branches. Each kind sees
# only its own pull requests. earlier is Fleet's only: Aurora's have no review.
#
# open and close need GH_TOKEN from the release GitHub App (Contents and Pull requests
# write): a pull request opened with the workflow's own token wouldn't start the plan and
# lint checks. show and declined only read. Needs GITHUB_REPOSITORY. Only pull requests from this
# repository's own release branches count: anyone can open one from a fork's branch
# of the same name, and this must never touch theirs.
set -euo pipefail

mode="${1:?mode}"
repo="${GITHUB_REPOSITORY:?}"
semver='^[0-9]+\.[0-9]+\.[0-9]+$'
kind="${RELEASE_KIND:-fleet}"
case "$kind" in
  fleet)
    name=Fleet file=fleet.Dockerfile
    edit() { sed -E "s|^FROM fleetdm/fleet:v[0-9]+\.[0-9]+\.[0-9]+$|FROM fleetdm/fleet:v$1|"; }
    ;;
  aurora)
    name="Aurora MySQL" file=fleet.tf
    edit() { sed -E "s|^( *engine_version *= *\"8\.0\.mysql_aurora\.)[0-9]+\.[0-9]+\.[0-9]+\"|\1$1\"|"; }
    ;;
  *)
    echo "RELEASE_KIND must be fleet or aurora (got '$kind')." >&2
    exit 2
    ;;
esac

# "<number> <branch>" for each open release pull request.
open_prs() {
  gh pr list --repo "$repo" --state open --limit 100 --json number,headRefName,isCrossRepository \
    | jq -r --arg kind "$kind" '.[] | select((.isCrossRepository | not) and (.headRefName | test("^" + $kind + "-release-[0-9]+\\.[0-9]+\\.[0-9]+$")))
      | "\(.number) \(.headRefName)"'
}

# Closes a release pull request with a comment. Its branch is deleted only if every commit
# on it (merges from main aside) is a bot's: the app's version change, never a person's.
close_pr() {
  local number="$1" branch="$2" comment="$3" people
  people=$(gh api "repos/$repo/compare/main...$branch" \
    --jq '[.commits[] | select((.parents | length) == 1) | .author.login // "" | select(endswith("[bot]") | not)] | length')
  if [ "$people" = 0 ]; then
    gh pr close "$number" --repo "$repo" --comment "$comment" --delete-branch > /dev/null
  else
    gh pr close "$number" --repo "$repo" --comment "$comment Its branch, \`$branch\`, is kept: it has commits beyond the version change." > /dev/null
  fi
  echo "Closed pull request #$number ($branch)."
}

case "$mode" in
  open)
    version="${2:?version}" title="${3:?title}" body="${4:?body file}"
    if [[ ! "$version" =~ $semver ]]; then
      echo "The version must look like 4.93.2 (got '$version')." >&2
      exit 2
    fi
    branch="$kind-release-$version"
    number=$(open_prs | awk -v b="$branch" '$2 == b { print $1 }')
    if [ -n "$number" ]; then
      gh pr edit "$number" --repo "$repo" --title "$title" --body-file "$body" > /dev/null
      echo "Updated pull request #$number."
    else
      # A fresh branch from main, replacing any left from an earlier pull request.
      main=$(gh api "repos/$repo/git/ref/heads/main" --jq .object.sha)
      if gh api "repos/$repo/git/ref/heads/$branch" > /dev/null 2>&1; then
        gh api -X PATCH "repos/$repo/git/refs/heads/$branch" -f sha="$main" -F force=true > /dev/null
      else
        gh api "repos/$repo/git/refs" -f ref="refs/heads/$branch" -f sha="$main" > /dev/null
      fi
      # Committed through the API, so the commit is the app's and signed by GitHub.
      current=$(gh api "repos/$repo/contents/$file?ref=$branch")
      old=$(jq -r .content <<< "$current" | base64 -d)
      new=$(edit "$version" <<< "$old")
      if [ "$new" = "$old" ]; then
        echo "$file on main is already on $version, or has no version to change." >&2
        exit 1
      fi
      gh api -X PUT "repos/$repo/contents/$file" \
        -f message="Upgrade $name to $version" -f branch="$branch" \
        -f sha="$(jq -r .sha <<< "$current")" \
        -f content="$(printf '%s\n' "$new" | base64 -w0)" > /dev/null
      url=$(gh pr create --repo "$repo" --base main --head "$branch" --title "$title" --body-file "$body")
      echo "$url"
      number="${url##*/}"
    fi
    # Any other release's pull request is superseded.
    open_prs | while read -r other other_branch; do
      if [ "$other" != "$number" ]; then
        close_pr "$other" "$other_branch" "Superseded by #$number: $name $version is out."
      fi
    done
    ;;
  close)
    comment="${2:?comment}"
    open_prs | while read -r number branch; do
      close_pr "$number" "$branch" "$comment"
    done
    ;;
  show)
    version="${2:-}"
    open_prs | while read -r number branch; do
      if [ -z "$version" ] || [ "$branch" = "$kind-release-$version" ]; then
        gh pr view "$number" --repo "$repo" --json body --jq .body
      fi
    done
    ;;
  declined)
    version="${2:?version}"
    gh pr list --repo "$repo" --state closed --head "$kind-release-$version" --limit 20 \
      --json number,mergedAt,isCrossRepository \
      --jq '[.[] | select((.isCrossRepository | not) and .mergedAt == null)] | first | .number // empty'
    ;;
  earlier)
    if [ "$kind" != fleet ]; then
      echo "earlier is for Fleet releases only." >&2
      exit 2
    fi
    from="${2:?from version}" to="${3:?to version}" links="${4:-}"
    if [[ ! "$from" =~ $semver ]] || [[ ! "$to" =~ $semver ]]; then
      echo "Versions must look like 4.93.2 (got '$from' and '$to')." >&2
      exit 2
    fi
    if [ -n "$links" ] && [ "$links" != --links ]; then
      echo "earlier takes only --links after the versions (got '$links')." >&2
      exit 2
    fi
    newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]; }
    # One line per pull request, "<version> <number>", oldest release first; the newest
    # pull request per version, if a version had more than one.
    gh pr list --repo "$repo" --state all --limit 1000 \
      --json number,headRefName,isCrossRepository,mergedAt \
      | jq -r '.[] | select((.isCrossRepository | not) and .mergedAt == null
          and (.headRefName | test("^fleet-release-[0-9]+\\.[0-9]+\\.[0-9]+$")))
        | "\(.headRefName | ltrimstr("fleet-release-")) \(.number)"' \
      | sort -k1,1V -k2,2nr | awk '!seen[$1]++' \
      | while read -r version number; do
          if ! newer "$version" "$from" || ! newer "$to" "$version"; then
            continue
          fi
          body=$(gh pr view "$number" --repo "$repo" --json body --jq .body)
          # Its own review only: from its heading to its marker. Older reviews it carried
          # are listed here on their own, so they aren't nested.
          review=$(awk '/^## Claude'"'"'s review: Fleet / { on = 1; next }
            /^<!-- release-review: / { on = 0 } /^## Earlier reviews/ { on = 0 } on' <<< "$body")
          if [ -z "$review" ]; then
            continue
          fi
          # The body is editable, so only a plain version range reaches the summary line.
          range=$(sed -n 's/^## Claude'"'"'s review: Fleet \([0-9]*\.[0-9]*\.[0-9]* to [0-9]*\.[0-9]*\.[0-9]*\)$/\1/p' <<< "$body" | head -n 1)
          label="#$number: Fleet ${range:-$version}"
          if [ -n "$links" ]; then
            printf -- '- %s\n' "$label"
            continue
          fi
          printf '<details><summary>%s</summary>\n\n' "$label"
          # It was posted sanitized, but the body is editable, so sanitize it again.
          "$(dirname "$0")/sanitize-markdown.sh" <<< "$review"
          printf '\n</details>\n\n'
        done
    ;;
  *)
    echo "Unknown mode: $mode" >&2
    exit 2
    ;;
esac
