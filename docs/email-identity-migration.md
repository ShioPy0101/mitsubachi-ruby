# メールidentityのHMAC検索と暗号化保存

DB流出時にメールアドレスが平文で一括流出しないよう、平文カラムを廃止し、次の2つを同じ入力から同時に保存する。

| 用途 | カラム | 方式 | 鍵 |
|---|---|---|---|
| 検索・照合・UNIQUE | `users.email_digest`（招待は `organization_invites.email_digest`） | HMAC-SHA256（64文字hex） | `EMAIL_IDENTITY_HMAC_KEY` |
| 表示・鍵の復旧/ローテーション | `users.email_ciphertext`（招待は `organization_invites.email_ciphertext`） | AES-256-GCM（Rails `ActiveRecord::Encryption::Encryptor`） | `EMAIL_ENCRYPTION_KEY` |

- 入力に既存と同じ `strip.downcase` を適用する。Deviseの設定は `case_insensitive_keys = [:email]`、`strip_whitespace_keys = [:email]`。プロバイダ固有のdot/plus除去、Unicode正規化は行わない。
- ログインは入力メールのHMACでindex検索し、Magic Linkは入力されたアドレスへ送る。**通常のログインでは復号しない。**
- 暗号文はメッセージごとにランダムな96bit IVを使う（Rails標準の非決定的暗号化）。nonceを使い回さない。改ざんはGCM認証タグで検出して復号を拒否する。
- AES鍵は設定値からHKDF-SHA256（salt `mitsubachi/email-encryption/aes-256-gcm/v1`、コード内の固定値）で32bytesを導出する。復号に必要なのは鍵の設定値だけで、Railsの `active_record_encryption` 設定・`secret_key_base`・HMAC鍵には依存しない。saltを変える場合は版を上げて再暗号化する。
- 認証履歴（`email_authentications`）とメール変更先（`user_email_changes`）はHMACだけを保存する。二段階メール変更・再認証用の一時宛先は従来どおり用途・期限付き暗号文（`secret_key_base` 由来）で、完了・期限切れで消去する。
- 公開鍵暗号で復号鍵を分離する構成は採用しない。復号はAPIの本人・管理者表示とローテーション/復旧でアプリ自身が行うため、秘密鍵をアプリから外すと表示を失い、得られる防御（アプリサーバー侵害時の一括復号防止）に比べて鍵の配布・復旧手順が二重になる。DBだけが流出した場合はAES鍵・HMAC鍵が無いので現在の構成でも平文は得られない。

## API表示

本人（`/me`、ログイン検証応答）と管理画面（管理ユーザー、ダッシュボード、管理ドライブ項目の `owner_email`、管理招待、組織メンバー）は暗号文を復号してメールを返す。
公開の招待コード照会、`pending_email`、メール変更確定応答は引き続きnull。復号できない場合（AES鍵の未設定・不一致）はnullを返し、APIは継続する。
管理ユーザー検索のqは名前の部分一致または正規化したメールの完全一致（HMAC）。メールの部分一致・メール順sortは提供しない。旧 `sort=email` はcreated_atへfallbackする。

## 鍵の設定・配布・バックアップ

| 鍵 | 設定 | credentials の代替 |
|---|---|---|
| HMAC鍵 | `EMAIL_IDENTITY_HMAC_KEY` | `email_identity_hmac_key` |
| AES鍵 | `EMAIL_ENCRYPTION_KEY` | `email_encryption_key` |
| ローテーション中の旧AES鍵 | `EMAIL_ENCRYPTION_PREVIOUS_KEYS`（カンマ区切り） | なし |

- 2つの鍵は独立したランダム値で、32bytes以上。生成例は `openssl rand -hex 32` を鍵ごとに実行する。同じ値・`secret_key_base` の流用をしない。未設定・短い鍵へのfallbackはない。
- 全web/worker/rakeプロセスで同じ値を使う。配布はGitHub Secrets（デプロイ時に環境変数へ展開）を基本とし、環境変数があればcredentialsより優先する。
- **GitHub Secretsはバックアップではない**（値を読み出せない）。生成時に、DBバックアップとは別の保管先（パスワードマネージャーの保管庫など、アクセス者を限定した場所）へ両方の鍵を保存する。DBバックアップと同じ場所に置かない。
- 生成結果をログ、チケット、リポジトリに保存しない。この変更では `.env`、credentials、本番DB設定を編集していない。テストはtest_helperで公開のテスト専用鍵を設定する。

