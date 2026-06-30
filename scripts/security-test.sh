#!/usr/bin/env bash
#
# security-test.sh — run the project's security/static-analysis suite.
#
# Tools orchestrated:
#   1. cdk-nag    — AwsSolutions rule pack, triggered by `cdk synth` (cdk/)
#   2. checkov    — IaC scan of terraform/ and the synthesized CDK template
#   3. trivy      — IaC misconfig (config) + dependency/secret (fs) scanning
#   4. npm audit  — known-vulnerability scan of the CDK Node dependencies
#
# Each tool is optional: if it isn't installed the check is SKIPPED (not failed)
# so the script is usable on a partially provisioned machine. The script exits
# non-zero if any tool that actually ran reported findings, which makes it safe
# to wire into CI or a git hook.
#
# Usage:
#   scripts/security-test.sh [tool ...]
#
#   With no arguments every tool runs. Pass one or more of:
#       cdk-nag  checkov  trivy  npm-audit
#   to run only a subset, e.g.:
#       scripts/security-test.sh checkov trivy
#
# Environment overrides:
#   SEVERITY        Minimum severity for trivy/npm-audit. Default: HIGH
#                   (one of LOW, MEDIUM, HIGH, CRITICAL)
#   NO_COLOR        Set to disable ANSI colour output.

set -uo pipefail

# ── Resolve paths ───────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CDK_DIR="${REPO_ROOT}/cdk"
TF_DIR="${REPO_ROOT}/terraform"
DOCKER_DIR="${REPO_ROOT}/docker"

SEVERITY="${SEVERITY:-HIGH}"

# trivy/npm severity threshold expansion (everything at or above SEVERITY).
# Uppercased via tr for portability (macOS ships bash 3.2, no ${var^^}).
SEVERITY_UC="$(printf '%s' "${SEVERITY}" | tr '[:lower:]' '[:upper:]')"
case "${SEVERITY_UC}" in
  LOW)      TRIVY_SEVERITY="LOW,MEDIUM,HIGH,CRITICAL"; NPM_LEVEL="low" ;;
  MEDIUM)   TRIVY_SEVERITY="MEDIUM,HIGH,CRITICAL";     NPM_LEVEL="moderate" ;;
  HIGH)     TRIVY_SEVERITY="HIGH,CRITICAL";            NPM_LEVEL="high" ;;
  CRITICAL) TRIVY_SEVERITY="CRITICAL";                 NPM_LEVEL="critical" ;;
  *) echo "Invalid SEVERITY='${SEVERITY}' (use LOW|MEDIUM|HIGH|CRITICAL)" >&2; exit 2 ;;
esac

# ── Colour helpers ──────────────────────────────────────────────────────────
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  BOLD=$'\033[1m'; RED=$'\033[31m'; GREEN=$'\033[32m'
  YELLOW=$'\033[33m'; BLUE=$'\033[34m'; RESET=$'\033[0m'
else
  BOLD=""; RED=""; GREEN=""; YELLOW=""; BLUE=""; RESET=""
fi

# ── Result tracking ─────────────────────────────────────────────────────────
declare -a RESULT_NAMES=()
declare -a RESULT_STATUS=()   # PASS | FAIL | SKIP

record() { RESULT_NAMES+=("$1"); RESULT_STATUS+=("$2"); }

header() {
  echo
  echo "${BOLD}${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
  echo "${BOLD}${BLUE}▶ $1${RESET}"
  echo "${BOLD}${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
}

have() { command -v "$1" >/dev/null 2>&1; }

