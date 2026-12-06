require_relative "environment"

# Unix socket専用Pumaプロセスからのみ起動する。通常のRails公開ルーターには登録しない。
run lambda { |env|
  path = %r{\A/internal/ai/v1/organizations/([1-9][0-9]*)/feature_flags\z}.match(env.fetch("PATH_INFO"))
  headers = { "content-type" => "application/json", "cache-control" => "no-store" }
  return [ 404, headers, [ '{"error":"not_found"}' ] ] unless path && env["REQUEST_METHOD"] == "GET"

  Rails.application.executor.wrap do
    organization = Organization.find_by(id: path[1])
    return [ 404, headers, [ '{"error":"not_found"}' ] ] unless organization

    flags = FeatureFlags::Evaluator.new(organization: organization).snapshot
    [ 200, headers, [ JSON.generate(data: flags) ] ]
  end
}
