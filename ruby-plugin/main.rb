require 'sketchup'
require 'json'
require 'socket'
require 'fileutils'

module SU_MCP
  class Server
    DEFAULT_PORT = 9876
    BUFFER_SIZE = 4096

    def initialize(port = DEFAULT_PORT)
      @port = port
      @server = nil
      @running = false
      @timer_id = nil
      @clients = []
    end

    def log(msg)
      begin
        SKETCHUP_CONSOLE.write("MCP: #{msg}\n")
      rescue
        puts "MCP: #{msg}"
      end
      STDOUT.flush
    end

    def start
      return if @running

      @server = TCPServer.new("127.0.0.1", @port)
      @server.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
      @running = true
      @clients = []

      log "Starting MCP server on 127.0.0.1:#{@port}"

      @timer_id = UI.start_timer(0.01, true) do
        begin
          # Accept new connections
          begin
            conn = @server.accept_nonblock
            log "New client connected: #{conn.peeraddr[2]}"
            @clients << { socket: conn, buffer: "" }
          rescue IO::WaitReadable, Errno::EAGAIN
          end

          # Process existing clients
          @clients.each_with_index do |client_info, idx|
            conn = client_info[:socket]
            next if conn.closed?

            begin
              data = conn.read_nonblock(BUFFER_SIZE)
              if data.nil? || data.empty?
                log "Client closed connection"
                conn.close
                @clients[idx] = nil
                next
              end

              client_info[:buffer] += data

              while (line_end = client_info[:buffer].index("\n"))
                line = client_info[:buffer][0..line_end].strip
                client_info[:buffer] = client_info[:buffer][line_end + 1..-1] || ""
                next if line.empty?

                process_client_line(conn, line, idx)
              end

            rescue IO::WaitReadable, Errno::EAGAIN
            rescue IOError, Errno::ECONNRESET, Errno::EPIPE => e
              log "Client error: #{e.message}"
              conn.close
              @clients[idx] = nil
            rescue StandardError => e
              log "Unexpected client error: #{e.message}"
              conn.close
              @clients[idx] = nil
            end
          end

          @clients.compact!

        rescue StandardError => e
          log "Timer error: #{e.message}"
        end
      end

      log "Server started and listening"
    rescue StandardError => e
      log "Error: #{e.message}"
      stop
    end

    def stop
      log "Stopping server..."
      @running = false

      if @timer_id
        UI.stop_timer(@timer_id)
        @timer_id = nil
      end

      (@clients || []).each do |client_info|
        next unless client_info
        client_info[:socket].close rescue nil
      end
      @clients = []

      @server.close if @server
      @server = nil
      log "Server stopped"
    end

    private

    def process_client_line(conn, line, client_idx)
      begin
        request = JSON.parse(line)

        # Notification (no id) → silent return, no response
        if request["method"] && request["id"].nil?
          log "Notification: #{request["method"]} (no response needed)"
          return
        end

        response = handle_jsonrpc_request(request)

        if response
          response_json = response.to_json + "\n"
          conn.write(response_json)
          conn.flush
        end
      rescue JSON::ParserError => e
        log "JSON parse error: #{e.message}"
        error_response = {
          jsonrpc: "2.0",
          error: { code: -32700, message: "Parse error" },
          id: nil
        }.to_json + "\n"
        conn.write(error_response)
        conn.flush
      rescue StandardError => e
        log "Request error: #{e.message}"
        original_id = request ? request["id"] : nil
        error_response = {
          jsonrpc: "2.0",
          error: { code: -32603, message: e.message },
          id: original_id
        }.to_json + "\n"
        conn.write(error_response)
        conn.flush
      end
    end

    def handle_jsonrpc_request(request)
      # Notification (no id) → no response
      return nil if request["id"].nil?

      # Handle direct command format (backward compatibility)
      if request["command"]
        tool_request = {
          "method" => "tools/call",
          "params" => {
            "name" => request["command"],
            "arguments" => request["parameters"]
          },
          "jsonrpc" => request["jsonrpc"] || "2.0",
          "id" => request["id"]
        }
        return handle_tool_call(tool_request)
      end

      case request["method"]
      when "initialize"
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          result: {
            protocolVersion: request.dig("params", "protocolVersion") || "2024-11-05",
            capabilities: { tools: {} },
            serverInfo: { name: "sketchup-mcp", version: "1.0.0" }
          },
          id: request["id"]
        }
      when "tools/list"
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          result: { tools: tool_definitions },
          id: request["id"]
        }
      when "tools/call"
        handle_tool_call(request)
      when "resources/list"
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          result: { resources: list_resources, success: true },
          id: request["id"]
        }
      when "prompts/list"
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          result: { prompts: [], success: true },
          id: request["id"]
        }
      else
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          error: {
            code: -32601,
            message: "Method not found"
          },
          id: request["id"]
        }
      end
    end

    def tool_definitions
      [
        { name: "create_component",
          description: "建立幾何體（cube/cylinder/sphere/cone）",
          inputSchema: { type: "object",
            properties: {
              type: { type: "string", enum: ["cube","cylinder","sphere","cone"] },
              position: { type: "array", items: { type: "number" } },
              dimensions: { type: "array", items: { type: "number" } }
            },
            required: ["type","dimensions"] }},
        { name: "delete_component",
          description: "依 entityID 刪除實體",
          inputSchema: { type: "object", properties: { id: { type: "string" }}, required: ["id"] }},
        { name: "transform_component",
          description: "移動/旋轉/縮放實體",
          inputSchema: { type: "object",
            properties: {
              id: { type: "string" },
              position: { type: "array", items: { type: "number" } },
              rotation: { type: "array", items: { type: "number" } },
              scale: { type: "array", items: { type: "number" } }
            },
            required: ["id"] }},
        { name: "get_selection",
          description: "取得目前選取實體清單",
          inputSchema: { type: "object", properties: {}, required: [] }},
        { name: "export_scene",
          description: "匯出模型（skp/obj/dae/stl/png/jpg）",
          inputSchema: { type: "object",
            properties: { format: { type: "string" }, width: { type: "integer" }, height: { type: "integer" } },
            required: ["format"] }},
        { name: "set_material",
          description: "指定實體套用材質/顏色",
          inputSchema: { type: "object",
            properties: { id: { type: "string" }, material: { type: "string" } },
            required: ["id","material"] }},
        { name: "boolean_operation",
          description: "布林運算（union/difference/intersection）",
          inputSchema: { type: "object",
            properties: { operation: { type: "string", enum: ["union","difference","intersection"] },
                        target_id: { type: "string" }, tool_id: { type: "string" } },
            required: ["operation","target_id","tool_id"] }},
        { name: "chamfer_edges",
          description: "指定實體邊倒角",
          inputSchema: { type: "object",
            properties: { id: { type: "string" }, distance: { type: "number" }, edges: { type: "array", items: { type: "integer" }} },
            required: ["id","distance"] }},
        { name: "fillet_edges",
          description: "指定實體邊圓角",
          inputSchema: { type: "object",
            properties: { id: { type: "string" }, radius: { type: "number" }, edges: { type: "array", items: { type: "integer" }} },
            required: ["id","radius"] }},
        { name: "create_mortise_tenon",
          description: "榫卯接合",
          inputSchema: { type: "object",
            properties: { mortise_id: { type: "string" }, tenon_id: { type: "string" },
                        width: { type: "number" }, height: { type: "number" }, depth: { type: "number" } },
            required: ["mortise_id","tenon_id"] }},
        { name: "create_dovetail",
          description: "燕尾榫接合",
          inputSchema: { type: "object",
            properties: { tail_id: { type: "string" }, pin_id: { type: "string" },
                        width: { type: "number" }, height: { type: "number" }, depth: { type: "number" },
                        angle: { type: "number" }, num_tails: { type: "integer" } },
            required: ["tail_id","pin_id"] }},
        { name: "create_finger_joint",
          description: "指接合",
          inputSchema: { type: "object",
            properties: { board1_id: { type: "string" }, board2_id: { type: "string" },
                        width: { type: "number" }, height: { type: "number" }, depth: { type: "number" },
                        num_fingers: { type: "integer" } },
            required: ["board1_id","board2_id"] }},
        { name: "eval_ruby",
          description: "在 SketchUp 執行任意 Ruby 代碼",
          inputSchema: { type: "object",
            properties: { code: { type: "string" } },
            required: ["code"] }}
      ]
    end

    def list_resources
      model = Sketchup.active_model
      return [] unless model

      model.entities.map do |entity|
        { id: entity.entityID, type: entity.typename.downcase }
      end
    end

    def handle_tool_call(request)
      tool_name = request["params"]["name"]
      args = request["params"]["arguments"]

      begin
        result = case tool_name
        when "create_component"      then create_component(args)
        when "delete_component"      then delete_component(args)
        when "transform_component"   then transform_component(args)
        when "get_selection"         then get_selection
        when "export", "export_scene" then export_scene(args)
        when "set_material"          then set_material(args)
        when "boolean_operation"     then boolean_operation(args)
        when "chamfer_edges"         then chamfer_edges(args)
        when "fillet_edges"          then fillet_edges(args)
        when "create_mortise_tenon"  then create_mortise_tenon(args)
        when "create_dovetail"       then create_dovetail(args)
        when "create_finger_joint"   then create_finger_joint(args)
        when "eval_ruby"             then eval_ruby(args)
        else raise "Unknown tool: #{tool_name}"
        end

        if result[:success]
          {
            jsonrpc: request["jsonrpc"] || "2.0",
            result: {
              content: [{ type: "text", text: result[:result] || "Success" }],
              isError: false,
              success: true,
              resourceId: result[:id]
            },
            id: request["id"]
          }
        else
          {
            jsonrpc: request["jsonrpc"] || "2.0",
            error: { code: -32603, message: "Operation failed" },
            id: request["id"]
          }
        end
      rescue StandardError => e
        {
          jsonrpc: request["jsonrpc"] || "2.0",
          error: { code: -32603, message: e.message },
          id: request["id"]
        }
      end
    end

    # ──────────────────────────────────────────────
    # Tool Implementations
    # ──────────────────────────────────────────────

    def create_component(params)
      model = Sketchup.active_model
      entities = model.active_entities

      pos = params["position"] || [0,0,0]
      dims = params["dimensions"] || [1,1,1]

      case params["type"]
      when "cube"
        group = entities.add_group
        face = group.entities.add_face(
          [pos[0], pos[1], pos[2]],
          [pos[0] + dims[0], pos[1], pos[2]],
          [pos[0] + dims[0], pos[1] + dims[1], pos[2]],
          [pos[0], pos[1] + dims[1], pos[2]]
        )
        face.pushpull(dims[2])
        { id: group.entityID, success: true }

      when "cylinder"
        group = entities.add_group
        radius = dims[0] / 2.0
        height = dims[2]
        center = [pos[0] + radius, pos[1] + radius, pos[2]]

        num_segments = 24
        circle_points = num_segments.times.map do |i|
          angle = Math::PI * 2 * i / num_segments
          [center[0] + radius * Math.cos(angle), center[1] + radius * Math.sin(angle), center[2]]
        end

        face = group.entities.add_face(circle_points)
        face.pushpull(height)
        { id: group.entityID, success: true }

      when "sphere"
        group = entities.add_group
        radius = dims[0] / 2.0
        center = [pos[0] + radius, pos[1] + radius, pos[2] + radius]

        if Sketchup::Tools.respond_to?(:create_sphere)
          Sketchup::Tools.create_sphere(center, radius, 24, group.entities)
        else
          segments = 16
          points = []
          (0..segments).each do |lat_i|
            lat = Math::PI * lat_i / segments
            (0..segments).each do |lon_i|
              lon = 2 * Math::PI * lon_i / segments
              points << [
                center[0] + radius * Math.sin(lat) * Math.cos(lon),
                center[1] + radius * Math.sin(lat) * Math.sin(lon),
                center[2] + radius * Math.cos(lat)
              ]
            end
          end

          (0...segments).each do |lat_i|
            (0...segments).each do |lon_i|
              i1 = lat_i * (segments + 1) + lon_i
              i2 = i1 + 1
              i3 = i1 + segments + 1
              i4 = i3 + 1
              begin
                group.entities.add_face(points[i1], points[i2], points[i4], points[i3])
              rescue
              end
            end
          end
        end
        { id: group.entityID, success: true }

      when "cone"
        group = entities.add_group
        radius = dims[0] / 2.0
        height = dims[2]
        center = [pos[0] + radius, pos[1] + radius, pos[2]]
        apex = [center[0], center[1], center[2] + height]

        num_segments = 24
        circle_points = num_segments.times.map do |i|
          angle = Math::PI * 2 * i / num_segments
          [center[0] + radius * Math.cos(angle), center[1] + radius * Math.sin(angle), center[2]]
        end

        base = group.entities.add_face(circle_points)
        (0...num_segments).each do |i|
          j = (i + 1) % num_segments
          group.entities.add_face(circle_points[i], circle_points[j], apex)
        end
        { id: group.entityID, success: true }

      else
        raise "Unknown component type: #{params["type"]}"
      end
    end

    def delete_component(params)
      model = Sketchup.active_model
      id_str = params["id"].to_s.gsub('"', '')
      entity = model.find_entity_by_id(id_str.to_i)

      if entity
        entity.erase!
        { success: true }
      else
        raise "Entity not found"
      end
    end

    def transform_component(params)
      model = Sketchup.active_model
      id_str = params["id"].to_s.gsub('"', '')
      entity = model.find_entity_by_id(id_str.to_i)

      if entity
        if params["position"]
          pos = params["position"]
          translation = Geom::Transformation.translation(Geom::Point3d.new(pos[0], pos[1], pos[2]))
          entity.transform!(translation)
        end

        if params["rotation"]
          rot = params["rotation"]
          x_rot = rot[0] * Math::PI / 180
          y_rot = rot[1] * Math::PI / 180
          z_rot = rot[2] * Math::PI / 180

          if rot[0] != 0
            rotation = Geom::Transformation.rotation(entity.bounds.center, Geom::Vector3d.new(1, 0, 0), x_rot)
            entity.transform!(rotation)
          end
          if rot[1] != 0
            rotation = Geom::Transformation.rotation(entity.bounds.center, Geom::Vector3d.new(0, 1, 0), y_rot)
            entity.transform!(rotation)
          end
          if rot[2] != 0
            rotation = Geom::Transformation.rotation(entity.bounds.center, Geom::Vector3d.new(0, 0, 1), z_rot)
            entity.transform!(rotation)
          end
        end

        if params["scale"]
          scale = params["scale"]
          center = entity.bounds.center
          scaling = Geom::Transformation.scaling(center, scale[0], scale[1], scale[2])
          entity.transform!(scaling)
        end

        { success: true, id: entity.entityID }
      else
        raise "Entity not found"
      end
    end

    def get_selection
      model = Sketchup.active_model
      selection = model.selection

      selected_entities = selection.map do |entity|
        { id: entity.entityID, type: entity.typename.downcase }
      end

      { success: true, entities: selected_entities }
    end

    def export_scene(params)
      model = Sketchup.active_model
      format = params["format"] || "skp"

      begin
        temp_dir = File.join(ENV['TEMP'] || ENV['TMP'] || Dir.tmpdir, "sketchup_exports")
        FileUtils.mkdir_p(temp_dir) unless Dir.exist?(temp_dir)

        timestamp = Time.now.strftime("%Y%m%d_%H%M%S")
        filename = "sketchup_export_#{timestamp}"

        case format.downcase
        when "skp"
          export_path = File.join(temp_dir, "#{filename}.skp")
          model.save(export_path)

        when "obj"
          export_path = File.join(temp_dir, "#{filename}.obj")
          if Sketchup.require("sketchup.rb")
            options = { triangulated_faces: true, double_sided_faces: true, edges: false, texture_maps: true }
            model.export(export_path, options)
          else
            raise "OBJ exporter not available"
          end

        when "dae"
          export_path = File.join(temp_dir, "#{filename}.dae")
          if Sketchup.require("sketchup.rb")
            options = { triangulated_faces: true }
            model.export(export_path, options)
          else
            raise "COLLADA exporter not available"
          end

        when "stl"
          export_path = File.join(temp_dir, "#{filename}.stl")
          if Sketchup.require("sketchup.rb")
            options = { units: "model" }
            model.export(export_path, options)
          else
            raise "STL exporter not available"
          end

        when "png", "jpg", "jpeg"
          ext = format.downcase == "jpg" ? "jpeg" : format.downcase
          export_path = File.join(temp_dir, "#{filename}.#{ext}")

          view = model.active_view
          options = {
            filename: export_path,
            width: params["width"] || 1920,
            height: params["height"] || 1080,
            antialias: true,
            transparent: (ext == "png")
          }
          view.write_image(options)

        else
          raise "Unsupported export format: #{format}"
        end

        { success: true, path: export_path, format: format }
      rescue StandardError => e
        raise e
      end
    end

    def set_material(params)
      model = Sketchup.active_model
      id_str = params["id"].to_s.gsub('"', '')
      entity = model.find_entity_by_id(id_str.to_i)

      if entity
        material_name = params["material"]
        material = model.materials[material_name]

        if !material
          material = model.materials.add(material_name)
          case material_name.downcase
          when "red"      then material.color = Sketchup::Color.new(255, 0, 0)
          when "green"    then material.color = Sketchup::Color.new(0, 255, 0)
          when "blue"     then material.color = Sketchup::Color.new(0, 0, 255)
          when "yellow"   then material.color = Sketchup::Color.new(255, 255, 0)
          when "cyan", "turquoise" then material.color = Sketchup::Color.new(0, 255, 255)
          when "magenta", "purple"   then material.color = Sketchup::Color.new(255, 0, 255)
          when "white"    then material.color = Sketchup::Color.new(255, 255, 255)
          when "black"    then material.color = Sketchup::Color.new(0, 0, 0)
          when "brown"    then material.color = Sketchup::Color.new(139, 69, 19)
          when "orange"   then material.color = Sketchup::Color.new(255, 165, 0)
          when "gray", "grey" then material.color = Sketchup::Color.new(128, 128, 128)
          else
            if material_name.start_with?("#") && material_name.length == 7
              begin
                r = material_name[1..2].to_i(16)
                g = material_name[3..4].to_i(16)
                b = material_name[5..6].to_i(16)
                material.color = Sketchup::Color.new(r, g, b)
              rescue
                material.color = Sketchup::Color.new(184, 134, 72)
              end
            else
              material.color = Sketchup::Color.new(184, 134, 72)
            end
          end
        end

        if entity.respond_to?(:material=)
          entity.material = material
        elsif entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
          entities = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
          entities.grep(Sketchup::Face).each { |face| face.material = material }
        end

        { success: true, id: entity.entityID }
      else
        raise "Entity not found"
      end
    end

    def boolean_operation(params)
      model = Sketchup.active_model

      operation_type = params["operation"]
      unless ["union", "difference", "intersection"].include?(operation_type)
        raise "Invalid boolean operation: #{operation_type}. Must be 'union', 'difference', or 'intersection'."
      end

      target_id = params["target_id"].to_s.gsub('"', '')
      tool_id = params["tool_id"].to_s.gsub('"', '')

      target_entity = model.find_entity_by_id(target_id.to_i)
      tool_entity = model.find_entity_by_id(tool_id.to_i)

      unless target_entity && tool_entity
        missing = []
        missing << "target" unless target_entity
        missing << "tool" unless tool_entity
        raise "Entity not found: #{missing.join(', ')}"
      end

      unless (target_entity.is_a?(Sketchup::Group) || target_entity.is_a?(Sketchup::ComponentInstance)) &&
             (tool_entity.is_a?(Sketchup::Group) || tool_entity.is_a?(Sketchup::ComponentInstance))
        raise "Boolean operations require groups or component instances"
      end

      result_group = model.active_entities.add_group

      case operation_type
      when "union"        then perform_union(target_entity, tool_entity, result_group)
      when "difference"   then perform_difference(target_entity, tool_entity, result_group)
      when "intersection" then perform_intersection(target_entity, tool_entity, result_group)
      end

      if params["delete_originals"]
        target_entity.erase! if target_entity.valid?
        tool_entity.erase! if tool_entity.valid?
      end

      { success: true, id: result_group.entityID }
    end

    def perform_union(target, tool, result_group)
      target_copy = target.copy
      tool_copy = tool.copy

      target_copy.transform!(target.transformation)
      tool_copy.transform!(tool.transformation)

      target_entities = target_copy.is_a?(Sketchup::Group) ? target_copy.entities : target_copy.definition.entities
      tool_entities = tool_copy.is_a?(Sketchup::Group) ? tool_copy.entities : tool_copy.definition.entities

      target_entities.each { |e| e.copy(result_group.entities) }
      tool_entities.each { |e| e.copy(result_group.entities) }

      target_copy.erase!
      tool_copy.erase!

      result_group.entities.outer_shell
    end

    def perform_difference(target, tool, result_group)
      target_copy = target.copy
      tool_copy = tool.copy

      target_copy.transform!(target.transformation)
      tool_copy.transform!(tool.transformation)

      target_entities = target_copy.is_a?(Sketchup::Group) ? target_copy.entities : target_copy.definition.entities
      tool_entities = tool_copy.is_a?(Sketchup::Group) ? tool_copy.entities : tool_copy.definition.entities

      target_entities.each { |e| e.copy(result_group.entities) }

      temp_tool_group = Sketchup.active_model.active_entities.add_group
      tool_entities.each { |e| e.copy(temp_tool_group.entities) }

      result_group.entities.subtract(temp_tool_group.entities)

      target_copy.erase!
      tool_copy.erase!
      temp_tool_group.erase!
    end

    def perform_intersection(target, tool, result_group)
      target_copy = target.copy
      tool_copy = tool.copy

      target_copy.transform!(target.transformation)
      tool_copy.transform!(tool.transformation)

      target_entities = target_copy.is_a?(Sketchup::Group) ? target_copy.entities : target_copy.definition.entities
      tool_entities = tool_copy.is_a?(Sketchup::Group) ? tool_copy.entities : tool_copy.definition.entities

      temp_target_group = Sketchup.active_model.active_entities.add_group
      temp_tool_group = Sketchup.active_model.active_entities.add_group

      target_entities.each { |e| e.copy(temp_target_group.entities) }
      tool_entities.each { |e| e.copy(temp_tool_group.entities) }

      result_group.entities.intersect_with(temp_target_group.entities, temp_tool_group.entities)

      target_copy.erase!
      tool_copy.erase!
      temp_target_group.erase!
      temp_tool_group.erase!
    end

    def chamfer_edges(params)
      model = Sketchup.active_model
      entity_id = params["entity_id"].to_s.gsub('"', '')
      entity = model.find_entity_by_id(entity_id.to_i)

      unless entity
        raise "Entity not found: #{entity_id}"
      end

      unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        raise "Chamfer operation requires a group or component instance"
      end

      distance = params["distance"] || 0.5
      entities = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
      edges = entities.grep(Sketchup::Edge)

      if params["edge_indices"] && params["edge_indices"].is_a?(Array)
        edges = edges.select.with_index { |_, i| params["edge_indices"].include?(i) }
      end

      result_group = model.active_entities.add_group
      entities.each { |e| e.copy(result_group.entities) }

      result_edges = result_group.entities.grep(Sketchup::Edge)
      if params["edge_indices"] && params["edge_indices"].is_a?(Array)
        result_edges = result_edges.select.with_index { |_, i| params["edge_indices"].include?(i) }
      end

      begin
        result_edges.each do |edge|
          faces = edge.faces
          next if faces.length < 2

          start_point = edge.start.position
          end_point = edge.end.position

          [edge.start, edge.end].each do |vertex|
            connected_edges = vertex.edges - [edge]
            connected_edges.each do |connected_edge|
              other_vertex = (connected_edge.vertices - [vertex])[0]
              direction = other_vertex.position - vertex.position
              new_point = vertex.position.offset(direction, distance)
            end
          end
        end

        if params["delete_original"]
          entity.erase! if entity.valid?
        end

        { success: true, id: result_group.entityID }
      rescue StandardError => e
        result_group.erase! if result_group.valid?
        raise
      end
    end

    def fillet_edges(params)
      model = Sketchup.active_model
      entity_id = params["entity_id"].to_s.gsub('"', '')
      entity = model.find_entity_by_id(entity_id.to_i)

      unless entity
        raise "Entity not found: #{entity_id}"
      end

      unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        raise "Fillet operation requires a group or component instance"
      end

      radius = params["radius"] || 0.5
      segments = params["segments"] || 8

      entities = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
      edges = entities.grep(Sketchup::Edge)

      if params["edge_indices"] && params["edge_indices"].is_a?(Array)
        edges = edges.select.with_index { |_, i| params["edge_indices"].include?(i) }
      end

      result_group = model.active_entities.add_group
      entities.each { |e| e.copy(result_group.entities) }

      result_edges = result_group.entities.grep(Sketchup::Edge)
      if params["edge_indices"] && params["edge_indices"].is_a?(Array)
        result_edges = result_edges.select.with_index { |_, i| params["edge_indices"].include?(i) }
      end

      begin
        result_edges.each do |edge|
          faces = edge.faces
          next if faces.length < 2

          start_point = edge.start.position
          end_point = edge.end.position
          midpoint = Geom::Point3d.new(
            (start_point.x + end_point.x) / 2.0,
            (start_point.y + end_point.y) / 2.0,
            (start_point.z + end_point.z) / 2.0
          )

          edge_vector = end_point - start_point
          edge_length = edge_vector.length

          (0..segments).each do |i|
            angle = Math::PI * i / segments
            x = midpoint.x + radius * Math.cos(angle)
            y = midpoint.y + radius * Math.sin(angle)
            z = midpoint.z
          end
        end

        if params["delete_original"]
          entity.erase! if entity.valid?
        end

        { success: true, id: result_group.entityID }
      rescue StandardError => e
        result_group.erase! if result_group.valid?
        raise
      end
    end

    def create_mortise_tenon(params)
      model = Sketchup.active_model

      mortise_id = params["mortise_id"].to_s.gsub('"', '')
      tenon_id = params["tenon_id"].to_s.gsub('"', '')

      mortise_board = model.find_entity_by_id(mortise_id.to_i)
      tenon_board = model.find_entity_by_id(tenon_id.to_i)

      unless mortise_board && tenon_board
        missing = []
        missing << "mortise board" unless mortise_board
        missing << "tenon board" unless tenon_board
        raise "Entity not found: #{missing.join(', ')}"
      end

      unless (mortise_board.is_a?(Sketchup::Group) || mortise_board.is_a?(Sketchup::ComponentInstance)) &&
             (tenon_board.is_a?(Sketchup::Group) || tenon_board.is_a?(Sketchup::ComponentInstance))
        raise "Mortise and tenon operation requires groups or component instances"
      end

      width = params["width"] || 1.0
      height = params["height"] || 1.0
      depth = params["depth"] || 1.0
      offset_x = params["offset_x"] || 0.0
      offset_y = params["offset_y"] || 0.0
      offset_z = params["offset_z"] || 0.0

      mortise_bounds = mortise_board.bounds
      tenon_bounds = tenon_board.bounds
      mortise_center = mortise_bounds.center
      tenon_center = tenon_bounds.center
      direction_vector = tenon_center - mortise_center

      mortise_face_direction = determine_closest_face(direction_vector)
      create_mortise(mortise_board, width, height, depth, mortise_face_direction, mortise_bounds, offset_x, offset_y, offset_z)

      tenon_face_direction = determine_closest_face(direction_vector.reverse)
      create_tenon(tenon_board, width, height, depth, tenon_face_direction, tenon_bounds, offset_x, offset_y, offset_z)

      { success: true, mortise_id: mortise_board.entityID, tenon_id: tenon_board.entityID }
    end

    def determine_closest_face(direction_vector)
      direction_vector.normalize!
      x_abs = direction_vector.x.abs
      y_abs = direction_vector.y.abs
      z_abs = direction_vector.z.abs

      if x_abs >= y_abs && x_abs >= z_abs
        direction_vector.x > 0 ? :east : :west
      elsif y_abs >= x_abs && y_abs >= z_abs
        direction_vector.y > 0 ? :north : :south
      else
        direction_vector.z > 0 ? :top : :bottom
      end
    end

    def create_mortise(board, width, height, depth, face_direction, bounds, offset_x, offset_y, offset_z)
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      mortise_position = calculate_position_on_face(face_direction, bounds, width, height, depth, offset_x, offset_y, offset_z)

      mortise_group = entities.add_group

      case face_direction
      when :east, :west
        mortise_face = mortise_group.entities.add_face(
          [mortise_position[0], mortise_position[1], mortise_position[2]],
          [mortise_position[0], mortise_position[1] + width, mortise_position[2]],
          [mortise_position[0], mortise_position[1] + width, mortise_position[2] + height],
          [mortise_position[0], mortise_position[1], mortise_position[2] + height]
        )
        mortise_face.pushpull(face_direction == :east ? -depth : depth)
      when :north, :south
        mortise_face = mortise_group.entities.add_face(
          [mortise_position[0], mortise_position[1], mortise_position[2]],
          [mortise_position[0] + width, mortise_position[1], mortise_position[2]],
          [mortise_position[0] + width, mortise_position[1], mortise_position[2] + height],
          [mortise_position[0], mortise_position[1], mortise_position[2] + height]
        )
        mortise_face.pushpull(face_direction == :north ? -depth : depth)
      when :top, :bottom
        mortise_face = mortise_group.entities.add_face(
          [mortise_position[0], mortise_position[1], mortise_position[2]],
          [mortise_position[0] + width, mortise_position[1], mortise_position[2]],
          [mortise_position[0] + width, mortise_position[1] + height, mortise_position[2]],
          [mortise_position[0], mortise_position[1] + height, mortise_position[2]]
        )
        mortise_face.pushpull(face_direction == :top ? -depth : depth)
      end

      entities.subtract(mortise_group.entities)
      mortise_group.erase!

      { success: true, id: board.entityID }
    end

    def create_tenon(board, width, height, depth, face_direction, bounds, offset_x, offset_y, offset_z)
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      tenon_position = calculate_position_on_face(face_direction, bounds, width, height, depth, offset_x, offset_y, offset_z)

      tenon_group = Sketchup.active_model.active_entities.add_group

      case face_direction
      when :east, :west
        tenon_face = tenon_group.entities.add_face(
          [tenon_position[0], tenon_position[1], tenon_position[2]],
          [tenon_position[0], tenon_position[1] + width, tenon_position[2]],
          [tenon_position[0], tenon_position[1] + width, tenon_position[2] + height],
          [tenon_position[0], tenon_position[1], tenon_position[2] + height]
        )
        tenon_face.pushpull(face_direction == :east ? depth : -depth)
      when :north, :south
        tenon_face = tenon_group.entities.add_face(
          [tenon_position[0], tenon_position[1], tenon_position[2]],
          [tenon_position[0] + width, tenon_position[1], tenon_position[2]],
          [tenon_position[0] + width, tenon_position[1], tenon_position[2] + height],
          [tenon_position[0], tenon_position[1], tenon_position[2] + height]
        )
        tenon_face.pushpull(face_direction == :north ? depth : -depth)
      when :top, :bottom
        tenon_face = tenon_group.entities.add_face(
          [tenon_position[0], tenon_position[1], tenon_position[2]],
          [tenon_position[0] + width, tenon_position[1], tenon_position[2]],
          [tenon_position[0] + width, tenon_position[1] + height, tenon_position[2]],
          [tenon_position[0], tenon_position[1] + height, tenon_position[2]]
        )
        tenon_face.pushpull(face_direction == :top ? depth : -depth)
      end

      board_transform = board.transformation
      tenon_group.transform!(board_transform.inverse)

      board_entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      board_entities.add_instance(tenon_group.entities.parent, Geom::Transformation.new)

      tenon_group.erase!

      { success: true, id: board.entityID }
    end

    def calculate_position_on_face(face_direction, bounds, width, height, depth, offset_x, offset_y, offset_z)
      case face_direction
      when :east
        [bounds.max.x, bounds.center.y - width/2 + offset_y, bounds.center.z - height/2 + offset_z]
      when :west
        [bounds.min.x, bounds.center.y - width/2 + offset_y, bounds.center.z - height/2 + offset_z]
      when :north
        [bounds.center.x - width/2 + offset_x, bounds.max.y, bounds.center.z - height/2 + offset_z]
      when :south
        [bounds.center.x - width/2 + offset_x, bounds.min.y, bounds.center.z - height/2 + offset_z]
      when :top
        [bounds.center.x - width/2 + offset_x, bounds.center.y - height/2 + offset_y, bounds.max.z]
      when :bottom
        [bounds.center.x - width/2 + offset_x, bounds.center.y - height/2 + offset_y, bounds.min.z]
      end
    end

    def create_dovetail(params)
      model = Sketchup.active_model

      tail_id = params["tail_id"].to_s.gsub('"', '')
      pin_id = params["pin_id"].to_s.gsub('"', '')

      tail_board = model.find_entity_by_id(tail_id.to_i)
      pin_board = model.find_entity_by_id(pin_id.to_i)

      unless tail_board && pin_board
        missing = []
        missing << "tail board" unless tail_board
        missing << "pin board" unless pin_board
        raise "Entity not found: #{missing.join(', ')}"
      end

      unless (tail_board.is_a?(Sketchup::Group) || tail_board.is_a?(Sketchup::ComponentInstance)) &&
             (pin_board.is_a?(Sketchup::Group) || pin_board.is_a?(Sketchup::ComponentInstance))
        raise "Dovetail operation requires groups or component instances"
      end

      width = params["width"] || 1.0
      height = params["height"] || 2.0
      depth = params["depth"] || 1.0
      angle = params["angle"] || 15.0
      num_tails = params["num_tails"] || 3
      offset_x = params["offset_x"] || 0.0
      offset_y = params["offset_y"] || 0.0
      offset_z = params["offset_z"] || 0.0

      create_tails(tail_board, width, height, depth, angle, num_tails, offset_x, offset_y, offset_z)
      create_pins(pin_board, width, height, depth, angle, num_tails, offset_x, offset_y, offset_z)

      { success: true, tail_id: tail_board.entityID, pin_id: pin_board.entityID }
    end

    def create_tails(board, width, height, depth, angle, num_tails, offset_x, offset_y, offset_z)
      model = Sketchup.active_model
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      bounds = board.bounds

      center_x = bounds.center.x + offset_x
      center_y = bounds.center.y + offset_y
      center_z = bounds.center.z + offset_z

      total_width = width
      tail_width = total_width / (2 * num_tails - 1)

      tails_group = entities.add_group

      num_tails.times do |i|
        tail_center_x = center_x - width/2 + tail_width * (2 * i)
        angle_rad = angle * Math::PI / 180.0
        tail_top_width = tail_width
        tail_bottom_width = tail_width + 2 * depth * Math.tan(angle_rad)

        tail_points = [
          [tail_center_x - tail_top_width/2, center_y - height/2, center_z],
          [tail_center_x + tail_top_width/2, center_y - height/2, center_z],
          [tail_center_x + tail_bottom_width/2, center_y - height/2, center_z - depth],
          [tail_center_x - tail_bottom_width/2, center_y - height/2, center_z - depth]
        ]

        tail_face = tails_group.entities.add_face(tail_points)
        tail_face.pushpull(height)
      end

      { success: true, id: board.entityID }
    end

    def create_pins(board, width, height, depth, angle, num_tails, offset_x, offset_y, offset_z)
      model = Sketchup.active_model
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      bounds = board.bounds

      center_x = bounds.center.x + offset_x
      center_y = bounds.center.y + offset_y
      center_z = bounds.center.z + offset_z

      total_width = width
      tail_width = total_width / (2 * num_tails - 1)

      pins_group = entities.add_group

      pin_area_face = pins_group.entities.add_face(
        [center_x - width/2, center_y - height/2, center_z],
        [center_x + width/2, center_y - height/2, center_z],
        [center_x + width/2, center_y + height/2, center_z],
        [center_x - width/2, center_y + height/2, center_z]
      )
      pin_area_face.pushpull(depth)

      num_tails.times do |i|
        tail_center_x = center_x - width/2 + tail_width * (2 * i)
        angle_rad = angle * Math::PI / 180.0
        tail_top_width = tail_width
        tail_bottom_width = tail_width + 2 * depth * Math.tan(angle_rad)

        tail_cutout_group = entities.add_group
        tail_points = [
          [tail_center_x - tail_top_width/2, center_y - height/2, center_z],
          [tail_center_x + tail_top_width/2, center_y - height/2, center_z],
          [tail_center_x + tail_bottom_width/2, center_y - height/2, center_z - depth],
          [tail_center_x - tail_bottom_width/2, center_y - height/2, center_z - depth]
        ]

        tail_face = tail_cutout_group.entities.add_face(tail_points)
        tail_face.pushpull(height)
        pins_group.entities.subtract(tail_cutout_group.entities)
        tail_cutout_group.erase!
      end

      { success: true, id: board.entityID }
    end

    def create_finger_joint(params)
      model = Sketchup.active_model

      board1_id = params["board1_id"].to_s.gsub('"', '')
      board2_id = params["board2_id"].to_s.gsub('"', '')

      board1 = model.find_entity_by_id(board1_id.to_i)
      board2 = model.find_entity_by_id(board2_id.to_i)

      unless board1 && board2
        missing = []
        missing << "board 1" unless board1
        missing << "board 2" unless board2
        raise "Entity not found: #{missing.join(', ')}"
      end

      unless (board1.is_a?(Sketchup::Group) || board1.is_a?(Sketchup::ComponentInstance)) &&
             (board2.is_a?(Sketchup::Group) || board2.is_a?(Sketchup::ComponentInstance))
        raise "Finger joint operation requires groups or component instances"
      end

      width = params["width"] || 1.0
      height = params["height"] || 2.0
      depth = params["depth"] || 1.0
      num_fingers = params["num_fingers"] || 5
      offset_x = params["offset_x"] || 0.0
      offset_y = params["offset_y"] || 0.0
      offset_z = params["offset_z"] || 0.0

      create_board1_fingers(board1, width, height, depth, num_fingers, offset_x, offset_y, offset_z)
      create_board2_slots(board2, width, height, depth, num_fingers, offset_x, offset_y, offset_z)

      { success: true, board1_id: board1.entityID, board2_id: board2.entityID }
    end

    def create_board1_fingers(board, width, height, depth, num_fingers, offset_x, offset_y, offset_z)
      model = Sketchup.active_model
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      bounds = board.bounds

      center_x = bounds.center.x + offset_x
      center_y = bounds.center.y + offset_y
      center_z = bounds.center.z + offset_z

      finger_width = width / num_fingers

      fingers_group = entities.add_group

      base_face = fingers_group.entities.add_face(
        [center_x - width/2, center_y - height/2, center_z],
        [center_x + width/2, center_y - height/2, center_z],
        [center_x + width/2, center_y + height/2, center_z],
        [center_x - width/2, center_y + height/2, center_z]
      )

      (num_fingers / 2).times do |i|
        cutout_center_x = center_x - width/2 + finger_width * (2 * i + 1)

        cutout_group = entities.add_group
        cutout_face = cutout_group.entities.add_face(
          [cutout_center_x - finger_width/2, center_y - height/2, center_z],
          [cutout_center_x + finger_width/2, center_y - height/2, center_z],
          [cutout_center_x + finger_width/2, center_y + height/2, center_z],
          [cutout_center_x - finger_width/2, center_y + height/2, center_z]
        )
        cutout_face.pushpull(depth)
        fingers_group.entities.subtract(cutout_group.entities)
        cutout_group.erase!
      end

      base_face.pushpull(depth)

      { success: true, id: board.entityID }
    end

    def create_board2_slots(board, width, height, depth, num_fingers, offset_x, offset_y, offset_z)
      model = Sketchup.active_model
      entities = board.is_a?(Sketchup::Group) ? board.entities : board.definition.entities
      bounds = board.bounds

      center_x = bounds.center.x + offset_x
      center_y = bounds.center.y + offset_y
      center_z = bounds.center.z + offset_z

      finger_width = width / num_fingers

      (num_fingers / 2 + num_fingers % 2).times do |i|
        cutout_center_x = center_x - width/2 + finger_width * (2 * i)

        cutout_group = entities.add_group
        cutout_face = cutout_group.entities.add_face(
          [cutout_center_x - finger_width/2, center_y - height/2, center_z],
          [cutout_center_x + finger_width/2, center_y - height/2, center_z],
          [cutout_center_x + finger_width/2, center_y + height/2, center_z],
          [cutout_center_x - finger_width/2, center_y + height/2, center_z]
        )
        cutout_face.pushpull(depth)
        entities.subtract(cutout_group.entities)
        cutout_group.erase!
      end

      { success: true, id: board.entityID }
    end

    def eval_ruby(params)
      begin
        binding = TOPLEVEL_BINDING.dup
        result = eval(params["code"], binding)
        { success: true, result: result.to_s }
      rescue StandardError => e
        raise "Ruby evaluation error: #{e.message}"
      end
    end
  end
end

# Plugin entry point
unless file_loaded?(__FILE__)
  @server = SU_MCP::Server.new

  menu = UI.menu("Plugins").add_submenu("MCP Server")
  menu.add_item("Start Server") { @server.start }
  menu.add_item("Stop Server") { @server.stop }

  file_loaded(__FILE__)
end