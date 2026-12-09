#!/usr/bin/env bash

set -euo pipefail

workflows=(
  .github/workflows/ci.yml
  .github/workflows/container-smoke.yml
  .github/workflows/vulnerability-scan.yml
  .github/workflows/release-pr.yml
  .github/workflows/release.yml
  .github/workflows/runner-smoke.yml
)

metadata_workflows=(
  .github/workflows/ci.yml
  .github/workflows/vulnerability-scan.yml
  .github/workflows/release-pr.yml
  .github/workflows/release.yml
  .github/workflows/runner-smoke.yml
)

fail() {
  printf 'workflow validation failed: %s\n' "$*" >&2
  exit 1
}

declare -A reviewed_versions
while IFS='=' read -r name value; do
  [[ -n "$name" ]] || continue
  reviewed_versions["$name"]="$value"
done < images/versions.env

while IFS='=' read -r name value; do
  [[ -n "${reviewed_versions[$name]:-}" ]] \
    || fail "Bake argument ${name} is missing from images/versions.env"
  [[ "$value" == "${reviewed_versions[$name]}" ]] \
    || fail "Bake argument ${name} must match images/versions.env"
done < <(awk '
  /^variable "/ { name = $2; gsub(/"/, "", name) }
  /^  default = "/ && (name ~ /_IMAGE$/ || name ~ /_VERSION$/) {
    value = $3; gsub(/"/, "", value); print name "=" value
  }
' images/docker-bake.hcl)

for dockerfile in images/go/Dockerfile images/go-node/Dockerfile \
  images/node/Dockerfile images/go-release/Dockerfile \
  images/postgis/Dockerfile images/redis/Dockerfile \
  images/rustfs/Dockerfile images/ryuk/Dockerfile; do
  image_arguments="$(sed -nE 's/^ARG ([A-Z_]+_IMAGE=.*)$/\1/p' "$dockerfile")"
  [[ -n "$image_arguments" ]] || fail "${dockerfile} must declare pinned upstream images"
  while IFS='=' read -r name value; do
    [[ "$value" =~ ^.+@sha256:[0-9a-f]{64}$ ]] \
      || fail "${dockerfile} argument ${name} must pin its image by digest"
    [[ "$value" == "${reviewed_versions[$name]:-}" ]] \
      || fail "${dockerfile} argument ${name} must match images/versions.env"
  done <<<"$image_arguments"
  while IFS='=' read -r name value; do
    [[ "$value" == "${reviewed_versions[$name]:-}" ]] \
      || fail "${dockerfile} argument ${name} must match images/versions.env"
  done < <(sed -nE 's/^ARG ([A-Z_]+_VERSION=.*)$/\1/p' "$dockerfile")
  if grep --extended-regexp --quiet \
    'COPY[[:space:]].*(\.git|\.env|package-lock\.json|go\.sum|/home/|/var/)' \
    "$dockerfile"; then
    fail "${dockerfile} must not copy repository or host material"
  fi
done

if grep --recursive --fixed-strings --quiet 'ghcr.io' images; then
  fail 'trusted runtime sources must not depend on GHCR'
fi

if ! docker buildx bake --file images/docker-bake.hcl --print \
  | grep --fixed-strings --quiet '"linux/amd64"'; then
  fail 'runtime image bake definition must target linux/amd64'
fi

job_block() {
  local workflow="$1"
  local job="$2"

  awk -v header="  ${job}:" '
    $0 == header { found = 1 }
    found && $0 != header && $0 ~ /^  [[:alnum:]_-]+:$/ { exit }
    found { print }
    END { if (!found) exit 1 }
  ' "$workflow"
}

assert_job_contains() {
  local workflow="$1"
  local job="$2"
  local expected="$3"
  local block

  block="$(job_block "$workflow" "$job")"
  grep --fixed-strings --quiet -- "$expected" <<<"$block" \
    || fail "${workflow} job ${job} must contain: ${expected}"
}

assert_job_excludes() {
  local workflow="$1"
  local job="$2"
  local forbidden="$3"
  local block

  block="$(job_block "$workflow" "$job")"
  if grep --fixed-strings --quiet -- "$forbidden" <<<"$block"; then
    fail "${workflow} job ${job} must not contain: ${forbidden}"
  fi
}

assert_workflow_contains() {
  local workflow="$1"
  local expected="$2"

  grep --fixed-strings --quiet -- "$expected" "$workflow" \
    || fail "${workflow} must contain: ${expected}"
}

assert_container_contract() {
  local workflow="$1"
  local job="$2"
  local image="$3"
  local minutes="$4"
  local seconds="$5"

  assert_job_contains "$workflow" "$job" "timeout-minutes: ${minutes}"
  assert_job_contains "$workflow" "$job" 'container:'
  assert_job_contains "$workflow" "$job" "image: ${image}"
  assert_job_contains "$workflow" "$job" 'HOME: /github/home'
  assert_job_contains "$workflow" "$job" "DUCTOR_JOB_TIMEOUT_SECONDS: \"${seconds}\""
}

if grep --fixed-strings --quiet 'github.repository_owner' "${workflows[@]}"; then
  fail 'workflows must not route by repository owner'
