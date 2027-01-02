# Architecture

## Test Framework
- Minitest
- Root: `test/`
- Helper: `test/test_helper.rb`

## Controllers
- `ApplicationController` - API 共通のベースコントローラ。Cookie セッションと CSRF 保護を有効にする
- `Api::HealthController` - reverse proxy やプロセス監視向けの live / ready check を扱う
- `Api::V1::DriveItemsController` - ドライブ項目の一覧、作成、移動、削除、復元、ファイル配信、一括ダウンロードを扱う
- `Api::V1::MeController` - 認証済みユーザー自身のプロフィール情報を返す
- `Api::V1::EmailAuthenticationsController` - メール認証リンクの発行と検証を扱う
- `Api::V1::CsrfTokensController` - 同一オリジン frontend が状態変更リクエスト前に使う CSRF token を返す
- `Api::V1::SessionsController` - logout を扱う
- `Api::V1::Admin::BaseController` - 管理 API 共通の認証、role 認可、テナント scope、ページネーション、エラーレスポンス、操作履歴記録を扱う
- `Api::V1::Admin::DashboardsController` - 管理画面ダッシュボード集計を扱う
- `Api::V1::Admin::OrganizationsController` - organization 管理を扱う
- `Api::V1::Admin::UsersController` - user 管理、role 変更、停止・停止解除を扱う
- `Api::V1::Admin::DriveItemsController` - drive item の管理用一覧、論理削除、復元を扱う
- `Api::V1::Admin::AuditLogsController` - 管理操作履歴閲覧を扱う

## API Boundary
- Rails は API 専用プロセスとして起動し、フロントエンドの view、Importmap、Turbo、Stimulus、asset 配信を担当しない
- 公開 API は `/api/v1` 配下、health check は `/api/health` 配下に置く
- 管理 API は通常ユーザー API と分離し、`/api/v1/admin` 配下に置く
- 本番は frontend の `https://mitsubachi.shiosalt.com/` から API の `https://mitsubachi-api.shiosalt.com/` を呼び出す別オリジン構成を前提とする
- API CORS は `FRONTEND_ORIGIN` の allowlist に一致する `Origin` のみ許可し、404 や認証エラーにも CORS ヘッダーを付与する
- Rails の内部ポートは `127.0.0.1:3000` などに bind し、インターネットへ直接公開しない
- ブラウザ API は Devise の Cookie セッションを使う
- 本番 Cookie は `Secure`、`HttpOnly`、`SameSite=Lax` とする
- 停止済み User の既存 Cookie セッションは、認証必須 API の共通 before action で拒否する。logout は停止後も利用できるように除外する

## Models
- `Organization` - ユーザー、招待、ドライブ項目を束ねる組織
- `User` - Devise 認証を持つ組織所属ユーザー
- `OperationLog` - 管理操作の操作履歴
- `DriveItem` - ファイル/ディレクトリを表す階層オブジェクト
- `Tag` - 組織ごとの汎用タグ。人が作る API は無く、改名・削除は組織の管理者が行う
- `DriveItemTag` - ファイルへのタグの付与。手動と自動を `source` で区別し、利用者が外した記録を `removed_at` で残す
- `DrivePermission` - ユーザーとドライブ項目の権限付与
- `DriveItemAccessLog` - ドライブ項目アクセスの記録
- `OrganizationInvite` - 組織招待と stand-by 状態の管理
- `OrganizationReservation` - テナント作成の予約。1件につき1テナント。セルフサービス型招待リンクから作ったテナントの記録にも使う
- `OrganizationSignupLink` - 公開して配布するセルフサービス型招待リンク。残り回数・累計・期限・無効化を管理する
- `EmailAuthentication` - メール認証トークンと有効期限の管理
- `ApplicationRecord` - Active Record 共通ベース

