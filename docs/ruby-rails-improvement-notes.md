# Ruby / Rails 改善メモ

Ruby 言語、Rails、Rails 周辺ツールに起因して実装・保守・検証が難しくなった点を記録する。新しい気づきがあれば、該当作業のコミットに含める。

## 2026-10-30: 推移依存の脆弱性と通常チェックの範囲

- 状況: テナント検査追加のローカル `bin/check` は成功したが、CI の `bin/bundler-audit` が crass と net-ssh の脆弱性を検出した。
- 困った点: crass は HTML sanitizer、net-ssh は Kamal / SSHKit 経由の推移依存であり、通常のテスト・Lint・Brakeman だけでは advisory DB に基づく脆弱性を検出できない。
- 望ましい改善: 検証コマンドごとの検査範囲と advisory DB の更新日時を共通の結果として提示し、ローカルと CI の検査範囲の違いを把握しやすくすること。
- 今回の回避策: `bundle update crass net-ssh --conservative --patch` で対象二つのみを更新し、全体チェックに加えて advisory DB を更新した `bin/bundler-audit` を実行する。

## 2026-10-30: Active Record の動的な Relation と静的テナント検査

- 状況: DriveItem のテナント条件を AST で検査し、既存の組織横断処理も CI の対象にした。
- 困った点: 独自 scope、Relation への後続条件付加、組織条件の消去が同じメソッド呼び出し形式で表現され、構文だけでは組織境界や認可を証明できない。
- 望ましい改善: Active Record の scope に、テナント条件の保持・消去とクエリ実行の性質を静的解析へ伝える共通の宣言があるとよい。
- 今回の回避策: 定数から始まる呼び出し鎖を保守的に検査し、既存の横断式は理由付きの完全一致例外で管理する。データフロー解析の限界を設計文書に明記し、認可テストとコードレビューを併用する。

## 2026-07-25: 単一所属から複数 OrganizationMembership への移行

- 状況: `User` が `organization_id` を持つ単一所属設計から、`OrganizationMembership` 経由の複数所属へ移行した。
- 困った点: Rails の `belongs_to` は標準で presence validation を持つため、互換カラムとして残した `users.organization_id` が `null: false` / required のままだと、membership が正しい状態でも旧カラムが実質的な真実として残り続ける。
- 改善されるとよい点: 移行期間中の legacy association を明示的に非推奨化し、参照箇所を検出しやすくする Rails 標準の仕組みがあるとよい。例えば association に deprecation warning や lint 対象の metadata を付けられると、マルチテナント境界の移行で取りこぼしを減らせる。
- 今回の回避策: `users.organization_id` を nullable にし、`belongs_to :organization, optional: true` としたうえで、認証・招待・組織選択の判定を `organization_memberships.active` 起点へ移した。

## 2026-07-25: 招待承諾と登録用 magic link の状態混同

- 状況: 新規登録用 invite と、既存ユーザーによる追加組織参加を同じ `organization_invites` 周辺の状態で扱っていた。
- 困った点: `stand_by_user`、`used_at`、`EmailAuthentication.used_at`、`OrganizationMembership` の有無が同じサービス内に混在し、メール認証未完了と組織未所属を混同しやすかった。
- 改善されるとよい点: Active Record enum や state machine 相当の状態遷移を DB 制約・トランザクション・エラーコードと一体で表現できる標準機能があると、招待の `invited / accepted / revoked / expired` とメール認証の `issued / used / expired` を分離しやすい。
- 今回の回避策: 既存ユーザーの組織参加は `OrganizationInvitations::AcceptanceService` に分離し、登録用メール認証を要求しない API とした。エラーコードも `email_mismatch`、`already_member`、`invitation_expired` などに分けた。

## 2026-07-25: schema dump の整形差分

- 状況: migration 実行後、`db/schema.rb` の index 配列表記が広範囲に整形変更され、実質差分が見えにくくなった。
- 困った点: migration の意味ある差分と schema dumper の整形差分が混ざり、レビュー時に DB 変更の意図を追いにくい。
- 改善されるとよい点: Rails schema dumper と RuboCop の標準整形が衝突しないか、schema dump 専用の安定した canonical format がより明確に提供されるとよい。
- 今回の回避策: 意味のない index 配列の空白差分を戻し、schema 差分を migration version と対象カラム・index だけに絞った。

## 2026-07-25: API 追加と OpenAPI 追従

- 状況: Rails routes に API を追加したあと、`docs/api.yml` の追従漏れを `bin/ai-check` で検出した。
- 困った点: Rails の routing DSL と OpenAPI は別管理のため、Controller 実装・routes・API spec の同期が手作業になりやすい。
- 改善されるとよい点: Rails の route/controller/request spec から OpenAPI の path skeleton を安全に生成・更新できる標準的な仕組みがあるとよい。特に error response の `code` 一覧を実装から同期できると、クライアント実装の取りこぼしを減らせる。
- 今回の回避策: `bin/ai-check` の API spec チェックで漏れを検出し、`organization_invitations` の show / accept を `docs/api.yml` に追記した。