fi
if grep --extended-regexp --quiet \
  "github\.repository[[:space:]]*(==|!=)[[:space:]]*'[^']+'" \
  "${workflows[@]}"; then
  fail 'workflows must not route by a hard-coded repository name'
fi
if grep --extended-regexp --quiet \
  'RUNNER_NAME|hostname|[0-9]{1,3}(\.[0-9]{1,3}){3}|(^|[^[:alnum:]_-])/(home|var|etc|opt|srv|run|tmp)/' \
  README.md "${metadata_workflows[@]}"; then
  fail 'public files must not expose host metadata'
fi
if grep --extended-regexp --quiet \
  '^[[:space:]]{6}(group|labels):' \
  "${workflows[@]}"; then
  fail 'public jobs must route only through runs-on selectors'
fi

while IFS= read -r action_ref; do
  if [[ "$action_ref" == ./* ]]; then
    continue
  fi
  if [[ ! "$action_ref" =~ ^[^@]+@[0-9a-f]{40}$ ]]; then
    fail "third-party action is not pinned to an immutable SHA: ${action_ref}"
  fi
done < <(sed -nE 's/^[[:space:]]*uses:[[:space:]]+([^[:space:]]+).*/\1/p' .github/workflows/*.yml)

ci_workflow=.github/workflows/ci.yml
golangci_lint_version="$(sed -n 's/^GOLANGCI_LINT_VERSION=//p' images/versions.env)"
govulncheck_version="$(sed -n 's/^GOVULNCHECK_VERSION=//p' images/versions.env)"
[[ -n "$golangci_lint_version" && -n "$govulncheck_version" ]] \
  || fail 'the reviewed CI tool versions must be present'
assert_job_contains "$ci_workflow" full-hosted 'runs-on: ubuntu-latest'
assert_job_contains "$ci_workflow" full-hosted \
  "GOLANGCI_LINT_VERSION: v${golangci_lint_version}"
assert_job_contains "$ci_workflow" full-hosted \
  "GOVULNCHECK_VERSION: v${govulncheck_version}"
assert_job_contains "$ci_workflow" full-hosted \
  "NPM_VERSION: ${reviewed_versions[NPM_VERSION]}"
assert_job_contains "$ci_workflow" full-hosted \
  "node-version: \"${reviewed_versions[NODE_VERSION]}\""
assert_workflow_contains .github/workflows/validate.yml \
  "go-version: ${reviewed_versions[GO_VERSION]}"
assert_job_contains "$ci_workflow" full-hosted '- name: Fast CI'
assert_job_contains "$ci_workflow" full-hosted 'run: make ci-fast'
assert_job_contains "$ci_workflow" full-hosted 'files: ${{ inputs.codecov-files }}'
assert_job_excludes "$ci_workflow" full-hosted 'ductor.invalid/runtime/'
assert_job_excludes "$ci_workflow" full-hosted 'DUCTOR_JOB_TIMEOUT_SECONDS'
assert_job_contains "$ci_workflow" full-trusted 'runs-on: ductor-ci'
assert_container_contract "$ci_workflow" full-trusted \
  "\${{ format('ductor.invalid/runtime/{0}:v1', inputs.services && 'go-node-services' || (inputs.frontend && 'go-node' || 'go')) }}" \
  30 1800
assert_job_contains "$ci_workflow" full-trusted 'run: make ci-fast'
assert_job_contains "$ci_workflow" full-trusted 'run: make ci-full'
assert_job_contains "$ci_workflow" full-trusted 'files: ${{ inputs.codecov-files }}'
for forbidden in 'actions/setup-go@' 'actions/setup-node@' \
  'goreleaser/goreleaser-action@' 'ductor-ci bootstrap' 'npm install' 'go install' \
  'ductor run'; do
  assert_job_excludes "$ci_workflow" full-trusted "$forbidden"
done
assert_workflow_contains "$ci_workflow" 'description: Route every pull request to a GitHub-hosted runner'
assert_workflow_contains "$ci_workflow" "github.event_name != 'pull_request' || github.event.pull_request.base.ref == github.event.repository.default_branch"
for removed_input in golangci-lint-version govulncheck-version goreleaser \
  goreleaser-version node-version npm-version timeout-minutes; do
  if grep --extended-regexp --quiet "^[[:space:]]{6}${removed_input}:" "$ci_workflow"; then
    fail "${ci_workflow} must not expose tool version input ${removed_input}"
  fi
done

confined_input="$(awk '
  /^      confined:$/ { found = 1 }
  found && $0 != "      confined:" && /^      [[:alnum:]_-]+:$/ { exit }
  found { print }
' "$ci_workflow")"
test "$confined_input" = '      confined:
        description: Select the complete confined CI gates
        required: false
        type: boolean
        default: false' \
  || fail 'CI must expose only a default-false boolean confined selection'
ci_inputs="$(awk '
  /^    inputs:$/ { inputs = 1; next }
  inputs && /^    secrets:$/ { exit }
  inputs && /^      [[:alnum:]_-]+:$/ { print }
' "$ci_workflow")"
test "$ci_inputs" = '      codecov-files:
      confined:
      frontend:
      frontend-lockfile:
      hosted-pull-requests:
      services:
      upload-codecov:' \
  || fail 'CI inputs must retain the finite reviewed capabilities'
ci_jobs="$(awk '
  /^jobs:$/ { jobs = 1; next }
  jobs && /^  [[:alnum:]_-]+:$/ { print }
' "$ci_workflow")"
test "$ci_jobs" = '  full-hosted:
  full-trusted:
  core-gates:
  omarchy-qml:
  confined-complete:' \
  || fail 'CI must retain exactly the generic and four confined executions'

hosted_condition="if: \${{ github.event_name == 'pull_request' && (inputs.hosted-pull-requests || !github.event.repository.private || github.event.pull_request.head.repo.full_name != github.repository) }}"
test "$(job_block "$ci_workflow" full-hosted | sed -n 's/^    if: /if: /p')" = "$hosted_condition" \
  || fail 'hosted pull request routing must remain unchanged'
test "$(job_block "$ci_workflow" full-hosted | sed -n 's/^    name: /name: /p')" = 'name: full-hosted' \
  || fail 'hosted CI must retain the exact static full-hosted name'
trusted_condition="if: \${{ !inputs.confined && (github.event_name == 'push' || github.event_name == 'pull_request' || github.event_name == 'schedule' || github.event_name == 'workflow_dispatch') && (github.event_name == 'pull_request' || github.ref == format('refs/heads/{0}', github.event.repository.default_branch)) && (github.event_name != 'pull_request' || github.event.pull_request.base.ref == github.event.repository.default_branch) && (github.event_name != 'pull_request' || (!inputs.hosted-pull-requests && github.event.repository.private && github.event.pull_request.head.repo.full_name == github.repository)) }}"
test "$(job_block "$ci_workflow" full-trusted | sed -n 's/^    if: /if: /p')" = "$trusted_condition" \
  || fail 'generic trusted routing must exclude confined selection only'
confined_trust="github.event.repository.private && (github.event_name == 'push' || github.event_name == 'pull_request' || github.event_name == 'schedule' || github.event_name == 'workflow_dispatch') && (github.event_name == 'pull_request' || github.ref == format('refs/heads/{0}', github.event.repository.default_branch)) && (github.event_name != 'pull_request' || (github.event.pull_request.base.ref == github.event.repository.default_branch && !inputs.hosted-pull-requests && github.event.pull_request.head.repo.full_name == github.repository))"
for job in core-gates omarchy-qml confined-complete; do
  condition="if: \${{ inputs.confined && ${confined_trust} }}"
  if [[ "$job" == confined-complete ]]; then
    condition="if: \${{ always() && inputs.confined && ${confined_trust} }}"
  fi
  test "$(job_block "$ci_workflow" "$job" | sed -n 's/^    if: /if: /p')" = "$condition" \
    || fail "confined job ${job} must retain the exact private event trust guard"
  assert_job_contains "$ci_workflow" "$job" 'runs-on: ductor-ci'
  for forbidden in 'runs-on: ubuntu-latest' 'options:' 'permissions:' 'secrets.' \
    'codecov/' 'GITHUB_TOKEN' 'actions/setup-go@' 'actions/setup-node@' \
    'npm install' 'go install' 'docker.sock'; do
    assert_job_excludes "$ci_workflow" "$job" "$forbidden"
  done
  case "$job" in
    core-gates) minutes=60; seconds=3600 ;;
    omarchy-qml) minutes=10; seconds=600 ;;
    confined-complete) minutes=5; seconds=300 ;;
  esac
  assert_container_contract "$ci_workflow" "$job" \
    'ductor.invalid/runtime/zadok-ci:v1' "$minutes" "$seconds"
  actual_container="$(job_block "$ci_workflow" "$job" | awk '
    /^    container:$/ { container = 1 }
    container && $0 != "    container:" && /^    [[:alnum:]_-]+:$/ { exit }
    container { print }
  ')"
  expected_container="$(printf '    container:\n      image: ductor.invalid/runtime/zadok-ci:v1\n      env:\n        HOME: /github/home\n        DUCTOR_JOB_TIMEOUT_SECONDS: "%s"' "$seconds")"
  test "$actual_container" = "$expected_container" \
    || fail "confined job ${job} must retain only its exact runtime and container environment"