## Email Authentication
- 登録用リンク発行では、OrganizationInvite をトランザクション内でロックし、使用済み、有効期限、stand-by 状態をロック後に再検証する
- 登録用リンク発行時に作成または再利用する仮ユーザー、invite の stand-by 更新、EmailAuthentication 作成は同一トランザクションで行う
- メール送信は DB コミット後に Active Job へ投入し、ロールバックされた stand-by 状態のリンクを送らない
- active な stand-by は 15 分間有効とし、同一 invite の二重登録開始を拒否する。stale な stand-by は解除して再利用できる
- 本登録済み User と別 organization の通常 User は、登録 API から organization を変更できない
- ログイン用リンク発行では User をロック後に停止状態と仮登録状態を再検証する
- 新しいログイン用リンクを発行すると、同一メールアドレスの古い未使用かつ有効なログイントークンを使用済み扱いにする
- 新しい登録用リンクを発行すると、同一 invite の古い未使用かつ有効な登録トークンを使用済み扱いにする
- verify では EmailAuthentication をロック後、使用済み、有効期限、対象 User、停止状態を再検証する
- 登録用 verify では OrganizationInvite もロックし、使用済み、有効期限、stand-by user と認証対象 User の一致を再検証する
- User が token 発行後に停止された場合、セッションを作成せず、token は使用済み扱いにする
- token は SHA-256 hash を DB に保存し、平文 token はメール送信用にのみ扱う

## Self-service Signup
- `OrganizationSignupLink` は同じ URL を複数の新規利用者が使い、それぞれ独立したテナントを作る。個別の招待と予約の「1件で1人・1テナント」の制約は変えない
- 責務は次のように分ける。別の認証方式（OAuth など）を加えるときは、認証の処理と利用者を返すブロックだけを足す
  - `OrganizationSignupLink` - 受付の可否、残り回数と累計、無効化
  - `OrganizationSignupLinks::Provisioning` - 認証を終えた新規利用者のテナント作成。ロック・重複の防止・設定の適用・回数の消費を1つのトランザクションで行う
  - `OrganizationReservations::TenantCreation` - 組織と組織管理者の作成。個別の予約と共通
  - `Auth::SignupLinkRegistration` - メールアドレスの確認
- 登録に使える認証方式をリンクごとに制限できる（`registration_method`：any・email・discord）。申し込みと確定の両方で確かめ、確定ではリンクをロックした後の設定に従う。登録済みの利用者のログインは制限しない
- 画面とメールでは、公開の招待リンクから登録する人に「組織」「管理者」を説明しない。LP と同じく「自分専用のドライブ」と案内する
- 回数はテナントの作成が確定したときだけ減る。URL を開く・メールを送るだけでは減らず、枠の確保もしない。確認の時点で枠が無ければ断り、メールのリンクは使用済みにしない
- ロックはリンク → 利用者の順に取る。登録と残り回数の変更はリンクの行で直列になり、管理者が見ていない消費は `lock_version` で検出する
- 残り0回（枯渇）は回数を足すと再開する。`revoked_at`（無効化）は元に戻せない
- `organization_reservations.registrant_user_id` の一意制約で、1人が複数のテナントを作ることを DB でも防ぐ
- リンクは誰でも手に入るため、メールアドレスを確かめるまで `users` を作らず変更もしない。登録済みのアドレスにはログイン用のリンクを送り、応答を変えない
- 紹介リンクの経路（`ReferralRoute`）は LP が作り、ブラウザから届く未検証の値。認証・認可・受付の判定には使わない。Discord での登録だけが受け取り、認可画面へ移動する間は `discord_authentication_requests`、登録の確定後は `organization_reservations.referral_route` に残す。登録済みの利用者のログインでは残さない
- 紹介リンクで登録方法を Discord に絞るのは画面の役割。サーバーは元の招待リンクの `registration_method` だけを強制するので、経路を消したり作ったりしても、できることは元のリンクより広がらない
- 経路の要素は `{ id, source, ts }`。同じ `id` を含む登録は同じコピーから伝わったもので、`OrganizationSignupLinks::ReferralPropagation` が、コピーごとに直接の登録者と、その先を含む登録数を求める。同じリンクは何人でも開け、経路も時刻も書き換えられるため、誰がコピーしたか・誰が誰を紹介したかは断定しない。監査の記録にも使わない
- 登録メールには、申し込んだ人が決められる文字列（組織名）を載せない。発行者の名前とメールアドレスも公開しない

