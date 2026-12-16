# Watchモード

`--watch [<間隔>][,<最大監視回数>]` を指定した場合の手順。PR全体を監視し、監視開始後に発生したCI失敗とレビューコメントを1件ずつ検出する。各イベントは、そのURLを位置引数に指定した通常の呼出しと同じ手順（Phase 1〜8）で処理する。

1件ずつ処理するのは、単一指摘を独立に検証して最小修正する本スキルの原則を監視中も保つためである。

`--watch-include-existing` も同じ手順で監視する。違いは、手順1で `init` に `--include-existing` を渡し、監視開始時点の既存イベントも処理する点だけである。

## 入力の条件

Phase 1の入力解析で次を確認する。満たさない場合は、監視を始める前に入力エラーとして訂正を求める。

- 位置引数はPR URL（`https://github.com/{owner}/{repo}/pull/{PR}`）とする。コメントURLやCI URLは受け付けない。監視対象はPR全体であり、単一URLと組み合わせると処理対象が曖昧になるためである。
- `--watch` の値は `[<間隔>][,<最大監視回数>]` とする。
  - 間隔は `<正の整数>s`（秒）または `<正の整数>m`（分）で、省略時は `2m`。10秒未満はGitHub APIの呼出し上限に近づくため受け付けない。
  - 最大監視回数は正の整数で、省略時は `5`。1回の監視とは、間隔だけ待ってからPRを1回確認することを指す。
  - 書式とデフォルト値の解釈は `scripts/watch_pr_events.bash` の `init` が一元的に行う。値をそのまま `--watch` に渡し、値がなければ省略する。入力エラーはスクリプトのメッセージをそのまま示す。
- `--commit-push` または `--commit-push-reply` を必須とする。pushしないと修正後のCIが再実行されず、監視するPRの状態も進まない。さらにローカルHEADとPR headがずれ、後続イベントの前提（Phase 1の6）が崩れる。
- `--auto` を暗黙に有効化する。監視中に承認を待つと、後続イベントの処理も止まるためである。
- `--issue`、`--guidelines`、`--request-review` は各イベントの処理に同じ意味で適用する。`--guidelines` のファイルは監視開始時に一度だけ読む。
- `--worktree` は監視開始時のPhase 1で一度だけ適用する。以降の待機とイベント処理は選んだworktreeで行う。

## 検出するイベント

検出は `scripts/watch_pr_events.bash` で行う。このスクリプトは、監視開始時点で存在するコメント、失敗check、approveを既知として記録し、その後に現れたものだけを報告する。開始前からある失敗や未対応コメントは「変化」ではないため対象外とし、開始報告でその件数を示す。個別に直したい場合は、そのURLを指定した通常の呼出しを案内する。`--include-existing` を渡した場合は、開始時点の既存イベント（approveを除く）も `init` が新規イベントとして出力する。

| kind | 内容 | 処理時の位置引数 |
|---|---|---|
| `review_comment` | 差分行へのレビューコメントと、その返信 | `url`（`discussion_r...`） |
| `review` | 本文を持つreview（本文のないreviewは配下の `review_comment` として検出） | `url`（`pullrequestreview-...`） |
| `issue_comment` | PRのconversationコメント | `url`（`issuecomment-...`） |
| `check_run` | 現在のhead SHAで完了し、`failure`・`timed_out`・`startup_failure` になったcheck | `url`（GitHub Actionsではjob URL） |
| `status` | 現在のhead SHAで `failure`・`error` になったcommit status（Actions以外のCI） | `url`（提供元のURL） |

gh認証ユーザー自身のコメント・reviewは除外する。`--commit-push-reply` で投稿した返信を新規コメントとして再検出し、処理が自己ループするのを防ぐためである。実行中・キャンセル・skipのcheckは対象外とする。

監視開始後の新しいapproveはイベントとして処理せず、停止条件として `status` 行で報告する。開始時点で既にapprove済みのPRでも監視は始め、その後に別のapproveが付いた時点から停止の判定を始める。