done

core_strategy="$(job_block "$ci_workflow" core-gates | awk '
  /^    strategy:$/ { strategy = 1 }
  strategy && $0 != "    strategy:" && /^    [[:alnum:]_-]+:$/ { exit }
  strategy { print }
')"
test "$core_strategy" = '    strategy:
      fail-fast: false
      matrix:
        include:
          - name: go-coverage
            target: ci-coverage
          - name: full-checks
            target: ci-full-checks' \
  || fail 'confined core matrix must retain both complete fixed gates without fail-fast'
assert_job_contains "$ci_workflow" core-gates "name: \${{ matrix.name }}"
assert_job_contains "$ci_workflow" omarchy-qml 'name: omarchy-qml'
test "$(job_block "$ci_workflow" confined-complete | sed -n 's/^    name: /name: /p')" = 'name: full-confined' \
  || fail 'confined aggregate must retain the exact static full-confined name'
assert_job_contains "$ci_workflow" confined-complete 'needs: [core-gates, omarchy-qml]'
assert_job_contains "$ci_workflow" confined-complete "test \"\$CORE_RESULT\" = success"
assert_job_contains "$ci_workflow" confined-complete "test \"\$QML_RESULT\" = success"
for job in core-gates omarchy-qml; do
  test "$(job_block "$ci_workflow" "$job" | sed -n 's/^        uses: /uses: /p')" = \
    'uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1' \
    || fail "confined job ${job} must use only the reviewed checkout action"
  assert_job_contains "$ci_workflow" "$job" 'persist-credentials: false'