## 鍵の検証データ

`email_identity_keys`（id=1の1行）に鍵そのものではなく検証データを保存する。

- `fingerprint`: 既知の固定文字列に対するHMAC。
- `encryption_check`: 既知の固定文字列のAES-256-GCM暗号文。復号して一致を確認する。

検証データは明示的な操作（`setup_keys`、`backfill`、ローテーション/復旧タスク）でのみ作成・更新する。通常の起動・リクエストでは作成しない。不一致の値は上書きしない（暗号化導入前のHMACだけの行には、HMAC照合が成功した場合に `encryption_check` を追加する）。

| 状態 | 挙動 |
|---|---|
| HMAC鍵の未設定・不一致・検証データなし | ログイン・登録・招待・メール変更・管理メール検索が停止（設定エラー）。`/api/health/ready` は503 |
| AES鍵の未設定・不一致（HMACは正常） | ログイン・Magic Link検証は継続。登録・招待作成・メール変更の確定など暗号文を書く処理は拒否。API表示のメールはnull。`/api/health/ready` は503 |

- アプリの起動自体は拒否しない（migration・復旧タスクを実行できるようにするため）。代わりにready checkが失敗するので、`deploy_api.sh` の再起動後health checkで旧リリースへ自動で戻る。動作中の状態は `bin/rails mitsubachi:email_identities:key_status` で確認できる。ready応答は鍵の状態を公開せず、サーバーログにだけ `hmac=`/`encryption=` を記録する。
- 書き込みはHMACとAESの両方の検証が成功した場合だけ行い、照合できないidentityや復号できない暗号文を作らない。

## 鍵ローテーション・障害時の復旧

ローテーション/復旧は通常の起動と分離した運用タスクで、明示的に実行する。実行前に保護されたDBバックアップを取得する。

| 障害・作業 | 手順 |
|---|---|
| AES鍵の変更 | 1. 新鍵を生成・保管 2. 全プロセスに `EMAIL_ENCRYPTION_KEY=新鍵`、`EMAIL_ENCRYPTION_PREVIOUS_KEYS=旧鍵` を配布して再起動（新規書き込みは新鍵、読み取りは両方） 3. `bin/rails mitsubachi:email_identities:reencrypt`（全暗号文をHMACと照合して新鍵で再暗号化、検証データも更新。再実行可能） 4. `key_status` 成功後、`EMAIL_ENCRYPTION_PREVIOUS_KEYS` を削除して再起動 5. 旧鍵の保管を期限付きで廃棄。書き込み停止は不要 |
| HMAC鍵の変更・紛失 | 1. 全writerを停止 2. 新鍵を生成・保管 3. `NEW_EMAIL_IDENTITY_HMAC_KEY=新鍵 bin/rails mitsubachi:email_identities:rebuild_digests`（旧HMAC鍵は不要。暗号文を復号して全users・招待のHMACを再計算し、未使用Magic Linkを失効、進行中のメール変更を取消、fingerprintを更新。1transactionで失敗時は全rollback） 4. 全プロセスの `EMAIL_IDENTITY_HMAC_KEY` を新鍵にして再起動 5. `key_status` とログインを確認。利用者は再度ログインリンクを要求する |
| AES鍵の紛失 | HMACによるログインは継続する（ready checkは失敗するので、新規デプロイは鍵を戻すまで成功しない）。登録・メール変更・メール表示は停止。保管先から鍵を戻すのが正規の復旧。戻せない場合、既存暗号文は復号不能なので、新AES鍵で検証データを作り直し、利用者のログイン時入力などから再暗号化する専用の手順が別途必要（自動化していない） |
| 両方の鍵の紛失 | 保管先の鍵とDBバックアップから復旧する。鍵が戻らない場合は既存identityを照合できず、本人確認と再登録が必要 |
| サーバー移行 | DB（`email_identity_keys` を含む）と両方の鍵、`EMAIL_ENCRYPTION_PREVIOUS_KEYS`（ローテーション中のみ）を引き継ぎ、移行先で `key_status` を確認する |

