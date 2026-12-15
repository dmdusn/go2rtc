#!/usr/bin/env bash
# Keep master in step with https://github.com/bhamiltoncx/go2rtc.
#
# What this does, in plain terms:
#   - Nothing, when master already has upstream.
#   - Fast-forward master, only when master has no commits of its own,
#     then start the GHCR image build. A push made with GITHUB_TOKEN does
#     not start other workflows by itself, so the build is started here.
#   - Otherwise open or update ONE pull request on branch sync/upstream.
#     A clean merge is ready to merge. Merging it (use "Create a merge
#     commit") updates master and GitHub builds the image.
#     A conflict becomes a draft note on that same pull request. Master
#     is not changed and the image is not rebuilt. The job still exits 0
#     so it does not fail every week; the open pull request is the signal.
#
# The branch sync/upstream is rebuilt by this script. Do not add commits
# to it; the next run replaces them.
#
# Needs Settings → Actions → General →
# "Allow GitHub Actions to create and approve pull requests".
#
# SYNC_DRY_RUN=1 does the local git work and prints the gh/push commands
# without running them. UPSTREAM_URL overrides the upstream remote.

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/bhamiltoncx/go2rtc.git}"
BRANCH="sync/upstream"
NOTICE=".github/UPSTREAM_SYNC.md"

export GIT_MERGE_AUTOEDIT=no
export GIT_EDITOR=true

command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }
command -v gh >/dev/null || { echo "gh is required" >&2; exit 1; }

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

summarize() {
  printf '%s\n' "$1"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"
  fi
}

run_gh() {
  if [[ "${SYNC_DRY_RUN:-}" == 1 ]]; then
    printf 'DRY gh' >&2
    printf ' %q' "$@" >&2
    printf '\n' >&2
    return 0
  fi
  gh "$@"
}

push_ref() {
  if [[ "${SYNC_DRY_RUN:-}" == 1 ]]; then
    printf 'DRY push' >&2
    printf ' %q' "$@" >&2
    printf '\n' >&2
    return 0
  fi
  git push "$@"
}

# The only update of master in this script. Used when upstream is strictly ahead.
push_master() {
  push_ref origin HEAD:master
}

image_name() {
  printf 'ghcr.io/%s' "$(printf '%s' "${GITHUB_REPOSITORY:-dmdusn/go2rtc}" | tr '[:upper:]' '[:lower:]')"
}

# Print "number STATE" for the latest pull request from sync/upstream, or nothing.
find_pr() {
  local json
  json="$(run_gh pr list --head "$BRANCH" --base master --state all --limit 1 --json number,state)"
  if [[ "${SYNC_DRY_RUN:-}" == 1 ]]; then
    return 0
  fi
  printf '%s' "$json" | jq -r 'if length == 0 then "" else "\(.[0].number) \(.[0].state)" end'
}

pr_is_draft() {
  local number="$1" json
  json="$(run_gh pr view "$number" --json isDraft)"
  if [[ "${SYNC_DRY_RUN:-}" == 1 ]]; then
    printf 'false'
    return 0
  fi
  printf '%s' "$json" | jq -r '.isDraft'
}

# want_draft is "true" or "false". pushed is "1" when this run changed the branch.
ensure_pr() {
  local want_draft="$1" title="$2" body_file="$3" pushed="$4" comment="$5"
  local info number state draft
  info="$(find_pr)"
  if [[ -z "$info" || "${info#* }" == "MERGED" ]]; then
    if [[ "$want_draft" == "true" ]]; then
      run_gh pr create --base master --head "$BRANCH" --title "$title" --body-file "$body_file" --draft
    else
      run_gh pr create --base master --head "$BRANCH" --title "$title" --body-file "$body_file"
    fi
    summarize "Opened a pull request: ${title}"
    return 0
  fi
  number="${info%% *}"
  state="${info#* }"
  if [[ "$state" == "CLOSED" ]]; then
    run_gh pr reopen "$number"
    summarize "Reopened pull request #${number}."
  fi
  draft="$(pr_is_draft "$number")"
  if [[ "$pushed" == 1 ]]; then
    run_gh pr edit "$number" --title "$title" --body-file "$body_file"
    run_gh pr comment "$number" --body "$comment"
  fi
  if [[ "$want_draft" == "true" && "$draft" == "false" ]]; then
    run_gh pr ready "$number" --undo
  elif [[ "$want_draft" == "false" && "$draft" == "true" ]]; then
    run_gh pr ready "$number"
  fi
  summarize "Pull request #${number} is up to date (${title})."
}