done
assert_job_excludes "$ci_workflow" confined-complete 'uses:'
test "$(job_block "$ci_workflow" core-gates | sed -n 's/^        run: /run: /p')" = \
  "run: scripts/ci-runtime-check.sh core
run: bash scripts/ci-core-gate.sh \"\$CI_TARGET\"" \
  || fail 'confined core must invoke only its checked-out runtime check and fixed core gate'
test "$(job_block "$ci_workflow" omarchy-qml | sed -n 's/^        run: /run: /p')" = \
  'run: scripts/ci-runtime-check.sh qml
run: make omarchy-plugin-check' \
  || fail 'confined QML must invoke only its checked-out runtime check and gate'
core_environment="$(job_block "$ci_workflow" core-gates | grep -E '^ +[A-Z][A-Z0-9_]*:')"
test "$core_environment" = "      GOTOOLCHAIN: local
      GOMAXPROCS: \"2\"
      GOFLAGS: -p=2
        HOME: /github/home
        DUCTOR_JOB_TIMEOUT_SECONDS: \"3600\"
          CI_TARGET: \${{ matrix.target }}" \
  || fail 'confined core must preserve its exact Go budget and gate environment'
barrier_environment="$(job_block "$ci_workflow" confined-complete | grep -E '^ +[A-Z][A-Z0-9_]*:')"
test "$barrier_environment" = "        HOME: /github/home
        DUCTOR_JOB_TIMEOUT_SECONDS: \"300\"
          CORE_RESULT: \${{ needs.core-gates.result }}
          QML_RESULT: \${{ needs.omarchy-qml.result }}" \
  || fail 'confined aggregate must bind both actual prerequisite results'
concurrency_count="$(grep -c '^concurrency:$' "$ci_workflow")"
test "$concurrency_count" = 1 \
  || fail 'reusable CI must own one concurrency declaration'
assert_workflow_contains "$ci_workflow" \
  "group: ci-\${{ github.repository }}-\${{ github.event_name == 'pull_request' && github.ref || github.run_id }}"
assert_workflow_contains "$ci_workflow" \
  "cancel-in-progress: \${{ github.event_name == 'pull_request' }}"

for dockerfile in images/go/Dockerfile images/go-node/Dockerfile; do
  grep --fixed-strings --quiet \
    "ARG GOVULNCHECK_VERSION=${govulncheck_version}" "$dockerfile" \
    || fail "${dockerfile} must use the reviewed govulncheck version"
  awk '
    /^FROM / {
      stage = ($0 == "FROM ${GO_IMAGE} AS govulncheck")
      if (stage) stages++
    }
    stage && /^ENV / {
      environments++
      if ($0 != "ENV GOMAXPROCS=2 GOFLAGS=-p=2" || runs) invalid = 1
    }
    stage && /(GOMAXPROCS|GOFLAGS)/ {
      if ($0 != "ENV GOMAXPROCS=2 GOFLAGS=-p=2") invalid = 1
    }
    stage && /^RUN / {
      runs++
      if (environments != 1) invalid = 1
    }
    stage && /go install/ {
      installs++
      if ($0 != "    GOBIN=/out CGO_ENABLED=0 go install \\") invalid = 1
    }
    END { exit (stages != 1 || environments != 1 || runs != 1 || installs != 1 || invalid) }
  ' "$dockerfile" \
    || fail "${dockerfile} must bound the govulncheck build stage with GOMAXPROCS=2 GOFLAGS=-p=2 before go install"
done
grep --fixed-strings --quiet \
  "default = \"${govulncheck_version}\"" images/docker-bake.hcl \
  || fail 'the Bake definition must use the reviewed govulncheck version'
grep --fixed-strings --quiet 'target "node"' images/docker-bake.hcl \
  || fail 'the Bake definition must define the node runtime target'
node_ci_image="${reviewed_versions[NODE_CI_IMAGE]:-}"
[[ -n "$node_ci_image" ]] || fail 'the reviewed node CI image must be present'
grep --fixed-strings --quiet "ARG NODE_CI_IMAGE=${node_ci_image}" images/node/Dockerfile \
  || fail 'images/node/Dockerfile must use the reviewed node CI image'
grep --fixed-strings --quiet "ARG VITE_PLUS_VERSION=${reviewed_versions[VITE_PLUS_VERSION]}" \
  images/node/Dockerfile \
  || fail 'images/node/Dockerfile must use the reviewed Vite+ version'

