# 失敗した処理をテナントの利用量に数えるかを、提供元へ送った実績（state の unknown）と分けて持つ。
#
# 既存の行は false（これまでどおり数える）、これから作る行は true（失敗したら数えない）。過去の利用実績を変えないため、
# 一度 false で埋めてから既定値を切り替える。既定値で決まるので、入れ替え中の古い Rails が作る行にも、
# 全体補正の失敗を unknown にする Go にも、変更なしで効く。
class AddRefundOnFailureToAiUsage < ActiveRecord::Migration[8.1]
  def up
    add_column :ai_audio_analysis_usages, :refund_on_failure, :boolean, null: false, default: false
    change_column_default :ai_audio_analysis_usages, :refund_on_failure, from: false, to: true
    # まだ結果の出ていない予約は過去の実績ではない。この後に失敗したら返還する。
    execute "UPDATE ai_audio_analysis_usages SET refund_on_failure = TRUE WHERE state = 'reserved'"

    add_column :ai_audio_submissions, :refund_on_failure, :boolean, null: false, default: false
    change_column_default :ai_audio_submissions, :refund_on_failure, from: false, to: true
  end

  def down
    remove_column :ai_audio_submissions, :refund_on_failure
    remove_column :ai_audio_analysis_usages, :refund_on_failure
  end
end