## Discord Authentication
- `Discord::Client` が OAuth 2.0（Authorization Code Flow、Confidential Client + PKCE の S256）で本人の ID・ユーザー名・表示名を取得する。求める権限は `identify` だけ。アクセストークンはこのクラスの外へ出さず、リフレッシュトークンは読み取らない。どちらも保存しない
- `Auth::DiscordAuthentication` は、登録済みの Discord アカウントならログイン、未登録ならセルフサービス型招待リンクから始めた場合だけ `OrganizationSignupLinks::Provisioning` でテナントを作る
- 識別には Discord のユーザー ID（`discord_accounts.discord_user_id`）だけを使う。username は変更・再取得できるので使わない
- 途中の状態は `discord_authentication_requests` に置き、Cookie セッションにはランダムな ID だけを置く。CookieStore だけでは、削除する前の Cookie の再送を使用済みと判断できないため
- `DiscordAuthenticationRequest.consume!` が行をロックして使用済みにし、Discord との通信はその後に行う。失敗した場合も再利用できず、最初からやり直す。期限は10分で、過ぎた行は定期ジョブで消す
- Discord からはフロントエンドの `/auth/discord/callback` に戻り、画面が CSRF トークン付きの POST で認可コードを送る

### アカウント連携
- ログイン中の利用者は、Discord アカウントを連携・解除できる（`Auth::DiscordAccountLinking`）。1人が持てる Discord アカウントは1つ
- 連携を始める前に、登録済みのメールアドレスで本人確認をする（`Auth::DiscordLinkVerification`）。`users.email` へ送ったリンクの値を `DiscordAccountsController#create` で確かめ、認可画面へ進む時点で使用済みにする。ログインの画面は経由しない
- リンクの値は `email_authentications` に用途 `discord_link` と利用者を付けて置く。申請した利用者がログインしているセッションでだけ使え、`Auth::MagicLinks` は受け付けない。期限は15分で、送り直すか、メールアドレスを変更すると前のリンクは無効になる
- リンクを開いた画面は有効かどうかを確かめるだけで、使用済みにしない。メールのリンクプレビューやセキュリティスキャナーが開いても、利用者がボタンを押すまで何も変わらない
- 登録・ログイン・連携は同じ callback で確定する。どれなのかはブラウザに指定させず、始めたときに保存した `discord_authentication_requests.user_id` で決める。確定する時点でも同じ利用者がログインしていることを求める
- メールアドレスや名前を手がかりに、既存の利用者と Discord アカウントを自動で結び付けない。別の利用者が使っている Discord アカウントは断り、2人の利用者をまとめない
- 最後のログイン手段は解除できない。利用者の行をロックし、`users.email` があるときだけ解除する。確認待ちの変更予定のアドレスは数えない
- 連携も解除も所属には触れない

### メールアドレスの無い利用者
- Discord からメールアドレスを取得しないので、Discord で登録した利用者の `users.email` は NULL になる。架空のアドレスは作らない
- 空にできるのは `discord_account` を持つ利用者だけ（`User#email_required?`）。利用者設定からアドレスを登録すると、メールでもログインできる
- 別の組織へは、ログインしてから個別の招待を承諾して参加する。宛先を指定した招待は、アドレスが一致しないので承諾できない
- 監査ログの `actor_email` は残らない。利用者 ID と表示名で追跡する