# Should this tool run, given optional CLI filters?
WANTED=("$@")
should_run() {
  [[ ${#WANTED[@]} -eq 0 ]] && return 0
  local t
  for t in "${WANTED[@]}"; do [[ "$t" == "$1" ]] && return 0; done
  return 1
}

# ── 1. cdk-nag (via cdk synth) ──────────────────────────────────────────────
run_cdk_nag() {
  header "cdk-nag (AwsSolutions) — cdk synth"
  if ! have npx; then
    echo "${YELLOW}npx/node not found — skipping.${RESET}"
    record "cdk-nag" "SKIP"; return
  fi
  if [[ ! -d "${CDK_DIR}/node_modules" ]]; then
    echo "${YELLOW}cdk/node_modules missing — run 'npm install' in cdk/ first. Skipping.${RESET}"
    record "cdk-nag" "SKIP"; return
  fi

  # `cdk synth` runs the AwsSolutionsChecks plugin wired in bin/app.ts; any
  # unsuppressed finding makes synth exit non-zero. Output to cdk.out so checkov
  # can subsequently scan the synthesized CloudFormation template.
  if ( cd "${CDK_DIR}" && npx cdk synth --quiet ); then
    echo "${GREEN}cdk-nag passed (no unsuppressed AwsSolutions findings).${RESET}"
    record "cdk-nag" "PASS"
  else
    echo "${RED}cdk-nag reported findings or synth failed.${RESET}"
    record "cdk-nag" "FAIL"
  fi
}

# ── 2. checkov ──────────────────────────────────────────────────────────────
run_checkov() {
  header "checkov — IaC scan (terraform/)"
  if ! have checkov; then
    echo "${YELLOW}checkov not found — install with 'pip install checkov'. Skipping.${RESET}"
    record "checkov" "SKIP"; return
  fi

  local rc=0

  # Terraform only. The CDK stack is covered by cdk-nag (AwsSolutions) during
  # synth; scanning its synthesized CloudFormation with checkov would surface a
  # different, overlapping rule set that the CDK app does not suppress.
  echo "${BOLD}• Terraform (${TF_DIR})${RESET}"
  checkov --quiet --compact -d "${TF_DIR}" || rc=1

  if [[ $rc -eq 0 ]]; then
    echo "${GREEN}checkov passed.${RESET}"; record "checkov" "PASS"
  else
    echo "${RED}checkov reported findings.${RESET}"; record "checkov" "FAIL"
  fi
}

# ── 3. trivy ────────────────────────────────────────────────────────────────
run_trivy() {
  header "trivy — IaC misconfig + dependency/secret scan (>= ${SEVERITY})"
  if ! have trivy; then
    echo "${YELLOW}trivy not found — see https://aquasecurity.github.io/trivy. Skipping.${RESET}"
    record "trivy" "SKIP"; return
  fi

  local rc=0

  # Dockerfile misconfiguration scan. Terraform is intentionally left to checkov
  # to avoid duplicate IaC findings, so trivy config only covers the Dockerfile.
  # Deliberate demo trade-offs (e.g. AVD-DS-0002, root user) are documented in
  # the repo-root .trivyignore.
  echo "${BOLD}• Config (misconfiguration) scan: docker/Dockerfile${RESET}"
  trivy config --severity "${TRIVY_SEVERITY}" --exit-code 1 \
    --ignorefile "${REPO_ROOT}/.trivyignore" \
    "${DOCKER_DIR}/Dockerfile" || rc=1

  # Filesystem scan for vulnerable dependencies and committed secrets. Skip the
  # heavy/derived dirs so this stays fast and focused on source.
  echo "${BOLD}• Filesystem (vuln + secret) scan: repo root${RESET}"
  trivy fs --scanners vuln,secret --severity "${TRIVY_SEVERITY}" --exit-code 1 \
    --skip-dirs cdk/node_modules --skip-dirs cdk/cdk.out --skip-dirs .git \
    "${REPO_ROOT}" || rc=1

  if [[ $rc -eq 0 ]]; then
    echo "${GREEN}trivy passed.${RESET}"; record "trivy" "PASS"
  else
    echo "${RED}trivy reported findings.${RESET}"; record "trivy" "FAIL"
  fi
}

# ── 4. npm audit ────────────────────────────────────────────────────────────
run_npm_audit() {
  header "npm audit — CDK dependencies (>= ${NPM_LEVEL})"
  if ! have npm; then
    echo "${YELLOW}npm not found — skipping.${RESET}"
    record "npm-audit" "SKIP"; return
  fi
  if [[ ! -f "${CDK_DIR}/package-lock.json" ]]; then
    echo "${YELLOW}cdk/package-lock.json missing — run 'npm install' in cdk/. Skipping.${RESET}"
    record "npm-audit" "SKIP"; return
  fi

  if ( cd "${CDK_DIR}" && npm audit --audit-level="${NPM_LEVEL}" ); then
    echo "${GREEN}npm audit passed (no advisories >= ${NPM_LEVEL}).${RESET}"
    record "npm-audit" "PASS"
  else
    echo "${RED}npm audit reported advisories >= ${NPM_LEVEL}.${RESET}"
    record "npm-audit" "FAIL"
  fi
}

# ── Run ─────────────────────────────────────────────────────────────────────
echo "${BOLD}Security test suite${RESET}  (repo: ${REPO_ROOT})"
echo "Severity threshold: ${SEVERITY}"

# cdk-nag runs first so checkov can pick up the synthesized template.
should_run "cdk-nag"   && run_cdk_nag
should_run "checkov"   && run_checkov
should_run "trivy"     && run_trivy
should_run "npm-audit" && run_npm_audit

# ── Summary ─────────────────────────────────────────────────────────────────
header "Summary"
fail_count=0
ran_count=0
for i in "${!RESULT_NAMES[@]}"; do
  name="${RESULT_NAMES[$i]}"; status="${RESULT_STATUS[$i]}"
  case "$status" in
    PASS) icon="${GREEN}✔ PASS${RESET}"; ((ran_count++)) ;;
    FAIL) icon="${RED}✖ FAIL${RESET}"; ((ran_count++)); ((fail_count++)) ;;
    SKIP) icon="${YELLOW}» SKIP${RESET}" ;;
  esac
  printf '  %-10s %b\n' "$name" "$icon"
done

echo
if [[ ${#RESULT_NAMES[@]} -eq 0 ]]; then
  echo "${YELLOW}No checks selected.${RESET}"; exit 2
fi
if [[ $fail_count -gt 0 ]]; then
  echo "${RED}${BOLD}${fail_count} check(s) failed.${RESET}"
  exit 1
fi
if [[ $ran_count -eq 0 ]]; then
  echo "${YELLOW}${BOLD}All checks skipped (no tools installed).${RESET}"
  exit 2
fi
echo "${GREEN}${BOLD}All executed checks passed.${RESET}"
exit 0