approveがあっても、現在のheadに未完了のCI（`completed` でないcheck run、`pending` のcommit status）が残っている間、またはその回に新規イベントを検出した場合は監視を続ける。CIの完了より先にapproveされた場合でも、その後のCI失敗や、修正のpushで走るCIの結果を見逃さないためである。

## スクリプトの出力

`init` と `wait` は、新規イベントを1行1件のJSONで出力し、最終行に必ず次の `status` 行を出力する。`init` がイベントを出力するのは `--include-existing` を渡した場合だけである。

```json
{"kind":"status","pr_state":"OPEN","head_sha":"...","polls_done":2,"max_polls":3,"interval_seconds":60,"stop_reason":null,"approved_by":[],"pending_checks":0}
```

`approved_by` は監視開始後にapproveしたユーザー、`pending_checks` は現在のheadで未完了のCIの件数である。

`stop_reason` は次のいずれかである。

| 値 | 意味 |
|---|---|
| `null` | 監視を続ける |
| `"pr_not_open"` | PRがmerge・closeされた。イベントは出力しない |
| `"approved"` | 監視開始後にapproveが付き、未完了のCIがなく、その回に新規イベントもない。イベントは出力しない |
| `"max_polls_reached"` | 最大監視回数に達した |

`max_polls_reached` では、同じ回に検出したイベントも出力される。そのイベントを処理し終えてから監視を終える。

終了コードは `0`（正常。`status` 行あり）、`1`（GitHub APIからの取得失敗）、`2`（入力エラー）のいずれかである。

## 手順

### 1. 監視を開始する

1. SKILL.mdのPhase 1を実行する。ローカルHEADがPR headと一致すること、`gh auth status` を確認する。
2. `--guidelines` 指定時はここで読む。
3. セッション固有の一時ディレクトリに状態ディレクトリのパスを決め、基準点を記録する。

   ```bash
   bash <skill-dir>/scripts/watch_pr_events.bash init \
     --repo {owner}/{repo} --pr {PR} --state-dir {state_dir} [--watch {--watchの値}] [--include-existing]
   ```

   `--include-existing` は `--watch-include-existing` 指定時だけ渡す。

4. `stop_reason` が `"pr_not_open"` なら、監視を始めずに終了する。
5. 対象PR、head SHA、間隔、最大監視回数、既知として除外した件数（`known_events`）、停止条件をユーザーへ短く報告する。
6. `init` がイベントを出力した場合は、手順3・4で処理してから手順2へ進む。

### 2. 変化を待つ

```bash
bash <skill-dir>/scripts/watch_pr_events.bash wait --state-dir {state_dir}
```

間隔と最大監視回数は `init` で記録した値を使い、実施済みの回数も状態ディレクトリへ残る。このコマンドは、新規イベントを検出するか停止条件に該当するまで終了しない。その間の最長時間は「間隔 × 残りの監視回数」である。

実行環境がバックグラウンド実行と終了通知に対応していれば、それを使う。対応していなければ、最長時間より長いタイムアウトでフォアグラウンド実行する。ツールのタイムアウトで中断された場合は、同じコマンドを再実行してよい。イベントは出力してから状態ディレクトリへ記録するため、中断しても未出力のイベントは失われない。

終了コードごとに次へ進む。

- `0`: 最終行の `status` 行の前にあるイベントを手順3で処理する。イベントがなく `stop_reason` が `null` 以外なら手順5へ進む。
- `1`: 標準エラーを読む。ネットワーク断・5xx・rate limitなど一時的な障害と判断できる場合は、同じコマンドを再実行する。認証・権限・対象不在のエラー、または同じエラーが3回続いた場合は監視を停止する。
- `2`: 入力エラー。監視を停止し、メッセージを報告する。

### 3. イベントを振り分ける

検出された各イベントを、出力順に次の基準で振り分ける。