route_ci() {
  local event_name="$1"
  local ref="$2"
  local private_repository="$3"
  local same_repository="$4"
  local hosted_pull_requests="$5"
  local default_base="$6"
  local confined="${7:-false}"
  local execution=rejected
  local target=none

  if [[ "$event_name" == pull_request ]] \
    && [[ "$hosted_pull_requests" == true \
      || "$private_repository" == false \
      || "$same_repository" == false ]]; then
    execution=hosted
  elif [[ "$event_name" == push \
      || "$event_name" == pull_request \
      || "$event_name" == schedule \
      || "$event_name" == workflow_dispatch ]] \
    && [[ "$event_name" == pull_request || "$ref" == refs/heads/main ]] \
    && [[ "$event_name" != pull_request || "$default_base" == true ]] \
    && [[ "$event_name" != pull_request \
      || ( "$hosted_pull_requests" == false \
        && "$private_repository" == true \
        && "$same_repository" == true ) ]] \
    && [[ "$confined" == false || "$private_repository" == true ]]; then
    if [[ "$confined" == true ]]; then
      execution='confined-ci'
    else
      execution=persistent-ci
    fi
  fi

  if [[ "$execution" == confined-ci ]]; then
    target=ci-coverage+ci-full-checks+omarchy-plugin-check
  elif [[ "$execution" != rejected ]]; then
    if [[ "$event_name" == pull_request ]]; then
      target=ci-fast
    else
      target=ci-full
    fi
  fi

  printf '%s:%s\n' "$execution" "$target"
}

test "$(route_ci push refs/heads/main true true true true)" = persistent-ci:ci-full
test "$(route_ci pull_request refs/pull/1/merge true true true true)" = hosted:ci-fast
test "$(route_ci pull_request refs/pull/2/merge true false true true)" = hosted:ci-fast
test "$(route_ci pull_request refs/pull/3/merge true true false true)" = persistent-ci:ci-fast
test "$(route_ci pull_request refs/pull/4/merge false true false true)" = hosted:ci-fast
test "$(route_ci pull_request refs/pull/5/merge false true false false)" = hosted:ci-fast
test "$(route_ci pull_request refs/pull/6/merge true true false false)" = rejected:none
test "$(route_ci schedule refs/heads/main true true true true)" = persistent-ci:ci-full
test "$(route_ci workflow_dispatch refs/heads/main true true true true)" = persistent-ci:ci-full
test "$(route_ci workflow_dispatch refs/heads/feature true true true true)" = rejected:none
test "$(route_ci push refs/heads/feature true true true true)" = rejected:none

test "$(route_ci pull_request refs/pull/7/merge true true false true true)" = confined-ci:ci-coverage+ci-full-checks+omarchy-plugin-check
test "$(route_ci push refs/heads/main true true false true true)" = confined-ci:ci-coverage+ci-full-checks+omarchy-plugin-check
test "$(route_ci schedule refs/heads/main true true false true true)" = confined-ci:ci-coverage+ci-full-checks+omarchy-plugin-check
test "$(route_ci workflow_dispatch refs/heads/main true true false true true)" = confined-ci:ci-coverage+ci-full-checks+omarchy-plugin-check
test "$(route_ci pull_request refs/pull/8/merge false true false true true)" = hosted:ci-fast
test "$(route_ci pull_request refs/pull/9/merge true false false true true)" = hosted:ci-fast
test "$(route_ci pull_request refs/pull/10/merge true true true true true)" = hosted:ci-fast
test "$(route_ci pull_request refs/pull/11/merge true true false false true)" = rejected:none
test "$(route_ci workflow_dispatch refs/heads/feature true true false true true)" = rejected:none
test "$(route_ci push refs/heads/main false true false true true)" = rejected:none
test "$(route_ci pull_request_target refs/heads/main true true false true true)" = rejected:none

vulnerability_workflow=.github/workflows/vulnerability-scan.yml
assert_workflow_contains "$vulnerability_workflow" \
  "(github.event_name == 'schedule' || github.event_name == 'workflow_dispatch') && github.ref == format('refs/heads/{0}', github.event.repository.default_branch)"
assert_container_contract "$vulnerability_workflow" vulnerability-scan \
  'ductor.invalid/runtime/go:v1' 15 900
assert_job_contains "$vulnerability_workflow" vulnerability-scan \
  'run: make vuln'
for forbidden in 'actions/setup-go@' 'ductor-ci bootstrap' 'go install' 'ductor run'; do
  assert_job_excludes "$vulnerability_workflow" vulnerability-scan "$forbidden"
done

release_pr_workflow=.github/workflows/release-pr.yml
assert_job_contains "$release_pr_workflow" classify 'runs-on: ductor-release'
assert_job_contains "$release_pr_workflow" classify 'permissions:'
assert_job_contains "$release_pr_workflow" classify 'contents: read'
assert_container_contract "$release_pr_workflow" classify \
  'ductor.invalid/runtime/go-release:v1' 5 300
assert_job_contains "$release_pr_workflow" release-please-pr 'runs-on: ductor-release'
assert_job_contains "$release_pr_workflow" release-please-pr 'contents: write'
assert_job_contains "$release_pr_workflow" release-please-pr 'skip-github-release: true'
assert_container_contract "$release_pr_workflow" release-please-pr \
  'ductor.invalid/runtime/go-release:v1' 10 600
assert_job_excludes "$release_pr_workflow" classify 'contents: write'

publish_workflow=.github/workflows/release.yml
assert_workflow_contains "$publish_workflow" 'recovery_release_sha:'
assert_job_contains "$publish_workflow" release-gate 'runs-on: ductor-release'
assert_container_contract "$publish_workflow" release-gate \
  'ductor.invalid/runtime/go-release:v1' 155 9300