# True when origin/sync/upstream already has this tree and already contains master.
remote_is_current() {
  local tree="$1"
  git rev-parse --verify --quiet "refs/remotes/origin/${BRANCH}" >/dev/null || return 1
  [[ "$(git rev-parse "origin/${BRANCH}^{tree}")" == "$tree" ]] || return 1
  git merge-base --is-ancestor origin/master "origin/${BRANCH}"
}

push_sync_branch() {
  if git rev-parse --verify --quiet "refs/remotes/origin/${BRANCH}" >/dev/null; then
    push_ref --force-with-lease="refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}" -u origin "HEAD:${BRANCH}"
  else
    push_ref -u origin "HEAD:${BRANCH}"
  fi
  if [[ "${SYNC_DRY_RUN:-}" != 1 ]]; then
    git fetch origin "${BRANCH}"
  fi
}

close_sync_pr() {
  local info number state
  info="$(find_pr)"
  if [[ -z "$info" ]]; then
    return 0
  fi
  number="${info%% *}"
  state="${info#* }"
  if [[ "$state" == "OPEN" ]]; then
    run_gh pr close "$number" --comment "Master already contains bhamiltoncx/go2rtc. Closing this sync pull request."
    summarize "Closed pull request #${number} because master is up to date."
  fi
}

write_notice() {
  local up_full="$1" up_short="$2" master_sha="$3" files="$4" image
  image="$(image_name)"
  {
    printf '%s\n\n' "# Upstream sync is blocked"
    printf '%s\n\n' "The weekly sync could not combine this fork with [bhamiltoncx/go2rtc](https://github.com/bhamiltoncx/go2rtc)."
    printf -- '- Upstream commit: [`%s`](https://github.com/bhamiltoncx/go2rtc/commit/%s)\n' "$up_short" "$up_full"
    printf -- '- This fork'\''s master: `%s`\n\n' "$master_sha"
    printf 'Master was not changed. The Unraid image `%s` was not rebuilt. The server keeps running the image it already has.\n\n' "$image"
    printf '%s\n\n' "Git could not combine these files:"
    while IFS= read -r f; do
      [[ -z "$f" ]] && continue
      printf -- '- `%s`\n' "$f"
    done <<< "$files"
    printf '\n%s\n\n' "This usually means bhamiltoncx rewrote history (the same Nest changes were rebased onto a newer go2rtc), so git sees two copies of one change."
    printf '%s\n\n' "What to do: someone needs to update the fork the way the last sync did, keeping the GHCR workflow in \`.github/workflows/docker-ghcr.yml\`. Do not merge this pull request. The file you are reading is only the note. Merging it does not update go2rtc."
    printf '%s\n' "Next week's run updates this note if upstream moves. If the merge becomes clean, the same pull request turns into a normal sync you can merge."
  } > "$NOTICE"
}

body_blocked() {
  local file="$1"
  cp "$NOTICE" "$file"
  {
    echo
    if [[ -n "${GITHUB_RUN_ID:-}" && -n "${GITHUB_REPOSITORY:-}" ]]; then
      echo "Workflow run: https://github.com/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
      echo
    fi
    echo "Use this pull request as the reminder. Leave it as a draft until it becomes a normal sync."
  } >> "$file"
}

