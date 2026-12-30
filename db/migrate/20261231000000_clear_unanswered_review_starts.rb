# 語の review_start の false を消す。これまでの false は、全体補正が文の始まりとして挙げなかった語すべてに付き、
# 番号のずれも含むので、文が続く根拠にはなっていなかった。以後の false は「文の途中」という答えを表し、句読点より
# 優先してつなぐ。残しておくと、文章区間を作り直したときに、以前の録音の文が句読点を越えてつながる。
class ClearUnansweredReviewStarts < ActiveRecord::Migration[8.1]
  def up
    execute "UPDATE ai_audio_transcript_words SET review_start = NULL WHERE review_start = FALSE"
  end

  def down
    # 戻す必要はない。以前のコードは false と NULL を同じに扱う。
  end
end
