# AI処理の追跡（システム管理画面）

SQL やサーバーログを直接見ずに、AI処理で何が起き、提供元が何を返したかを調べるための設計。

## 画面の役割

| 画面 | 単位 | API |
| --- | --- | --- |
| AI処理状況 | 進行中の処理、待機、再試行、利用枠 | `ai_processing_jobs?outcome=active`、`ai_collection_board` |
| AI処理履歴 | 音声ジョブ（元音声1つの処理） | `ai_processing_jobs` |
| AIリクエスト履歴 | 外部AIへの HTTP 呼び出し1回 | `ai_requests` |
| AI監査ログ | 個々のイベント（補助） | `ai_audit_events` |

## 何がどこに残っているか

| 内容 | 保存先 | 過去分 |
| --- | --- | --- |
| 使えなかった文字起こしの生の応答 | `ai_audio_transcription_requests.unusable` | あり |
| 成功した文字起こしの応答（Gateway の解析後） | `ai_audio_transcription_requests.response` | あり |
| 成功した文字起こしの**生の応答** | `FILE_STORAGE_ROOT/ai_provider_answers` の gzip ファイル（控えは `raw_answer`） | なし（今後の分から） |
| 文章補正・意思決定・要約の送信本文 | `ai_audit_events.details.provider_posts[].body` | あり |
| 文章補正・意思決定・要約の生の応答（成功） | `provider_posts[].response` | なし（今後の分から） |
| 同（使えなかった応答） | `provider_response` イベント、`ai_audio_analyses.retained_response`（最後の1件） | あり |
| 文章系の呼び出し1回ごとの判定・失敗理由・応答内の状態・トークン数 | `provider_posts[]` の `verdict` など | なし（今後の分から） |
| 名前の案の有無と、付いたかどうか | 反映の完了イベントの `naming` | なし（今後の分から） |
| 送受信の時刻、提供元の状態、Gateway の検証理由 | `ai_audio_transcription_requests.exchange`、`provider_posts[]`、`validation` | なし（今後の分から） |
| 提供元が 2xx 以外で返した本文 | 保存しない | なし |
| 送信した音声 | 保存しない（開発環境の `MITSUBACHI_AI_CAPTURE_AUDIO_DIR` だけ） | なし |
| 送信した音声の構成（元音声のどこを、どの順で送ったか） | `ai_audio_transcription_requests.parts` | あり |
| 開始時の指定、その時点のポリシー | `ai_audio_submissions.requested_settings`・`policy_snapshot` | なし（今後の分から） |

残っていないものは、画面でも API でも「保存していない」「記録がない」と理由を付けて示す。解析後のデータを生の応答として返したり、
今の設定で過去の条件を補ったりしない。

成功した文字起こしの生の応答は1時間の音声で数MBになるので、DB には入れない。Gateway が gzip にしたものを Go が開かずに渡し、
Rails が展開できることと大きさを確かめてファイルに置く（`ProviderAnswerFile`）。どの段階で失敗しても、文字起こしの結果は捨てない。
移行では、保存済みの「使えなかった応答」に書かれている状態（とトークン数）だけを、一覧で読める場所に写した。

## 呼び出し1回の単位

`AiMaterials::Tracing::RequestIndex` が既存の記録を1つの一覧にまとめる。新しい表は作らない。

- まとめて送った要求は1件。どのジョブからもたどれるように、`gateway_request_id` で各ジョブのイベントと結ぶ。
- まとめて送る判断（`dispatch_id`・`decision_id`）は呼び出しではないので、詳細に別の値として示す。1つの判断から複数の呼び出しが生まれることがある。
- 利用枠などで Gateway が送る前に断ったものは呼び出しに含めない。ジョブの経過に出る。
- 送信本文と生の応答は数MBになり得る。一覧は `ai_audit_events` の生成列（`gateway_request_id`・`provider_calls`・`outline`）だけを読む。
  生成列にしたのは、この表に Go と Rails の両方が書くため。書き込む側を変えずに、過去の行にも同じ式が効く。

## 1つの Gateway リクエストの中の複数の呼び出し

Gateway は1つのリクエストで提供元を複数回呼び出すことがある。また、タグだけの意思決定が失敗しても、駅名の結果で 200 を返す。
Gateway リクエスト全体の成否を呼び出しに当てはめると、失敗した呼び出しが「採用・保存」に見えるので、次のように分ける。

