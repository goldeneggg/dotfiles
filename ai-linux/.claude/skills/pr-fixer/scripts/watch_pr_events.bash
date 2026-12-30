#!/bin/bash
# watch_pr_events.bash — PRの新規CI失敗・レビューコメントをポーリングで検出する
#
# 使い方:
#   watch_pr_events.bash init --repo OWNER/REPO --pr NUMBER --state-dir DIR [--watch SPEC] [--include-existing]
#   watch_pr_events.bash wait --state-dir DIR
#   watch_pr_events.bash validate [--watch SPEC]
#
# SPEC: [<間隔>][,<最大監視回数>]。例: 1m,3 / 30s / ,10 / 空文字
#   間隔は <正の整数>s または <正の整数>m（10秒以上）。省略時は 2m。
#   最大監視回数は正の整数。省略時は 5。
#
# init: 現時点のコメント・失敗check・approveを既知として記録し、監視の基準点にする。
#   --include-existing 指定時は、approve以外の既存イベントを新規イベントとして出力してから記録する。
# wait: 間隔ごとにPRを確認し、新規イベントの検出または停止条件で終了する。
#   最大監視回数を省略した場合は、回数に達しても、未完了のCIがある間と、イベントを処理した
#   直後の1回は監視を延長する。延長は監視開始（init）から40分以内に限る。
# validate: SPECの書式だけを検証し、{"interval_seconds":N,"max_polls":M} を出力する。
#   GitHub APIは呼ばない。PR作成前に値を確かめたい呼出し元のためにある。
#   approveによる停止は、監視開始後のapproveがあり、現在のheadに未完了のCIがなく、
#   その回に新規イベントがない場合に限る。approve後に完了したCIの失敗を見逃さないためである。
#
# 出力（JSON Lines）: 新規イベントを1行ずつ出力し、最終行に必ず
#   {"kind":"status", ..., "stop_reason": null | "pr_not_open" | "approved" | "max_polls_reached"}
# を出力する。stop_reasonがnullでなければ、同時に出力したイベントを処理した後に監視を終える。
#
# 終了コード: 0 = 正常（status行を出力）, 1 = GitHub APIからの取得失敗, 2 = 入力エラー
#
# gh認証ユーザー自身のコメント・reviewは、スキルが投稿した返信を再検出して
# 処理が自己ループしないよう、常に除外する。

set -euo pipefail

readonly EXIT_FETCH_ERROR=1
readonly EXIT_USAGE_ERROR=2
readonly DEFAULT_INTERVAL="2m"
readonly DEFAULT_MAX_POLLS=5
# 1回の監視でAPIを約6回呼ぶ。10秒未満にすると認証済みREST APIの
# 上限（5,000回/時）に近づくため、下限を設ける。
readonly MIN_INTERVAL_SECONDS=10
# 完了しないcheckがあっても監視を終えるための上限。
# issue-performerの --commit-push-pr-follow-once が初回CIを待つ上限と揃える。
readonly EXTENSION_LIMIT_SECONDS=2400

usage() {
  sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit "${EXIT_USAGE_ERROR}"
}

fail_usage() {
  echo "エラー: $1" >&2
  exit "${EXIT_USAGE_ERROR}"
}

