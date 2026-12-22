cat << 'EOF' > scan_pull_request_target.sh
#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   ./scan_pull_request_target.sh <org> [out_jsonl] [hostname] [--triage-only]
# Example:
#   ./scan_pull_request_target.sh my-org /tmp/pr_target_audit.jsonl
#   ./scan_pull_request_target.sh my-org /tmp/pr_target_audit.jsonl github.com --triage-only

ORG="${1:-}"
OUT_JSONL="${2:-/tmp/pr_target_audit.jsonl}"
GH_HOST="${3:-github.com}"
MODE="${4:-}"

if [ -z "${ORG}" ]; then
    echo "Usage: $0 <org> [out_jsonl] [hostname] [--triage-only]" >&2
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

CACHE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pr_target_triage.XXXXXX")"
trap 'rm -rf "${CACHE_DIR}"' EXIT

fetch_workflow_yaml() {
    local host="$1" org="$2" repo="$3" wf_path="$4"
    local safe_key cache_file content_b64
    safe_key="$(printf '%s/%s/%s' "$org" "$repo" "$wf_path" | tr '/.' '__')"
    cache_file="${CACHE_DIR}/${safe_key}"

    if [ ! -f "${cache_file}" ]; then
        content_b64="$(gh api --hostname "${host}" \
            "/repos/${org}/${repo}/contents/${wf_path}" \
            --jq 'if .encoding == "base64" then (.content // "") else "" end' 2>/dev/null || true)"
        if [ -n "${content_b64}" ]; then
            printf '%s' "${content_b64}" | tr -d '\n' | base64 -d 2>/dev/null > "${cache_file}" || true
        fi
    fi

    if [ -s "${cache_file}" ]; then
        printf '%s\n' "${cache_file}"
    fi
}

triage_findings() {
    if ! command -v fzf >/dev/null 2>&1; then
        echo "[-] fzf not installed; skipping interactive triage." >&2
        return 0
    fi

    if [ ! -s "${OUT_JSONL}" ]; then
        echo "[*] No JSONL findings in ${OUT_JSONL} to triage."
        return 0
    fi

    local rows_file
    rows_file="${CACHE_DIR}/rows.tsv"

    jq -r --arg host "${GH_HOST}" --arg org "${ORG}" '
        select(.host == $host and .org == $org)
        | [
            .risk,
            .repo,
            .workflow,
            .fork_checkout_pattern,
            "\(.risk)  \(.repo)/\(.workflow)  [fork_checkout=\(.fork_checkout_pattern)]"
          ] | @tsv
    ' "${OUT_JSONL}" | sort -u > "${rows_file}"

    if [ ! -s "${rows_file}" ]; then
        echo "[*] No findings matching ${ORG} on ${GH_HOST} in ${OUT_JSONL}."
        return 0
    fi

    export TRIAGE_CACHE_DIR="${CACHE_DIR}"
    export TRIAGE_GH_HOST="${GH_HOST}"
    export TRIAGE_ORG="${ORG}"

    local preview_cmd
    preview_cmd='
        IFS=$'\''\t'\'' read -r risk repo wf fork_hit _label <<< "{}"
        safe_key=$(printf "%s/%s/%s" "$TRIAGE_ORG" "$repo" "$wf" | tr "/." "__")
        cache_file="${TRIAGE_CACHE_DIR}/${safe_key}"
        if [ ! -s "$cache_file" ]; then
            b64=$(gh api --hostname "$TRIAGE_GH_HOST" "/repos/${TRIAGE_ORG}/${repo}/contents/${wf}" --jq "if .encoding == \"base64\" then (.content // \"\") else \"\" end" 2>/dev/null || true)
            [ -n "$b64" ] && printf "%s" "$b64" | tr -d "\n" | base64 -d 2>/dev/null > "$cache_file" || true
        fi
        printf "REPO: %s/%s  |  RISK: %s  |  FORK_CHECKOUT: %s\nFILE: %s\n---\n" "$TRIAGE_ORG" "$repo" "$risk" "$fork_hit" "$wf"
        if command -v nl >/dev/null 2>&1; then
            nl -ba "$cache_file" 2>/dev/null | grep -nE --color=always "pull_request_target|actions/checkout|head\.ref|github\.head_ref|pull_request\.head|$" | sed -n "1,220p"
        else
            sed -n "1,220p" "$cache_file" 2>/dev/null
        fi
    '

    while true; do
        local selection key line risk repo wf _fork _label local_file
        selection="$(
            fzf \
                --delimiter=$'\t' \
                --with-nth=5 \
                --prompt='triage> ' \
                --header='Enter: inspect pager | Ctrl-O: open workflow in browser | Ctrl-A: Actions tab | Esc: exit' \
                --expect=ctrl-o,ctrl-a \
                --layout=reverse \
                --height=85% \
                --border=rounded \
                --preview-window='right:62%:wrap' \
                --preview "${preview_cmd}" < "${rows_file}"
        )" || break

        key="$(printf '%s\n' "${selection}" | sed -n '1p')"
        line="$(printf '%s\n' "${selection}" | sed -n '2p')"
        [ -n "${line}" ] || break

        IFS=$'\t' read -r risk repo wf _fork _label <<< "${line}"

        case "${key}" in
            ctrl-o)
                echo "[*] Opening ${ORG}/${repo}/${wf} in browser..."
                GH_HOST="${GH_HOST}" gh browse "${wf}" --repo "${ORG}/${repo}"
                ;;
            ctrl-a)
                echo "[*] Opening ${ORG}/${repo} Actions tab in browser..."
                GH_HOST="${GH_HOST}" gh browse --actions --repo "${ORG}/${repo}"
                ;;
            *)
                local_file="$(fetch_workflow_yaml "${GH_HOST}" "${ORG}" "${repo}" "${wf}" || true)"
                if [ -n "${local_file}" ]; then
                    "${PAGER:-less -R}" "${local_file}"
                else
                    echo "[-] Could not fetch ${ORG}/${repo}/${wf}" >&2
                fi
                ;;
        esac
    done
}

if [ "${MODE}" = "--triage-only" ]; then
    triage_findings
    exit 0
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

        content_file="$(fetch_workflow_yaml "${GH_HOST}" "${ORG}" "${repo}" "${wf_path}" || true)"
        [ -n "${content_file}" ] || continue

        content="$(cat "${content_file}")"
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

if [ -t 0 ] && [ -t 1 ] && [ "${matches_found}" -gt 0 ]; then
    triage_findings
fi
EOF
chmod +x scan_pull_request_target.sh
