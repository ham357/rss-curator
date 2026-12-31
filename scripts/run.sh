#!/usr/bin/env bash
set -euo pipefail
umask 077
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
bin=${RSS_CURATOR_BIN:-"$root/rss-curator"}
if [[ ! -x "$bin" ]]; then go build -o "$bin" .; fi
work=$(mktemp -d)
state_dir="$work/state"
output="$work/output"
attached=0
initial_branch=""
worker=""
checkpoint() {
  [[ -f "$state_dir/state.json" ]] || return 0
  git -C "$state_dir" add -- state.json || return 1
  if ! git -C "$state_dir" diff --cached --quiet; then
    git -C "$state_dir" -c user.name=github-actions\[bot\] -c user.email=41898282+github-actions\[bot\]@users.noreply.github.com commit -q -m '処理状態を更新' || return 1
  fi
  git -C "$state_dir" push origin HEAD:refs/heads/rss-state || return 1
}
cleanup() {
  status=$?
  trap - EXIT
  if [[ -n "$worker" ]]; then
    exec 4>&-
    kill "$worker" 2>/dev/null || true
    wait "$worker" 2>/dev/null || true
  fi
  if [[ "$attached" == 1 ]]; then
    if ! checkpoint; then echo '状態の保存に失敗しました' >&2; status=1; fi
    git worktree remove --force "$state_dir" >/dev/null 2>&1 || true
  fi
  if [[ -n "$initial_branch" ]]; then git branch -D "$initial_branch" >/dev/null 2>&1 || true; fi
  rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ "${1:-}" == '--dry-run' ]]; then
  # リモートへの書き込みとSlack投稿をしない。ローカル状態は任意。
  dry_state=${RSS_STATE_FILE:-state.json}
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    remote_status=0
    git ls-remote --exit-code origin refs/heads/rss-state >"$work/remote" || remote_status=$?
    if [[ "$remote_status" == 0 ]]; then
      git fetch --no-tags origin refs/heads/rss-state
      git show FETCH_HEAD:state.json >"$work/state.json"
      dry_state="$work/state.json"
    elif [[ "$remote_status" != 2 ]]; then
      echo 'rss-stateブランチの確認に失敗しました' >&2; exit 1
    fi
  fi
  "$bin" run -config feeds.json -state "$dry_state" -output "$output" -dry-run
  exit 0
fi
: "${NOTIFY_SLACK_TOKEN:?NOTIFY_SLACK_TOKENを設定してください}"
: "${NOTIFY_SLACK_CHANNEL_ID:?NOTIFY_SLACK_CHANNEL_IDを設定してください}"
command -v notify_slack >/dev/null || { echo 'notify_slackがありません' >&2; exit 1; }
remote_status=0
git ls-remote --exit-code origin refs/heads/rss-state >"$work/remote" || remote_status=$?
if [[ "$remote_status" == 0 ]]; then
  git fetch --no-tags origin refs/heads/rss-state
  git worktree add --detach "$state_dir" FETCH_HEAD
elif [[ "$remote_status" == 2 ]]; then
  git worktree add --detach "$state_dir" HEAD
  attached=1
  initial_branch="rss-curator-initial-$$"
  git -C "$state_dir" switch --orphan "$initial_branch"
else
  echo 'rss-stateブランチの確認に失敗しました' >&2; exit 1
fi
attached=1
# 1記事ごとにGoを待機させ、シェルで投稿と永続化を完了する。
mkfifo "$work/events" "$work/replies"
"$bin" run -config feeds.json -state "$state_dir/state.json" -output "$output" -stream \
  <"$work/replies" >"$work/events" &
