module Garnet::MeshEdit
  # Binary glTF 2.0 export and import.
  #
  # Export writes the render mesh (`RenderMesh`): per material one
  # primitive with `POSITION`, `NORMAL`, `TANGENT` (MikkTSpace), every UV
  # set as `TEXCOORD_n`, `COLOR_0` when colours are enabled, and `uint32`
  # indices. The editable cage itself (`Mesh#to_bytes`: n-gons, ids, seams,
  # creases, hard edges) rides along in a buffer view referenced from the
  # mesh's `extras.garnet_mesh_edit`, so `GLB.read` restores it exactly.
  # Files without the cage import as welded triangles.
  module GLB
    private LE         = IO::ByteFormat::LittleEndian
    private JSON_CHUNK = 0x4e4f534a_u32
    private BIN_CHUNK  = 0x004e4942_u32
    EXTRAS_KEY = "garnet_mesh_edit"

    # Writes *mesh* as GLB to *io*. *material_names* names glTF materials
    # by material id; *auto_smooth_angle* is passed to `RenderMesh.build`.
    def self.write(mesh : Mesh, io : IO, *, name : String = "mesh", material_names : Hash(Int32, String) = {} of Int32 => String,
                   auto_smooth_angle : Float64? = nil, include_cage : Bool = true) : Nil
      render = RenderMesh.build(mesh, auto_smooth_angle)
      Writer.new.write(mesh, render, io, name, material_names, include_cage)
    end

    # Writes *mesh* to *path* atomically (a temporary file renamed into
    # place), so readers never see a partial side file.
    def self.write(mesh : Mesh, path : String | Path, **options) : Nil
      path = Path[path]
      Dir.mkdir_p(path.parent)
      temp = Path["#{path}.tmp-#{Process.pid}-#{Random::Secure.hex(4)}"]
      begin
        File.open(temp, "wb") { |file| write(mesh, file, **options) }
        File.rename(temp, path)
      ensure
        File.delete(temp) if File.exists?(temp)
      end
    end

    def self.to_bytes(mesh : Mesh, **options) : Bytes
      io = IO::Memory.new
      write(mesh, io, **options)
      io.to_slice
    end

    private class Writer
      @bin = IO::Memory.new
      @views = [] of JSON::Any
      @accessors = [] of JSON::Any

      def write(mesh : Mesh, render : RenderMesh, io : IO, name : String, material_names : Hash(Int32, String),
                include_cage : Bool) : Nil
        materials = [] of JSON::Any
        material_index = {} of Int32 => Int32
        primitives = render.primitives.map do |p|
          attrs = {} of String => JSON::Any
          attrs["POSITION"] = JSON::Any.new(floats(p.positions, 3, "VEC3", bounds: true).to_i64)
          attrs["NORMAL"] = JSON::Any.new(floats(p.normals, 3, "VEC3").to_i64)
          attrs["TANGENT"] = JSON::Any.new(floats(p.tangents, 4, "VEC4").to_i64)
          p.uvs.each_with_index { |uv, s| attrs["TEXCOORD_#{s}"] = JSON::Any.new(floats(uv, 2, "VEC2").to_i64) }
          p.colors.try { |c| attrs["COLOR_0"] = JSON::Any.new(floats(c, 4, "VEC4").to_i64) }
          mi = material_index[p.material] ||= begin
            materials << JSON::Any.new({
              "name"                 => JSON::Any.new(material_names[p.material]? || "material_#{p.material}"),
              "pbrMetallicRoughness" => JSON::Any.new({"metallicFactor" => JSON::Any.new(0.0), "roughnessFactor" => JSON::Any.new(0.72)}),
              "extras"               => JSON::Any.new({"material_id" => JSON::Any.new(p.material.to_i64)}),
            })
            materials.size - 1
          end
          JSON::Any.new({
            "attributes" => JSON::Any.new(attrs),
            "indices"    => JSON::Any.new(indices(p.indices).to_i64),
            "material"   => JSON::Any.new(mi.to_i64),
            "mode"       => JSON::Any.new(4_i64),
          })
        end
        mesh_json = {"name" => JSON::Any.new(name), "primitives" => JSON::Any.new(primitives)}
        if include_cage
          cage = view(mesh.to_bytes)
          mesh_json["extras"] = JSON::Any.new({
            EXTRAS_KEY => JSON::Any.new({
              "version"    => JSON::Any.new(1_i64),
              "cage"       => JSON::Any.new(cage.to_i64),
              "uv_sets"    => JSON::Any.new(render.uv_set_names.map { |n| JSON::Any.new(n) }),
              "polygons"   => JSON::Any.new(mesh.face_count.to_i64),
              "byteLength" => JSON::Any.new(mesh.to_bytes.size.to_i64),
            }),
          })
        end
        pad
        bin = @bin.to_slice
        doc = {
          "asset"       => JSON::Any.new({"version" => JSON::Any.new("2.0"), "generator" => JSON::Any.new("Garnet::MeshEdit")}),
          "scene"       => JSON::Any.new(0_i64),
          "scenes"      => JSON::Any.new([JSON::Any.new({"nodes" => JSON::Any.new([JSON::Any.new(0_i64)])})]),
          "nodes"       => JSON::Any.new([JSON::Any.new({"name" => JSON::Any.new(name), "mesh" => JSON::Any.new(0_i64)})]),
          "meshes"      => JSON::Any.new([JSON::Any.new(mesh_json)]),
          "materials"   => JSON::Any.new(materials),
          "accessors"   => JSON::Any.new(@accessors),
          "bufferViews" => JSON::Any.new(@views),
          "buffers"     => JSON::Any.new([JSON::Any.new({"byteLength" => JSON::Any.new(bin.size.to_i64)})]),
        }
        if render.primitives.empty?
          doc["nodes"] = JSON::Any.new([JSON::Any.new({"name" => JSON::Any.new(name)})])
          doc.delete("meshes")
          doc.delete("accessors") if @accessors.empty?
          if include_cage
            doc["extras"] = JSON::Any.new({EXTRAS_KEY => mesh_json["extras"][EXTRAS_KEY]})
          end
        end
        json = IO::Memory.new
        json << doc.to_json
        until json.size % 4 == 0
          json.write_byte(0x20_u8)
        end
        jbytes = json.to_slice
        io.write("glTF".to_slice)
        io.write_bytes(2_u32, LE)
        io.write_bytes((12 + 8 + jbytes.size + 8 + bin.size).to_u32, LE)
        io.write_bytes(jbytes.size.to_u32, LE)
        io.write_bytes(JSON_CHUNK, LE)
        io.write(jbytes)
        io.write_bytes(bin.size.to_u32, LE)
        io.write_bytes(BIN_CHUNK, LE)
        io.write(bin)
      end

      private def pad : Nil
        until @bin.size % 4 == 0
          @bin.write_byte(0_u8)
        end
      end

      private def view(bytes : Bytes) : Int32
        pad
        start = @bin.size
        @bin.write(bytes)
        @views << JSON::Any.new({"buffer" => JSON::Any.new(0_i64), "byteOffset" => JSON::Any.new(start.to_i64),
                                 "byteLength" => JSON::Any.new(bytes.size.to_i64)})
        @views.size - 1
      end

      private def floats(values : Array(Float32), arity : Int32, type : String, bounds : Bool = false) : Int32
        io = IO::Memory.new
        values.each { |v| io.write_bytes(v, LE) }
        v = view(io.to_slice)
        acc = {"bufferView" => JSON::Any.new(v.to_i64), "componentType" => JSON::Any.new(5126_i64),
               "count" => JSON::Any.new((values.size // arity).to_i64), "type" => JSON::Any.new(type)}
        if bounds
          lo = Array(Float64).new(arity, Float64::INFINITY)
          hi = Array(Float64).new(arity, -Float64::INFINITY)
          values.each_with_index do |x, i|
            lo[i % arity] = {lo[i % arity], x.to_f64}.min
            hi[i % arity] = {hi[i % arity], x.to_f64}.max
          end
          acc["min"] = JSON::Any.new(lo.map { |x| JSON::Any.new(x) })
          acc["max"] = JSON::Any.new(hi.map { |x| JSON::Any.new(x) })
        end
        @accessors << JSON::Any.new(acc)
        @accessors.size - 1
      end

      private def indices(values : Array(UInt32)) : Int32
        io = IO::Memory.new
        values.each { |v| io.write_bytes(v, LE) }
        v = view(io.to_slice)
        @accessors << JSON::Any.new({"bufferView" => JSON::Any.new(v.to_i64), "componentType" => JSON::Any.new(5125_i64),
                                     "count" => JSON::Any.new(values.size.to_i64), "type" => JSON::Any.new("SCALAR")})
        @accessors.size - 1
      end
    end

    # Reads a GLB (or embedded `.gltf` JSON) document. Restores the
    # editable cage when present (unless *use_cage* is false); otherwise
    # flattens the default scene's triangle primitives (node transforms
    # applied) into welded triangles, with material ids from glTF material
    # indices.
    def self.read(bytes : Bytes, use_cage : Bool = true) : Mesh
      Reader.new(bytes).read(use_cage)
    rescue error : JSON::ParseException | TypeCastError | KeyError | IndexError | OverflowError | IO::EOFError
      raise Error.new("Invalid glTF: #{error.message}", "invalid_glb", error)
    end

    def self.read(path : String | Path, use_cage : Bool = true) : Mesh
      read(File.read(path).to_slice, use_cage)
    end

    private class Reader
      @json : JSON::Any
      @bin : Bytes?

      def initialize(bytes : Bytes)
        if bytes.size >= 4 && String.new(bytes[0, 4]) == "glTF"
          raise Error.new("Invalid GLB header", "invalid_glb") unless bytes.size >= 20 && LE.decode(UInt32, bytes[4, 4]) == 2
          total = LE.decode(UInt32, bytes[8, 4]).to_i64
          raise Error.new("GLB length does not match its header", "invalid_glb") unless total <= bytes.size
          offset = 12_i64
          json = nil
          while offset + 8 <= total
            length = LE.decode(UInt32, bytes[offset, 4]).to_i64
            kind = LE.decode(UInt32, bytes[offset + 4, 4])
            raise Error.new("GLB chunk exceeds the file", "invalid_glb") if offset + 8 + length > total
            chunk = bytes[offset + 8, length]
            json = chunk if kind == JSON_CHUNK && json.nil?
            @bin = chunk if kind == BIN_CHUNK && @bin.nil?
            offset += 8 + length
          end
          @json = JSON.parse(String.new(json || raise Error.new("GLB has no JSON chunk", "invalid_glb")))
        else
          @json = JSON.parse(String.new(bytes))
        end
        raise Error.new("Expected glTF 2.0", "invalid_glb") unless @json["asset"]["version"].as_s.starts_with?("2.")
      end

      private def list(key : String) : Array(JSON::Any)
        @json[key]?.try(&.as_a) || [] of JSON::Any
      end

      private def buffer(index : Int32) : Bytes
        entry = list("buffers")[index]
        if uri = entry["uri"]?.try(&.as_s)
          raise Error.new("Only embedded glTF buffers are supported", "invalid_glb") unless uri.starts_with?("data:") && uri.includes?(";base64,")
          Base64.decode(uri.split(',', 2)[1])
        else
          @bin || raise Error.new("GLB buffer has no BIN chunk", "invalid_glb")
        end
      end

      private def view_bytes(index : Int32) : Tuple(Bytes, Int32?)
        v = list("bufferViews")[index]
        data = buffer(v["buffer"].as_i)
        offset = v["byteOffset"]?.try(&.as_i) || 0
        length = v["byteLength"].as_i
        raise Error.new("Buffer view exceeds its buffer", "invalid_glb") if offset < 0 || length < 0 || offset.to_i64 + length > data.size
        {data[offset, length], v["byteStride"]?.try(&.as_i)}
      end

      def read(use_cage : Bool) : Mesh
        if use_cage
          extras = list("meshes").compact_map { |m| m["extras"]?.try(&.[EXTRAS_KEY]?) }
          extras << @json["extras"][EXTRAS_KEY] if @json["extras"]?.try(&.[EXTRAS_KEY]?)
          if cage = extras.first?
            bytes, _ = view_bytes(cage["cage"].as_i)
            return Mesh.from_bytes(bytes.dup)
          end
        end
        flatten
      end

      private def flatten : Mesh
        nodes = list("nodes")
        roots = if (scenes = list("scenes")).empty?
                  children = nodes.flat_map { |n| n["children"]?.try(&.as_a.map(&.as_i)) || [] of Int32 }.to_set
                  (0...nodes.size).reject { |i| children.includes?(i) }
                else
                  scenes[@json["scene"]?.try(&.as_i) || 0]["nodes"]?.try(&.as_a.map(&.as_i)) || [] of Int32
                end
        positions = [] of Float32
        normals = [] of Float32
        uvs = [] of Array(Float32)
        colors = [] of Float32
        indices = [] of UInt32
        materials = [] of Int32
        prims = [] of Tuple(JSON::Any, Affine)
        stack = roots.map { |r| {r, Affine.identity} }
        visited = Set(Int32).new
        until stack.empty?
          index, parent = stack.shift
          raise Error.new("glTF node hierarchy has a cycle", "invalid_glb") unless visited.add?(index)
          node = nodes[index]
          world = parent * local(node)
          if m = node["mesh"]?
            list("meshes")[m.as_i]["primitives"].as_a.each { |p| prims << {p, world} }
          end
          (node["children"]?.try(&.as_a) || [] of JSON::Any).each { |c| stack << {c.as_i, world} }
        end
        set_count = prims.max_of? { |(p, _)| (0..7).count { |s| p["attributes"]["TEXCOORD_#{s}"]? } } || 0
        uvs = Array(Array(Float32)).new(set_count) { [] of Float32 }
        has_normals = prims.all? { |(p, _)| p["attributes"]["NORMAL"]? }
        has_colors = prims.any? { |(p, _)| p["attributes"]["COLOR_0"]? }
        prims.each do |(p, world)|
          mode = p["mode"]?.try(&.as_i) || 4
          raise Error.new("Only triangle primitives import (mode #{mode})", "invalid_glb") unless {4, 5, 6}.includes?(mode)
          attrs = p["attributes"]
          pos = floats(attrs["POSITION"].as_i, 3)
          count = pos.size // 3
          base = (positions.size // 3).to_u32
          inv = inverse_transpose(world)
          count.times do |i|
            q = world.apply(V3.new(pos[i * 3].to_f64, pos[i * 3 + 1].to_f64, pos[i * 3 + 2].to_f64))
            positions << q.x.to_f32 << q.y.to_f32 << q.z.to_f32
          end
          if has_normals
            n = floats(attrs["NORMAL"].as_i, 3)
            count.times do |i|
              q = inv.apply(V3.new(n[i * 3].to_f64, n[i * 3 + 1].to_f64, n[i * 3 + 2].to_f64)).normalize
              normals << q.x.to_f32 << q.y.to_f32 << q.z.to_f32
            end
          end
          set_count.times do |s|
            if ref = attrs["TEXCOORD_#{s}"]?
              uvs[s].concat(floats(ref.as_i, 2))
            else
              count.times { uvs[s] << 0_f32 << 0_f32 }
            end
          end
          if has_colors
            if ref = attrs["COLOR_0"]?
              arity = accessor_arity(ref.as_i)
              c = floats(ref.as_i, arity)
              count.times do |i|
                arity.times { |k| colors << c[i * arity + k] }
                colors << 1_f32 if arity == 3
              end
            else
              count.times { 4.times { colors << 1_f32 } }
            end
          end
          raw = if ref = p["indices"]?
                  uints(ref.as_i)
                else
                  Array(UInt32).new(count, &.to_u32)
                end
          tris = case mode
                 when 5 then (0...(raw.size - 2)).flat_map { |i| i.even? ? [raw[i], raw[i + 1], raw[i + 2]] : [raw[i + 1], raw[i], raw[i + 2]] }
                 when 6 then (1...(raw.size - 1)).flat_map { |i| [raw[0], raw[i], raw[i + 1]] }
                 else        raw
                 end
          flip = world.determinant < 0
          material = p["material"]?.try(&.as_i) || 0
          (tris.size // 3).times do |t|
            a, b, c = tris[t * 3], tris[t * 3 + 1], tris[t * 3 + 2]
            raise Error.new("glTF index exceeds its vertex count", "invalid_glb") unless {a, b, c}.all? { |x| x < count }
            b, c = c, b if flip
            indices << base + a << base + b << base + c
            materials << material
          end
        end
        Mesh.from_triangles(positions, indices, normals: has_normals ? normals : nil,
          uvs: uvs.map(&.as(Indexable(Float32))), colors: has_colors ? colors : nil, materials: materials)
      end

      private def local(node : JSON::Any) : Affine
        if m = node["matrix"]?
          v = m.as_a.map(&.as_f)
          raise Error.new("Node matrix needs 16 numbers", "invalid_glb") unless v.size == 16
          # glTF matrices are column-major.
          return Affine.new(StaticArray[v[0], v[4], v[8], v[12], v[1], v[5], v[9], v[13], v[2], v[6], v[10], v[14]])
        end
        t = node["translation"]?.try(&.as_a.map(&.as_f)) || [0.0, 0.0, 0.0]
        r = node["rotation"]?.try(&.as_a.map(&.as_f)) || [0.0, 0.0, 0.0, 1.0]
        s = node["scale"]?.try(&.as_a.map(&.as_f)) || [1.0, 1.0, 1.0]
        x, y, z, w = r
        rot = StaticArray[1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w),
          2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w),
          2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)]
        Affine.new(StaticArray[rot[0] * s[0], rot[1] * s[1], rot[2] * s[2], t[0],
          rot[3] * s[0], rot[4] * s[1], rot[5] * s[2], t[1],
          rot[6] * s[0], rot[7] * s[1], rot[8] * s[2], t[2]])
      end

      private def inverse_transpose(a : Affine) : Affine
        m = a.m
        det = a.determinant
        return Affine.identity if det.abs <= 1e-300
        c = StaticArray[
          m[5] * m[10] - m[6] * m[9], m[6] * m[8] - m[4] * m[10], m[4] * m[9] - m[5] * m[8],
          m[2] * m[9] - m[1] * m[10], m[0] * m[10] - m[2] * m[8], m[1] * m[8] - m[0] * m[9],
          m[1] * m[6] - m[2] * m[5], m[2] * m[4] - m[0] * m[6], m[0] * m[5] - m[1] * m[4],
        ]
        # Cofactor matrix / det is the inverse transpose.
        Affine.new(StaticArray[c[0] / det, c[1] / det, c[2] / det, 0.0, c[3] / det, c[4] / det, c[5] / det, 0.0,
          c[6] / det, c[7] / det, c[8] / det, 0.0])
      end

      private def accessor_arity(index : Int32) : Int32
        {"SCALAR" => 1, "VEC2" => 2, "VEC3" => 3, "VEC4" => 4}[list("accessors")[index]["type"].as_s]? ||
          raise Error.new("Unsupported accessor type", "invalid_glb")
      end

      private def component_size(type : Int32) : Int32
        case type
        when 5120, 5121 then 1
        when 5122, 5123 then 2
        when 5125, 5126 then 4
        else                 raise Error.new("Unsupported accessor component type #{type}", "invalid_glb")
        end
      end

      private def each_component(index : Int32, arity : Int32, & : Bytes, Int32, Bool ->) : Nil
        acc = list("accessors")[index]
        raise Error.new("Sparse accessors are not supported", "invalid_glb") if acc["sparse"]?
        raise Error.new("Accessor arity mismatch", "invalid_glb") unless accessor_arity(index) == arity
        type = acc["componentType"].as_i
        csize = component_size(type)
        count = acc["count"].as_i
        normalized = acc["normalized"]?.try(&.as_bool) || false
        view = acc["bufferView"]? || raise Error.new("Accessor without buffer view", "invalid_glb")
        data, stride = view_bytes(view.as_i)
        offset = acc["byteOffset"]?.try(&.as_i) || 0
        elem = csize * arity
        stride ||= elem
        if count > 0 && offset.to_i64 + (count - 1).to_i64 * stride + elem > data.size
          raise Error.new("Accessor exceeds its buffer view", "invalid_glb")
        end
        count.times do |i|
          arity.times do |k|
            yield data[offset + i * stride + k * csize, csize], type, normalized
          end
        end
      end

      private def floats(index : Int32, arity : Int32) : Array(Float32)
        result = [] of Float32
        each_component(index, arity) do |bytes, type, normalized|
          value = case type
                  when 5126 then LE.decode(Float32, bytes)
                  when 5121 then normalized ? bytes[0] / 255_f32 : bytes[0].to_f32
                  when 5123 then normalized ? LE.decode(UInt16, bytes) / 65535_f32 : LE.decode(UInt16, bytes).to_f32
                  when 5120 then normalized ? {bytes[0].unsafe_as(Int8) / 127_f32, -1_f32}.max : bytes[0].unsafe_as(Int8).to_f32
                  when 5122 then normalized ? {LE.decode(Int16, bytes) / 32767_f32, -1_f32}.max : LE.decode(Int16, bytes).to_f32
                  else           raise Error.new("Unsupported float accessor", "invalid_glb")
                  end
          raise Error.new("Accessor holds a nonfinite value", "invalid_glb") unless value.finite?
          result << value.to_f32
        end
        result
      end

      private def uints(index : Int32) : Array(UInt32)
        result = [] of UInt32
        each_component(index, 1) do |bytes, type, _|
          result << case type
          when 5121 then bytes[0].to_u32
          when 5123 then LE.decode(UInt16, bytes).to_u32
          when 5125 then LE.decode(UInt32, bytes)
          else           raise Error.new("Indices must be unsigned integers", "invalid_glb")
          end
        end
        result
      end
    end
  end
end
