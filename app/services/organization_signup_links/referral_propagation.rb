module OrganizationSignupLinks
  # 紹介の経路に共通する識別子から、紹介リンクがどう伝わり、どこで分かれたかを調べる。
  #
  # 分かるのは「どのコピーのリンクから登録したか」まで。同じリンクは何人でも開け、経路も書き換えられるので、
  # 誰がコピーしたか、誰が誰を紹介したかは断定できない。
  class ReferralPropagation
    # 多数の人に広まったリンクでも、読み込む登録者と応答が膨らまないようにする。全体の人数は別に数える。
    MAXIMUM_REGISTRATIONS = 5
    LAST_ID = "organization_reservations.referral_route -> -1 ->> 'id'"

    # @param link [OrganizationSignupLink] 別の招待リンクが同じ識別子を名乗っていても、混ぜない
    # @param routes [Array<Array<Hash>>] 調べる経路
    def initialize(link, routes)
      @reservations = link.organization_reservations
      @ids = routes.flatten.pluck("id").uniq
    end

    # そのコピーのリンクから直接登録した記録。古い順に MAXIMUM_REGISTRATIONS 件まで。
    def registrations(id)
      @registrations ||= OrganizationReservation.from(ranked, :organization_reservations).where(copy_rank: ..MAXIMUM_REGISTRATIONS)
        .includes(registrant_user: :discord_account).order(:id).group_by { |reservation| reservation.referral_route.last["id"] }
      @registrations.fetch(id, [])
    end

    def registration_count(id)
      @registration_counts ||= @reservations.where("#{LAST_ID} IN (?)", @ids).group(Arel.sql(LAST_ID)).count
      @registration_counts.fetch(id, 0)
    end

    # そこからさらにコピーされたリンクも含めて、そのコピーを経由した登録の数。
    def descendant_count(id)
      @descendant_counts ||= @reservations.joins("CROSS JOIN LATERAL jsonb_array_elements(organization_reservations.referral_route) AS copies(element)")
        .where("copies.element ->> 'id' IN (?)", @ids).group(Arel.sql("copies.element ->> 'id'")).count
      @descendant_counts.fetch(id, 0)
    end

    private

    def ranked
      @reservations.where("#{LAST_ID} IN (?)", @ids)
        .select("organization_reservations.*", Arel.sql("ROW_NUMBER() OVER (PARTITION BY #{LAST_ID} ORDER BY organization_reservations.id) AS copy_rank"))
    end
  end
end
