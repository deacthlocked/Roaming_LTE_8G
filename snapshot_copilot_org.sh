cat << 'EOF' > snapshot_copilot_org.sh
#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   ./snapshot_copilot_org.sh <org> [out_dir] [enterprise_slug] [hostname]
# Example:
#   ./snapshot_copilot_org.sh my-org ./copilot-snapshots my-enterprise

ORG="${1:-}"
OUT_ROOT="${2:-./copilot-snapshots}"
ENTERPRISE="${3:-}"
GH_HOST="${4:-github.com}"

if [ -z "${ORG}" ]; then
    echo "Usage: $0 <org> [out_dir] [enterprise_slug] [hostname]" >&2
    exit 1
fi

for cmd in gh jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "[-] Missing required command: $cmd" >&2
        exit 1
    fi
done

if ! gh auth status --hostname "${GH_HOST}" >/dev/null 2>&1; then
    echo "[-] gh is not authenticated for ${GH_HOST}. Run: gh auth login --hostname ${GH_HOST}" >&2
    exit 1
fi

stamp="$(date -u '+%Y%m%dT%H%M%SZ')"
snap_dir="${OUT_ROOT}/${ORG}/${stamp}"
mkdir -p "${snap_dir}"

api_get() {
    local path="$1"
    local out_file="$2"
    if gh api --hostname "${GH_HOST}" -H "Accept: application/vnd.github+json" "${path}" > "${out_file}" 2>"${out_file}.err"; then
        rm -f "${out_file}.err"
    else
        echo "[!] Warning: ${path} failed ($(head -n1 "${out_file}.err" 2>/dev/null || true))" >&2
        printf '{"error":true,"endpoint":%s}\n' "$(printf '%s' "${path}" | jq -Rs .)" > "${out_file}"
        rm -f "${out_file}.err"
    fi
}

echo "[*] Snapshotting Copilot state for ${ORG} (${GH_HOST}) -> ${snap_dir}"

# 1. Org Copilot billing & feature policies
api_get "/orgs/${ORG}/copilot/billing" "${snap_dir}/org_billing.json"

# 2. Assigned Copilot seats (normalized/sorted for clean diffs)
gh api --hostname "${GH_HOST}" --paginate -H "Accept: application/vnd.github+json" \
    "/orgs/${ORG}/copilot/billing/seats?per_page=100" \
    | jq -s '{
        total_seats: (map(.total_seats // 0) | max // 0),
        seats: (
          [.[].seats[]?]
          | sort_by(.assignee.login // "")
          | map({
              login: .assignee.login,
              plan_type: .plan_type,
              assigning_team: (.assigning_team.slug // null),
              pending_cancellation_date: .pending_cancellation_date,
              last_activity_at: .last_activity_at,
              last_activity_editor: .last_activity_editor
            })
        )
      }' > "${snap_dir}/org_seats.json" 2>/dev/null || echo '{"error":true}' > "${snap_dir}/org_seats.json"

# 3. Organization audit log filtered to Copilot events (if permitted)
gh api --hostname "${GH_HOST}" --paginate -H "Accept: application/vnd.github+json" \
    "/orgs/${ORG}/audit-log?phrase=action:copilot&per_page=100" \
    > "${snap_dir}/org_audit_copilot.json" 2>/dev/null || echo '[]' > "${snap_dir}/org_audit_copilot.json"

# 4. Optional enterprise audit log snapshot
if [ -n "${ENTERPRISE}" ]; then
    gh api --hostname "${GH_HOST}" --paginate -H "Accept: application/vnd.github+json" \
        "/enterprises/${ENTERPRISE}/audit-log?phrase=action:copilot&per_page=100" \
        > "${snap_dir}/enterprise_audit_copilot.json" 2>/dev/null || echo '[]' > "${snap_dir}/enterprise_audit_copilot.json"
fi

# Diff against the immediately preceding snapshot if one exists
prev_dir="$(find "${OUT_ROOT}/${ORG}" -mindepth 1 -maxdepth 1 -type d | sort | tail -n 2 | head -n 1 || true)"
if [ -n "${prev_dir}" ] && [ "${prev_dir}" != "${snap_dir}" ]; then
    diff_file="${snap_dir}/diff_from_$(basename "${prev_dir}").patch"
    {
        echo "=== Diff: $(basename "${prev_dir}") -> ${stamp} ==="
        diff -u <(jq -S 'del(.seat_breakdown)' "${prev_dir}/org_billing.json" 2>/dev/null || true) \
                 <(jq -S 'del(.seat_breakdown)' "${snap_dir}/org_billing.json" 2>/dev/null || true) || true
        diff -u <(jq -S '.seats' "${prev_dir}/org_seats.json" 2>/dev/null || true) \
                 <(jq -S '.seats' "${snap_dir}/org_seats.json" 2>/dev/null || true) || true
    } > "${diff_file}"
    echo "[+] Saved diff: ${diff_file}"
fi

echo "[+] Snapshot complete."
EOF
chmod +x snapshot_copilot_org.sh
