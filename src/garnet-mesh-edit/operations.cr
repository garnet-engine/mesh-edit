module Garnet::MeshEdit
  # One editing operation: an `op` name and its parameters, as in
  # `{"op": "extrude", "faces": [3, 4], "distance": 0.25}`.
  #
  # Operations are deterministic. Element parameters accept id arrays or
  # the string `"@selection"`, which `#resolve` replaces with explicit ids
  # so the recorded operation replays identically. `SPECS` lists every
  # operation and its parameters; `Operation.schema` turns it into JSON
  # Schema. Angles are in degrees.
  class Operation
    # Parameter kinds: `ids` (element id array or "@selection"), `id`,
    # `number`, `integer`, `boolean`, `vec3`, `color` (RGBA), `scale` (a
    # number or a vec3), `string`, or `enum:a|b|c`.
    SPECS = {
      "add_primitive" => {
        doc:      "Adds a primitive (box, plane, cylinder, cone, sphere, torus or stairs). Returns its faces.",
        required: ["type"],
        params:   {
          "type" => "enum:box|plane|cylinder|cone|sphere|torus|stairs", "size" => "scale", "segments" => "integer_list",
          "radius" => "number", "top_radius" => "number", "depth" => "number", "rings" => "integer", "caps" => "enum:ngon|fan|none",
          "major_radius" => "number", "minor_radius" => "number", "major_segments" => "integer", "minor_segments" => "integer",
          "steps" => "integer", "width" => "number", "step_height" => "number", "step_depth" => "number",
          "center" => "vec3", "material" => "integer",
        },
      },
      "select" => {
        doc:      "Changes the selection. action: set (default), add, remove, all, none, invert, grow, shrink, linked, loop, ring, face_loop, by_normal.",
        required: [] of String,
        params:   {
          "action" => "enum:set|add|remove|all|none|invert|grow|shrink|linked|loop|ring|face_loop|by_normal",
          "mode" => "enum:vertex|edge|face", "ids" => "ids", "edge" => "id", "normal" => "vec3", "tolerance" => "number",
          "delimit_seams" => "boolean", "query" => "object",
        },
      },
      "translate"               => {doc: "Moves elements by offset.", required: ["offset"], params: {"vertices" => "ids", "edges" => "ids", "faces" => "ids", "offset" => "vec3"}},
      "rotate"                  => {doc: "Rotates elements by angle degrees about axis through pivot (default: their centre).", required: ["axis", "angle"], params: {"vertices" => "ids", "edges" => "ids", "faces" => "ids", "axis" => "vec3", "angle" => "number", "pivot" => "vec3"}},
      "scale"                   => {doc: "Scales elements by factor about pivot (default: their centre).", required: ["factor"], params: {"vertices" => "ids", "edges" => "ids", "faces" => "ids", "factor" => "scale", "pivot" => "vec3"}},
      "extrude"                 => {doc: "Extrudes faces by distance (mode region or individual; optional direction). Returns the side faces.", required: ["faces", "distance"], params: {"faces" => "ids", "distance" => "number", "mode" => "enum:region|individual", "direction" => "vec3"}},
      "extrude_edges"           => {doc: "Extrudes boundary edges by offset. Returns the new faces.", required: ["edges", "offset"], params: {"edges" => "ids", "offset" => "vec3", "mode" => "enum:region|individual"}},
      "inset"                   => {doc: "Insets faces by thickness, lifting the inner faces by depth. Returns the rim faces.", required: ["faces", "thickness"], params: {"faces" => "ids", "thickness" => "number", "depth" => "number", "mode" => "enum:region|individual"}},
      "bevel"                   => {doc: "Bevels edges (or vertices) by width with segments.", required: ["width"], params: {"edges" => "ids", "vertices" => "ids", "width" => "number", "segments" => "integer"}},
      "loop_cut"                => {doc: "Cuts loops through the quad ring of edge.", required: ["edge"], params: {"edge" => "id", "cuts" => "integer", "factor" => "number"}},
      "knife"                   => {doc: "Cuts faces (default all) along the plane through point with normal; clear: none, above or below.", required: ["point", "normal"], params: {"faces" => "ids", "point" => "vec3", "normal" => "vec3", "clear" => "enum:none|above|below"}},
      "bridge"                  => {doc: "Bridges two closed boundary loops given by their edges.", required: ["edges"], params: {"edges" => "ids", "twist" => "integer"}},
      "merge"                   => {doc: "Merges vertices into the first one, placed at center, first or last.", required: ["vertices"], params: {"vertices" => "ids", "at" => "enum:center|first|last"}},
      "merge_by_distance"       => {doc: "Welds vertices (default all) closer than distance.", required: ["distance"], params: {"vertices" => "ids", "distance" => "number", "center" => "boolean"}},
      "dissolve"                => {doc: "Dissolves vertices, edges or faces into the surrounding n-gons.", required: [] of String, params: {"vertices" => "ids", "edges" => "ids", "faces" => "ids"}},
      "delete"                  => {doc: "Deletes vertices, edges or faces (and faces using them).", required: [] of String, params: {"vertices" => "ids", "edges" => "ids", "faces" => "ids"}},
      "fill_holes"              => {doc: "Fills the boundary loops through edges with n-gons.", required: ["edges"], params: {"edges" => "ids", "material" => "integer"}},
      "flip_normals"            => {doc: "Reverses face winding.", required: ["faces"], params: {"faces" => "ids"}},
      "recalculate_normals"     => {doc: "Makes winding consistent and outward (or inward).", required: [] of String, params: {"faces" => "ids", "inside" => "boolean"}},
      "mirror"                  => {doc: "Mirrors faces (default all) across axis through pivot.", required: ["axis"], params: {"faces" => "ids", "axis" => "enum:x|y|z", "pivot" => "vec3", "duplicate" => "boolean", "merge_distance" => "number", "mirror_u" => "boolean"}},
      "subdivide"               => {doc: "One level of Catmull-Clark (or linear, smooth: false) subdivision.", required: [] of String, params: {"smooth" => "boolean"}},
      "triangulate"             => {doc: "Splits faces (default all) into triangles.", required: [] of String, params: {"faces" => "ids", "quad_method" => "enum:beauty|fixed"}},
      "remove_degenerates"      => {doc: "Collapses short edges, deletes zero-area faces and loose vertices.", required: [] of String, params: {"distance" => "number", "area" => "number"}},
      "set_edges"               => {doc: "Sets seam, hard and crease on edges.", required: ["edges"], params: {"edges" => "ids", "seam" => "boolean", "hard" => "boolean", "crease" => "number"}},
      "mark_seam"               => {doc: "Marks (or clears) UV seams.", required: ["edges"], params: {"edges" => "ids", "seam" => "boolean"}},
      "set_material"            => {doc: "Assigns a material id to faces.", required: ["faces", "material"], params: {"faces" => "ids", "material" => "integer"}},
      "set_smooth"              => {doc: "Sets smooth or flat shading on faces.", required: ["faces", "smooth"], params: {"faces" => "ids", "smooth" => "boolean"}},
      "set_color"               => {doc: "Paints corner colours on faces or on all corners of vertices (enables colours).", required: ["color"], params: {"faces" => "ids", "vertices" => "ids", "color" => "color"}},
      "set_uvs"                 => {doc: "Sets one face's UVs in a set (one [u, v] per corner).", required: ["face", "uvs"], params: {"face" => "id", "set" => "integer", "uvs" => "uv_list"}},
      "add_uv_set"              => {doc: "Adds a UV set.", required: ["name"], params: {"name" => "string"}},
      "remove_uv_set"           => {doc: "Removes a UV set.", required: ["set"], params: {"set" => "integer"}},
      "project_uvs"             => {doc: "Projects faces (default all) into a UV set: planar, box (default), cylindrical or spherical.", required: [] of String, params: {"faces" => "ids", "set" => "integer", "method" => "enum:planar|box|cylindrical|spherical", "axis" => "vec3", "scale" => "number"}},
      "unwrap"                  => {doc: "Unwraps faces (default all) along seams with conformal maps (or a projection method) and packs them.", required: [] of String, params: {"faces" => "ids", "set" => "integer", "method" => "enum:conformal|planar|box|cylindrical|spherical", "margin" => "number"}},
      "pack_uvs"                => {doc: "Packs UV charts into 0..1 with margin (or padding_px at resolution); optional texel_density.", required: [] of String, params: {"faces" => "ids", "set" => "integer", "margin" => "number", "padding_px" => "number", "resolution" => "integer", "rotate" => "boolean", "texel_density" => "number"}},
      "normalize_texel_density" => {doc: "Scales UV charts to one texel density (default: their average).", required: [] of String, params: {"faces" => "ids", "set" => "integer", "density" => "number", "resolution" => "integer"}},
      "apply_patch"             => {doc: "Applies a recorded change (inverse operations use this).", required: ["before", "after"], params: {"before" => "object", "after" => "object"}},
    }

    getter name : String
    getter params : Hash(String, JSON::Any)

    def initialize(@name : String, @params : Hash(String, JSON::Any) = {} of String => JSON::Any)
      spec = SPECS[@name]? || raise Error.new("Unknown operation #{@name}", "unknown_operation")
      @params.each_key do |key|
        raise Error.new("Operation #{@name} has no parameter #{key}", "invalid_value") unless spec[:params].has_key?(key)
      end
      spec[:required].each do |key|
        raise Error.new("Operation #{@name} needs #{key}", "invalid_value") unless @params.has_key?(key)
      end
    end

    def self.parse(value : JSON::Any) : Operation
      hash = value.as_h? || raise Error.new("An operation must be a JSON object", "invalid_value")
      name = hash["op"]?.try(&.as_s?) || raise Error.new("An operation needs an op name", "invalid_value")
      params = hash.reject { |k, _| k == "op" }
      new(name, params)
    end

    def self.parse(text : String) : Array(Operation)
      JSON.parse(text).as_a.map { |v| parse(v) }
    rescue error : JSON::ParseException | TypeCastError
      raise Error.new("Invalid operation JSON: #{error.message}", "invalid_value", error)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "op", @name
        @params.keys.sort!.each { |k| json.field k, @params[k] }
      end
    end

    def to_json_any : JSON::Any
      JSON.parse(to_json)
    end

    # JSON Schema for one operation object (a `oneOf` over all operations).
    def self.schema : JSON::Any
      variants = SPECS.keys.sort!.map do |name|
        spec = SPECS[name]
        props = {"op" => JSON::Any.new({"const" => JSON::Any.new(name)})}
        spec[:params].each { |key, kind| props[key] = kind_schema(kind) }
        JSON::Any.new({
          "type"                 => JSON::Any.new("object"),
          "description"          => JSON::Any.new(spec[:doc]),
          "properties"           => JSON::Any.new(props),
          "required"             => JSON::Any.new((["op"] + spec[:required]).map { |r| JSON::Any.new(r) }),
          "additionalProperties" => JSON::Any.new(false),
        })
      end
      JSON::Any.new({
        "$schema" => JSON::Any.new("https://json-schema.org/draft/2020-12/schema"),
        "title"   => JSON::Any.new("garnet-mesh-edit operation"),
        "oneOf"   => JSON::Any.new(variants),
      })
    end

    private def self.kind_schema(kind : String) : JSON::Any
      num = JSON::Any.new({"type" => JSON::Any.new("number")})
      int = JSON::Any.new({"type" => JSON::Any.new("integer")})
      array_of = ->(item : JSON::Any, size : Int32?) do
        h = {"type" => JSON::Any.new("array"), "items" => item}
        if size
          h["minItems"] = JSON::Any.new(size.to_i64)
          h["maxItems"] = JSON::Any.new(size.to_i64)
        end
        JSON::Any.new(h)
      end
      case kind
      when "ids"
        JSON::Any.new({"oneOf" => JSON::Any.new([array_of.call(int, nil), JSON::Any.new({"const" => JSON::Any.new("@selection")})])})
      when "id", "integer" then int
      when "number"        then num
      when "boolean"       then JSON::Any.new({"type" => JSON::Any.new("boolean")})
      when "string"        then JSON::Any.new({"type" => JSON::Any.new("string")})
      when "object"        then JSON::Any.new({"type" => JSON::Any.new("object")})
      when "vec3"          then array_of.call(num, 3)
      when "color"         then array_of.call(num, 4)
      when "scale"         then JSON::Any.new({"oneOf" => JSON::Any.new([num, array_of.call(num, 3)])})
      when "integer_list"  then JSON::Any.new({"oneOf" => JSON::Any.new([int, array_of.call(int, nil)])})
      when "uv_list"       then array_of.call(array_of.call(num, 2), nil)
      else
        values = kind.lchop("enum:").split('|').map { |v| JSON::Any.new(v) }
        JSON::Any.new({"type" => JSON::Any.new("string"), "enum" => JSON::Any.new(values)})
      end
    end

    # A copy with every `"@selection"` replaced by explicit ids.
    def resolve(mesh : Mesh, selection : Selection) : Operation
      spec = SPECS[@name]
      resolved = @params.dup
      @params.each do |key, value|
        next unless spec[:params][key] == "ids" && value.as_s? == "@selection"
        ids = case key
              when "vertices" then selection.touched_vertices(mesh).to_a.sort!
              when "edges"    then (selection.mode.edge? ? selection.edges.to_a : selection.convert(mesh, SelectMode::Edge).edges.to_a).sort!
              else                 (selection.mode.face? ? selection.faces.to_a : selection.convert(mesh, SelectMode::Face).faces.to_a).sort!
              end
        resolved[key] = JSON::Any.new(ids.map { |i| JSON::Any.new(i.to_i64) })
      end
      Operation.new(@name, resolved)
    end

    # ------------------------------------------------------ param access

    def has?(key : String) : Bool
      @params.has_key?(key)
    end

    private def bad(key : String, expected : String) : NoReturn
      raise Error.new("#{@name}.#{key} must be #{expected}", "invalid_value")
    end

    def ids(key : String) : Array(Int32)
      value = @params[key]? || return [] of Int32
      bad(key, "an id array (resolve \"@selection\" first)") unless arr = value.as_a?
      arr.map { |v| v.as_i? || bad(key, "an array of integers") }
    end

    def id(key : String) : Int32
      (@params[key]?.try(&.as_i?)) || bad(key, "an integer id")
    end

    def int(key : String, default : Int32) : Int32
      value = @params[key]? || return default
      value.as_i? || bad(key, "an integer")
    end

    def float(key : String, default : Float64) : Float64
      value = @params[key]? || return default
      f = value.as_f? || value.as_i?.try(&.to_f64) || bad(key, "a number")
      bad(key, "finite") unless f.finite?
      f
    end

    def float?(key : String) : Float64?
      has?(key) ? float(key, 0.0) : nil
    end

    def bool(key : String, default : Bool) : Bool
      value = @params[key]? || return default
      v = value.as_bool?
      bad(key, "a boolean") if v.nil?
      v
    end

    def bool?(key : String) : Bool?
      has?(key) ? bool(key, false) : nil
    end

    def str(key : String, default : String) : String
      value = @params[key]? || return default
      s = value.as_s? || bad(key, "a string")
      kind = SPECS[@name][:params][key]
      if kind.starts_with?("enum:") && !kind.lchop("enum:").split('|').includes?(s)
        bad(key, "one of #{kind.lchop("enum:").split('|').join(", ")}")
      end
      s
    end

    def numbers(key : String, size : Int32) : Array(Float64)
      arr = @params[key]?.try(&.as_a?) || bad(key, "an array of #{size} numbers")
      bad(key, "an array of #{size} numbers") unless arr.size == size
      arr.map do |v|
        f = v.as_f? || v.as_i?.try(&.to_f64) || bad(key, "an array of #{size} numbers")
        bad(key, "finite") unless f.finite?
        f
      end
    end

    def vec3(key : String, default : V3) : V3
      has?(key) ? V3.from(numbers(key, 3)) : default
    end

    def vec3?(key : String) : V3?
      has?(key) ? vec3(key, V3.zero) : nil
    end

    def scale_vec(key : String, default : V3) : V3
      value = @params[key]? || return default
      if n = value.as_f? || value.as_i?.try(&.to_f64)
        V3.new(n, n, n)
      else
        vec3(key, default)
      end
    end

    def int_list(key : String) : Array(Int32)?
      value = @params[key]? || return
      if i = value.as_i?
        [i]
      else
        (value.as_a? || bad(key, "an integer or integer array")).map { |v| v.as_i? || bad(key, "integers") }
      end
    end
  end
end