fingerprint・encryption_checkだけを手で書き換えてはいけない。誤った鍵で検証が通り、別identityの作成や復号不能な書き込みにつながる。

## 段階的なcutover（maintenance window）

自動migrationはカラムの追加と旧カラムのnullable化のみ。既存平文の削除は含まない。
アプリは旧カラムをignored_columnsで除外するので、**backfill前に新コードの通常トラフィックを再開しない**。
これは書き込み停止を伴う段階移行であり、旧・新workerの同時稼働を前提とした無停止移行ではない。

1. 復旧可能な保護されたバックアップを取得し、専用鍵を保管する。平文入りのバックアップには保持期限とアクセス制限を設ける。
2. ログイン・登録・管理更新・メール変更など全writerを停止する。既存のメール配信ジョブを旧workerでdrainしてから停止する。
3. 新リリースのコマンド実行環境で `bin/rails db:migrate` を実行する。web/workerは停止したままとする。
4. `bin/rails mitsubachi:email_identities:backfill` を実行する。初回は鍵の検証データを作成する（`setup_keys` と同じ）。再実行可能。usersだけでなく認証履歴・招待先・変更先も対象とし、usersと招待先には暗号文も作る。
5. `bin/rails mitsubachi:email_identities:verify` を実行する。元アドレスのHMACと全件照合し、暗号文を復号して再計算したHMACとも照合する。欠損・不一致・重複・復号失敗があれば停止する。自動的なユーザー統合・アドレス修正は行わない。
6. ここでバックフィル結果・件数と鍵の保管を運用担当者が確認する。**この時点までは元アドレスを保持する**。digestと元メールが一致する間は再検証できる。
7. `bin/rails mitsubachi:email_identities:scrub_logs` で既存の監査ログ・システムイベント・アクセスログ内のメールを伏せる。行・ID・日時は保持する。
8. `bin/rails mitsubachi:email_identities:finalize` を実行する。全identityテーブルを排他ロックし再照合してから、同一transactionで旧カラムと旧indexを削除し、必須digestと `users.email_ciphertext` をNOT NULLにする。失敗時は全削除をrollbackする。成功後もverify/finalizeを再実行できる。
9. 新web/worker/scheduler、更新したNginx設定、対応済みフロントエンドを起動する。`EmailIdentities::CleanupJob` が毎分実行されることを確認する。
10. 登録・ログイン・メール変更・招待参加の運用確認をする。既存の未使用Magic Linkはdigestへの移行により継続できる。session saltの変更により既存ログインsessionは失効し、再ログインが必要。

finalizeは不可逆であり、旧アプリへの単純rollbackはできない。失敗調査中は旧カラムを削除せず、writerを再開しない。
旧方式の保留メール変更は旧アドレス承認情報を持たないので、新方式で再申請する必要がある。期限後cleanupで予約を解放する。
リポジトリの `db/schema.rb` は追加段階を表す。schema loadで新環境を作った場合も、両方の専用鍵を設定し空DBにbackfill/verify/finalizeを実行する（backfillが検証データを作成する。DBの移行が不要な環境では `setup_keys` だけでもよい）。通常のdb:migrateだけでは平文消去まで完了しない。

## フロントエンド連携とメール変更

本リポジトリはAPI専用で、ログイン画面は別フロントエンドが提供する。以下の連携がデプロイ条件。