assert_job_contains "$publish_workflow" release-gate 'actions: read'
assert_job_contains "$publish_workflow" release-gate 'contents: read'
assert_job_contains "$publish_workflow" release-gate 'github.event_name == '\''workflow_dispatch'\'''
assert_job_contains "$publish_workflow" release-gate "inputs.recovery_release_sha != ''"
assert_job_contains "$publish_workflow" release-gate "repos/\$GITHUB_REPOSITORY/commits/\$DEFAULT_BRANCH"
assert_job_contains "$publish_workflow" release-gate "[[ \"\$verification_sha\" != \"\$default_sha\" ]]"
assert_job_contains "$publish_workflow" release-gate "release_sha: \${{ steps.release_check.outputs.release_sha }}"
assert_job_contains "$publish_workflow" release-gate "ref: \${{ steps.resolve.outputs.verification_sha }}"
assert_job_contains "$publish_workflow" release-gate "git log --first-parent -1 --format=%H -- \"\$RELEASE_PLEASE_MANIFEST\""
assert_job_contains "$publish_workflow" release-gate "git merge-base --is-ancestor \"\$release_sha\" \"\$VERIFICATION_SHA\""
assert_job_contains "$publish_workflow" release-gate 'release_manifest_version'
assert_job_contains "$publish_workflow" release-gate "deadline=\$((SECONDS + 9000))"
assert_job_contains "$publish_workflow" release-gate 'was found within 150 minutes.'
assert_job_contains "$publish_workflow" release-gate 'actions/workflows/ci.yml/runs'
assert_job_contains "$publish_workflow" release-gate 'select(.path == ".github/workflows/ci.yml")'
assert_job_contains "$publish_workflow" release-gate 'select(.event == "push")'
assert_job_contains "$publish_workflow" release-gate "select(.head_sha == \$sha)"
assert_job_contains "$publish_workflow" release-gate "select(.head_branch == \$branch)"
assert_job_contains "$publish_workflow" release-gate 'completed)'
assert_job_contains "$publish_workflow" release-gate "[[ \"\$conclusion\" == success ]]"
assert_job_excludes "$publish_workflow" release-gate 'contents: write'
assert_job_excludes "$publish_workflow" release-gate 'runs-on: ubuntu-latest'
assert_job_excludes "$publish_workflow" release-gate 'make ci-'
assert_job_excludes "$publish_workflow" release-gate 'actions/setup-go@'
assert_job_excludes "$publish_workflow" release-gate 'actions/setup-node@'
assert_job_excludes "$publish_workflow" release-gate 'goreleaser/goreleaser-action@'
assert_job_excludes "$publish_workflow" release-gate 'ductor-ci bootstrap'

assert_job_contains "$publish_workflow" release-please \
  "if: \${{ github.event_name == 'pull_request' }}"
assert_container_contract "$publish_workflow" release-please \
  'ductor.invalid/runtime/go-release:v1' 10 600
assert_job_contains "$publish_workflow" release-please \
  "repos/\$GITHUB_REPOSITORY/releases/tags/\$EXPECTED_TAG_NAME"
assert_job_contains "$publish_workflow" release-please \
  "[[ \"\$tag_commit\" != \"\$RELEASE_SHA\" ]]"

assert_job_contains "$publish_workflow" goreleaser 'runs-on: ductor-release'
assert_container_contract "$publish_workflow" goreleaser \
  'ductor.invalid/runtime/go-release:v1' 60 3600
assert_job_contains "$publish_workflow" goreleaser 'run: goreleaser release --clean'
assert_job_excludes "$publish_workflow" goreleaser 'make ci-'
for forbidden in 'actions/setup-go@' 'actions/setup-node@' \
  'goreleaser/goreleaser-action@' 'sigstore/cosign-installer@' \
  'ductor-ci bootstrap' 'install-only: true' 'ductor run'; do
  assert_job_excludes "$publish_workflow" goreleaser "$forbidden"
done

goreleaser_invocations="$(job_block "$publish_workflow" goreleaser \
  | awk 'index($0, "run: goreleaser release --clean") { count++ } END { print count + 0 }')"
test "$goreleaser_invocations" -eq 1 \
  || fail 'the publication job must invoke GoReleaser exactly once inside its job container'

assert_job_contains "$publish_workflow" reconcile-release-please \
  "if: \${{ github.event_name == 'workflow_dispatch' }}"
assert_container_contract "$publish_workflow" reconcile-release-please \
  'ductor.invalid/runtime/go-release:v1' 5 300
assert_job_contains "$publish_workflow" reconcile-release-please \
  '- goreleaser'
assert_job_contains "$publish_workflow" reconcile-release-please \
  'issues: write'
assert_job_contains "$publish_workflow" reconcile-release-please \
  'pull-requests: write'
assert_job_contains "$publish_workflow" reconcile-release-please \
  "repos/\$GITHUB_REPOSITORY/commits/\$RELEASE_SHA/pulls"
assert_job_contains "$publish_workflow" reconcile-release-please \
  ".merge_commit_sha == \$sha"
assert_job_contains "$publish_workflow" reconcile-release-please \
  'autorelease: pending'
assert_job_contains "$publish_workflow" reconcile-release-please \
  'autorelease: tagged'
