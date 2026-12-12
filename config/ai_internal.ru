require_relative "environment"

# Unix socket専用Pumaプロセスからのみ起動する。通常のRails公開ルーターには登録しない。
use Rack::TempfileReaper
run AiMaterials::InternalApi.new
