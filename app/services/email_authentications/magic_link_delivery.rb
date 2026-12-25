module EmailAuthentications
  class MagicLinkDelivery
    def self.call(email:, organization:, organizations:, authentication:, organization_name: nil, creates_organization: false)
      new(email:, organization:, organizations:, authentication:, organization_name:, creates_organization:).call
    end

    def initialize(email:, organization:, organizations:, authentication:, organization_name: nil, creates_organization: false)
      @email = email
      @organization = organization
      @organizations = organizations
      @authentication = authentication
      @organization_name = organization_name || organization&.name
      @creates_organization = creates_organization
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
          creates_organization: creates_organization,
          authentication: authentication
        ).registration_link.deliver_later
      else
        raise ArgumentError, "Unknown email authentication purpose: #{authentication.purpose.inspect}"
      end
    end

    private

    attr_reader :email, :organization, :organizations, :authentication, :organization_name, :creates_organization
  end
end
