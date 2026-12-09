module AiMaterials
  module BrowserRun
    TABLE = "ai_browser_audio_runs"

    def self.available?
      ApplicationRecord.connection.data_source_exists?(TABLE)
    end

    def self.register(job, token)
      connection = ApplicationRecord.connection
      connection.execute(<<~SQL)
        INSERT INTO #{TABLE} (audio_job_id, state, lease_token, expires_at)
        VALUES (#{job.id}, 'active', #{connection.quote(token)}, now() + interval '90 seconds')
        ON CONFLICT DO NOTHING
      SQL
    end

    def self.lease(job)
      return unless available?

      ApplicationRecord.connection.select_one(<<~SQL)
        SELECT CASE WHEN state = 'active' AND expires_at <= now() THEN 'interrupted' ELSE state END AS state,
               lease_token::text
        FROM #{TABLE} WHERE audio_job_id = #{job.id}
      SQL
    end

    def self.permitted?(job, token)
      current = lease(job)
      return true unless current

      current["state"] == "active" && current["lease_token"] == token
    end

    def self.transition(job, action, token)
      connection = ApplicationRecord.connection
      connection.exec_query("SELECT transition_ai_browser_audio_run(#{job.id}, #{connection.quote(action)}, #{connection.quote(token)})").rows.dig(0, 0) == true
    end
  end
end
