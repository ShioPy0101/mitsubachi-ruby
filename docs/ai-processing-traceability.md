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
| 応答から除いた異常反復、バッチごとの採用の結果 | `ai_audio_transcription_requests.recovery` | なし（今後の分から） |
| そのバッチで文字起こしが欠けている元音声の範囲 | `ai_audio_transcription_batches.results` の `recovery` | なし（今後の分から） |
| 文章補正・意思決定・要約の送信本文 | `ai_audit_events.details.provider_posts[].body` | あり |
| 文章補正・意思決定・要約の生の応答（成功） | `provider_posts[].response` | なし（今後の分から） |
| 同（使えなかった応答） | `provider_response` イベント、`ai_audio_analyses.retained_response`（最後の1件） | あり |
| 文章系の呼び出し1回ごとの判定・失敗理由・応答内の状態・トークン数 | `provider_posts[]` の `verdict` など | なし（今後の分から） |
| 名前の案の有無と、付いたかどうか | 反映の完了イベントの `naming` | なし（今後の分から） |
| Gateway 自身が行った計算（駅・停留所の補正、経路の参考情報）の結果・時間・失敗 | `computation` イベントの `details.computation` | なし（今後の分から） |
| 同じ計算が失敗したときに渡した内容 | `computation` イベントの `details.request` | なし（今後の分から） |
| 送受信の時刻、提供元の状態、Gateway の検証理由 | `ai_audio_transcription_requests.exchange`、`provider_posts[]`、`validation` | なし（今後の分から） |
| 提供元が 2xx 以外で返した本文 | 保存しない | なし |
| 送信した音声 | 保存しない（開発環境の `MITSUBACHI_AI_CAPTURE_AUDIO_DIR` だけ） | なし |
| 送信した音声の構成（元音声のどこを、どの順で送ったか） | `ai_audio_transcription_requests.parts` | あり |
| 無音で求めた素材の候補、境界ごとの判断と前後の本文、確定した区間 | `ai_audio_jobs.boundary_review` | なし（今後の分から） |
| 開始時の指定、その時点のポリシー | `ai_audio_submissions.requested_settings`・`policy_snapshot` | なし（今後の分から） |

残っていないものは、画面でも API でも「保存していない」「記録がない」と理由を付けて示す。解析後のデータを生の応答として返したり、
今の設定で過去の条件を補ったりしない。

成功した文字起こしの生の応答は1時間の音声で数MBになるので、DB には入れない。Gateway が gzip にしたものを Go が開かずに渡し、
Rails が展開できることと大きさを確かめてファイルに置く（`ProviderAnswerFile`）。どの段階で失敗しても、文字起こしの結果は捨てない。
移行では、保存済みの「使えなかった応答」に書かれている状態（とトークン数）だけを、一覧で読める場所に写した。

## 途中で終わった応答と異常反復

提供元が `incomplete` で返した応答や、同じ語の並びを異常な速さで繰り返した応答も、録音（バッチ）ごとに使える部分だけを採用する。
判定は Go の `transcriptionbatch/recovery.go` が行い、Rails は記録と表示だけを行う（`TranscriptRecovery`）。

- 応答は変えない。`response` は Gateway が渡したまま、生の応答は `raw_answer` のファイルのまま。除いた範囲は `response.pieces` の番号
  （`first_index`〜`last_index`）で指すので、除去の前後をいつでも比べられる。後段へ渡した文字起こしは `ai_audio_transcript_words`。
- `recovery.repetitions` は、反復した語の並び（`pattern`）、連続した回数（`repeats`。正常として残した出現も含む）、除いた語の数、
  異常に短い語の数、提供元の時刻の範囲、根拠（`reasons`）、影響を受けたバッチ（`batch_ids`）。
- `recovery.batches` は、`complete`（影響なし）・`partial`（一部の音声に文字起こしがない）・`missing`（使える文字起こしがない）。
  理由は `repetition`（異常反復）か `provider_incomplete`（途中で終わった）。