# SPECを解析し、INTERVAL_SECONDS・MAX_POLLS・EXTENDABLEへ設定する。
# 回数が明示された場合は、利用者が決めた長さを優先して延長しない。
parse_watch_spec() {
  local spec="$1"
  local interval="${spec}"
  local max_polls=""
  if [[ "${spec}" == *,* ]]; then
    interval="${spec%%,*}"
    max_polls="${spec#*,}"
  fi
  [ -n "${interval}" ] || interval="${DEFAULT_INTERVAL}"
  EXTENDABLE=false
  if [ -z "${max_polls}" ]; then
    max_polls="${DEFAULT_MAX_POLLS}"
    EXTENDABLE=true
  fi

  if [[ ! "${interval}" =~ ^([1-9][0-9]*)([sm])$ ]]; then
    fail_usage "--watch '${spec}' の間隔 '${interval}' は不正です。30s や 5m のように <正の整数>s または <正の整数>m で指定してください"
  fi
  INTERVAL_SECONDS="${BASH_REMATCH[1]}"
  if [ "${BASH_REMATCH[2]}" = "m" ]; then
    INTERVAL_SECONDS=$((INTERVAL_SECONDS * 60))
  fi
  if [ "${INTERVAL_SECONDS}" -lt "${MIN_INTERVAL_SECONDS}" ]; then
    fail_usage "--watch '${spec}' の間隔 '${interval}' は短すぎます。GitHub APIの呼出し上限を避けるため ${MIN_INTERVAL_SECONDS}s 以上を指定してください"
  fi
  if [[ ! "${max_polls}" =~ ^[1-9][0-9]*$ ]]; then
    fail_usage "--watch '${spec}' の最大監視回数 '${max_polls}' は不正です。1m,3 のように正の整数で指定してください"
  fi
  MAX_POLLS="${max_polls}"
}

# ghは成功時にもポーリング向けのhintを標準エラーへ出す。長時間の監視で出力が
# 膨らまないよう、標準エラーは失敗時だけ表示する。
run_gh() {
  local status=0
  gh "$@" 2>"${GH_STDERR_FILE}" || status=$?
  if [ "${status}" -ne 0 ]; then
    cat "${GH_STDERR_FILE}" >&2
  fi
  return "${status}"
}

# 出力: "<state>\t<head SHA>"
fetch_pr_state() {
  run_gh pr view "${PR_NUMBER}" --repo "${REPO}" --json state,headRefOid \
    --jq '[.state, .headRefOid] | @tsv'
}

