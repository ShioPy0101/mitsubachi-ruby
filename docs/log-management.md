# ログ管理設計

ログは、人間の意思による操作を保存する `OperationLog`、実ファイル配信を保存する `DriveItemAccessLog`、内部処理・障害を保存する `SystemEvent` の3系統だけで構成する。同じ事実を複数へ保存しない。

## 分類と命名

- `OperationLog`: 認証、設定変更、メンバー・権限変更、DriveItemの状態変更、外部共有設定、拒否操作。`operation_type` は `対象.過去形`（例 `drive_item.deleted`）、成否は `result` で表す。
- `DriveItemAccessLog`: `preview`、`stream`、`download`、`bulk_download`、`download_folder`、`download_audio_segments`。ファイル名・hash・size・content type・client typeは `metadata` にスナップショット保存する。Rangeごとには作成せず、streamは5分間重複抑止する。MP3の再生専用ファイル（`playback`）は、ログイン利用者では `stream`、外部共有では `preview` として残す。
- `SystemEvent`: mail、storage、worker、maintenance等の構造化された内部イベント。`event_type` は `source.事象`、重要度は `severity` で表す。ユーザー操作は保存しない。

新規イベントは「誰が何をしたか」が重要ならOperationLog、「どのファイル内容へアクセスしたか」ならDriveItemAccessLog、「内部で何が起きたか」が重要ならSystemEventへ記録する。ユーザー操作を契機に非同期処理が失敗した場合だけ、操作と内部失敗を別々の事実として保存できる。

## actor・PII・秘密情報

actorは `user`、`external_share`、`anonymous`。anonymousは関連IDを持たない。削除済みactor・DriveItemでも履歴はmetadataのスナップショットで表示する。共有token、password、cookie、session、Authorization等は保存しない。

IPアドレス、User-Agent、ファイル名、非可逆なメール識別子は、不正操作・情報流出調査と同一アクセスの追跡に限って保持する。SystemEvent metadataと例外文字列は `SystemEvents::Sanitizer` が大文字小文字・ネストを問わず秘密キー、絶対path、過大文字列を除去する。

## APIと権限

- `/api/v1/admin/operation_logs`、`/api/v1/organizations/:organization_id/admin/operation_logs`
- `/api/v1/admin/drive_item_access_logs`、`/api/v1/organizations/:organization_id/admin/drive_item_access_logs`
- `/api/v1/organizations/:organization_id/admin/system_events`
- `/api/v1/system_admin/system_events`

Organization管理者は管理対象Organizationだけ、system adminは全Organizationを閲覧できる。一般ユーザーは管理APIを利用できない。Organization管理者向けSystemEventはsummaryと識別情報だけを返し、error_message、job/trace情報、内部metadataはsystem adminだけに返す。

### 音声区間のダウンロード

解析結果から切り出した音声のダウンロード（`download_audio_segments`）は、元の音声へのアクセスとして残す。

- トークンの発行や利用者への配信の許可では残さず、生成側（Go）が引き取った時点（`AiMaterials::TranscriptExport.claim!`）で1件残す。Go が混雑などで断った要求は配信されないため。履歴を保存できなければ引き取りも取り消し、配信しない。
- 引き取りは Go からの内部通信なので、接続元（IPアドレス、User-Agent、request ID）は配信を許可したときに `ai_audio_export_requests` へ控えた値を使う。行は引き取りと同時に消し、使われなかった行は期限（5分）の後、次の発行のときに消す。
- `metadata` に `audio_job_id`、選んだ件数、結合後の区間数、余白を含む合計の長さを残す。
- 通常のダウンロードと同じく、履歴の後に生成や通信が失敗したかは履歴から区別できない。

### システム管理者によるファイルアクセス

system_admin のファイルアクセスも省略せず記録し、閲覧だけを system_admin に限定する。

- 実行者の権限は、アクセス時点の値を `drive_item_access_logs.actor_system_admin` に保存する。後の権限変更では書き換えない。
- 閲覧者の権限は、取得時点の値で判定する。`/api/v1/organization_management/organizations/:organization_id/drive_item_access_logs` は、system_admin 以外には `true` の履歴を返さず、件数とページ数にも含めない。
- 組織管理では、閲覧者が system_admin でも、実行者が現在対象組織に所属（`active` または `suspended`）しない `true` の履歴をページ分割前に除外する。システム管理 API では所属にかかわらず全履歴を閲覧できる。
- `NULL` は権限を保存する前の履歴で、当時の権限が不明であることを表す。現在の role から推測せず、従来どおり表示する。
### システム管理者による操作履歴

- 操作履歴は操作種別に関係なく、記録時の権限を `operation_logs.metadata.actor_system_admin` に保存する。呼び出し側の metadata で上書きできない。
- `/api/v1/organization_management/organizations/:organization_id/operation_logs` は、system_admin による操作をページ分割前に除外する。システム管理 API は引き続き全履歴を返す。
- 旧操作履歴に権限がない場合、現在の権限または成功した `user.updated` の role 変更履歴に system_admin が含まれる実行者のログを安全側に倒して非公開とする。過去の一般ユーザー時代の操作も非公開になる可能性がある。権限変更が記録されていない元管理者については判定できない場合がある。
- `/api/v1/admin/users/:id` の更新は、変更と `user.updated` を同じトランザクションで確定する。記録できなければ変更も取り消し、`audit_failed`（500）を返す。降格だけが確定して旧操作履歴が公開されることを防ぐため。
- 既に権限のスナップショットがあるログは、その値を優先する。外部共有経由・匿名の操作は引き続き操作種別の許可リストに従う。

### 過去のファイルアクセス履歴の補完

過去のアクセス履歴のうち、操作履歴の role 変更（`user.updated`）が前後ともそろい、その間 system_admin だったと分かるものは次のタスクで印を付けられる。既定は件数の表示だけで、判定できない履歴は変更しない。操作履歴に残らない role 変更（コンソール等）は検出できないため、該当する変更があった場合は実行前に確認する。

```sh
bin/rails audit_logs:backfill_access_actor_roles
DRY_RUN=false bin/rails audit_logs:backfill_access_actor_roles
```

## 保持期間

`OPERATION_LOG_RETENTION_DAYS`、`DRIVE_ITEM_ACCESS_LOG_RETENTION_DAYS`、severity別の `SYSTEM_EVENT_*_RETENTION_DAYS` で個別設定する。未設定なら削除しない。削除は小さいbatchで行い、完了件数をSystemEventに残すため、SystemEvent自身の保持後に完了イベントが1件追加される。

他組織の文字起こしや AI とのやり取りの本文を見た記録（`ai_request.content_viewed`、`ai_request.content_downloaded`、`ai_job.transcripts_viewed`）は、
`OPERATION_LOG_RETENTION_DAYS` を設定しても削除しない。AI の送信本文と生の応答の保持期間は `docs/ai-processing-traceability.md` を参照。

## 本番移行とrollback

短時間のmaintenance modeで、DB backup、移行前件数記録、migration、整合性検証、backend/frontend同時配置、health check、新API・3画面・Organization切替・権限境界の確認を行う。drop前の移行はsource、duplicate、migrated、unmigrated、actor/target未解決件数を出力し、unmigratedが1件でもあればmigrationを停止する。

テーブルdrop後はcode rollbackだけでは戻せない。backupから復元するか、`operation_logs` の `legacy_source_id` スナップショットと移行レポートを使って緊急復元する。backend/frontendの直前release IDを作業記録へ残す。