## 2026-07-25: Brakeman と enum role の mass assignment

- 状況: 招待作成 API で `role` を strong parameters に含めたところ、Brakeman が mass assignment の警告を出した。
- 困った点: enum の許可値を validation していても、権限に関わる属性は mass assignment として検出される。警告自体は妥当だが、安全な enum 代入パターンを毎回個別に書く必要がある。
- 改善されるとよい点: 権限属性などの sensitive enum に対して、許可値・代入権限・操作履歴をまとめて宣言できる Rails 標準の仕組みがあるとよい。
- 今回の回避策: `role` は strong parameters から外し、`OrganizationInvite.roles.key?` で明示確認した値だけを controller 内で代入した。

## 2026-07-27: AIチェック用シェルスクリプトのBashバージョン依存

- 状況: macOS環境で `bin/ai-check` を実行すると、内部の `bin/ai-lint-changed` が利用する `mapfile` を標準Bash 3.2で解釈できず、Lint開始前に終了した。
- 困った点: Ruby/Railsコードの検証結果ではなく開発端末のBashバージョンでチェック可否が変わり、通常の実行方法だけでは失敗原因を判別しにくい。
- 改善されるとよい点: Rails周辺の検証スクリプトがPOSIX shell互換の構文を使うか、必要なBashバージョンを起動時に検査して具体的な導入・再実行方法を表示するとよい。
- 今回の回避策: Homebrew Bashを明示して `bin/ai-check` と `bin/check` を実行する。

## 2026-08-22: Action Mailerの推移依存に対する脆弱性検出

- 状況: `bin/bundler-audit` が、Action Mailer経由で導入される `mail 2.9.0` のGHSA-mvxr-6m87-mv2qを検出し、CIが失敗した。
- 困った点: アプリケーションが直接指定していない推移依存であり、Rails本体のバージョンを変えなくても個別gemの更新が必要か、lockfileだけからは判断しにくかった。
- 改善されるとよい点: BundlerやRailsの依存更新支援が、脆弱な推移依存について互換性を保った最小更新候補と、その依存元を一度に提示できるとよい。
- 今回の回避策: `bundle update mail --conservative` で `mail` のみを修正版の2.9.1へ更新し、`bin/bundler-audit` とリポジトリ全体のチェックで互換性を確認する。

## 2026-08-28: parallel test のDB分離とfilesystem共有

- 状況: DriveItem ID から決定的に算出する Preview cache を追加し、Rails の process 並列テストで purge と生成を検証した。
- 困った点: Rails は test DB を worker ごとに分離するが filesystem root は自動では分離しないため、別 DB で同じ ID が採番され、ある worker の purge が別 worker の cache を削除した。
- 改善されるとよい点: Active Storage 以外の filesystem を使う test 向けに、parallel worker ID を含む一時 root と終了時 cleanup を Rails が共通設定として提供するとよい。
- 今回の回避策: `parallelize_setup` で `media_preview_root` を worker ごとに分離し、production の決定的な cache path は変更せずに filesystem を使うテスト間の干渉を防いだ。

## 2026-10-23: Ruby 更新時の実行環境と公開状況の確認

- 状況: Ruby の指定をアプリ側へ集約し、infra がリリースの `.ruby-version` から実行環境を準備する構成へ変更した。
- 困った点: リリース外の `gem install` は global Ruby に Bundler を導入し得る。また、指定された Ruby 3.4.12 は公式リリース一覧・配布一覧で確認できず、実行環境の準備と動作検証ができない。
- 改善されるとよい点: バージョン宣言・配布の有無・Bundler の導入先を、更新前に一貫して検証できる仕組み。
- 今回の回避策: infra で Ruby・Gem の準備と Rails 起動検査を切り替え前に行い、旧 Ruby を保持する。アプリ側の Docker 指定も揃え、3.4.12 の公開と対象 Ruby での検証が済むまでは Draft PR とする。Gemfile.lock は Ruby 固定項目を持たず依存解決も変更しないため据え置く。

### 開発環境の native Gem ビルド

- 状況: 既存 Ruby 3.4.9 で不足 Gem を導入して既存チェックを実行した。
- 困った点: Homebrew の `ld` が選択され、システムの `libcrypt.so.1` を見つけられなかったが、mkmf は「開発ツールを導入する必要がある」と表示した。また PATH から mise を外すと reshim hook が終了時に失敗した。
- 改善されるとよい点: mkmf が検査失敗の根拠となるリンクエラーを要約し、Ruby 管理ツールの hook 失敗と Gem 導入の成否を分けて示すこと。
- 今回の回避策: Gem 導入時は Ubuntu 標準リンカーを選ぶ PATH を指定し、hook 失敗後に `bundle check` で依存 Gem の充足を確認した。既存 Ruby での `bin/ai-check` と `bin/check` は成功したが、3.4.12 での検証の代替とはしない。