- `check_run`・`status` の `head_sha` が現在のPR headと異なる場合は、新しいcommitで再実行されるため「対象外（古いhead）」とする。
- コメント・reviewが、コードの修正要求も不具合の指摘も含まない場合は「対象外」とする。例: デプロイ通知、カバレッジ・ベンチマークの自動レポート、承認や謝辞だけのコメント。本文だけで判断できない場合は対象として手順4へ進む。
- 同じcheck名について、この監視中の自動修正が既に3回に達している場合は「要判断」とし、修正しない。修正のたびに同じcheckが失敗し続けるのは、原因の見立てが誤っている可能性が高いためである。

### 4. イベントを1件ずつ処理する

1. 処理前に `git status --short --branch` とPRのhead SHAを確認する。
   - ローカルHEADとPR headが一致していれば続ける。
   - 他者のpushでPR headだけが進み、作業ツリーにユーザー変更がなく、fast-forwardできる場合は `git pull --ff-only` で追従する。
   - それ以外は監視を停止する。stash・reset・checkoutで解消しない。
2. イベントの `url` を位置引数とし、`--auto` と指定された後処理オプションを付けた呼出しとして、SKILL.mdのPhase 2〜8を実行する。CIイベントでは `--commit-push-reply` を `--commit-push` として扱い、返信しない。
3. 通常の呼出しでユーザー確認が必要になる状況は、監視中は次のように扱う。
   - コード変更前に判明した状況（`仕様判断が必要`、`原因未確定`、依頼範囲の拡張、権限不足、ユーザー変更との重なり）は、そのイベントを「要判断」として記録し、修正せず次へ進む。判断に必要な情報は最終報告にまとめる。
   - 承認が必要な重いテストは実行せず、未検証条件として記録する。
   - コード変更後に検証が3回の修正で通らない場合、およびcommit・push・PR本文更新・Issue本文の同期が失敗した場合は、作業ツリーに未完了の変更が残るため監視を停止する。
4. Phase 7の報告は、判定・修正内容・検証結果・commit SHAを数行にまとめた中間報告とする。

すべてのイベントを処理した後、`status` 行の `stop_reason` が `null` なら手順2へ戻り、それ以外なら手順5へ進む。修正をpushすると新しいhead SHAでCIが走るため、監視回数が残っていれば、その結果も次の待機で検出される。

### 5. 停止と最終報告

次のいずれかで監視を終える。

- PRがmerge・closeされた（`stop_reason: "pr_not_open"`）。
- PRに新しいapproveが付き、CIがすべて完了した（`stop_reason: "approved"`）。
- 最大監視回数に達した（`stop_reason: "max_polls_reached"`）。
- ユーザーが停止を指示した。
- 手順2・4で定めた停止条件に該当した。

停止時は、停止理由と最後に確認したhead SHAに続けて、監視中に処理したイベントの一覧を示す。

```markdown
## 監視結果
- 対象PR: {PR URL}
- 停止理由: {PRのmerge・close / {ユーザー}によるapproveとCI完了 / 最大監視回数（{N}回）に到達 / ユーザー指示 / エラーと内容}
- 監視回数: {polls_done}/{max_polls}（間隔 {間隔}）
- 最終head SHA: {SHA}
- 作業worktree（`--worktree` 指定時）: {パス・ブランチ、既存 / 新規}

| 検出順 | 種別 | URL | 判定 | 結果 |
|---|---|---|---|---|
| 1 | check_run: {check名} | {URL} | PR変更による回帰 | 修正済み（{commit SHA}） |
| 2 | review_comment | {URL} | 不当 | 修正なし・返信済み |

## 要判断
- {URL}: {ユーザーに判断してほしい内容と、判断に必要な事実}

## 未完了・未検証
- {停止時に残った変更、未検証条件、または「なし」}
```

結果欄は「修正済み（commit SHA）」「修正不要」「対象外」「要判断」「失敗」のいずれかとし、返信・review requestを行った場合は併記する。最大監視回数で終えた場合、最後のpushに対するCIの結果は未確認のことがあるため、その旨を「未完了・未検証」に書く。`approved_by` が空でなく `pending_checks` が1以上で終えた場合は、「approve済み・CI未完了（{件数}件）」と書く。
