# AI の利用許可・文字起こし方式・利用量制限を組織ごとの設定からポリシーへ移す。
# 組織はポリシーを1つ参照し、値はコピーしない。旧設定の列は、全サーバーが
# ポリシーを読むようになった後のリリースで削除する。
class CreateAiUsagePolicies < ActiveRecord::Migration[8.1]
  INITIAL = [
    { name: "ブラウザ", ai_enabled: true, transcription_method: "browser", cloud_correction: true, default_policy: true },
    { name: "Whisper", ai_enabled: true, transcription_method: "whisper", cloud_correction: true },
    { name: "Gemini", ai_enabled: true, transcription_method: "gemini", cloud_correction: true },
    { name: "使用不可", ai_enabled: false, transcription_method: "none", cloud_correction: false }
  ].freeze
  # 初期ポリシーに当てはまらない組み合わせ（クラウド補正なし・分割のみ）は、
  # 既存組織の動作を変えないため、同じ組み合わせのポリシーを作って移す。
  EXTRA_NAMES = {
    [ "browser", false ] => "ブラウザ（補正なし）",
    [ "whisper", false ] => "Whisper（補正なし）",
    [ "gemini", false ] => "Gemini（補正なし）",
    [ "none", false ] => "分割のみ"
  }.freeze
  LIMIT_COLUMNS = %w[cloud_audio_daily_ms cloud_audio_monthly_ms summary_daily_requests summary_monthly_requests].freeze

  def up
    create_table :ai_usage_policies do |t|
      t.string :name, null: false
      t.boolean :ai_enabled, null: false
      t.string :transcription_method, null: false
      t.boolean :cloud_correction, null: false
      t.boolean :usage_limits_enabled, null: false, default: false
      t.bigint :cloud_audio_daily_ms
      t.bigint :cloud_audio_monthly_ms
      t.integer :summary_daily_requests
      t.integer :summary_monthly_requests
      t.boolean :default_policy, null: false, default: false
      t.integer :lock_version, null: false, default: 0
      t.timestamps
      t.index :name, unique: true
      t.index :default_policy, unique: true, where: "default_policy", name: "index_ai_usage_policies_single_default"
      t.check_constraint "transcription_method IN ('browser', 'whisper', 'gemini', 'none')", name: "ai_usage_policies_transcription_method"
      t.check_constraint "transcription_method <> 'none' OR NOT cloud_correction", name: "ai_usage_policies_correction_needs_transcription"
      LIMIT_COLUMNS.each do |column|
        t.check_constraint "#{column} IS NULL OR #{column} >= 0", name: "ai_usage_policies_#{column}_non_negative"
      end
    end
    add_reference :organizations, :ai_usage_policy, foreign_key: { on_delete: :restrict }

    now = Time.current
    ids = INITIAL.to_h do |attributes|
      [ [ attributes[:transcription_method], attributes[:cloud_correction], attributes[:ai_enabled] ], insert_policy(attributes, now) ]
    end
    disabled = ids.fetch([ "none", false, false ])

    select_all(<<~SQL).each do |row|
      SELECT organizations.id, settings.processing_options, settings.analysis_paused,
             settings.cloud_transcription_provider, #{LIMIT_COLUMNS.map { |column| "settings.#{column}" }.join(", ")},
             settings.id AS settings_id
      FROM organizations LEFT JOIN ai_material_tenant_settings settings ON settings.organization_id = organizations.id
    SQL
      options = row["processing_options"] ? JSON.parse(row["processing_options"]) : {}
      paused = ActiveModel::Type::Boolean.new.cast(row["analysis_paused"])
      policy_id = if options["enabled"] == true && !paused
        method = case options["transcription"]
        when "browser" then "browser"
        when "cloud" then row["cloud_transcription_provider"] == "gemini_transcribe" ? "gemini" : "whisper"
        else "none"
        end
        correction = options["gemini"] == true && method != "none"
        ids[[ method, correction, true ]] ||= insert_policy(
          { name: EXTRA_NAMES.fetch([ method, correction ]), ai_enabled: true, transcription_method: method, cloud_correction: correction }, now
        )
      else
        disabled
      end
      execute "UPDATE organizations SET ai_usage_policy_id = #{Integer(policy_id)} WHERE id = #{Integer(row["id"])}"
      next unless row["settings_id"]

      # 旧設定（個別の上限値を含む）は、ポリシーへ移した後も監査ログで確認できるようにする。
      previous = {
        processing_options: options, analysis_paused: paused, cloud_transcription_provider: row["cloud_transcription_provider"]
      }.merge(LIMIT_COLUMNS.to_h { |column| [ column, row[column]&.to_i ] })
      execute <<~SQL
        INSERT INTO ai_audit_events (organization_id, event, operation, details, created_at)
        VALUES (#{Integer(row["id"])}, 'policy_migrated', 'tenant_settings',
          #{connection.quote({ previous: previous, ai_usage_policy_id: policy_id }.to_json)}::jsonb, #{connection.quote(now)})
      SQL
    end

    change_column_null :organizations, :ai_usage_policy_id, false
  end

  def down
    remove_reference :organizations, :ai_usage_policy, foreign_key: true
    drop_table :ai_usage_policies
    execute "DELETE FROM ai_audit_events WHERE event = 'policy_migrated'"
  end

  private

  def insert_policy(attributes, now)
    values = { default_policy: false }.merge(attributes).merge(created_at: now, updated_at: now)
    select_value(<<~SQL).to_i
      INSERT INTO ai_usage_policies (#{values.keys.join(", ")})
      VALUES (#{values.values.map { |value| connection.quote(value) }.join(", ")}) RETURNING id
    SQL
  end
end