## Recent Authentication
- メールアドレスの登録・変更と、Discord の連携の解除はログインの手段を変えるので、10分以内のログインを求める（`require_recent_authentication!`）。盗まれたセッションから別のログイン手段を登録され、使われ続けることを防ぐ
- ログインの時刻は Cookie セッションの `authenticated_at` に置く。認証方式ごとの再認証は設けず、メールか Discord でログインし直すと新しくなる。Discord の連携だけは、直前のログインの代わりにメールでの本人確認を求める（アカウント連携）
- 盗まれた Cookie の時刻は、本人がログインし直しても新しくならない。ログインから10分以内に盗まれた場合は防げない

## Admin Authorization
- 管理 API と組織設定の更新は、アカウントに付与された `system_admin` に限る。
- 従来の `organization_admin` の値は段階リリースとロールバックのため保存する。認可では一般ユーザーとして扱う。
- システム管理では明示的な管理対象を使用する。組織の所属や、通常の Drive での組織選択から管理対象を決めない。
- 通常の Drive は引き続き有効な所属とファイル認可でアクセスを制御する。
- `system_admin` は所属が無くても、通常の Drive で URL に指定した組織を扱える。仮の所属の作成や、ほかの利用者へのなりすましは行わず、操作履歴とアクセス履歴には本人を記録する。
- 名前、ログインメール、システム管理者権限、停止状態はアカウント全体に適用する。
- 最後の active な `system_admin` の降格・停止は禁止する。

## AI Result Authorization
- AI 機能の認可は `AiMaterials::AccessPolicy` で、閲覧（`viewable?`）、音声区間のダウンロード（`exportable?`）、操作（`enabled?`、開始は `can_start?`）を分ける。

| | 有効な所属のある利用者 | `system_admin` |
| --- | --- | --- |
| 文字起こし・検索・解析結果・修正履歴の閲覧 | AI の利用を許可した組織でできる | 所属と AI の利用の許可によらずできる |
| 処理の進捗・履歴・生成した素材の閲覧 | 同上。本人の処理だけ | 同上。全員の処理 |
| 音声区間のダウンロード | 同上 | 同上 |
| 処理の開始・再試行・取り消し、本文の修正 | 同上。処理の操作は本人のものだけ | 有効な所属があり、AI の利用を許可した組織だけでできる。処理の操作は本人のものだけ |

- 閲覧できても操作できない理由は、`audio_preferences` の `operation_blockers`（`ai_disabled`、`not_member`）で返す。
- 音声区間のダウンロードは、発行・許可・生成側の引き取りのそれぞれで `exportable?` を確かめ、引き取りでファイルアクセス履歴に残す（`docs/log-management.md`）。
- 一括処理の識別子は `AiAudioSubmission#id`。`submission_id` は二重に始めないための送信IDで、一意なのはメンバーの中だけなので、複数のメンバーの処理を扱う API・画面の識別には使わない。
- 処理は所属を持ち主として、組織の配分と監査の単位にする。操作に所属を求めるのは、この対応を崩さないため。

## Admin Audit Logs
- 管理操作の操作履歴は `operation_logs` に保存する
- 対象操作は organization 更新、user 更新、role 変更、user 停止・停止解除、drive item 削除・復元
- 保存項目は actor user、organization、action、target type / id、change_set、IP、User-Agent
- パスワード、認証トークン、Cookie、生ファイル内容は保存しない

