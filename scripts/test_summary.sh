#!/usr/bin/env bash
# 指定したフィードの最新2記事を、rss-stateを使わずに要約してSlackへ投稿する（要約の形を試すため）。
set -euo pipefail
umask 077
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
feed_url=${1:?フィードのURLを指定してください}
bin=${RSS_CURATOR_BIN:-"$root/rss-curator"}
if [[ ! -x "$bin" ]]; then go build -o "$bin" .; fi
: "${NOTIFY_SLACK_TOKEN:?NOTIFY_SLACK_TOKENを設定してください}"
: "${NOTIFY_SLACK_CHANNEL_ID:?NOTIFY_SLACK_CHANNEL_IDを設定してください}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
output="$work/output"
jq -n --arg url "$feed_url" '[{name: "要約のテスト", url: $url, mode: "all"}]' >"$work/feeds.json"
# 状態は一時ファイルなので、初回扱いで最新2記事だけが対象になる。
"$bin" run -config "$work/feeds.json" -state "$work/state.json" -output "$output"
# 投稿の処理はrun.shと同じものを使う。
eval "$(awk '/^post_article\(\) \{/{p=1} /^while IFS=/{p=0} p' scripts/run.sh)"
shopt -s nullglob
files=("$output"/pending/*.md)
[[ ${#files[@]} -gt 0 ]] || { echo '投稿する記事がありませんでした' >&2; exit 1; }
for f in "${files[@]}"; do
  id=$(basename "$f" .md)
  event="ready $id"
  if ! post_article >"$work/slack.log" 2>&1; then
    echo "Slackへの投稿に失敗しました: $id" >&2
    grep -oE 'missing_scope|invalid_auth|not_authed|not_in_channel|channel_not_found|invalid_blocks|msg_too_long|ratelimited' "$work/slack.log" | sed 's/^/Slack error: /' >&2 || true
    exit 1
  fi
  sleep 1
done
echo "${#files[@]}件を投稿しました"