worker=$!
exec 4>"$work/replies"
exec 3<"$work/events"
post_article() {
  if [[ "${SLACK_POST_MODE:-snippet}" == message ]]; then
    local text
    if [[ "$event" == link\ * ]]; then
      text=$(printf '%s' "$link_payload" | base64 --decode)
    else
      text=$(to_slack_markdown <"$output/pending/$id.md")
    fi
    # markdownブロックは12,000文字までなので、長すぎる要約だけ従来のスニペットで投稿する。
    if (( ${#text} <= 11000 )); then
      post_with_thread "$text"
      return
    fi
  fi
  if [[ "$event" == link\ * ]]; then
    printf '%s' "$link_payload" | base64 --decode | notify_slack -c /dev/null -snippet -snippet-type text -filename "$id.txt"
  else
    notify_slack -c /dev/null -snippet -snippet-type markdown -filename "$id.md" <"$output/pending/$id.md"
  fi
}
# Goが書いた投稿本文（# タイトル、原文URL、情報源、score、要約）を、Slackで読みやすい形に並べ替える。
to_slack_markdown() {
  local line title="" url="" source="" score="" body="" in_header=1 meta
  while IFS= read -r line || [[ -n "$line" ]]; do
    if (( in_header )); then
      case "$line" in
        '# '*) [[ -z "$title" ]] && { title=${line#'# '}; continue; } ;;
        '原文URL: '*) [[ -z "$url" ]] && { url=${line#'原文URL: '}; continue; } ;;
        '情報源: '*) [[ -z "$source" ]] && { source=${line#'情報源: '}; continue; } ;;
        'score: '*) [[ -z "$score" ]] && { score=${line#'score: '}; continue; } ;;
        '') continue ;;
      esac
      in_header=0
    fi
    body+="$line"$'\n'
  done
  meta=""
  [[ -n "$source" ]] && meta=$source
  [[ -n "$score" ]] && meta+="${meta:+ ・ }score $score"
  printf '**[%s](%s)**\n' "$title" "$url"
  [[ -n "$meta" ]] && printf '%s\n' "$meta"
  [[ -n "$body" ]] && printf '\n%s' "$body"
  return 0
}
# 表面にはタイトル・ひとこと・As-is/To-beを出し、箇条書き・見るべきポイント・用語集・英語の表現はスレッドに書く。
# 詳細の始まりは、最初の箇条書きか「見るべきポイント」「用語集」「英語の表現」の見出しで判断する。
post_with_thread() {
  local text=$1 surface="" detail="" line in_detail=0 ts
  while IFS= read -r line || [[ -n "$line" ]]; do
    if (( ! in_detail )) && [[ "$line" =~ ^(-\ |\*\*見るべきポイント\*\*|\*\*用語集\*\*|\*\*英語の表現\*\*) ]]; then
      in_detail=1
    fi
    if (( in_detail )); then detail+="$line"$'\n'; else surface+="$line"$'\n'; fi
  done <<<"$text"
  # 末尾の空行を落とす。
  surface=$(printf '%s' "$surface"); detail=$(printf '%s' "$detail")
  printf '%s' "$surface" | post_message || return 1
  ts=$(jq -r '.ts // empty' "$work/slack-response.json")
  [[ -z "$detail" || -z "$ts" ]] && return 0
  # 表面は投稿済みなので、スレッドの失敗で全体を失敗にすると次の実行で表面が重複する。1回だけやり直し、だめなら警告に留める。
  printf '%s' "$detail" | post_message "$ts" && return 0
  sleep 2
  printf '%s' "$detail" | post_message "$ts" && return 0
  echo "スレッドへの投稿に失敗しました（表面は投稿済み）" >&2
  return 0
}
# chat.postMessageでmarkdownブロックとして投稿する。リンクのプレビューは展開しない。
# 引数にtsを渡すと、そのメッセージのスレッドに返信する。
post_message() {
  local text fallback thread_ts=${1:-} header="$work/slack-header" response="$work/slack-response.json"
  text=$(cat)
  if [[ -n "$thread_ts" ]]; then
    fallback='詳細'
  else
    fallback=$(head -n 1 <<<"$text" | sed -e 's/^\*\*\[//' -e 's/\](.*$//')
  fi
  printf 'Authorization: Bearer %s\n' "$NOTIFY_SLACK_TOKEN" >"$header"
  jq -cn --arg ch "$NOTIFY_SLACK_CHANNEL_ID" --arg text "$text" --arg fb "$fallback" --arg ts "$thread_ts" \
    '{channel: $ch, text: $fb, unfurl_links: false, unfurl_media: false, blocks: [{type: "markdown", text: $text}]} + (if $ts == "" then {} else {thread_ts: $ts} end)' |
    curl -sS --max-time 60 -H "@$header" -H 'Content-Type: application/json; charset=utf-8' \
      --data-binary @- https://slack.com/api/chat.postMessage >"$response"
  rm -f "$header"
  jq -e '.ok == true' "$response" >/dev/null && return 0
  jq -r '.error // "unknown_error"' "$response"
  return 1
}
while IFS= read -r event <&3; do
  case "$event" in
    'ready '*|'link '*)
      link_payload=""
      if [[ "$event" == link\ * ]]; then
        link_data=${event#link }
        id=${link_data%% *}
        link_payload=${link_data#* }
        [[ "$link_payload" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || { echo '投稿データが不正です' >&2; exit 1; }
      else
        id=${event#ready }
      fi
      [[ "$id" =~ ^[0-9a-f]{64}$ ]] || { echo '投稿IDが不正です' >&2; exit 1; }
      if post_article >"$work/slack.log" 2>&1; then
        echo posted >&4
      else
        slack_status=$?
        echo "Slackへの投稿に失敗しました: $id (notify_slack exit=$slack_status)" >&2
        # 出力全文にはトークンや要約が含まれ得るため、既知のエラーコードだけを出す。
        while IFS= read -r line || [[ -n "$line" ]]; do
          if [[ "$line" =~ (^|[^a-z_])(missing_scope|invalid_auth|not_authed|token_revoked|token_expired|account_inactive|not_in_channel|channel_not_found|no_permission|is_archived|invalid_arguments|invalid_snippet_type|file_uploads_disabled|file_upload_size_restricted|ratelimited|rate_limited|internal_error|fatal_error|request_timeout|service_unavailable|method_deprecated|invalid_blocks|msg_too_long)([^a-z_]|$) ]]; then
            echo "Slack error: ${BASH_REMATCH[2]}" >&2
          fi
        done <"$work/slack.log"
        echo failed >&4
        wait "$worker" || true
        worker=""
        exit 1
      fi
      ;;
    saved)
      if ! checkpoint; then
        echo '投稿成功後の状態の永続化に失敗しました' >&2
        echo failed >&4
        wait "$worker" || true
        worker=""
        exit 1
      fi
      sleep 1
      echo continue >&4
      ;;
    *) echo 'Goからの通知が不正です' >&2; exit 1 ;;
  esac
done
status=0
wait "$worker" || status=$?
worker=""
exit "$status"