## Services
- `DriveItemAccessLogs::Recorder` - preview / download / stream の操作履歴記録を集約する。動画の Range リクエストで `stream` ログが増え続けないよう、同一 organization / user / drive_item は 5 分間重複記録を抑制する
- `Auth::MagicLinks` - ブラウザ向け magic link 発行と検証の業務ロジックを集約する
- `DriveItems::Query` - organization 境界内の DriveItem 一覧、詳細、配信対象取得を集約する
- `Tags::Catalog` - 候補の名前を組織のタグに結び付け、無ければ作る。改名・削除したタグを元の名前で作り直さない
- `Tags::AssignAutomatically` - 自動処理が選んだタグを付ける。すでにある付与と、利用者が外した記録には触れない
- `AiMaterials::NamingExamples` - 組織が希望する素材名の形式や具体例を検証し、全体補正の入力に添える（文章補正・命名のモデルだけが参考にする）
- `AiMaterials::AutoTagging` - 全体補正の入力に組織のタグを添え、意思決定モデルが選んだタグを素材ごとに付ける
- `Tags::UpdateAssignments` - 利用者による既存タグの付与・解除を、1件でも複数件でも1つのトランザクションで行う
- `DriveItems::DeliveryService` - 配信対象ファイルの検証、操作履歴記録、`X-Accel-Redirect` 用レスポンスヘッダー生成を担当する
- `MediaPreviews::PlaybackDeliveryService` - MP3 の再生専用ファイルを用意し、操作履歴記録と `X-Accel-Redirect` 用レスポンスヘッダー生成を担当する
- `DriveItems::BulkDownloadService` - 複数 drive_item から ZIP を作成し、directory 配下の active file を再帰的に含める
- `DriveItems::StoredFileInspector` - アップロードファイルを保存しながらサイズ、SHA-256、Content-Type を算出する
- `DriveItems::IntegrityChecker` - DB に記録されたサイズ、SHA-256、Content-Type と実ファイルの整合性を検査する
- SHA-256 は内容重複の拒否には使用せず、保存後の完全性確認と改竄検知のために保持する。同一内容でも名前が競合しなければアップロード・復元を許可する

## Drive Item Storage
- 実ファイルは `FILE_STORAGE_ROOT/drive_items/:storage_key` に保存する。未指定時は既存互換のため `storage` を使う
- アップロードサイズ上限は `MAX_UPLOAD_SIZE_BYTES` で設定する。未指定時は 10 GiB とする
- アップロードは Rack の一時ファイルからチャンクコピーし、ファイル全体を Ruby のメモリへ読み込まない
- `storage_key` はファイル名として安全な文字だけを許可し、`/`、`\`、`..`、NUL を含む値は拒否する
- `DriveItem#blob_path` は `drive_items/:storage_key` 形式に同期する
- ディレクトリは `storage_key`、`blob_path`、`extension`、`file_hash` を持たない
- ファイルは `storage_key`、`blob_path`、`extension` を必須とする

## Tags
- 付与できるのはファイルだけ。付与・解除の権限はファイルの操作と同じで、組織の有効なメンバー全員が行える
- `drive_item_tags` は `organization_id` を含む複合外部キーでファイルとタグを参照し、別組織のタグ付けを DB で拒否する
- 同じ組織の移動・ゴミ箱・復元ではタグを保つ。別組織への移動と完全削除では付与を消す
- 自動付与は AI利用ポリシーの `auto_tagging`（既定は無効、固有名詞補正が必要）で決まる。駅名の補正が不要な録音や駅名のない録音でも、候補（既存タグ、駅名から求めた路線）があればタグだけを選ぶ。意思決定モデルの呼び出しは、駅名の補正と合わせて録音1件につき最大1回
- 自動処理はタグを付けるだけで外さない。利用者が外したタグ（`removed_at`）、管理者が削除・改名したタグ（`deleted_at`・`origin_name`）は、再処理でも復活しない
- 保存先の自動振り分け（`folder_mode: existing`、`AiMaterials::AutoPlacement`）も同じ仕組みを使う。既存フォルダのパスを全体補正の入力に添え、タグと同じ1回の要求で、保存対象（分割した素材ごと、分割しないときは元音声）に1つだけ選ぶ。フォルダは作らず、該当なしはドライブ直下に置く。固有名詞補正が有効な組織だけで使える
- 検索は `drive_items/search?target=tag`。`tag_id` は完全一致、`q` はタグ名の部分一致

