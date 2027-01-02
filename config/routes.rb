Rails.application.routes.draw do
  devise_for :users, skip: :all

  namespace :api do
    get "health", to: "health#ready"
    get "health/live", to: "health#live"
    get "health/ready", to: "health#ready"

    namespace :v1 do
      resource :csrf_token, only: :show
      resource :me, only: %i[show update], controller: :me do
        post "email_change", action: :request_email_change
        post "email_change/verify", action: :verify_email_change
        delete "email_change", action: :cancel_email_change
        resource :discord_account, only: %i[create destroy] do
          # リンクを開いたときの確認では使用済みにしない。値が URL に残らないよう、確認も POST で受け付ける。
          resource :verification, only: :create, controller: :discord_link_verifications do
            post :check
          end
        end
      end
      resource :group, only: %i[show update], controller: :groups
      post "upload_metrics", to: "upload_metrics#create"
      patch "upload_metrics/:upload_session_id", to: "upload_metrics#update"
      post "organizations/:organization_id/upload_metrics", to: "upload_metrics#create"
      patch "organizations/:organization_id/upload_metrics/:upload_session_id", to: "upload_metrics#update"
      resources :external_shares, only: %i[index show create update destroy] do
        member do
          post :regenerate_password
        end
      end

      namespace :public do
        get "shares/:token", to: "shares#show"
        post "shares/:token/unlock", to: "shares#unlock"
        get "shares/:token/items", to: "shares#items"
        get "shares/:token/items/:drive_item_id", to: "shares#item"
        get "shares/:token/items/:drive_item_id/preview", to: "shares#preview"
        get "shares/:token/items/:drive_item_id/thumbnail", to: "shares#thumbnail"
        get "shares/:token/items/:drive_item_id/playback", to: "shares#playback"
        get "shares/:token/items/:drive_item_id/download", to: "shares#download"
        post "shares/:token/bulk_download", to: "shares#bulk_download"
      end

      namespace :admin do
        resource :dashboard, only: :show
        resources :organizations, only: %i[index show create update]
        resources :organization_invites, only: :create
        resources :users, only: %i[index show update] do
          member do
            patch :suspend
            patch :unsuspend
          end
        end
        resources :drive_items, only: %i[index show destroy] do
          member do
            get :preview
            get :download
            get :stream
            delete :purge
            patch :restore
          end
        end
        resources :operation_logs, only: %i[index show]
        resources :drive_item_access_logs, only: %i[index show]
      end

      resources :organizations, only: [] do
        resource :storage_usage, only: :show, controller: :organization_storage_usages
        resource :upload_policy, only: :show, controller: :organization_upload_policies
        resource :audio_preferences, only: :show, controller: :organization_audio_preferences
        patch "audio_preferences", to: "organization_audio_preferences#update"
        resources :offline_transcripts, only: %i[index show]
        resources :ai_audio_uploads, only: :create
        resources :ai_audio_submissions, only: %i[index show create] do
          get :materials, on: :member
        end
        resources :ai_audio_jobs, only: %i[index create show] do
          post :retry_split, on: :member
          post :complete_browser_vad, on: :member
          post :retry_collection_review, on: :member
          post :retry_transcription, on: :member
          post :cancel_quota_wait, on: :member
          post :browser_run, on: :member
          resources :analyses, only: %i[index create], controller: :ai_audio_analyses
        end
        resource :group, only: %i[show update], controller: :groups
        resources :external_shares, only: %i[index show create update destroy] do
          member do
            post :regenerate_password
          end
        end

        namespace :admin do
          resource :dashboard, only: :show
          resources :organization_invites, only: :create
          resources :users, only: %i[index show update] do
            member do
              patch :suspend
              patch :unsuspend
            end
          end
          resources :drive_items, only: %i[index show destroy] do
            member do
              get :preview
              get :download
              get :stream
              delete :purge
              patch :restore
            end
          end
          resources :operation_logs, only: %i[index show]
          resources :drive_item_access_logs, only: %i[index show]
          resources :system_events, only: %i[index show]
        end

        resources :tags, only: %i[index update destroy]
        resources :drive_items do
          collection do
            get :search
            get :transcript_search
            post :bulk_update_tags
            get :check_name
            get :trash
            post :bulk_move
            post :bulk_delete
            delete :bulk_purge
            post :bulk_restore_preview
            post :bulk_restore
            post :bulk_download
          end

          member do
            get :preview
            get :thumbnail
            get :playback
            get :download
            get :stream
            get :ai_analysis
            get :transcript_matches
            get :audio_split_relations
            get :audio_transcripts
            get "audio_transcripts/:job_id/spans", action: :audio_transcript_spans
            post "audio_transcripts/:job_id/exports", action: :create_audio_export
            get "audio_transcripts/:job_id/sentences/:sentence_id/revisions", action: :audio_transcript_revisions
            post "audio_transcripts/:job_id/sentences/:sentence_id/revisions", action: :create_audio_transcript_revision
            get "audio_exports/:token/download", action: :download_audio_export
            patch :move
            post :restore_preview
            post :restore
            delete :purge
          end
        end
      end

      namespace :organization_management do
        scope "organizations/:organization_id" do
          get "/", to: "organizations#show"
          patch "/", to: "organizations#update"
          get "members", to: "members#index"
          get "operation_logs", to: "logs#operations"
          get "drive_item_access_logs", to: "logs#file_accesses"
        end
      end

      namespace :system_admin do
        resources :organizations, only: [] do
          resources :memberships, only: :index, controller: :organization_memberships
          patch "memberships/:id", to: "organization_memberships#update"
        end
        resources :ai_audit_events, only: %i[index show], controller: "/api/v1/admin/ai_audit_events"
        get "organizations/:organization_id/upload_policy", to: "organization_upload_policies#show"
        patch "organizations/:organization_id/upload_policy", to: "organization_upload_policies#update"
        get "organizations/:organization_id/offline_policy", to: "organization_offline_policies#show"
        patch "organizations/:organization_id/offline_policy", to: "organization_offline_policies#update"
        get "organizations/:organization_id/ai_audio_settings", to: "ai_audio_organization_settings#show"
        patch "organizations/:organization_id/ai_audio_settings", to: "ai_audio_organization_settings#update"
        patch "ai_usage_policies/assignments", to: "ai_usage_policies#assign"
        resources :ai_usage_policies, only: %i[index create destroy] do
          post :default, on: :member, action: :make_default
        end
        patch "ai_usage_policies/:id", to: "ai_usage_policies#update"
        resources :organization_reservations, only: %i[index show create] do
          post :cancel, on: :member
          post :invites, on: :member, action: :reissue_invite
        end
        resources :organization_signup_links, only: %i[index show create] do
          post :revoke, on: :member
          get :organizations, on: :member
        end
        patch "organization_signup_links/:id", to: "organization_signup_links#update"
        get "ai_system_settings", to: "ai_system_settings#show"
        patch "ai_system_settings", to: "ai_system_settings#update"
        resources :system_events, only: %i[index show]
        get "upload_metrics/summary", to: "upload_metrics#summary"
        get "upload_metrics/timeseries", to: "upload_metrics#timeseries"
        resources :upload_metrics, only: %i[index show]
        resource :ai_provider_quota, only: :show, controller: :ai_provider_quota
        resource :ai_collection_board, only: :show, controller: :ai_collection_board
        post "ai_collection_board/jobs/:audio_job_id/cancel_quota_wait", to: "ai_collection_board#cancel_quota_wait"
        resources :ai_processing_jobs, only: %i[index show] do
          get :transcripts, on: :member
        end
        # ID は呼び出しの種類と番号（t54、p120.0 など）なので、「.」を拡張子の区切りとして扱わない。
        resources :ai_requests, only: %i[index show], constraints: { id: /[^\/]+/ }, format: false do
          get "content/:part", on: :member, action: :content, as: :content
        end
      end

      post "auth/create", to: "email_authentications#create"
      post "auth/invitations/check", to: "email_authentications#check_invite"
      post "auth/login", to: "email_authentications#login"
      post "auth/verify", to: "email_authentications#verify"
      post "auth/registration/verify", to: "email_authentications#verify_registration"
      post "auth/login/verify", to: "email_authentications#verify_login"
      get "auth/discord", to: "discord_authentications#show"
      post "auth/discord", to: "discord_authentications#create"
      post "auth/discord/callback", to: "discord_authentications#callback"
      delete "logout", to: "sessions#destroy"
      get "organization_invitations/:token",
          to: "organization_invitations#show",
          as: :organization_invitation
      post "organization_invitations/:token/accept",
           to: "organization_invitations#accept",
           as: :accept_organization_invitation

      resources :drive_items do
        collection do
          get :search
          get :check_name
          get :trash
          post :bulk_move
          post :bulk_delete
          delete :bulk_purge
          post :bulk_restore_preview
          post :bulk_restore
          post :bulk_download
        end

        member do
          get :preview
          get :thumbnail
          get :playback
          get :download
          get :stream
          patch :move
          post :restore_preview
          post :restore
          delete :purge
        end
      end

      resources :organizations, only: [] do
        resources :drive_items, controller: :drive_items do
          collection do
            get :search
            get :check_name
            get :trash
            post :bulk_move
            post :bulk_delete
            delete :bulk_purge
            post :bulk_restore_preview
            post :bulk_restore
            post :bulk_download
          end

          member do
            get :preview
            get :thumbnail
            get :playback
            get :download
            get :stream
            get :ai_analysis
            get :audio_split_relations
            get :audio_transcripts
            get "audio_transcripts/:job_id/spans", action: :audio_transcript_spans
            post "audio_transcripts/:job_id/exports", action: :create_audio_export
            get "audio_transcripts/:job_id/sentences/:sentence_id/revisions", action: :audio_transcript_revisions
            post "audio_transcripts/:job_id/sentences/:sentence_id/revisions", action: :create_audio_transcript_revision
            get "audio_exports/:token/download", action: :download_audio_export
            patch :move
            post :restore_preview
            post :restore
            delete :purge
          end
        end
      end
    end
  end
end