- `missing` のバッチは、無音として完了させずに `transcription_missing` で失敗にする。同じ応答からは同じ結果になるので、再試行できない。
- `partial` の素材は、文が空でも無音とは示さない。全体補正の入力には `transcript_missing` を付け、欠けた発話を補わないよう Gateway が指示する。
  除いた所の前後の語は、1つの文につながない（`TranscriptSentences` の gap）。
- `recovery` が無いのは、何も除かなかった応答か、記録を始める前の要求。どちらかは区別できない。
- 反復した語の並びは本文なので、詳細の JSON には語数だけを含め、`content/recovery` で読んだときに `operation_logs` に残す。

## 素材の境界の判断

無音で切った候補を結合したか、維持したかの記録（[素材の境界の検証](ai-material-boundaries.md)）。

- 処理履歴の詳細の `material_boundaries` に、候補・境界ごとの無音の長さ・尋ねたか（`asked`）・全体補正の答え（`continues_previous`）・結果・理由と、確定した区間を返す。`decision.decided_by` は、答えで確定したなら `collection_review`、候補のまま確定したなら `fallback`。
- 境界の前後の本文は、閲覧を記録する `transcripts` の応答（1ページ目）だけに含める。監査イベントと処理履歴の詳細には含めない。
- モデルに尋ねるのは全体補正の要求の中なので、送信本文と生の応答は、その要求（`operation=collection_review`）で読める。

## 呼び出し1回の単位

`AiMaterials::Tracing::RequestIndex` が既存の記録を1つの一覧にまとめる。新しい表は作らない。

- まとめて送った要求は1件。どのジョブからもたどれるように、`gateway_request_id` で各ジョブのイベントと結ぶ。
- まとめて送る判断（`dispatch_id`・`decision_id`）は呼び出しではないので、詳細に別の値として示す。1つの判断から複数の呼び出しが生まれることがある。
- 利用枠などで Gateway が送る前に断ったものは呼び出しに含めない。ジョブの経過に出る。
- 送信本文と生の応答は数MBになり得る。一覧は `ai_audit_events` の生成列（`gateway_request_id`・`provider_calls`・`outline`）だけを読む。
  生成列にしたのは、この表に Go と Rails の両方が書くため。書き込む側を変えずに、過去の行にも同じ式が効く。

## Gateway 自身の計算

駅・停留所の検索や経路の照合は、外部AIを使わない決まった計算で、Gateway が Durable Object の中で行う。外部AIの呼び出しと混同すると、
回数や費用、失敗の原因を読み違えるので、`provider_posts` とは別の `computation` イベントに残す。

- AIリクエスト履歴と利用量の集計には含めない。処理履歴の経過、同じ Gateway リクエストの呼び出しの詳細、AI監査ログに出す。
- `outcome` は `succeeded`、`stopped`（外部AIから使える回答がなく中断。計算の失敗ではない）、`rejected`（入力を読めない）、`failed`。
- `elapsed_ms` は外部AIの回答を待った時間（`model_wait_ms`）を除き、順番待ちとデータの読み込みを含む。CPU 時間ではない。
- `details.request` は失敗したときだけあり、文字起こしを含む。一覧と詳細の JSON には `request_saved` だけを載せ、`ai_audit_events/:id` で
  読んだときに `operation_logs` に残す。失敗した計算には応答が無い。
- 一般利用者の画面には出さない。計算が失敗して固有名詞を補正できなかったジョブは、固有名詞の工程が `computation_failed` になる。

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
| 送信本文、文章系の採用した生の応答（DB）、失敗した計算へ渡した内容 | 14日 |
| 採用しなかった生の応答、採否を判定できなかった応答 | 30日 |
| 文字起こし・補正の結果（`response`、`recovery`、語、補正の結果） | この処理では消さない |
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
   途中で終わった応答は、Go と Gateway の両方が対応版のときだけ渡る。それまでは、これまでどおり失敗になる。
   Rails は必ず Go より先に配備する。古い Rails は `provider_state` を保存しないため、貸し出し直したバッチが途中で終わった応答だと分からない。
3. Front。