## 2026-12-06 CIとローカルの依存監査データの差

- 状況は、同じ `Gemfile.lock` に対してローカル監査が成功し、GitHub Actions の監査が既知の脆弱性を検出した。
- ローカルに既存の advisory DB がある場合、通常の監査出力では、そのDBの更新状況が分かりにくかった。
- 監査結果に advisory DB のコミットを常に表示すると、CIとの差を調べやすくなる。
- 今回は一時ディレクトリに最新の advisory DB を取得し、更新した lockfile を再監査した。`image_processing` 2系で推移依存から外れた `ruby-vips` は明示的に指定し、既存の遅延ロードを保った。

## 2026-12-13 組織管理の連続リクエストと認証ヘルパー

- 組織を切り替えながら認可を確認する統合テストで、Devise の `sign_in` ヘルパーを使うと、後続のリクエストが 401 を返した。
- テスト上の Warden ログインと、アプリケーションが発行する Cookie セッションで、認証が維持される範囲をテストから判別できると原因を絞り込みやすい。
- 組織管理の統合テストは既存の `sign_in_with_magic_link` を使い、Cookie セッションを経由した複数リクエストで権限と停止状態を検証した。

## 2026-12-13 ログイン済みユーザーによる認証リンクの再検証

- AI 利用設定の結合テストで、ログイン済みの利用者が同じアカウントの認証リンクを開いた後、次のリクエストが 401 を返した。
- Rails の `reset_session` の直後も、Warden はそのリクエスト内に同じユーザーを保持していた。Devise は同じユーザーへの通常の `sign_in` でセッションへの書き込みを省略する。
- セッションを新しくしたうえで `sign_in(user, force: true)` を行い、後続のリクエストが同じアカウントとして成功することを検証した。

## 2026-12-14 音声バッチ変更の検証

Rails の API ルートと OpenAPI を照合する際、作業開始時の main で分割履歴取得ルートがすでに二重に検出され、仕様に未記載でした。ルート追加と仕様更新を同じ変更に含めると、別機能の検証を妨げずに済みます。今回のバッチ用ルートは同時に仕様へ追加し、既存の差分は変更前と照合しました。

## 2026-12-22 関連の `delete_all` 後に残る空の読み込み結果

- 文字起こしの文を作り直すサービスで `job.ai_audio_transcript_sentences.delete_all` の後に行を挿入した。同じ `job` オブジェクトで `job.ai_audio_transcript_sentences.sole` を呼ぶと、DB には行があるのに見つからないと失敗した。
- `CollectionProxy#delete_all` は関連を空の読み込み済みとして扱うため、後続の `sole` が DB を読まなかった。サービスと呼び出し元が同じオブジェクトを共有していると、原因を特定しにくい。
- 関連の削除が読み込み状態を変えることを、警告や名前で区別できると誤用を避けやすい。
- 今回は削除・更新を `AiAudioTranscriptSentence.where(ai_audio_job_id: job.id)` のように関連を経由しないリレーションで行った。

## 2026-12-22 ローカルでのマイグレーション確認と `schema.rb` の再出力

- 移行の確認に専用 DB で `bin/rails db:migrate` を実行すると、ローカルの PostgreSQL の版に合わせた `schema.rb` が全体に出力された。手で最小限に整えた差分も上書きされた。development 環境は起動に送信用の秘密情報を要するため、test 環境と `DATABASE_URL` で確認した。
- 確認用に移行するときに `schema.rb` を書き換えない指定が一つのコマンドで行えると、確認と差分の整理を分けやすい。
- 今回は出力された定義から新しい表の部分だけを取り出して、既存の `schema.rb` に追記した。

## 2026-12-27 メールアドレスを任意にするときの Devise と一意制約

- 状況: Discord で登録した利用者はメールアドレスを持たないため、`users.email` を NULL 可にした。
- 困った点: Devise の `validatable` は `email_required?` で必須を外せるが、アプリ側の `validates :email, uniqueness:` は NULL も `IS NULL` で検索するため、2人目の利用者から検証に失敗する。空文字は DB の一意制約にも違反する。
- 望ましい改善: `uniqueness` の検証が、DB の一意制約と同じく NULL どうしを重複とみなさない既定だと、制約との食い違いを避けられる。
- 今回の回避策: `allow_nil: true` を付け、`before_validation` で空文字を NULL にそろえた。メールアドレスの無い利用者を2人作るテストで確かめた。

## 2026-12-27 並行するブランチでの migration 番号の重複

