mkdir -p ~/.local/bin
cat << 'EOF' > ~/.local/bin/gh-palette
#!/usr/bin/env bash
set -euo pipefail

# Dependencies check
for cmd in fzf gh jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "[-] Missing dependency: $cmd" >&2
        exit 1
    fi
done

build_items() {
    local repo_limit=30
    local issue_limit=20

    # Local CLI actions (static, fast)
    cat << 'ACTIONS'
ACTION	git-status	git status -sb	[CLI] Git status (short branch)
ACTION	git-log	git log -n 10 --oneline --graph --decorate	[CLI] Recent commits graph
ACTION	git-pull	git pull --rebase	[CLI] Pull with rebase
ACTION	pr-list	gh pr list --limit 15	[CLI] List open pull requests
ACTION	issue-create	gh issue create	[CLI] Create a new issue
ACTION	repo-view-web	gh repo view --web	[CLI] Open current repo in browser
ACTIONS

    # GitHub repositories (authenticated user)
    if gh auth status >/dev/null 2>&1; then
        gh repo list --limit "$repo_limit" --json nameWithOwner,description 2>/dev/null \
            | jq -r '.[] | "REPO\t\(.nameWithOwner)\t\(.nameWithOwner)\t[REPO] \(.nameWithOwner) — \(.description // "no description")"'

        # Issues in the current repo (if inside a git checkout)
        if gh repo view >/dev/null 2>&1; then
            gh issue list --limit "$issue_limit" --state open --json number,title,url 2>/dev/null \
                | jq -r '.[] | "ISSUE\t\(.number)\t\(.url)\t[ISSUE #\(.number)] \(.title)"'
        fi
    fi
}

selection="$(
    build_items | fzf \
        --delimiter=$'\t' \
        --with-nth=4 \
        --prompt='> ' \
        --header='Enter: run/open | Ctrl-O: open in browser | Esc: cancel' \
        --expect=ctrl-o \
        --layout=reverse \
        --height=60% \
        --border=rounded \
        --no-multi
)" || exit 0

key="$(printf '%s\n' "$selection" | sed -n '1p')"
line="$(printf '%s\n' "$selection" | sed -n '2p')"
[ -n "$line" ] || exit 0

IFS=$'\t' read -r kind target payload _label <<< "$line"

case "$kind" in
    ACTION)
        if [ "$key" = "ctrl-o" ] && [[ "$target" == "pr-list" || "$target" == "issue-create" ]]; then
            gh repo view --web
        else
            echo "[*] Running: $payload"
            eval "$payload"
        fi
        ;;
    REPO)
        if [ "$key" = "ctrl-o" ]; then
            gh repo view "$target" --web
        else
            echo "[*] Opening repo view for $target..."
            gh repo view "$target"
        fi
        ;;
    ISSUE)
        if [ "$key" = "ctrl-o" ]; then
            gh issue view "$target" --web
        else
            gh issue view "$target"
        fi
        ;;
esac
EOF
chmod +x ~/.local/bin/gh-palette
bind-key k display-popup -E -w 80% -h 60% "gh-palette"
export PATH="$HOME/.local/bin:$PATH"
bind -x '"\C-k": gh-palette' 2>/dev/null || true
