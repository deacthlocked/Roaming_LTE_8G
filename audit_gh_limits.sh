cat << 'EOF' > audit_gh_limits.sh
#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   ./audit_gh_limits.sh <org> [enterprise_slug] [output_jsonl]
# Example:
#   ./audit_gh_limits.sh my-org my-enterprise /tmp/gh_limits_audit.jsonl

ORG="${1:-}"
ENTERPRISE="${2:-}"
OUT_JSONL="${3:-/tmp/gh_limits_audit.jsonl}"

SOFT_ORG_USERS=25000
HARD_ORG_USERS=50000
SOFT_ORG_TEAMS=25000
HARD_ORG_TEAMS=50000
SOFT_ENT_ORGS=500
HARD_ENT_ORGS=1000

if [ -z "${ORG}" ]; then
    echo "Usage: $0 <org> [enterprise_slug] [output_jsonl]" >&2
    exit 1
fi

for cmd in gh jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "[-] Missing required command: $cmd" >&2
        exit 1
    fi
done

if ! gh auth status >/dev/null 2>&1; then
    echo "[-] gh is not authenticated. Run: gh auth login" >&2
    exit 1
fi

status_for_count() {
    local val="$1" soft="$2" hard="$3"
    if [ "$val" -ge "$hard" ]; then
        echo "HARD_EXCEEDED"
    elif [ "$val" -ge "$soft" ]; then
        echo "SOFT_WARNING"
    else
        echo "OK"
    fi
}

# Total count via Link header pagination when available, falling back to array length.
count_paginated_items() {
    local endpoint="$1"
    local headers body total last_page

    headers="$(mktemp)"
    body="$(mktemp)"
    trap 'rm -f "$headers" "$body"' RETURN

    gh api --paginate -i "${endpoint}?per_page=100" > "${headers}" 2>/dev/null || {
        echo "0"
        return 0
    }

    last_page="$(grep -i '^link:' "${headers}" | tr ',' '\n' | grep -i 'rel="last"' | sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p' | tail -n1 || true)"
    if [ -n "${last_page}" ]; then
        # Fetch only the last page to compute exact total without summing duplicate headers
        local last_json last_count
        last_json="$(gh api "${endpoint}?per_page=100&page=${last_page}" 2>/dev/null || echo '[]')"
        last_count="$(printf '%s' "$last_json" | jq 'if type=="array" then length else 0 end')"
        echo $(( (last_page - 1) * 100 + last_count ))
    else
        local all_json
        all_json="$(gh api --slurp "${endpoint}?per_page=100" 2>/dev/null || echo '[]')"
        printf '%s' "$all_json" | jq '[.[][]? ] | length'
    fi
}

org_members="$(count_paginated_items "/orgs/${ORG}/members")"
org_teams="$(count_paginated_items "/orgs/${ORG}/teams")"

member_status="$(status_for_count "$org_members" "$SOFT_ORG_USERS" "$HARD_ORG_USERS")"
team_status="$(status_for_count "$org_teams" "$SOFT_ORG_TEAMS" "$HARD_ORG_TEAMS")"

ent_orgs="null"
ent_status="SKIPPED"
if [ -n "${ENTERPRISE}" ]; then
    # Enterprise orgs via GraphQL (requires enterprise read permissions)
    ent_orgs="$(gh api graphql -f enterprise="${ENTERPRISE}" -f query='
      query($enterprise: String!) {
        enterprise(slug: $enterprise) {
          organizations(first: 1) {
            totalCount
          }
        }
      }' --jq '.data.enterprise.organizations.totalCount // 0' 2>/dev/null || echo "0")"
    ent_status="$(status_for_count "$ent_orgs" "$SOFT_ENT_ORGS" "$HARD_ENT_ORGS")"
fi

ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

echo "=== GitHub Platform Limits Audit (${ts}) ==="
printf "Org Members (%s): %s  [soft=%s, hard=%s] -> %s\n" "$ORG" "$org_members" "$SOFT_ORG_USERS" "$HARD_ORG_USERS" "$member_status"
printf "Org Teams   (%s): %s  [soft=%s, hard=%s] -> %s\n" "$ORG" "$org_teams" "$SOFT_ORG_TEAMS" "$HARD_ORG_TEAMS" "$team_status"
if [ -n "${ENTERPRISE}" ]; then
    printf "Ent Orgs    (%s): %s  [soft=%s, hard=%s] -> %s\n" "$ENTERPRISE" "$ent_orgs" "$SOFT_ENT_ORGS" "$HARD_ENT_ORGS" "$ent_status"
else
    echo "Ent Orgs    : skipped (pass enterprise slug as arg 2)"
fi
echo "Note        : Enterprise user count requires SCIM/audit/billing export (not queried here)."

jq -nc \
  --arg timestamp "$ts" \
  --arg org "$ORG" \
  --arg enterprise "$ENTERPRISE" \
  --argjson org_members "$org_members" \
  --arg member_status "$member_status" \
  --argjson org_teams "$org_teams" \
  --arg team_status "$team_status" \
  --argjson ent_orgs "$ent_orgs" \
  --arg ent_status "$ent_status" \
  '{
    timestamp: $timestamp,
    org: $org,
    enterprise: (if $enterprise == "" then null else $enterprise end),
    checks: {
      org_members: { count: $org_members, soft_limit: 25000, hard_limit: 50000, status: $member_status },
      org_teams: { count: $org_teams, soft_limit: 25000, hard_limit: 50000, status: $team_status },
      enterprise_orgs: { count: $ent_orgs, soft_limit: 500, hard_limit: 1000, status: $ent_status }
    }
  }' >> "${OUT_JSONL}"

echo "[+] Appended JSONL report to ${OUT_JSONL}"
EOF
chmod +x audit_gh_limits.sh
