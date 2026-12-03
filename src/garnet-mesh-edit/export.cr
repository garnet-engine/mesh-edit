module Garnet::MeshEdit
  # A triangulated, render-ready copy of a mesh: one primitive per
  # material with welded vertices carrying position, split normal,
  # MikkTSpace tangent (`xyzw`), every UV set and, when enabled, colour.
  class RenderMesh
    # Vertex streams and triangle indices for one material.
    class Primitive
      getter material : Int32
      getter positions = [] of Float32
      getter normals = [] of Float32
      getter tangents = [] of Float32
      getter uvs : Array(Array(Float32))
      getter colors : Array(Float32)?
      getter indices = [] of UInt32
      # Source face id of each triangle.
      getter faces = [] of Int32

      def initialize(@material : Int32, uv_sets : Int32, colors : Bool)
        @uvs = Array(Array(Float32)).new(uv_sets) { [] of Float32 }
        @colors = colors ? [] of Float32 : nil
      end

      def vertex_count : Int32
        @positions.size // 3
      end

      def triangle_count : Int32
        @indices.size // 3
      end

      # The runtime mesh (UV set 0, normals and colours; `Mesh3D` has no
      # tangent or second UV stream).
      def to_mesh3d : Graphics::Mesh3D
        Graphics::Mesh3D.new(Graphics::Stream(Float32).new(@positions), Graphics::Stream(UInt32).new(@indices),
          uvs: @uvs.first?.try { |uv| Graphics::Stream(Float32).new(uv) },
          normals: Graphics::Stream(Float32).new(@normals),
          colors: @colors.try { |c| Graphics::Stream(Float32).new(c) })
      end
    end

    getter primitives : Array(Primitive)
    getter uv_set_names : Array(String)

    def initialize(@primitives, @uv_set_names)
    end

    def triangle_count : Int32
      @primitives.sum(&.triangle_count)
    end

    # Builds the render mesh of *mesh*. *auto_smooth_angle* (radians) also
    # splits normals across sharp dihedral angles; see `Mesh#corner_normals`.
    def self.build(mesh : Mesh, auto_smooth_angle : Float64? = nil) : RenderMesh
      offsets = mesh.corner_offsets
      normals = mesh.corner_normals(auto_smooth_angle)
      sets = mesh.uv_set_count
      by_material = {} of Int32 => Array(Int32)
      mesh.each_face { |f| (by_material[mesh.material(f)] ||= [] of Int32) << f }
      prims = by_material.keys.sort!.map do |material|
        build_primitive(mesh, by_material[material], material, offsets, normals, sets)
      end
      new(prims, mesh.uv_set_names)
    end

    private def self.build_primitive(mesh, faces, material, offsets, normals, sets) : Primitive
      # Unwelded triangle corners: {face, local corner}.
      corners = [] of Tuple(Int32, Int32)
      tri_faces = [] of Int32
      faces.each do |f|
        verts = mesh.face_vertices(f)
        local = Triangulator.triangulate(verts.map { |v| mesh.position(v) })
        (local.size // 3).times do |t|
          3.times { |k| corners << {f, local[t * 3 + k]} }
          tri_faces << f
        end
      end
      count = corners.size
      pos = Array(Float32).new(count * 3, 0_f32)
      nrm = Array(Float32).new(count * 3, 0_f32)
      tex = Array(Float32).new(count * 2, 0_f32)
      corners.each_with_index do |(f, i), k|
        p = mesh.position(mesh.face_vertices(f)[i])
        pos[k * 3], pos[k * 3 + 1], pos[k * 3 + 2] = p.x.to_f32, p.y.to_f32, p.z.to_f32
        o = (offsets[f] + i) * 3
        nrm[k * 3], nrm[k * 3 + 1], nrm[k * 3 + 2] = normals[o].to_f32, normals[o + 1].to_f32, normals[o + 2].to_f32
        if sets > 0
          a = mesh.corner_attr(f, i)
          tex[k * 2], tex[k * 2 + 1] = a.u(0).to_f32, a.v(0).to_f32
        end
      end
      tangents = MikkTSpace.generate(Array(Int32).new(tri_faces.size, 3), pos, nrm, tex).tangents
      prim = Primitive.new(material, sets, mesh.colors_enabled?)
      weld = {} of Array(UInt32) => UInt32
      corners.each_with_index do |(f, i), k|
        a = mesh.corner_attr(f, i)
        values = [] of Float32
        3.times { |c| values << pos[k * 3 + c] }
        3.times { |c| values << nrm[k * 3 + c] }
        4.times { |c| values << tangents[k * 4 + c] }
        sets.times { |s| values << a.u(s).to_f32 << a.v(s).to_f32 }
        4.times { |c| values << a.color[c] } if mesh.colors_enabled?
        key = values.map(&.unsafe_as(UInt32))
        index = weld[key]? || begin
          id = prim.vertex_count.to_u32
          3.times { |c| prim.positions << values[c] }
          3.times { |c| prim.normals << values[3 + c] }
          4.times { |c| prim.tangents << values[6 + c] }
          sets.times do |s|
            prim.uvs[s] << values[10 + s * 2] << values[11 + s * 2]
          end
          prim.colors.try { |colors| 4.times { |c| colors << values[10 + sets * 2 + c] } }
          weld[key] = id
        end
        prim.indices << index
      end
      prim.faces.concat(tri_faces)
      prim
    end

    # A one-node `Model::Asset` with one primitive per material.
    # *materials* maps material ids to runtime materials (default white).
    def to_model_asset(materials : Hash(Int32, Graphics::Material3D) = {} of Int32 => Graphics::Material3D,
                       name : String? = nil) : Model::Asset
      prims = @primitives.map do |p|
        Model::Primitive.new(p.to_mesh3d, materials[p.material]? || Graphics::Material3D.new, name)
      end
      Model::Asset.new([Model::Node.new(name, nil, prims)])
    end
  end

  class Mesh
    # Builds a mesh from triangles. *positions* holds `xyz` per vertex;
    # optional streams hold per-vertex normals, UV sets and RGBA colours.
    # Vertices at identical positions are welded so faces connect;
    # degenerate triangles are skipped. Faces whose vertex normals differ
    # from their face normal are marked smooth, and edges whose two sides
    # disagree on normals or UVs become hard edges or seams.
    def self.from_triangles(positions : Indexable(Float32), indices : Indexable(UInt32), *,
                            normals : Indexable(Float32)? = nil, uvs : Array(Indexable(Float32)) = [] of Indexable(Float32),
                            colors : Indexable(Float32)? = nil, materials : Indexable(Int32)? = nil,
                            uv_set_names : Array(String)? = nil) : Mesh
      names = uv_set_names || (0...uvs.size).map { |i| i == 0 ? "UVMap" : "UVMap#{i}" }
      raise Error.new("Expected one name per UV set", "invalid_value") unless names.size == uvs.size
      mesh = Mesh.new(names)
      mesh.transaction { mesh.append_triangles(positions, indices, normals, uvs, colors, materials) }
      mesh
    end

    protected def append_triangles(positions, indices, normals, uvs, colors, materials) : Nil
      count = positions.size // 3
      raise Error.new("Expected xyz positions and whole triangles", "invalid_value") unless positions.size % 3 == 0 && indices.size % 3 == 0
      raise Error.new("Expected one normal per vertex", "invalid_value") if normals && normals.size != count * 3
      raise Error.new("Expected one UV pair per vertex", "invalid_value") unless uvs.all? { |uv| uv.size == count * 2 }
      raise Error.new("Expected one RGBA colour per vertex", "invalid_value") if colors && colors.size != count * 4
      raise Error.new("Expected one material per triangle", "invalid_value") if materials && materials.size != indices.size // 3
      self.colors_enabled = true if colors
      welded = {} of Tuple(UInt32, UInt32, UInt32) => Int32
      ids = Array(Int32).new(count) do |i|
        x, y, z = positions[i * 3].to_f32, positions[i * 3 + 1].to_f32, positions[i * 3 + 2].to_f32
        welded[{x.unsafe_as(UInt32), y.unsafe_as(UInt32), z.unsafe_as(UInt32)}] ||= add_vertex(V3.new(x.to_f64, y.to_f64, z.to_f64))
      end
      corner_normals = {} of Tuple(Int32, Int32) => V3
      (indices.size // 3).times do |t|
        src = {indices[t * 3].to_i, indices[t * 3 + 1].to_i, indices[t * 3 + 2].to_i}
        raise Error.new("Triangle index out of range", "invalid_value") unless src.all? { |i| 0 <= i < count }
        verts = src.map { |i| ids[i] }
        next if verts[0] == verts[1] || verts[1] == verts[2] || verts[0] == verts[2]
        attrs = src.map do |i|
          uv = Array(Float64).new(uvs.size * 2) { |k| uvs[k // 2][i * 2 + k % 2].to_f64 }
          color = colors ? StaticArray(Float32, 4).new { |c| colors[i * 4 + c].to_f32 } : CornerAttr::WHITE
          CornerAttr.new(uv, color)
        end
        f = add_face(verts.to_a, attrs.to_a, material: materials.try(&.[t]) || 0)
        if n = normals
          src.each_with_index do |i, k|
            corner_normals[{f, k}] = V3.new(n[i * 3].to_f64, n[i * 3 + 1].to_f64, n[i * 3 + 2].to_f64).normalize
          end
          face_n = face_normal(f)
          if src.each_with_index.any? { |_, k| (corner_normals[{f, k}] - face_n).length > 1e-3 }
            set_smooth(f, true)
          end
        end
      end
      edges.each do |e|
        adjacent = edge_faces(e)
        next unless adjacent.size == 2
        a, b = edge_vertices(e)
        f0, f1 = adjacent
        i0a, i0b = corner_index!(f0, a), corner_index!(f0, b)
        i1a, i1b = corner_index!(f1, a), corner_index!(f1, b)
        if normals && ((corner_normals[{f0, i0a}] - corner_normals[{f1, i1a}]).length > 1e-4 ||
           (corner_normals[{f0, i0b}] - corner_normals[{f1, i1b}]).length > 1e-4)
          set_hard(e, true)
        end
        if uv_set_count > 0
          ca, cb = corner_attr(f0, i0a), corner_attr(f0, i0b)
          da, db = corner_attr(f1, i1a), corner_attr(f1, i1b)
          if ca.u(0) != da.u(0) || ca.v(0) != da.v(0) || cb.u(0) != db.u(0) || cb.v(0) != db.v(0)
            set_seam(e, true)
          end
        end
      end
    end

    # Converts a runtime mesh (positions, indices, optional UVs, normals and
    # colours).
    def self.from_mesh3d(mesh3d : Graphics::Mesh3D) : Mesh
      from_triangles(mesh3d.positions.to_a, mesh3d.indices.to_a, normals: mesh3d.normals.try(&.to_a),
        uvs: mesh3d.uvs.try { |uv| [uv.to_a.as(Indexable(Float32))] } || [] of Indexable(Float32),
        colors: mesh3d.colors.try(&.to_a))
    end

    # Flattens a model asset's bind pose (node transforms applied, skins
    # and morphs at rest) into one mesh. Each primitive becomes material
    # id equal to its draw index.
    def self.from_model(asset : Model::Asset) : Mesh
      positions = [] of Float32
      normals = [] of Float32
      uvs = [] of Float32
      colors = [] of Float32
      indices = [] of UInt32
      materials = [] of Int32
      has_uv = false
      has_color = false
      draws = asset.pose.draws(gpu_skinning: false)
      has_normal = draws.any? { |d| !d.mesh.normals.nil? }
      draws.each { |d| has_uv ||= !d.mesh.uvs.nil?; has_color ||= !d.mesh.colors.nil? }
      draws.each_with_index do |draw, material|
        m = draw.mesh
        base = (positions.size // 3).to_u32
        xf = Affine.new(StaticArray(Float64, 12).new { |k| draw.transform[k // 4, k % 4].to_f64 })
        inv = draw.transform.inverse_affine_3d?
        pos = m.positions.to_a
        nrm = m.normals.try(&.to_a)
        m.vertex_count.times do |i|
          p = xf.apply(V3.new(pos[i * 3].to_f64, pos[i * 3 + 1].to_f64, pos[i * 3 + 2].to_f64))
          positions << p.x.to_f32 << p.y.to_f32 << p.z.to_f32
          if has_normal
            if (n = nrm) && inv
              x, y, z = n[i * 3], n[i * 3 + 1], n[i * 3 + 2]
              3.times { |r| normals << inv[0, r] * x + inv[1, r] * y + inv[2, r] * z }
            else
              normals << 0_f32 << 0_f32 << 0_f32
            end
          end
          if has_uv
            if uv = m.uvs
              uvs << uv[i * 2] << uv[i * 2 + 1]
            else
              uvs << 0_f32 << 0_f32
            end
          end
          if has_color
            if c = m.colors
              4.times { |k| colors << c[i * 4 + k] }
            else
              4.times { colors << 1_f32 }
            end
          end
        end
        flip = xf.determinant < 0
        idx = m.indices.to_a
        (idx.size // 3).times do |t|
          a, b, c = idx[t * 3], idx[t * 3 + 1], idx[t * 3 + 2]
          b, c = c, b if flip
          indices << base + a << base + b << base + c
          materials << material
        end
      end
      from_triangles(positions, indices, normals: has_normal ? normals : nil, uvs: has_uv ? [uvs.as(Indexable(Float32))] : [] of Indexable(Float32),
        colors: has_color ? colors : nil, materials: materials)
    end
  end
end