assert_job_contains "$publish_workflow" reconcile-release-please \
  "repos/\$GITHUB_REPOSITORY/pulls/\$release_pr_number"
assert_job_excludes "$publish_workflow" reconcile-release-please \
  'contents: write'

if grep --fixed-strings --quiet 'run: make ci-' "$publish_workflow"; then
  fail 'release publication must not repeat CI'
fi
if grep --fixed-strings --quiet 'golangci-lint-version:' "$publish_workflow" \
  || grep --fixed-strings --quiet 'govulncheck-version:' "$publish_workflow"; then
  fail 'release publication must not accept unused CI tool inputs'
fi

ci_verdict() {
  local path="$1"
  local event="$2"
  local sha="$3"
  local branch="$4"
  local status="$5"
  local conclusion="$6"

  if [[ "$path" != .github/workflows/ci.yml \
    || "$event" != push \
    || "$sha" != release-sha \
    || "$branch" != main ]]; then
    printf '%s\n' ignored
    return
  fi

  case "$status" in
    completed)
      if [[ "$conclusion" == success ]]; then
        printf '%s\n' allow
      else
        printf '%s\n' fail
      fi
      ;;
    queued|in_progress|pending|requested|waiting)
      printf '%s\n' wait
      ;;
    *)
      printf '%s\n' fail
      ;;
  esac
}

test "$(ci_verdict .github/workflows/ci.yml push release-sha main in_progress '')" = wait
test "$(ci_verdict .github/workflows/ci.yml push release-sha main completed success)" = allow
test "$(ci_verdict .github/workflows/ci.yml push release-sha main completed failure)" = fail
test "$(ci_verdict .github/workflows/ci.yml push release-sha main completed cancelled)" = fail
test "$(ci_verdict .github/workflows/other.yml push release-sha main completed success)" = ignored
test "$(ci_verdict .github/workflows/ci.yml pull_request release-sha main completed success)" = ignored
test "$(ci_verdict .github/workflows/ci.yml push other-sha main completed success)" = ignored
test "$(ci_verdict .github/workflows/ci.yml push release-sha feature completed success)" = ignored

poll_outcome() {
  local verdict="$1"
  local deadline_reached="$2"

  case "$verdict" in
    allow|fail)
      printf '%s\n' "$verdict"
      ;;
    ignored|wait)
      if [[ "$deadline_reached" == true ]]; then
        printf '%s\n' fail
      else
        printf '%s\n' wait
      fi
      ;;
    *)
      printf '%s\n' fail
      ;;
  esac
}

test "$(poll_outcome wait false)" = wait
test "$(poll_outcome allow false)" = allow
test "$(poll_outcome fail false)" = fail
test "$(poll_outcome ignored false)" = wait
test "$(poll_outcome ignored true)" = fail
test "$(poll_outcome wait true)" = fail

route_release() {
  local event_name="$1"
  local action="$2"
  local merged="$3"
  local default_base="$4"
  local same_base_repository="$5"
  local same_head_repository="$6"
  local release_branch="$7"
  local pending_label="$8"
  local default_ref="${9}"
  local recovery_sha="${10}"

  if [[ "$event_name" == pull_request \
    && "$action" == closed \
    && "$merged" == true \
    && "$default_base" == true \
    && "$same_base_repository" == true \
    && "$same_head_repository" == true \
    && "$release_branch" == true \
    && "$pending_label" == true ]]; then
    printf '%s\n' verify
  elif [[ "$event_name" == workflow_dispatch \
    && "$default_ref" == true \
    && -n "$recovery_sha" ]]; then
    printf '%s\n' recover
  else
    printf '%s\n' rejected
  fi
}

test "$(route_release pull_request closed true true true true true true false '')" = verify
test "$(route_release pull_request closed true true true false true true false '')" = rejected
test "$(route_release pull_request closed false true true true true true false '')" = rejected
test "$(route_release pull_request closed true true true true false true false '')" = rejected
test "$(route_release pull_request closed true true true true true false false '')" = rejected
test "$(route_release workflow_dispatch '' false false false false false false true release-sha)" = recover
test "$(route_release workflow_dispatch '' false false false false false false false release-sha)" = rejected
test "$(route_release workflow_dispatch '' false false false false false false true '')" = rejected

recovery_target() {
  local requested_head="$1"
  local default_head="$2"
  local manifest_commit="$3"
  local ancestor="$4"
  local manifest_changed="$5"
  local version_matches="$6"

  if [[ "$requested_head" == "$default_head" \
    && "$ancestor" == true \
    && "$manifest_changed" == true \
    && "$version_matches" == true ]]; then
    printf '%s\n' "$manifest_commit"
  else
    printf '%s\n' rejected
  fi
}

test "$(recovery_target recovery-head recovery-head release-merge true true true)" = release-merge
test "$(recovery_target release-merge release-merge release-merge true true true)" = release-merge
test "$(recovery_target stale-head recovery-head release-merge true true true)" = rejected
test "$(recovery_target recovery-head recovery-head release-merge false true true)" = rejected
test "$(recovery_target recovery-head recovery-head release-merge true false true)" = rejected
test "$(recovery_target recovery-head recovery-head release-merge true true false)" = rejected