1. メール変更の入口では一度ログイン画面を表示し、現在のメールを入力させる。既存sessionだけでは変更申請を許可しない。
2. `POST /api/v1/auth/login` に `{email, intent: "email_change"}` を送る。通常ログインと同じMagic Linkで所有を確認する。
3. リンクの `/auth/verify?...&intent=email_change` を開き、`POST /api/v1/auth/login/verify`（または共通verify）で認証する。応答の `email_change_reauthenticated=true` ならメール変更画面へ戻す。sessionが再生成されるためCSRF tokenも再取得する。
4. 5分以内に新メールを `POST /api/v1/me/email_change` に送る。再認証は一度の申請にだけ利用できる。未再認証・期限切れは401 `reauthentication_required`、detailsに `login_path=/login` と `intent=email_change` が入るのでログイン画面へ戻す。
5. 旧メールに承認URL `/settings/email-change/approve?token=...` が届く。画面で明示的に承認して `POST /api/v1/me/email_change/approve` にtokenを送る。GETやメールscannerのアクセスだけでは変更しない。この段階ではユーザーidentityは変わらない。
6. 新メールに確認URL `/settings/email-change/verify?token=...` が届く。確認画面から `POST /api/v1/me/email_change/verify` に新tokenを送る。この確認が成功した場合だけidentityを更新し、旧メールへ完了通知を送る。
7. 旧tokenは新tokenへ置き換え、用途の取り違え・再利用・取消後の使用を拒否する。申請後にidentityが別途変更された場合も拒否する。旧session/remember cookieと旧メール用Magic Linkは変更後には使用できない。新メールでログインし直す。

メール変更の旧・新宛先は二段階の送信に必要な30分間だけ、用途・期限付きAES-256-GCMの暗号文として保存する。HMAC identityの復元には使わない。
完了・取消・再申請で消去し、期限切れは定期jobで暗号文を消去する。再認証用の旧宛先は最大15分の暗号文で、申請に使用した時点でも消去する。
メール変更メールは既存設計に合わせ同期送信し、送信失敗ではtransactionをrollbackする。SMTP配信自体はDB transactionで取り消せないので、応答不明時に通知が重複する可能性は残る。

APIのメール表示は上記「API表示」に従う。`pending_email` は常にnull。メールを表示名のfallbackにしない。
`/me` の `email_change_stage` は `awaiting_old_email_approval` / `awaiting_new_email_confirmation` / null。
管理ユーザー検索のqは名前の部分一致または正規化したメールの完全一致。メールの部分一致・メール順sortは廃止し、旧 `sort=email` は既定のcreated_atへfallbackする。
Devise標準ルートは引き続き無効。password validationとsession、Devise共通検索入口は維持する。Recoverableの検索でも入力宛先をそのリクエスト内だけに保持し、保存済みの暗号文を配送先に使わない（配送先は常に利用者が入力した値）。

## 他の永続ストレージ

- Magic LinkのActive Job引数には平文宛先・raw tokenを入れず、期限付き暗号化宛先とレコード参照を渡す。旧バージョンのジョブはcutover前にdrainし、finished/failed job・実行履歴の保持ポリシーに沿って旧引数を消去する。現行Solid Queueのfinished job定期消去も動作確認する。
- Action Mailer標準ログは本文・宛先・tokenを含むため無効。新配信jobは引数ログを無効化し、SMTP例外はクラスだけを残して宛先とcauseを除去する。
- Rails parameter filterはemail/tokenと管理検索qを伏せる。監査snapshotはdigestを使い、例外/任意metadataにもメールの伏字化を適用する。rate limit cacheはメール原文をキーに保存しない。
- Nginx access logからquery string・Referer・User-Agentを除外する。実稼働のCDN/ロードバランサ/APMでもbody、query、mailer instrumentationの宛先を収集しない設定を確認する。Nginxの実行バイナリがない開発環境では `nginx -t` は別途デプロイ前に実行する。
- `email_ciphertext` は `filter_parameters`（`:email`・`:crypt`）で伏せられ、監査snapshotにも含めない。
- 旧テキストログ・DB backup/WAL/replica・キューbackup・SMTPサービスの送信履歴・受信者のメールボックスはDBカラム削除で消えない。既存の保持期限とアクセス制限に沿って別途消去する。メールの配送に必要なSMTPサービスへの宛先送信は引き続き発生する。