## File Delivery
- Rails は認証、organization 境界での認可、対象ファイル検証、操作履歴、配信レスポンス生成を担当する
- 実ファイル転送は Nginx の `X-Accel-Redirect` に委譲する
- Caddy 単体では `X-Accel-Redirect` をそのまま使えないため、現構成では Nginx をファイル配信用 reverse proxy として利用する前提にする
- `preview` と `stream` は `Content-Disposition: inline`、`download` は `attachment` を返す
- `X-Accel-Redirect` の内部 URI は `DriveItem.storage_relative_path_for(storage_key)` から生成し、ユーザー入力を直接連結しない
- `storage_key` が不正、対象が directory、実ファイルが存在しない場合は配信しない
- Range Request は Rails では独自解析せず、内部リダイレクト先の Nginx に委譲する

### MP3 の再生専用ファイル（`playback`）
- Chromium は MP3 のシーク先を推定で決めるため、VBR では表示と音声が数秒ずれる。`playback` は音声を再エンコードせず、時刻表を持つ MP4 に格納し直した複製を返す
- `stream` は波形生成・AI 解析・素材分割・文字起こしも読むので、これまでどおり Original を返す。`preview`・`download` も変えない
- 初回の request の中で FFmpeg を実行し（上限60秒）、`previews/organization-*/drive-item-*/playback-v1/` に置く
- 変換は全 process を通じて同時に1件だけ。関われる request は変換中と待機中の2件まで、待つのは5秒までとし、あふれた request はすぐに 503 で断る。Puma の thread をほかの API に残すためと、HDD では並べて変換しても速くならないため
- cache の版は `file_hash` だけから決めるので、改名・タグ・移動では作り直さない。完全削除では item directory ごと消す
- 変換できないときは 422 を返し、10分間は再変換しない。混雑・容量不足・FFmpeg がない場合は 503 を返し、Original の問題ではないので記憶しない。同じ URL で Original を返すと Range request の途中で中身が入れ替わるため、どちらも frontend が `stream` へ切り替える
- Original とほぼ同じ容量を使う。変換の前に、出来上がる分を含めた合計が `MEDIA_PLAYBACK_CACHE_MAX_BYTES`（既定 20 GiB）以下で、disk の空きが `MEDIA_PLAYBACK_MIN_FREE_BYTES`（既定 10 GiB）以上残るよう、最後の再生が古い順に消す。直近1時間に再生されたものは消さず、それで足りなければ変換しない
- `MediaPlaybackCacheCleanupJob` は1時間ごとに、14日再生されていないものと、disk の逼迫や設定変更で上限を超えた分を消す
- 排他は2段。変換と容量整理は全体の lock（`PlaybackConversionGate`）で1つずつ行い、失敗の記録もその中で終える。再利用と削除は item ごとの短い lock で排他にするので、変換中でも変換済みの音声の再生は待たない

## Bulk Download
- `Api::V1::DriveItemsController#bulk_download` は `DriveItems::BulkDownloadService` に ZIP 作成を委譲する
- 対象は `current_user.organization.drive_items.active` から取得し、他 organization の項目は含めない
- directory が指定された場合、配下の active file を再帰的に ZIP へ含める
- ZIP エントリ名は改行、NUL、パス区切り、`..` を避ける形に正規化する
- 同一 file は ZIP 内に重複して含めない
- 生成した一時 ZIP はレスポンス body の close 時、またはエラー時に削除する
- 配信前に ZIP に含めた file ごとの `bulk_download` をファイルアクセス履歴へ記録する。記録できなければ ZIP を削除し、配信しない（ログイン利用者には 503、外部共有では 404）

## Mailers
- `ApplicationMailer` - 共通メーラーベース
- `EmailAuthenticationMailer` - 認証リンク送信

## Jobs
- `ApplicationJob` - Active Job 共通ベース