body_clean() {
  local file="$1" up_full="$2" up_short="$3" image log count
  image="$(image_name)"
  log="$(git log --oneline --no-decorate origin/master..upstream/master | head -n 20)"
  count="$(git rev-list --count origin/master..upstream/master)"
  {
    printf 'This brings master up to date with [bhamiltoncx/go2rtc](https://github.com/bhamiltoncx/go2rtc) at [`%s`](https://github.com/bhamiltoncx/go2rtc/commit/%s).\n\n' "$up_short" "$up_full"
    printf 'The merge was clean. Merging this pull request updates the code, and GitHub then builds `%s`.\n\n' "$image"
    printf '%s\n\n' "After the new image is published, update the container on Unraid and check that the Nest cameras still stream."
    printf '%s\n\n' "Merge with **Create a merge commit**. Squash or rebase hides the upstream history, and the next weekly sync can then conflict on changes you already have."
    printf 'This branch is rebuilt every week. Commits added directly to `%s` are replaced on the next run.\n\n' "$BRANCH"
    printf '%s\n\n' "Commits not yet on master:"
    printf '```\n%s\n```\n' "$log"
    if [[ "$count" -gt 20 ]]; then
      printf '\n... and more. See the compare link.\n'
    fi
  } > "$file"
}

if git remote get-url upstream >/dev/null 2>&1; then
  git remote set-url upstream "$UPSTREAM_URL"
else
  git remote add upstream "$UPSTREAM_URL"
fi

git fetch upstream master
git fetch origin master
# The sync branch does not exist until the first week that needs a pull request.
git fetch origin "${BRANCH}" 2>/dev/null || true
git checkout -B master origin/master

up_full="$(git rev-parse upstream/master)"
up_short="$(git rev-parse --short=12 upstream/master)"
master_sha="$(git rev-parse --short=12 HEAD)"

if git merge-base --is-ancestor upstream/master HEAD; then
  summarize "master already contains bhamiltoncx/go2rtc (${up_short}). Nothing to merge."
  close_sync_pr
  exit 0
fi

if git merge-base --is-ancestor HEAD upstream/master; then
  git merge --ff-only upstream/master
  summarize "Fast-forwarded master to bhamiltoncx/go2rtc (${up_short})."
  push_master
  # GITHUB_TOKEN pushes do not start workflows. Start the image build explicitly.
  run_gh workflow run docker-ghcr.yml --ref master
  summarize "Started the GHCR image build from master."
  close_sync_pr
  exit 0
fi

git checkout -B "${BRANCH}" origin/master
body="$(mktemp)"
trap 'rm -f "$body"' EXIT

if git merge --no-edit upstream/master; then
  tree="$(git rev-parse 'HEAD^{tree}')"
  pushed=1
  if remote_is_current "$tree"; then
    git reset --hard "origin/${BRANCH}"
    pushed=0
    summarize "Sync branch already matches upstream ${up_short}."
  else
    push_sync_branch
    summarize "Updated ${BRANCH} with a clean merge of upstream ${up_short}."
  fi
  body_clean "$body" "$up_full" "$up_short"
  ensure_pr "false" "Sync upstream bhamiltoncx/go2rtc" "$body" "$pushed" \
    "Updated the clean merge to upstream \`${up_short}\`. Master was not changed. Merge this pull request when you want the new image."
  exit 0
fi

files="$(git diff --name-only --diff-filter=U | sort || true)"
git merge --abort || true
git checkout -B "${BRANCH}" origin/master
if [[ -z "$files" ]]; then
  summarize "The merge failed before any conflicted files were listed. Master was not changed."
  exit 1
fi

write_notice "$up_full" "$up_short" "$master_sha" "$files"
git add "$NOTICE"
tree="$(git write-tree)"
pushed=1
if remote_is_current "$tree"; then
  git reset --hard "origin/${BRANCH}"
  pushed=0
  summarize "Conflict with upstream ${up_short} is unchanged. Master was not changed."
else
  git commit -m "Note an upstream sync conflict" -m "Master was not changed. This branch only records that the weekly sync could not merge bhamiltoncx/go2rtc (${up_short})."
  push_sync_branch
  summarize "Recorded a conflict with upstream ${up_short}. Master was not changed."
fi

body_blocked "$body"
ensure_pr "true" "Upstream sync is blocked (do not merge)" "$body" "$pushed" \
  "Still blocked on upstream \`${up_short}\`. Master was not changed and the image was not rebuilt."
exit 0