recovery_label_action() {
  local goreleaser_succeeded="$1"
  local release_pr_matches="$2"
  local pending_label="$3"
  local tagged_label="$4"

  if [[ "$goreleaser_succeeded" != true || "$release_pr_matches" != true ]]; then
    printf '%s\n' rejected
  elif [[ "$pending_label" == true ]]; then
    printf '%s\n' reconcile
  elif [[ "$tagged_label" == true ]]; then
    printf '%s\n' complete
  else
    printf '%s\n' rejected
  fi
}

test "$(recovery_label_action true true true false)" = reconcile
test "$(recovery_label_action true true false true)" = complete
test "$(recovery_label_action false true true false)" = rejected
test "$(recovery_label_action true false true false)" = rejected
test "$(recovery_label_action true true false false)" = rejected

smoke_workflow=.github/workflows/runner-smoke.yml
assert_workflow_contains "$smoke_workflow" 'permissions: {}'
assert_container_contract "$smoke_workflow" ci-runner \
  "\${{ format('ductor.invalid/runtime/{0}:v1', inputs.services && 'go-node-services' || 'go-node') }}" \
  20 1200
assert_job_contains "$smoke_workflow" ci-runner \
  "github.event.repository.default_branch) && !inputs.node }}"
assert_workflow_contains "$smoke_workflow" 'description: Select the Node CI runtime'
assert_container_contract "$smoke_workflow" node-runner \
  'ductor.invalid/runtime/node:v1' 20 1200
assert_job_contains "$smoke_workflow" node-runner 'shell: bash'
assert_job_contains "$smoke_workflow" node-runner \
  'for executable in node npm vp git make; do'
assert_job_contains "$smoke_workflow" node-runner \
  'for executable in goreleaser syft cosign golangci-lint govulncheck; do'
assert_job_contains "$smoke_workflow" node-runner "[[ -z \"\${DOCKER_HOST:-}\" ]]"
assert_job_contains "$smoke_workflow" ci-runner 'shell: bash'
assert_job_contains "$smoke_workflow" ci-runner "socket_path=\"\${DOCKER_HOST#unix://}\""
assert_job_contains "$smoke_workflow" ci-runner 'for executable in goreleaser syft cosign; do'
assert_job_contains "$smoke_workflow" release-runner 'shell: bash'
assert_job_contains "$smoke_workflow" release-runner \
  'for executable in go node npm gh jq goreleaser syft cosign; do'
assert_container_contract "$smoke_workflow" release-runner \
  'ductor.invalid/runtime/go-release:v1' 20 1200
assert_job_contains "$smoke_workflow" release-runner 'for executable in golangci-lint govulncheck; do'
assert_job_excludes "$smoke_workflow" release-runner 'sigstore/cosign-installer@'
assert_job_excludes "$smoke_workflow" release-runner 'ductor-ci bootstrap'

if grep --extended-regexp --quiet \
  'actions/checkout|contents:[[:space:]]+write|id-token:|GITHUB_TOKEN|github\.token|run:[[:space:]]+make|/(home|var|run)/|RUNNER_NAME|hostname|docker\.sock' \
  "$smoke_workflow"; then
  fail 'runner smoke must remain checkout-free, read-only, and metadata-free'
fi

container_smoke_workflow=.github/workflows/container-smoke.yml
if grep --extended-regexp --quiet \
  '^[[:space:]]{6}profile:|DUCTOR_PROFILE|ductor-profile-' \
  "$container_smoke_workflow"; then
  fail 'container smoke must not expose the removed profile contract'
fi
assert_job_contains "$container_smoke_workflow" slot \
  "ductor image status --pool \"\$EXPECTED_POOL\""
assert_container_contract "$container_smoke_workflow" slot \
  "\${{ format('ductor.invalid/runtime/{0}:v1', inputs.runtime) }}" 5 300
assert_workflow_contains "$container_smoke_workflow" \
  'description: Exact logical Ductor runtime exercised by every slot'

if grep --fixed-strings --quiet 'ductor-ci bootstrap' "${workflows[@]}"; then
  fail 'trusted workflows must not invoke the removed ductor-ci bootstrap path'
fi
if grep --fixed-strings --quiet 'ductor run' "${workflows[@]}"; then
  fail 'trusted workflows must execute directly inside job containers'
fi
if grep --extended-regexp --quiet '^[[:space:]]{4}services:' "${workflows[@]}"; then
  fail 'trusted workflows must not use GitHub YAML service containers'
fi
if grep --fixed-strings --quiet 'continue-on-error:' "${workflows[@]}"; then
  fail 'trusted workflows must not weaken failures with continue-on-error'
fi
if grep --extended-regexp --quiet 'uses:[[:space:]]+docker://' "${workflows[@]}"; then
  fail 'trusted workflows must not use container actions'
fi
if grep --fixed-strings --quiet 'ductor-profile-' README.md "${workflows[@]}" \
  "$container_smoke_workflow"; then
  fail 'public workflows must not expose removed profile labels'
fi

grep --fixed-strings --quiet '    - ductor-ci' .github/actionlint.yaml \
  || fail 'actionlint must know the CI selector'
grep --fixed-strings --quiet '    - ductor-release' .github/actionlint.yaml \
  || fail 'actionlint must know the release selector'

printf 'workflow behavior and topology are valid\n'
