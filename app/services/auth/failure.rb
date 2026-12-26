module Auth
  # 認証を断る理由。認証方式に関わらず、controller がそのまま応答にする。
  class Failure < StandardError
    attr_reader :message, :status, :code

    def initialize(message, status, code: :authentication_failed)
      @message = message
      @status = status
      @code = code
      super(message)
    end
  end
end