- 状況: 別々のブランチで作った2つの migration が、どちらも `20261227090000` だった。片方が main に入った後も、もう片方の PR は「マージ可能」で CI も成功のままだった。
- 困った点: ファイル名が違うので Git の衝突にならず、`schema.rb` のバージョンも同じ値なので衝突しない。CI の結果は main が進む前のもので、マージ後に初めて `DuplicateMigrationVersionError` になる。
- 望ましい改善: 番号に秒まで含む実際の作成時刻を使うか、適用の記録に番号だけでなく名前も含めると、重複に気づきやすい。
- 今回の回避策: main を取り込み、未適用の側を後の番号に変えた。旧番号を適用した開発 DB は、番号を変える前のブランチで `db:migrate:down` してから移る必要がある。

## 2026-12-28 並行実行のテストとクエリキャッシュ

- 状況: 別々の接続で同時に書き込むテストで、スレッドの終了後に同じ集計を呼ぶと、書き込む前の値が返った。
- 困った点: Rails のテストは既定で executor の中で実行され、クエリキャッシュが有効になる。キャッシュは同じ接続の書き込みでだけ消えるので、別のスレッドの書き込みの後も古い結果が残り、上限の判定の誤りに見える。
- 望ましい改善: `use_transactional_tests = false` のテストではクエリキャッシュを既定で無効にできると、原因を取り違えにくい。
- 今回の回避策: スレッドの終了後の集計だけを `uncached` で囲んだ。本番の判定は、直前の advisory lock の `execute` がキャッシュを消すので影響を受けない。

## 2026-12-28 生成列の追加と `schema.rb`、相関副問い合わせの JIT

- 状況: 監査イベントの JSON から要約だけを取り出す生成列を追加し、既存の記録を UNION した一覧を作った。
- 困った点: 手元で migration を実行すると、生成列に関係のない表まで `schema.rb` の書式が変わった。また、返す行が少ない一覧でも PostgreSQL が費用を大きく見積もって JIT を始め、組み立てだけで約0.9秒かかった。Rails 側からは遅い理由が見えない。
- 望ましい改善: `schema.rb` を変更した表だけ再出力できると差分を確認しやすい。リレーション単位で `jit` などの実行時設定を渡せると、生の SQL を足さずに済む。
- 今回の回避策: `schema.rb` は追加した行だけを反映し、migration から作った DB と列の定義を比べて一致を確かめた。一覧の問い合わせだけをトランザクションで囲み、`SET LOCAL jit = off` にした。

## 2026-12-29 ロケールの無い環境での `config.ru` の読み込み

- 状況: ロケールを設定していないコンテナで、AI 内部 API の `config/ai_internal.ru` を Puma から起動した。
- 困った点: Rack は `.ru` を外部エンコーディングで読むので、US-ASCII では日本語のコメントがあるだけで `invalid byte sequence in US-ASCII` になり、起動しない。通常の Ruby のソースは UTF-8 として読まれるため、同じ書き方でも `.ru` だけが失敗する。
- 望ましい改善: `.ru` も Ruby のソースと同じく、既定で UTF-8 として読まれるとよい。
- 今回の回避策: 起動する側で `LANG=C.UTF-8` を設定した。

## 2026-12-29 `File.utime` と `ActiveSupport::TimeWithZone`

- 状況: 再生専用ファイルの更新時刻を `File.utime(Time.current, ...)` で設定した。タイムゾーンを設定していない環境のテストは通り、Rails のテストで初めて失敗した。
- 困った点: `Time.current` はタイムゾーンの設定がなければ `Time`、あれば `TimeWithZone` を返す。`TimeWithZone` は比較や計算では `Time` と同じに使えるが、`File.utime` のような C 実装の引数では `TypeError` になる。
- 望ましい改善: `File.utime` が `to_time` を持つ値を受け取れるか、`Time.current` の戻り値の型が設定で変わらないとよい。
- 今回の回避策: ファイルの時刻の設定には `Time.now` か `to_time` を使った。

## 2026-12-31 テストの実行順とログイン回数の制限

- 状況: CI で、変更していない `AiTenantAccessTest` の3件が、ログインの応答 429 で失敗した。同じテストを含む別のブランチの CI では通った。
- 困った点: `test` 環境の `memory_store` はテストをまたいで残り、`sign_in_with_magic_link` は実際のログイン確認の API を通る。`Rails.cache.clear` を呼ぶクラスが続けて実行されない順になると、同じ IP の上限（10分に60回）に達し、関係のないテストが失敗する。
- 望ましい改善: トランザクションと同じように、テストごとにキャッシュを空にする設定が Rails にあるとよい。このリポジトリでは、テストの共通の `setup` でキャッシュを空にすると防げる。
- 今回の回避策: 共通の補助には手を加えず、CI を実行し直して確認した。