- Gateway が呼び出しごとに付けた `verdict`・`failure_code`・`provider_state`・トークン数があれば、それだけを使う。
- 付ける前の記録では、全体の失敗理由・使用量・採用の結果を最後の呼び出しだけのものとする。それより前の 2xx は `undetermined`。
- 使える応答を得ていない呼び出しは、処理全体が進んでいても `not_saved`。
- Mitsubachi が結果を保存できなかったこと（`save_failed`）は、Gateway の判定や提供元の失敗理由として出さない。

## 独立したステータス

提供元の HTTP、提供元が本文で返した状態、Gateway の HTTP、Gateway の判定、Mitsubachi での採用、ジョブの結果は別々に起こる。
提供元が HTTP 200 でも `incomplete` のことがあり、Gateway は 422 を返し、ジョブは失敗する。1つの成否にまとめない。

## 工程の状態

`JobStages` は保存された行とイベントだけから決める。`not_applicable`（行わないと決まっていた。理由付き）、`blocked`（前の工程の失敗や中断で
行われなかった）、`unrecorded`（記録がなく分からない）を、失敗と区別する。

工程が終わったことと、結果が得られたことも区別する。`partial` は一部の素材・対象だけに結果があるもの、`no_result` は終わったが使える
結果が無かったもの。名前の変更は、対象（素材・元ファイル・フォルダ）ごとに案があったかと、付いたかで決める。発話の無い素材では案が
無いのが正しいので、`failed` にはしない。対象ごとの記録を始める前のジョブで名前が変わっていないものは `unrecorded` とする。

## 開始時の条件

`JobConditions` は、利用者の指定（`requested`）、組織・システムの設定（`system`）、実際に使われたモデル（`executed`）を分ける。
`requested.source` が `recorded` なら開始時のリクエストそのもの、`job_snapshot` なら `processing_options` に残る分だけ、`none` なら記録がない。
`processing_options` は組織の設定と合わせた後の値で、ブラウザ処理の再開で `mode`・`model` が書き換わることがある。

## 閲覧の制限と記録

- どの API も system_admin 限定。
- 本文を返す操作（`ai_requests/:id/content/:part`、`ai_processing_jobs/:id/transcripts`、`ai_audit_events/:id`）は、`operation_logs` に
  `ai_request.content_viewed`・`ai_request.content_downloaded`・`ai_job.transcripts_viewed` を残す。残せなければ 503 とし、本文を返さない。
- Gateway は HTTP ヘッダーと URL のクエリを監査に含めないので、API キーと Authorization ヘッダーは保存されない。

## 保存量

- 増えるのは、文章系の成功時の生の応答（1件の上限 1 Mi文字。超えたものは切らずに `response_omitted` とする）、`exchange`、開始時の指定、生成列。

## 保持期間

毎日 `AiContentRetentionJob` が、調査のためだけの本文を消す（`ContentRetention`）。

| 内容 | 期間 |
| --- | --- |
| 処理履歴、開始時の条件、ステータス、時刻、トークン数、判定の理由 | 無期限 |
| 採用した文字起こしの生の応答（gzip ファイルと控えの `raw_answer`） | 無期限 |
| 送信本文、文章系の採用した生の応答（DB） | 14日 |
| 採用しなかった生の応答、採否を判定できなかった応答 | 30日 |
| 文字起こし・補正の結果（`response`、語、補正の結果） | この処理では消さない |
| 本文を見た記録（`operation_logs`） | 無期限 |

- 行は消さない。`response` は貸し出し直したバッチが使い（`TranscriptionRequests.saved_response`）、`ai_audit_events` は利用量の集計が読む。
- 消した項目には `*_expired_at` を残し、画面で「保存していなかった」と区別する。
- `retained_response` の `result` は再開に使うので残す。
- gzip のファイルは消さないので、`FILE_STORAGE_ROOT/ai_provider_answers` は増え続ける。1件ごとの大きさは `raw_answer` の `packed_bytes` に
  あり、合計すれば使用量が分かる。例外は要求の行を保存できなかったときの後始末だけで、応答は Go が渡し直す。
- 消した本文は戻せない。DB とファイルのバックアップに残る分は、バックアップ側の期間に従う。

## 配備の順序

1. Rails（migration を含む）。`ai_audit_events` の書き換え中は、この表への書き込みが待たされる。
2. Go、Gateway。順序は問わない。項目を送らない古い版と組み合わせても、処理は変わらず、その分の記録が空になる。
3. Front。