# 各イベントを "<key>\t<JSON>" の1行で出力する。keyは既知判定に使う一意な識別子。
# approveだけは処理対象ではなく停止条件のため、"approval:<id>\t<login>" で出力する。
# 未完了のCIは停止条件の判定で件数だけを使うため、"pending:<id>" で出力する。
# check名を含めないのは、名前の改行が偽のイベント行として解釈されるのを防ぐためである。
collect_events() {
  local head_sha="$1"
  local bot_expr='(.user.type == "Bot" or (.user.login | endswith("[bot]")))'
  local not_self="select(.user.login != \"${SELF_LOGIN}\")"

  run_gh api --paginate "repos/${REPO}/pulls/${PR_NUMBER}/comments?per_page=100" --jq "
    .[] | ${not_self}
    | {kind: \"review_comment\", key: \"review_comment:\(.id)\", url: .html_url,
       author: .user.login, author_is_bot: ${bot_expr}, created_at: .created_at,
       path: .path, in_reply_to_id: .in_reply_to_id}
    | \"\(.key)\t\(tojson)\"" || return 1

  run_gh api --paginate "repos/${REPO}/issues/${PR_NUMBER}/comments?per_page=100" --jq "
    .[] | ${not_self}
    | {kind: \"issue_comment\", key: \"issue_comment:\(.id)\", url: .html_url,
       author: .user.login, author_is_bot: ${bot_expr}, created_at: .created_at}
    | \"\(.key)\t\(tojson)\"" || return 1

  # 本文のないreviewはinline commentだけを持つため、review_commentとして別途検出される。
  run_gh api --paginate "repos/${REPO}/pulls/${PR_NUMBER}/reviews?per_page=100" --jq "
    .[] | ${not_self}
    | (select(.state == \"APPROVED\") | \"approval:\(.id)\t\(.user.login)\"),
      (select((.body // \"\") != \"\")
       | {kind: \"review\", key: \"review:\(.id)\", url: .html_url, author: .user.login,
          author_is_bot: ${bot_expr}, created_at: .submitted_at, review_state: .state}
       | \"\(.key)\t\(tojson)\")" || return 1

  run_gh api --paginate "repos/${REPO}/commits/${head_sha}/check-runs?per_page=100" --jq "
    .check_runs[]
    | if .status != \"completed\" then \"pending:check_run:\(.id)\"
      elif (.conclusion == \"failure\" or .conclusion == \"timed_out\" or .conclusion == \"startup_failure\") then
        {kind: \"check_run\", key: \"check_run:\(.id)\", url: .html_url, name: .name,
         conclusion: .conclusion, head_sha: .head_sha, created_at: .completed_at}
        | \"\(.key)\t\(tojson)\"
      else empty end" || return 1

  # GitHub Actions以外のCIが使うcommit status。contextごとの最新状態だけが返る。
  # statusが1件もなくても全体の .state は pending になるため、個々のstatusで判定する。
  run_gh api "repos/${REPO}/commits/${head_sha}/status" --jq "
    .sha as \$sha | .statuses[]
    | if .state == \"pending\" then \"pending:status:\(.id)\"
      elif (.state == \"failure\" or .state == \"error\") then
        {kind: \"status\", key: \"status:\(.id)\", url: .target_url, name: .context,
         conclusion: .state, head_sha: \$sha, created_at: .updated_at}
        | \"\(.key)\t\(tojson)\"
      else empty end" || return 1
}

# PRの状態を取得し、PR_STATEとHEAD_SHAへ設定する。OPENならイベントをEVENTSへ、
# 現在のheadで未完了のCIの件数をPENDING_CIへ設定する。
# exitで終了コードを呼出し元へ伝えるため、コマンド置換（サブシェル）で呼ばない。
load_pr_snapshot() {
  local pr_state_line collected
  pr_state_line="$(fetch_pr_state)" || {
    echo "エラー: PR ${REPO}#${PR_NUMBER} の状態を取得できませんでした" >&2
    exit "${EXIT_FETCH_ERROR}"
  }
  PR_STATE="${pr_state_line%%$'\t'*}"
  HEAD_SHA="${pr_state_line#*$'\t'}"
  EVENTS=""
  PENDING_CI=0
  [ "${PR_STATE}" = "OPEN" ] || return 0
  collected="$(collect_events "${HEAD_SHA}")" || {
    echo "エラー: PR ${REPO}#${PR_NUMBER} (head ${HEAD_SHA}) のコメントまたはcheckを取得できませんでした" >&2
    exit "${EXIT_FETCH_ERROR}"
  }
  EVENTS="$(printf '%s\n' "${collected}" | grep -v '^pending:' || true)"
  PENDING_CI="$(printf '%s\n' "${collected}" | grep -c '^pending:' || true)"
}

# 監視開始後にapproveしたユーザーを、重複を除いたJSON配列で出力する。
# GitHubのloginは英数字・ハイフン（botは末尾の[bot]）だけのため、エスケープは不要である。
approved_by_json() {
  local login json=""
  while IFS= read -r login; do
    [ -n "${login}" ] && json="${json:+${json},}\"${login}\""
  done < <(awk '!seen[$0]++' "${STATE_DIR}/approved_by")
  printf '[%s]' "${json}"
}

# 引数: stop_reason（"null" またはJSON文字列）, approved_byのJSON配列, 追加のJSONフィールド
print_status() {
  local stop_reason="$1"
  local approved_by="$2"
  local extra_fields="${3:-}"
  printf '{"kind":"status","pr_state":"%s","head_sha":"%s","polls_done":%s,"max_polls":%s,"interval_seconds":%s,"stop_reason":%s,"approved_by":%s,"pending_checks":%s%s}\n' \
    "${PR_STATE}" "${HEAD_SHA}" "${POLLS_DONE}" "${MAX_POLLS}" "${INTERVAL_SECONDS}" \
    "${stop_reason}" "${approved_by}" "${PENDING_CI}" "${extra_fields}"
}

run_init() {
  mkdir -p "${STATE_DIR}"
  POLLS_DONE=0

  load_pr_snapshot
  if [ "${PR_STATE}" != "OPEN" ]; then
    print_status '"pr_not_open"' '[]'
    return 0
  fi

  printf 'repo=%s\npr=%s\ninterval_seconds=%s\nmax_polls=%s\nextendable=%s\nstarted_at=%s\n' \
    "${REPO}" "${PR_NUMBER}" "${INTERVAL_SECONDS}" "${MAX_POLLS}" "${EXTENDABLE}" "$(date +%s)" >"${STATE_DIR}/config"
  echo "${POLLS_DONE}" >"${STATE_DIR}/polls_done"
  # 開始前のapproveは停止条件に数えないため、approved_byは空で始める。
  : >"${STATE_DIR}/approved_by"
  if [ "${INCLUDE_EXISTING}" = true ]; then
    # 作成直後のPRなど、既存イベントもすべて監視の対象とする作業に由来する場合のため。
    # approveは停止条件の基準点なので、従来どおり既知として扱う。
    printf '%s\n' "${EVENTS}" | awk -F '\t' '$1 != "" && $1 !~ /^approval:/ { print $2 }'
  fi
  # 出力後に記録する。途中で中断されても未出力のイベントは失われない。
  if [ -n "${EVENTS}" ]; then
    printf '%s\n' "${EVENTS}" | cut -f1 >"${STATE_DIR}/seen"
  else
    : >"${STATE_DIR}/seen"
  fi

  local known_events=0
  if [ "${INCLUDE_EXISTING}" = false ]; then
    known_events="$(grep -cv '^approval:' "${STATE_DIR}/seen" || true)"
  fi
  print_status 'null' '[]' ",\"known_events\":${known_events},\"self_login\":\"${SELF_LOGIN}\""
}

load_config() {
  [ -f "${STATE_DIR}/config" ] || fail_usage "--state-dir '${STATE_DIR}' に設定がありません。先に init を実行してください"
  local key value
  while IFS='=' read -r key value; do
    case "${key}" in
      repo) REPO="${value}" ;;
      pr) PR_NUMBER="${value}" ;;
      interval_seconds) INTERVAL_SECONDS="${value}" ;;
      max_polls) MAX_POLLS="${value}" ;;
      extendable) EXTENDABLE="${value}" ;;
      started_at) STARTED_AT="${value}" ;;
    esac
  done <"${STATE_DIR}/config"
  POLLS_DONE="$(cat "${STATE_DIR}/polls_done")"
}

# 次の確認を延長の上限までに終えられる場合だけ成功する。
can_extend() {
  [ "${EXTENDABLE}" = true ] || return 1
  local elapsed=$(($(date +%s) - STARTED_AT))
  [ $((elapsed + INTERVAL_SECONDS)) -le "${EXTENSION_LIMIT_SECONDS}" ]
}

run_wait() {
  load_config
  if [ "${POLLS_DONE}" -ge "${MAX_POLLS}" ] && ! can_extend; then
    PR_STATE="UNKNOWN"
    HEAD_SHA=""
    PENDING_CI="null"
    print_status '"max_polls_reached"' "$(approved_by_json)"
    return 0
  fi

  local key value new_keys has_new_events stop_reason
  while true; do
    sleep "${INTERVAL_SECONDS}"
    load_pr_snapshot
    POLLS_DONE=$((POLLS_DONE + 1))
    echo "${POLLS_DONE}" >"${STATE_DIR}/polls_done"

    if [ "${PR_STATE}" != "OPEN" ]; then
      print_status '"pr_not_open"' "$(approved_by_json)"
      return 0
    fi

    new_keys=""
    has_new_events=false
    while IFS=$'\t' read -r key value; do
      [ -z "${key}" ] && continue
      grep -Fxq -- "${key}" "${STATE_DIR}/seen" && continue
      new_keys="${new_keys}${key}"$'\n'
      if [[ "${key}" == approval:* ]]; then
        # 以降のwait呼出しでも停止条件に使うため、状態ディレクトリへ残す。
        echo "${value}" >>"${STATE_DIR}/approved_by"
      else
        has_new_events=true
        printf '%s\n' "${value}"
      fi
    done <<<"${EVENTS}"
    # 出力後に記録する。途中で中断されても未出力のイベントは失われない。
    printf '%s' "${new_keys}" >>"${STATE_DIR}/seen"

    # 新規イベントがある回は、その処理（修正のpushで新しいCIが走る）を待ってから
    # approveによる停止を判定するため、approvedにしない。
    stop_reason="null"
    if [ "${has_new_events}" = false ] && [ -s "${STATE_DIR}/approved_by" ] && [ "${PENDING_CI}" -eq 0 ]; then
      stop_reason='"approved"'
    elif [ "${POLLS_DONE}" -ge "${MAX_POLLS}" ]; then
      # 新規イベントの処理で修正をpushすると、CIはこの確認より後に始まる。
      # そのCIを見逃さないよう、未完了のCIがなくても次の確認まで延長する。
      if { [ "${has_new_events}" = false ] && [ "${PENDING_CI}" -eq 0 ]; } || ! can_extend; then
        stop_reason='"max_polls_reached"'
      fi
    fi
    if [ "${has_new_events}" = true ] || [ "${stop_reason}" != "null" ]; then
      print_status "${stop_reason}" "$(approved_by_json)"
      return 0
    fi
  done
}

main() {
  [ $# -ge 1 ] || usage
  local command="$1"
  shift

  REPO=""
  PR_NUMBER=""
  STATE_DIR=""
  INCLUDE_EXISTING=false
  local watch_spec=""
  local has_watch_spec=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) REPO="${2:-}"; shift 2 || usage ;;
      --pr) PR_NUMBER="${2:-}"; shift 2 || usage ;;
      --state-dir) STATE_DIR="${2:-}"; shift 2 || usage ;;
      --watch) watch_spec="${2-}"; has_watch_spec=true; shift 2 || usage ;;
      --include-existing) INCLUDE_EXISTING=true; shift ;;
      *) fail_usage "未定義の引数です: $1" ;;
    esac
  done

  case "${command}" in
    init)
      [ -n "${STATE_DIR}" ] || fail_usage "--state-dir を指定してください"
      [[ "${REPO}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || fail_usage "--repo は OWNER/REPO 形式で指定してください"
      [[ "${PR_NUMBER}" =~ ^[1-9][0-9]*$ ]] || fail_usage "--pr はPR番号（正の整数）で指定してください"
      # 外部APIを呼ぶ前に入力エラーを確定させる。
      parse_watch_spec "${watch_spec}"
      ;;
    wait)
      [ -n "${STATE_DIR}" ] || fail_usage "--state-dir を指定してください"
      if [ -n "${REPO}${PR_NUMBER}" ] || [ "${has_watch_spec}" = true ] || [ "${INCLUDE_EXISTING}" = true ]; then
        fail_usage "wait では --state-dir だけを指定してください。PR・監視設定・既存イベントの扱いは init で決まります"
      fi
      ;;
    validate)
      if [ -n "${REPO}${PR_NUMBER}${STATE_DIR}" ] || [ "${INCLUDE_EXISTING}" = true ]; then
        fail_usage "validate では --watch だけを指定してください"
      fi
      parse_watch_spec "${watch_spec}"
      printf '{"interval_seconds":%s,"max_polls":%s}\n' "${INTERVAL_SECONDS}" "${MAX_POLLS}"
      return 0
      ;;
    *) fail_usage "未定義のコマンドです: ${command}（init、wait または validate）" ;;
  esac

  GH_STDERR_FILE="$(mktemp)"
  trap 'rm -f "${GH_STDERR_FILE}"' EXIT

  SELF_LOGIN="$(run_gh api user --jq .login)" || {
    echo "エラー: gh認証ユーザーを取得できませんでした。gh auth status を確認してください" >&2
    exit "${EXIT_FETCH_ERROR}"
  }

  if [ "${command}" = "init" ]; then
    run_init
  else
    run_wait
  fi
}

main "$@"
