cat << 'EOF' > scan_pull_request_target.sh
#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   ./scan_pull_request_target.sh <org> [out_jsonl] [hostname]
# Example:
#   ./scan_pull_request_target.sh my-org /tmp/pr_target_audit.jsonl

ORG="${1:-}"
OUT_JSONL="${2:-/tmp/pr_target_audit.jsonl}"
GH_HOST="${3:-github.com}"

if [ -z "${ORG}" ]; then
    echo "Usage: $0 <org> [out_jsonl] [hostname]" >&2
    exit 1
fi

for cmd in gh jq base64; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "[-] Missing required command: $cmd" >&2
        exit 1
    fi
done

if ! gh auth status --hostname "${GH_HOST}" >/dev/null 2>&1; then
    echo "[-] gh is not authenticated for ${GH_HOST}. Run: gh auth login --hostname ${GH_HOST}" >&2
    exit 1
fi

ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
repos_scanned=0
matches_found=0
high_risk_found=0

echo "[*] Scanning public repos in ${ORG} (${GH_HOST}) for pull_request_target..."

repos_json="$(gh api --hostname "${GH_HOST}" --paginate \
    "/orgs/${ORG}/repos?type=public&per_page=100" \
    | jq -s '[.[][]? | select(.archived == false) | .name]')"

while IFS= read -r repo; do
    [ -n "${repo}" ] || continue
    repos_scanned=$(( repos_scanned + 1 ))

    workflows_json="$(gh api --hostname "${GH_HOST}" \
        "/repos/${ORG}/${repo}/contents/.github/workflows" 2>/dev/null || echo '[]')"

    workflow_paths="$(printf '%s' "${workflows_json}" \
        | jq -r 'if type=="array" then .[] | select(.type=="file" and (.name | test("\\.(yml|yaml)$"; "i"))) | .path else empty end')"

    while IFS= read -r wf_path; do
        [ -n "${wf_path}" ] || continue

        content_b64="$(gh api --hostname "${GH_HOST}" \
            "/repos/${ORG}/${repo}/contents/${wf_path}" \
            --jq 'if .encoding == "base64" then (.content // "") else "" end' 2>/dev/null || true)"
        [ -n "${content_b64}" ] || continue

        content="$(printf '%s' "${content_b64}" | tr -d '\n' | base64 -d 2>/dev/null || true)"
        [ -n "${content}" ] || continue

        if printf '%s\n' "${content}" | grep -qE 'pull_request_target'; then
            matches_found=$(( matches_found + 1 ))
            risk="LOW_OR_REVIEW"
            checkout_hit="false"

            if printf '%s\n' "${content}" | grep -A8 -E 'uses:[[:space:]]*actions/checkout' \
                | grep -qE 'head\.ref|github\.head_ref|pull_request\.head|ref:.*head'; then
                risk="HIGH_FORK_CHECKOUT"
                checkout_hit="true"
                high_risk_found=$(( high_risk_found + 1 ))
            fi

            printf '[!] %s/%s (%s) risk=%s\n' "${ORG}" "${repo}" "${wf_path}" "${risk}"

            jq -nc \
                --arg timestamp "${ts}" \
                --arg host "${GH_HOST}" \
                --arg org "${ORG}" \
                --arg repo "${repo}" \
                --arg workflow "${wf_path}" \
                --arg risk "${risk}" \
                --argjson fork_checkout_pattern "${checkout_hit}" \
                '{
                    timestamp: $timestamp,
                    host: $host,
                    org: $org,
                    repo: $repo,
                    workflow: $workflow,
                    trigger: "pull_request_target",
                    risk: $risk,
                    fork_checkout_pattern: $fork_checkout_pattern
                }' >> "${OUT_JSONL}"
        fi
    done <<< "${workflow_paths}"
done < <(printf '%s' "${repos_json}" | jq -r '.[]')

echo "=== Scan Complete ==="
echo "Repos scanned : ${repos_scanned}"
echo "Matches       : ${matches_found}"
echo "High-risk     : ${high_risk_found}"
echo "JSONL output  : ${OUT_JSONL}"
EOF
chmod +x scan_pull_request_target.sh
