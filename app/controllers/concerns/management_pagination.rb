module ManagementPagination
  private

  MAX_PER_PAGE = 100
  DEFAULT_PER_PAGE = 20

  def paginate(scope)
    page = positive_integer(params[:page], 1)
    per_page = [ positive_integer(params[:per_page], DEFAULT_PER_PAGE), MAX_PER_PAGE ].min
    total_count = scope.count
    total_pages = total_count.zero? ? 1 : (total_count.to_f / per_page).ceil

    [
      scope.offset((page - 1) * per_page).limit(per_page),
      {
        current_page: page,
        per_page: per_page,
        total_pages: total_pages,
        total_count: total_count
      }
    ]
  end

  def positive_integer(value, default)
    integer = value.to_i
    integer.positive? ? integer : default
  end

  def render_collection(scope, serializer)
    records, meta = paginate(scope)
    render json: { data: records.map { |record| serializer.call(record) }, meta: meta }
  end
end
