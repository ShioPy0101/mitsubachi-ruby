socket = ENV.fetch("MITSUBACHI_AI_INTERNAL_SOCKET")
raise ArgumentError, "MITSUBACHI_AI_INTERNAL_SOCKET must be an absolute socket path" unless socket.match?(%r{\A/[a-zA-Z0-9_./-]+\.sock\z})

bind "unix://#{socket}?mode=0660"
threads 1, 2
