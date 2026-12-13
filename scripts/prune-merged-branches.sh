#!/usr/bin/env bash
#
# Automatically prune merged local and remote (origin) branches using git and GitHub CLI (gh).

set -euo pipefail

BASE_BRANCH="main"
DRY_RUN=false
PRUNE_LOCAL=true
PRUNE_REMOTE=true
PROTECTED_EXTRA=()

usage() {
  cat <<'EOF'
Usage: bash scripts/prune-merged-branches.sh [options]

Automatically prune merged local and remote branches using GitHub CLI (gh).

Options:
  -b, --base <branch>     Base branch to check merges against (default: main)
      --local-only        Only prune local branches
      --remote-only       Only prune remote (origin) branches
  -p, --protect <branch>  Additional branch name to protect (repeatable)
  -n, --dry-run           Preview branches that would be deleted without deleting
  -h, --help              Show this help message and exit
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -b|--base)
      if [[ $# -lt 2 ]]; then
        echo "Error: Option '$1' requires a branch argument." >&2
        exit 1
      fi
      BASE_BRANCH="$2"
      shift 2
      ;;
    --local-only)
      PRUNE_REMOTE=false
      shift
      ;;
    --remote-only)
      PRUNE_LOCAL=false
      shift
      ;;
    -p|--protect)
      if [[ $# -lt 2 ]]; then
        echo "Error: Option '$1' requires a branch argument." >&2
        exit 1
      fi
      PROTECTED_EXTRA+=("$2")
      shift 2
      ;;
    -n|--dry-run)
      DRY_RUN=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if ! command -v gh >/dev/null 2>&1; then
  echo "Error: GitHub CLI (gh) is required but not installed." >&2
  exit 1
fi

if ! gh auth status >/dev/null 2>&1; then
  echo "Error: GitHub CLI is not authenticated. Run 'gh auth login' first." >&2
  exit 1
fi

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Error: Must be run inside a git repository." >&2
  exit 1
fi

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
IS_DIRTY=false
if [[ -n "$(git status --porcelain)" ]]; then
  IS_DIRTY=true
fi

if [[ "$DRY_RUN" == false && "$PRUNE_LOCAL" == true ]]; then
  if [[ "$CURRENT_BRANCH" != "$BASE_BRANCH" ]]; then
    if [[ "$IS_DIRTY" == true ]]; then
      echo "❌ Uncommitted changes on $CURRENT_BRANCH. Commit or stash before pruning." >&2
      exit 1
    fi
    git checkout "$BASE_BRANCH"
  fi
  git pull --prune origin "$BASE_BRANCH"
elif [[ "$DRY_RUN" == false ]]; then
  git fetch --prune origin "$BASE_BRANCH"
else
  echo "🔍 Dry-run against origin/${BASE_BRANCH} (no branches will be deleted)..."
fi

REPO="$(gh repo view --json nameWithOwner --jq '.nameWithOwner')"
OPEN_PRS="$(gh pr list -R "$REPO" --state open --limit 1000 --json headRefName --jq '.[].headRefName')"
MERGED_PRS="$(gh pr list -R "$REPO" --state merged --limit 1000 --json number,headRefName,headRefOid,baseRefName \
  --jq '.[] | "\(.headRefName)|\(.headRefOid)|\(.baseRefName)|\(.number)"')"
GH_BRANCHES="$(gh api --paginate "repos/${REPO}/branches" \
  --jq '.[] | "\(.name)\t\(.commit.sha)\t\(.protected)"')"
GH_PROTECTED="$(awk -F '\t' '$3 == "true" { print $1 }' <<< "$GH_BRANCHES")"
BASE_SHA="$(awk -F '\t' -v base="$BASE_BRANCH" '$1 == base { print $2; exit }' <<< "$GH_BRANCHES")"
WORKTREE_BRANCHES="$(git worktree list --porcelain | sed -n 's|^branch refs/heads/||p')"

is_protected_or_open() {
  local branch="$1"
  local extra
  case "$branch" in
    "$BASE_BRANCH"|main|gh-pages|HEAD)
      return 0
      ;;
  esac
  for extra in ${PROTECTED_EXTRA[@]+"${PROTECTED_EXTRA[@]}"}; do
    if [[ "$branch" == "$extra" ]]; then
      return 0
    fi
  done
  if [[ -n "$GH_PROTECTED" ]] && grep -qxF "$branch" <<< "$GH_PROTECTED"; then
    return 0
  fi
  if [[ -n "$OPEN_PRS" ]] && grep -qxF "$branch" <<< "$OPEN_PRS"; then
    return 0
  fi
  return 1
}

