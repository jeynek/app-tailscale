#!/usr/bin/env bash
set -euo pipefail

: "${UPSTREAM_REPO:=hassio-addons/app-tailscale}"
: "${UPSTREAM_URL:=https://github.com/${UPSTREAM_REPO}.git}"
: "${BRANCH:=main}"
: "${DRY_RUN:=true}"
: "${GITHUB_REPOSITORY:=jeynek/app-tailscale}"
: "${GH_REPO:=${GITHUB_REPOSITORY}}"

log() {
  printf '%s\n' "$*"
}

read_config_version() {
  local path="$1"
  sed -n 's/^version:[[:space:]]*//p' "$path" | head -n 1 | tr -d '[:space:]'
}

set_config_version() {
  local path="$1"
  local version="$2"
  python3 - "$path" "$version" <<'PY'
import re
import sys

path, version = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as fh:
    data = fh.read()
updated, count = re.subn(r"(?m)^version:[^\n]*$", f"version: {version}", data, count=1)
if count != 1:
    sys.exit(f"version line not found in {path}")
with open(path, "w", encoding="utf-8") as fh:
    fh.write(updated)
PY
}

resolve_target() {
  local tag=""
  tag="$(gh api "repos/${UPSTREAM_REPO}/releases/latest" --jq '.tag_name // empty' 2>/dev/null || true)"

  if git remote get-url upstream >/dev/null 2>&1; then
    git remote set-url upstream "$UPSTREAM_URL"
  else
    git remote add upstream "$UPSTREAM_URL"
  fi
  git fetch --quiet --force upstream "+refs/heads/${BRANCH}:refs/remotes/upstream/${BRANCH}"
  git fetch --quiet --force --tags upstream >/dev/null 2>&1 || true

  if [ -n "$tag" ] && git rev-parse -q --verify "refs/tags/${tag}^{commit}" >/dev/null 2>&1; then
    TARGET_SHA="$(git rev-parse "refs/tags/${tag}^{commit}")"
    TARGET_LABEL="tag ${tag}"
  elif [ -n "$tag" ]; then
    if git fetch --force upstream "refs/tags/${tag}:refs/tags/${tag}" >/dev/null 2>&1; then
      TARGET_SHA="$(git rev-parse "refs/tags/${tag}^{commit}")"
      TARGET_LABEL="tag ${tag}"
    else
      TARGET_SHA="$(git rev-parse "refs/remotes/upstream/${BRANCH}")"
      TARGET_LABEL="upstream/${BRANCH}"
    fi
  else
    TARGET_SHA="$(git rev-parse "refs/remotes/upstream/${BRANCH}")"
    TARGET_LABEL="upstream/${BRANCH}"
  fi
}

create_issue() {
  local title="$1"
  local body="$2"
  local existing=""
  existing="$(gh issue list --repo "$GH_REPO" --state open --limit 100 --json number,title 2>/dev/null \
    | jq -r --arg t "$title" '[.[] | select(.title == $t) | .number][0] // empty' 2>/dev/null || true)"
  if [ -n "$existing" ]; then
    log "Open issue #${existing} already exists; adding a comment"
    gh issue comment "$existing" --repo "$GH_REPO" --body "$body" >/dev/null 2>&1 || true
    return 0
  fi
  local url=""
  if url="$(gh issue create --repo "$GH_REPO" --title "$title" --body "$body" 2>/dev/null)"; then
    log "Created issue: ${url}"
  else
    log "WARN: failed to create issue: ${title}"
  fi
}

