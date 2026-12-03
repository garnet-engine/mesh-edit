module Garnet::MeshEdit
  module Tools
    # Mean value coordinates of *p* relative to polygon *poly* (projected on
    # the plane with *normal*). Points on a corner or an edge get exact
    # vertex or linear weights.
    def self.mean_value_weights(poly : Array(V3), normal : V3, p : V3) : Array(Float64)
      n = poly.size
      nn = normal.length_squared > 0 ? normal.normalize : V3.new(0.0, 0.0, 1.0)
      u = nn.perpendicular
      w = nn.cross(u)
      sx = poly.map { |q| (q - p).dot(u) }
      sy = poly.map { |q| (q - p).dot(w) }
      r = (0...n).map { |i| ::Math.sqrt(sx[i] ** 2 + sy[i] ** 2) }
      scale = r.max
      weights = Array(Float64).new(n, 0.0)
      n.times do |i|
        if r[i] <= scale * 1e-12
          weights[i] = 1.0
          return weights
        end
      end
      tans = Array(Float64).new(n, 0.0)
      n.times do |i|
        j = (i + 1) % n
        area = sx[i] * sy[j] - sy[i] * sx[j]
        dot = sx[i] * sx[j] + sy[i] * sy[j]
        if area.abs <= r[i] * r[j] * 1e-12 && dot < 0
          t = r[i] / (r[i] + r[j])
          weights[i] = 1.0 - t
          weights[j] = t
          return weights
        end
        tans[i] = area.abs <= 1e-300 ? 0.0 : (r[i] * r[j] - dot) / area
      end
      total = 0.0
      n.times do |i|
        weights[i] = (tans[(i - 1) % n] + tans[i]) / r[i]
        total += weights[i]
      end
      if total.abs <= 1e-300 || !total.finite?
        return Array(Float64).new(n, 1.0 / n)
      end
      weights.map(&./(total))
    end

    # Corner attributes of a face snapshot interpolated at point *p*.
    def self.interpolate_attr(points : Array(V3), attrs : Array(CornerAttr), p : V3) : CornerAttr
      normal = V3.zero
      points.size.times do |i|
        a = points[i]
        b = points[(i + 1) % points.size]
        normal += a.cross(b)
      end
      CornerAttr.blend(attrs, mean_value_weights(points, normal, p))
    end

    private record BoundaryHalf, from : Int32, to : Int32, from_attr : CornerAttr, to_attr : CornerAttr, face : Int32

    private def self.region_boundary(mesh : Mesh, faces : Array(Int32)) : Array(BoundaryHalf)
      region = faces.to_set
      result = [] of BoundaryHalf
      faces.each do |f|
        verts = mesh.face_vertices(f)
        edges = mesh.face_edges(f)
        attrs = mesh.face_attrs(f)
        verts.size.times do |i|
          next if mesh.edge_faces(edges[i]).count { |g| region.includes?(g) } >= 2
          j = (i + 1) % verts.size
          result << BoundaryHalf.new(verts[i], verts[j], attrs[i], attrs[j], f)
        end
      end
      result
    end

    # Extrudes *faces* by *distance*.
    #
    # `"region"` keeps connected faces together: region boundary vertices
    # are duplicated, side quads join old and new boundaries, and the
    # region moves along its area-weighted average normal (or *direction*
    # when given). `"individual"` extrudes each face along its own normal.
    # The extruded faces keep their ids; returns the new side faces.
    def self.extrude_faces(mesh : Mesh, faces : Enumerable(Int32), distance : Float64, mode : String = "region",
                           direction : V3? = nil) : Array(Int32)
      raise Error.new("Extrude distance must be finite", "invalid_value") unless distance.finite?
      list = faces.to_a.uniq.sort!
      raise Error.new("Extrude needs at least one face", "invalid_value") if list.empty?
      list.each { |f| mesh.check_face!(f) }
      case mode
      when "region"
        groups = components(list) { |f| mesh.face_edges(f).flat_map { |e| mesh.edge_faces(e) } }
        groups.flat_map { |g| extrude_region(mesh, g, distance, direction) }
      when "individual"
        list.flat_map { |f| extrude_region(mesh, [f], distance, direction) }
      else
        raise Error.new("Extrude mode must be region or individual", "invalid_value")
      end
    end

    private def self.extrude_region(mesh : Mesh, faces : Array(Int32), distance : Float64, direction : V3?) : Array(Int32)
      boundary = region_boundary(mesh, faces)
      raise Error.new("A closed face region has no boundary to extrude", "invalid_operation") if boundary.empty?
      dir = direction.try(&.normalize) || begin
        sum = V3.zero
        faces.each { |f| sum += mesh.face_normal(f) * mesh.face_area(f) }
        sum.normalize
      end
      raise Error.new("Extrude direction is undefined for this region", "invalid_operation") if dir.length_squared == 0
      dup = {} of Int32 => Int32
      boundary.each do |h|
        {h.from, h.to}.each { |v| dup[v] ||= mesh.add_vertex(mesh.position(v)) }
      end
      moved = Set(Int32).new
      faces.each do |f|
        verts = mesh.face_vertices(f).map { |v| dup[v]? || v }
        verts.each { |v| moved << v }
        mesh.set_face(f, verts, mesh.face_attrs(f))
      end
      offset = dir * distance
      moved.to_a.sort!.each { |v| mesh.set_position(v, mesh.position(v) + offset) }
      boundary.map do |h|
        mesh.add_face([h.from, h.to, dup[h.to], dup[h.from]], [h.from_attr, h.to_attr, h.to_attr, h.from_attr],
          material: mesh.material(h.face), smooth: mesh.smooth?(h.face))
      end
    end

    # Extrudes boundary *edges* into new quads, moving the copies by
    # *offset*. `"region"` shares copies between connected edges;
    # `"individual"` copies each edge separately. Returns the new faces.
    def self.extrude_edges(mesh : Mesh, edges : Enumerable(Int32), offset : V3, mode : String = "region") : Array(Int32)
      raise Error.new("Extrude offset must be finite", "invalid_value") unless offset.finite?
      raise Error.new("Edge extrude mode must be region or individual", "invalid_value") unless {"region", "individual"}.includes?(mode)
      list = edges.to_a.uniq.sort!
      raise Error.new("Extrude needs at least one edge", "invalid_value") if list.empty?
      list.each do |e|
        mesh.check_edge!(e)
        raise Error.new("Edge #{e} is not a boundary edge; only boundary edges extrude", "invalid_operation") unless mesh.boundary_edge?(e)
      end
      shared = {} of Int32 => Int32
      list.map do |e|
        f = mesh.edge_faces(e)[0]
        a, b = mesh.edge_direction_in(f, e)
        aa = mesh.corner_attr(f, mesh.corner_index!(f, a))
        ba = mesh.corner_attr(f, mesh.corner_index!(f, b))
        copy = ->(v : Int32) do
          if mode == "region"
            shared[v] ||= mesh.add_vertex(mesh.position(v) + offset)
          else
            mesh.add_vertex(mesh.position(v) + offset)
          end
        end
        ca = copy.call(a)
        cb = copy.call(b)
        mesh.add_face([b, a, ca, cb], [ba, aa, aa, ba], material: mesh.material(f), smooth: mesh.smooth?(f))
      end
    end

    # Insets *faces* by *thickness* and lifts the inner faces by *depth*
    # along the local normal. `"region"` insets the boundary of each
    # connected region; `"individual"` insets each face. Inner faces keep
    # their ids; returns the new rim quads.
    def self.inset(mesh : Mesh, faces : Enumerable(Int32), thickness : Float64, depth : Float64 = 0.0,
                   mode : String = "region") : Array(Int32)
      raise Error.new("Inset thickness and depth must be finite", "invalid_value") unless thickness.finite? && depth.finite?
      list = faces.to_a.uniq.sort!
      raise Error.new("Inset needs at least one face", "invalid_value") if list.empty?
      list.each { |f| mesh.check_face!(f) }
      case mode
      when "region"
        groups = components(list) { |f| mesh.face_edges(f).flat_map { |e| mesh.edge_faces(e) } }
        groups.flat_map { |g| inset_region(mesh, g, thickness, depth) }
      when "individual"
        list.flat_map { |f| inset_region(mesh, [f], thickness, depth) }
      else
        raise Error.new("Inset mode must be region or individual", "invalid_value")
      end
    end

    private def self.inset_region(mesh : Mesh, faces : Array(Int32), thickness : Float64, depth : Float64) : Array(Int32)
      boundary = region_boundary(mesh, faces)
      raise Error.new("A closed face region has no boundary to inset", "invalid_operation") if boundary.empty?
      outgoing = {} of Int32 => BoundaryHalf
      incoming = {} of Int32 => BoundaryHalf
      boundary.each do |h|
        raise Error.new("Inset region boundary touches itself at vertex #{h.from}", "non_manifold") if outgoing.has_key?(h.from)
        outgoing[h.from] = h
        incoming[h.to] = h
      end
      region = faces.to_set
      snapshot = faces.to_h { |f| {f, {mesh.face_vertices(f).map { |v| mesh.position(v) }, mesh.face_attrs(f)}} }
      inner = {} of Int32 => Int32
      inner_pos = {} of Int32 => V3
      outgoing.keys.sort!.each do |v|
        out_h = outgoing[v]
        in_h = incoming[v]? || raise Error.new("Inset region boundary is open at vertex #{v}", "non_manifold")
        normal = V3.zero
        mesh.vertex_faces(v).each { |f| normal += mesh.face_normal(f) * mesh.face_area(f) if region.includes?(f) }
        normal = normal.normalize
        p = mesh.position(v)
        d_in = (p - mesh.position(in_h.from)).normalize
        d_out = (mesh.position(out_h.to) - p).normalize
        in1 = normal.cross(d_in).normalize
        in2 = normal.cross(d_out).normalize
        bis = (in1 + in2).normalize
        bis = in1 if bis.length_squared == 0
        cos = {bis.dot(in1), 0.1}.max
        q = p + bis * (thickness / cos) + normal * depth
        inner_pos[v] = q
        inner[v] = mesh.add_vertex(q)
      end
      faces.each do |f|
        pts, attrs = snapshot[f]
        verts = mesh.face_vertices(f)
        new_attrs = verts.map_with_index do |v, i|
          inner.has_key?(v) ? interpolate_attr(pts, attrs, inner_pos[v]) : attrs[i]
        end
        mesh.set_face(f, verts.map { |v| inner[v]? || v }, new_attrs)
      end
      boundary.map do |h|
        verts = mesh.face_vertices(h.face)
        ia = verts.index(inner[h.from]).try { |i| mesh.corner_attr(h.face, i) } || h.from_attr
        ib = verts.index(inner[h.to]).try { |i| mesh.corner_attr(h.face, i) } || h.to_attr
        mesh.add_face([h.from, h.to, inner[h.to], inner[h.from]], [h.from_attr, h.to_attr, ib, ia],
          material: mesh.material(h.face), smooth: mesh.smooth?(h.face))
      end
    end
  end
end
