module Garnet::MeshEdit
  module Tools
    # One level of Catmull-Clark subdivision over the whole mesh (or linear
    # subdivision when *smooth* is false).
    #
    # Every n-gon becomes n quads. Boundary and non-manifold edges and
    # edges with crease 1 follow the sharp rules (edge midpoints; crease
    # and corner vertex rules); fractional creases blend the smooth and
    # sharp results. Original vertices keep their ids and each face keeps
    # its id for its first quad. UVs and colours are subdivided linearly,
    # and child edges inherit seam, hard and crease flags.
    def self.subdivide(mesh : Mesh, smooth : Bool = true) : Array(Int32)
      faces = mesh.faces
      raise Error.new("Nothing to subdivide", "invalid_operation") if faces.empty?
      edges = mesh.edges
      verts = mesh.vertices.select { |v| mesh.vertex_use_count(v) > 0 }
      fv = faces.to_h { |f| {f, mesh.face_vertices(f)} }
      fe = faces.to_h { |f| {f, mesh.face_edges(f)} }
      fa = faces.to_h { |f| {f, mesh.face_attrs(f)} }
      face_point = faces.to_h do |f|
        sum = V3.zero
        fv[f].each { |v| sum += mesh.position(v) }
        {f, sum / fv[f].size}
      end
      sharpness = ->(e : Int32) { mesh.edge_face_count(e) == 2 ? mesh.crease(e).to_f64 : 1.0 }
      edge_point = edges.to_h do |e|
        a, b = mesh.edge_vertices(e)
        mid = (mesh.position(a) + mesh.position(b)) * 0.5
        s = sharpness.call(e)
        pos = if !smooth || s >= 1.0
                mid
              else
                f0, f1 = mesh.edge_faces(e)
                soft = (mesh.position(a) + mesh.position(b) + face_point[f0] + face_point[f1]) * 0.25
                soft.lerp(mid, s)
              end
        {e, pos}
      end
      vertex_point = {} of Int32 => V3
      if smooth
        verts.each do |v|
          p = mesh.position(v)
          ves = mesh.vertex_edges(v)
          vfs = mesh.vertex_faces(v)
          sharp = ves.select { |e| sharpness.call(e) > 0 }
          boundary = ves.any? { |e| mesh.edge_face_count(e) != 2 }
          n = ves.size
          soft = if boundary || n < 3
                   p
                 else
                   q = V3.zero
                   vfs.each { |f| q += face_point[f] }
                   q = q / vfs.size
                   r = V3.zero
                   ves.each { |e| r += (mesh.position(mesh.edge_other(e, v)) + p) * 0.5 }
                   r = r / n
                   (q + r * 2.0 + p * (n - 3)) / n
                 end
          hard = case sharp.size
                 when 0, 1 then soft
                 when 2
                   (p * 6.0 + mesh.position(mesh.edge_other(sharp[0], v)) + mesh.position(mesh.edge_other(sharp[1], v))) / 8.0
                 else p
                 end
          weight = if boundary
                     1.0
                   elsif sharp.size < 2
                     0.0
                   else
                     sharp.sum { |e| sharpness.call(e) } / sharp.size
                   end
          vertex_point[v] = soft.lerp(hard, weight)
        end
      end
      flags = edges.to_h { |e| {e, {mesh.seam?(e), mesh.hard?(e), mesh.crease(e)}} }
      edge_ends = edges.to_h { |e| {e, mesh.edge_vertices(e)} }
      verts.each { |v| mesh.set_position(v, vertex_point[v]) } if smooth
      edge_vertex = edges.to_h { |e| {e, mesh.add_vertex(edge_point[e])} }
      face_vertex = faces.to_h { |f| {f, mesh.add_vertex(face_point[f])} }
      result = [] of Int32
      faces.each do |f|
        vs, es, attrs = fv[f], fe[f], fa[f]
        n = vs.size
        center = CornerAttr.blend(attrs, Array(Float64).new(n, 1.0 / n))
        material, is_smooth = mesh.material(f), mesh.smooth?(f)
        quads = (0...n).map do |i|
          prev = (i - 1) % n
          {[vs[i], edge_vertex[es[i]], face_vertex[f], edge_vertex[es[prev]]],
           [attrs[i], attrs[i].lerp(attrs[(i + 1) % n], 0.5), center, attrs[prev].lerp(attrs[i], 0.5)]}
        end
        mesh.set_face(f, quads[0][0], quads[0][1])
        result << f
        quads[1..].each { |(qv, qa)| result << mesh.add_face(qv, qa, material: material, smooth: is_smooth) }
      end
      flags.each do |e, (seam, hard, crease)|
        next unless seam || hard || crease > 0
        a, b = edge_ends[e]
        {a, b}.each do |end_v|
          child = mesh.edge_between!(end_v, edge_vertex[e])
          mesh.set_seam(child, true) if seam
          mesh.set_hard(child, true) if hard
          mesh.set_crease(child, crease) if crease > 0
        end
      end
      result
    end
  end
end