issue_body() {
  local reason="$1"
  local run_url="${GITHUB_SERVER_URL:-https://github.com}/${GH_REPO}/actions/runs/${GITHUB_RUN_ID:-unknown}"
  cat <<EOF
Automated upstream sync could not complete for \`${UPSTREAM_REPO}\` (${TARGET_LABEL}, \`${TARGET_SHA}\`).

Reason: ${reason}

The merge was aborted and no upstream changes were pushed. Our customizations (armv7 build, extra Serve/Funnel ports, automatic LAN forwarding, Tailscale interface binding fix, update workflow) were left untouched.

Workflow run: ${run_url}

Resolve manually by merging \`${TARGET_LABEL}\` into \`${BRANCH}\`, preserving the customizations, then re-run this workflow.
EOF
}

verify_preserved() {
  local ok=true
  local f

  require_pattern() {
    local file="$1" pattern="$2" description="$3"
    if ! grep -qE "$pattern" "$file"; then
      log "ERROR: ${file} lost ${description}"
      ok=false
    fi
  }

  if [ ! -f tailscale/config.yaml ] || [ ! -f tailscale/build.yaml ] || [ ! -f tailscale/Dockerfile ]; then
    log "ERROR: core add-on files are missing after merge"
    return 1
  fi

  require_pattern tailscale/config.yaml '^[[:space:]]*-[[:space:]]*armv7[[:space:]]*$' 'armv7 architecture'
  require_pattern tailscale/config.yaml '^[[:space:]]*local_forwarding:[[:space:]]*$' 'local_forwarding option'
  require_pattern tailscale/config.yaml '^[[:space:]]*proxy_and_funnel_port2:' 'extra port 2 option'
  require_pattern tailscale/config.yaml '^[[:space:]]*proxy_and_funnel_port3:' 'extra port 3 option'
  require_pattern tailscale/config.yaml '^[[:space:]]*share_homeassistant:' 'share_homeassistant option'
  require_pattern tailscale/config.yaml "^[[:space:]]*url:[[:space:]]*https://github\.com/jeynek/app-tailscale/?[[:space:]]*$" 'fork repository URL'
  require_pattern tailscale/build.yaml '^[[:space:]]*armv7:[[:space:]]+ghcr\.io/jeynek/armv7-hassio-addons-base:' 'armv7 base image'
  require_pattern tailscale/Dockerfile 'BUILD_ARCH\}" = "armv7"' 'armv7 Dockerfile architecture mapping'
  require_pattern tailscale/Dockerfile 'ARCH="arm"' 'armv7 Tailscale archive mapping'
  require_pattern tailscale/Dockerfile '^ARG TAILSCALE_VERSION=' 'Tailscale version build argument'

  for f in \
    repository.yaml \
    .github/workflows/update-tailscale.yaml \
    tailscale/rootfs/etc/s6-overlay/s6-rc.d/extra-serve/run \
    tailscale/rootfs/etc/s6-overlay/s6-rc.d/local-dnat/run \
    tailscale/rootfs/etc/s6-overlay/s6-rc.d/local-dnat/finish; do
    if [ ! -f "$f" ]; then
      log "ERROR: required customization file is missing after merge: ${f}"
      ok=false
    fi
  done

  if [ -f tailscale/rootfs/etc/s6-overlay/s6-rc.d/tailscaled/run ]; then
    require_pattern tailscale/rootfs/etc/s6-overlay/s6-rc.d/tailscaled/run \
      '^export TS_SERVE_ALLOW_ALL_INTERFACES=true$' 'TS_SERVE_ALLOW_ALL_INTERFACES export'
  else
    log "ERROR: tailscaled/run is missing after merge"
    ok=false
  fi

  if [ -f tailscale/rootfs/etc/s6-overlay/s6-rc.d/local-dnat/run ]; then
    require_pattern tailscale/rootfs/etc/s6-overlay/s6-rc.d/local-dnat/run \
      'NAT_CHAIN="LOCAL-DNAT"' 'LOCAL-DNAT chain'
    require_pattern tailscale/rootfs/etc/s6-overlay/s6-rc.d/local-dnat/run \
      'detect_source_address' 'automatic LAN address detection'
  else
    log "ERROR: local-dnat/run is missing after merge"
    ok=false
  fi

  # Validate shell syntax of all bashio/shell scripts in the app rootfs.
  while IFS= read -r f; do
    if head -n 1 "$f" | grep -qE '^#!.*(bash|sh)' && ! bash -n "$f"; then
      log "ERROR: shell syntax check failed after merge: ${f}"
      ok=false
    fi
  done < <(find tailscale/rootfs -type f \( -name run -o -name finish -o -name '*.sh' \) 2>/dev/null)

  [ "$ok" = true ]
}

run_dry_run() {
  resolve_target
  local current_version
  current_version="$(read_config_version tailscale/config.yaml)"

  log "Dry-run: upstream ${UPSTREAM_REPO} latest target ${TARGET_LABEL} (${TARGET_SHA})"
  log "Dry-run: current fork version ${current_version}"

  if git merge-base --is-ancestor "$TARGET_SHA" HEAD; then
    log "Dry-run: ${TARGET_LABEL} is already merged; no-upstream-merge needed"
  else
    log "Dry-run: would merge ${TARGET_LABEL} into ${BRANCH} (preserving version ${current_version})"
    if git merge-tree --write-tree HEAD "$TARGET_SHA" >/dev/null 2>&1; then
      log "Dry-run: merge simulation clean"
    else
      log "Dry-run: merge simulation CONFLICT (apply run would abort, open an issue, and fail)"
    fi
  fi
}

run_apply() {
  resolve_target
  local current_version
  current_version="$(read_config_version tailscale/config.yaml)"
  log "Apply: upstream ${UPSTREAM_REPO} target ${TARGET_LABEL} (${TARGET_SHA}); fork version ${current_version}"

  if git merge-base --is-ancestor "$TARGET_SHA" HEAD; then
    log "${TARGET_LABEL} is already merged into ${BRANCH}; nothing to do"
    exit 0
  fi

  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

  log "Merging ${TARGET_LABEL} (${TARGET_SHA}) into ${BRANCH}..."
  local merge_rc=0
  set +e
  git merge --no-commit --no-ff "$TARGET_SHA"
  merge_rc=$?
  set -e
  if [ "$merge_rc" -ne 0 ]; then
    git merge --abort 2>/dev/null || true
    local title="Auto-upstream merge conflict: ${UPSTREAM_REPO} ${TARGET_LABEL}"
    create_issue "$title" "$(issue_body "git merge reported conflicts; merge aborted.")"
    log "ERROR: merge conflict while merging ${TARGET_LABEL}; aborted"
    exit 1
  fi

  # Keep the fork's add-on version; it is managed separately (update-tailscale workflow).
  set_config_version tailscale/config.yaml "$current_version"
  git add -- tailscale/config.yaml

  if ! verify_preserved; then
    git merge --abort 2>/dev/null || true
    local title="Auto-upstream verification failed: ${UPSTREAM_REPO} ${TARGET_LABEL}"
    create_issue "$title" "$(issue_body "post-merge customization verification failed; merge aborted.")"
    log "ERROR: merge verification failed for ${TARGET_LABEL}; aborted"
    exit 1
  fi

  git commit -m "Auto-follow upstream ${UPSTREAM_REPO} ${TARGET_LABEL} [skip ci]"

  if ! git push origin "HEAD:${BRANCH}"; then
    local title="Auto-upstream push failed: ${UPSTREAM_REPO} ${TARGET_LABEL}"
    create_issue "$title" "$(issue_body "merge succeeded locally but git push failed.")"
    log "ERROR: failed to push merge commit for ${TARGET_LABEL}"
    exit 1
  fi
  log "Pushed upstream merge commit for ${TARGET_LABEL}: $(git rev-parse --short HEAD)"
}

if [ "$DRY_RUN" = "true" ]; then
  run_dry_run
else
  run_apply
fi
