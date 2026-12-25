module EmailAuthentications
  class MagicLinkDelivery
    def self.call(email:, organization:, organizations:, authentication:, organization_name: nil)
      new(email:, organization:, organizations:, authentication:, organization_name:).call
    end

    def initialize(email:, organization:, organizations:, authentication:, organization_name: nil)
      @email = email
      @organization = organization
      @organizations = organizations
      @authentication = authentication
      @organization_name = organization_name || organization&.name
    end

    def call
      case authentication.purpose
      when "login"
        EmailAuthenticationMailer.with(
          email: email,
          organizations: organizations,
          authentication: authentication
        ).login_link.deliver_later
      when "registration"
        EmailAuthenticationMailer.with(
          email: email,
          organization_name: organization_name,
          authentication: authentication
        ).registration_link.deliver_later
      else
        raise ArgumentError, "Unknown email authentication purpose: #{authentication.purpose.inspect}"
      end
    end

    private

    attr_reader :email, :organization, :organizations, :authentication, :organization_name
  end
end
