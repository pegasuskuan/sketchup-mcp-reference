require_relative 'main'

module SU_MCP
  # Entry point for SketchUp plugin loader
  def self.start_server(port = 9876)
    @server = SU_MCP::Server.new(port)
    @server.start
  end

  def self.stop_server
    @server&.stop
  end
end