is_checked_out_in_other_worktree() {
  local branch="$1"
  [[ "$branch" == "$CURRENT_BRANCH" ]] && return 1
  [[ -n "$WORKTREE_BRANCHES" ]] && grep -qxF "$branch" <<< "$WORKTREE_BRANCHES"
}

matches_merged_pr() {
  local branch="$1"
  local sha="$2"
  local pr_branch pr_oid pr_base pr_num
  while IFS='|' read -r pr_branch pr_oid pr_base pr_num; do
    [[ -n "$pr_branch" ]] || continue
    [[ "$pr_branch" == "$branch" && "$pr_base" == "$BASE_BRANCH" ]] || continue
    if [[ "$sha" == "$pr_oid" ]] || git merge-base --is-ancestor "$sha" "$pr_oid" 2>/dev/null; then
      printf '%s\n' "$pr_num"
      return 0
    fi
  done <<< "$MERGED_PRS"
  return 1
}

PRUNED_LOCAL=0
PRUNED_REMOTE=0
REMOTE_BASE_REF="refs/remotes/origin/${BASE_BRANCH}"

# 1. Local branches
if [[ "$PRUNE_LOCAL" == true ]]; then
  while IFS='|' read -r branch sha track; do
    [[ -n "$branch" ]] || continue
    is_protected_or_open "$branch" && continue
    is_checked_out_in_other_worktree "$branch" && continue
    if [[ "$branch" == "$CURRENT_BRANCH" && "$IS_DIRTY" == true ]]; then
      continue
    fi

    reason=""
    delete_flag="-d"
    if pr_num="$(matches_merged_pr "$branch" "$sha")"; then
      reason="merged PR #${pr_num}"
      delete_flag="-D"
    elif [[ "$track" == *"[gone]"* ]]; then
      reason="upstream gone"
      delete_flag="-D"
    elif git merge-base --is-ancestor "$sha" "$REMOTE_BASE_REF" 2>/dev/null; then
      reason="merged into origin/${BASE_BRANCH}"
      delete_flag="-d"
    fi

    [[ -n "$reason" ]] || continue

    PRUNED_LOCAL=$((PRUNED_LOCAL + 1))
    if [[ "$DRY_RUN" == true ]]; then
      echo "  [dry-run] Would delete local branch: ${branch} (${reason})"
    else
      git branch "$delete_flag" "$branch"
      echo "  Deleted local branch: ${branch} (${reason})"
    fi
  done < <(git for-each-ref --format='%(refname:short)|%(objectname)|%(upstream:track)' refs/heads)
fi

# 2. Remote origin branches (queried live from GitHub via gh)
if [[ "$PRUNE_REMOTE" == true ]]; then
  while IFS=$'\t' read -r branch sha gh_protected; do
    [[ -n "$branch" ]] || continue
    [[ "$gh_protected" == "true" ]] && continue
    is_protected_or_open "$branch" && continue

    reason=""
    if pr_num="$(matches_merged_pr "$branch" "$sha")"; then
      reason="merged PR #${pr_num}"
    elif git merge-base --is-ancestor "$sha" "$REMOTE_BASE_REF" 2>/dev/null; then
      reason="merged into origin/${BASE_BRANCH}"
    elif [[ -n "$BASE_SHA" ]]; then
      compare_status="$(gh api "repos/${REPO}/compare/${BASE_SHA}...${sha}" --jq '.status' 2>/dev/null || true)"
      if [[ "$compare_status" == "identical" || "$compare_status" == "behind" ]]; then
        reason="status: ${compare_status} vs ${BASE_BRANCH}"
      fi
    fi

    [[ -n "$reason" ]] || continue

    PRUNED_REMOTE=$((PRUNED_REMOTE + 1))
    if [[ "$DRY_RUN" == true ]]; then
      echo "  [dry-run] Would delete remote branch: origin/${branch} (${reason})"
    else
      gh api -X DELETE "repos/${REPO}/git/refs/heads/${branch}" >/dev/null
      echo "  Deleted remote branch: origin/${branch} (${reason})"
    fi
  done <<< "$GH_BRANCHES"
fi

if [[ "$DRY_RUN" == false && "$PRUNED_REMOTE" -gt 0 ]]; then
  git fetch --prune origin
fi

if [[ "$PRUNED_LOCAL" -eq 0 && "$PRUNED_REMOTE" -eq 0 ]]; then
  echo "✅ Already clean! No merged branches to prune."
elif [[ "$DRY_RUN" == true ]]; then
  echo "🔍 Dry-run summary: ${PRUNED_LOCAL} local branch(es), ${PRUNED_REMOTE} remote branch(es)."
else
  echo "✅ Pruned ${PRUNED_LOCAL} local branch(es) and ${PRUNED_REMOTE} remote branch(es)."
fi
