module Garnet::MeshEdit
  module Tools
    # Splits face *f* along the chord between its vertices *a* and *b*
    # (which must not be neighbours). *f* keeps the part from *a* to *b*;
    # returns the id of the other part.
    def self.split_face(mesh : Mesh, f : Int32, a : Int32, b : Int32) : Int32
      verts = mesh.face_vertices(f)
      attrs = mesh.face_attrs(f)
      n = verts.size
      i = verts.index(a) || raise Error.new("Vertex #{a} is not in face #{f}", "unknown_element")
      j = verts.index(b) || raise Error.new("Vertex #{b} is not in face #{f}", "unknown_element")
      if (i - j).abs == 1 || (i - j).abs == n - 1 || i == j
        raise Error.new("Cannot split face #{f} along an existing edge", "invalid_operation")
      end
      first_v = [] of Int32
      first_a = [] of CornerAttr
      k = i
      loop do
        first_v << verts[k]
        first_a << attrs[k]
        break if k == j
        k = (k + 1) % n
      end
      second_v = [] of Int32
      second_a = [] of CornerAttr
      k = j
      loop do
        second_v << verts[k]
        second_a << attrs[k]
        break if k == i
        k = (k + 1) % n
      end
      mesh.set_face(f, first_v, first_a)
      mesh.add_face(second_v, second_a, material: mesh.material(f), smooth: mesh.smooth?(f))
    end

    # Inserts *points* (vertex ids ordered from *from* to *to*) into every
    # face using edge (*from*, *to*), interpolating corner attributes, and
    # copies the edge's flags onto the pieces.
    def self.insert_on_edge(mesh : Mesh, from : Int32, to : Int32, points : Array(Int32), params : Array(Float64)) : Nil
      e = mesh.edge_between(from, to) || raise Error.new("No edge between #{from} and #{to}", "unknown_element")
      seam, hard, crease = mesh.seam?(e), mesh.hard?(e), mesh.crease(e)
      mesh.edge_faces(e).each do |f|
        verts = mesh.face_vertices(f)
        attrs = mesh.face_attrs(f)
        n = verts.size
        nv = [] of Int32
        na = [] of CornerAttr
        n.times do |i|
          nv << verts[i]
          na << attrs[i]
          j = (i + 1) % n
          if verts[i] == from && verts[j] == to
            points.each_with_index do |p, k|
              nv << p
              na << attrs[i].lerp(attrs[j], params[k])
            end
          elsif verts[i] == to && verts[j] == from
            points.reverse.each_with_index do |p, k|
              nv << p
              na << attrs[i].lerp(attrs[j], 1.0 - params[points.size - 1 - k])
            end
          end
        end
        mesh.set_face(f, nv, na)
      end
      chain = [from] + points + [to]
      (chain.size - 1).times do |k|
        piece = mesh.edge_between!(chain[k], chain[k + 1])
        mesh.set_seam(piece, true) if seam
        mesh.set_hard(piece, true) if hard
        mesh.set_crease(piece, crease) if crease > 0
      end
    end

    # The edge ring through *edge*: oriented edges `{edge, p, q}` across
    # consecutive quads (corresponding ends line up) and the quads crossed.
    def self.edge_ring(mesh : Mesh, edge : Int32) : Tuple(Array(Tuple(Int32, Int32, Int32)), Array(Int32))
      mesh.check_edge!(edge)
      p, q = mesh.edge_vertices(edge)
      seen = Set(Int32).new
      start = {edge, p, q}
      sides = mesh.edge_faces(edge)
      forward = [] of Tuple(Int32, Int32, Int32)
      backward = [] of Tuple(Int32, Int32, Int32)
      forward_faces = [] of Int32
      backward_faces = [] of Int32
      closed = false
      sides.first(2).each_with_index do |face, side|
        out_edges = side == 0 ? forward : backward
        out_faces = side == 0 ? forward_faces : backward_faces
        cur = start
        f = face
        loop do
          break unless mesh.face_size(f) == 4
          if seen.includes?(f)
            closed = true
            break
          end
          seen << f
          out_faces << f
          verts = mesh.face_vertices(f)
          _, cp, cq = cur
          k = (0...4).find! { |i| {verts[i], verts[(i + 1) % 4]}.in?({ {cp, cq}, {cq, cp} }) }
          np, nq = verts[k] == cp ? {verts[(k + 3) % 4], verts[(k + 2) % 4]} : {verts[(k + 2) % 4], verts[(k + 3) % 4]}
          ne = mesh.edge_between!(np, nq)
          if ne == edge
            closed = true
            break
          end
          cur = {ne, np, nq}
          out_edges << cur
          adjacent = mesh.edge_faces(ne)
          break unless adjacent.size == 2
          f = adjacent[0] == f ? adjacent[1] : adjacent[0]
        end
        break if closed
      end
      {backward.reverse + [start] + forward, backward_faces.reverse + forward_faces}
    end

    # Cuts *cuts* evenly spaced loops through the quad ring of *edge*. With
    # one cut, *factor* in -1..1 slides it toward either end. Returns the
    # new faces.
    def self.loop_cut(mesh : Mesh, edge : Int32, cuts : Int32 = 1, factor : Float64 = 0.0) : Array(Int32)
      raise Error.new("Loop cut count must be within 1..256", "out_of_range") unless 1 <= cuts <= 256
      raise Error.new("Loop cut factor must be within -1..1", "out_of_range") unless factor.finite? && -1 <= factor <= 1
      ring, ring_faces = edge_ring(mesh, edge)
      raise Error.new("Edge #{edge} has no quad ring to cut", "invalid_operation") if ring_faces.empty?
      params = if cuts == 1
                 [(1.0 + factor) * 0.5]
               else
                 (1..cuts).map { |i| i / (cuts + 1) }
               end
      inserted = ring.map do |(_, p, q)|
        pts = params.map { |t| mesh.add_vertex(mesh.position(p).lerp(mesh.position(q), t)) }
        insert_on_edge(mesh, p, q, pts, params)
        pts
      end
      index = ring.each_with_index.to_h { |(e, _, _), i| {e, i} }
      new_faces = [] of Int32
      ring_faces.each do |f|
        verts = mesh.face_vertices(f)
        hits = (0...ring.size).select { |i| inserted[i].all? { |v| verts.includes?(v) } }
        next unless hits.size == 2
        a, b = inserted[hits[0]], inserted[hits[1]]
        pieces = [f]
        cuts.times do |c|
          piece = pieces.find! { |g| mesh.face_vertices(g).includes?(a[c]) && mesh.face_vertices(g).includes?(b[c]) }
          created = split_face(mesh, piece, a[c], b[c])
          pieces << created
          new_faces << created
        end
      end
      index.clear
      new_faces
    end

    # Cuts *faces* (all faces when empty) along the plane through *point*
    # with *normal*: crossing edges get new vertices and faces split along
    # the plane. *clear* `"above"` or `"below"` then deletes the faces on
    # that side (the side *normal* points to is above). Returns the new
    # vertices on the cut.
    def self.knife_plane(mesh : Mesh, faces : Enumerable(Int32), point : V3, normal : V3, clear : String = "none") : Array(Int32)
      n = normal.normalize
      raise Error.new("Knife plane normal must be nonzero", "invalid_value") if n.length_squared == 0 || !point.finite?
      raise Error.new("Knife clear must be none, above or below", "invalid_value") unless {"none", "above", "below"}.includes?(clear)
      list = faces.to_a.uniq.sort!
      list = mesh.faces if list.empty?
      list.each { |f| mesh.check_face!(f) }
      lo, hi = bounds_of(mesh, list)
      eps = {(hi - lo).length * 1e-9, 1e-12}.max
      dist = {} of Int32 => Float64
      list.each { |f| mesh.face_vertices(f).each { |v| dist[v] ||= (mesh.position(v) - point).dot(n) } }
      side = ->(v : Int32) { d = dist[v]; d > eps ? 1 : (d < -eps ? -1 : 0) }
      on_plane = Set(Int32).new
      dist.each_key { |v| on_plane << v if side.call(v) == 0 }
      crossing = list.flat_map { |f| mesh.face_edges(f) }.uniq!.sort!.select do |e|
        a, b = mesh.edge_vertices(e)
        side.call(a) * side.call(b) < 0
      end
      created = [] of Int32
      crossing.each do |e|
        a, b = mesh.edge_vertices(e)
        t = dist[a] / (dist[a] - dist[b])
        v = mesh.add_vertex(mesh.position(a).lerp(mesh.position(b), t))
        dist[v] = 0.0
        on_plane << v
        created << v
        insert_on_edge(mesh, a, b, [v], [t])
      end
      pieces_all = [] of Int32
      list.each do |f|
        pieces = [f]
        verts = mesh.face_vertices(f)
        sides = verts.map { |v| side.call(v) }
        unless sides.includes?(1) && sides.includes?(-1)
          pieces_all << f
          next
        end
        fn = mesh.face_normal(f)
        axis = n.cross(fn).normalize
        hits = verts.select { |v| on_plane.includes?(v) }.sort_by! { |v| {mesh.position(v).dot(axis), v} }
        (hits.size // 2).times do |k|
          a, b = hits[k * 2], hits[k * 2 + 1]
          piece = pieces.find { |g| mesh.face_vertices(g).includes?(a) && mesh.face_vertices(g).includes?(b) }
          next unless piece
          pv = mesh.face_vertices(piece)
          ia, ib = pv.index!(a), pv.index!(b)
          next if (ia - ib).abs == 1 || (ia - ib).abs == pv.size - 1
          mid = (mesh.position(a) + mesh.position(b)) * 0.5
          next unless inside_polygon?(pv.map { |v| mesh.position(v) }, fn, mid)
          pieces << split_face(mesh, piece, a, b)
        end
        pieces_all.concat(pieces)
      end
      unless clear == "none"
        want = clear == "above" ? 1 : -1
        doomed = pieces_all.select do |f|
          mesh.face?(f) && mesh.face_vertices(f).all? { |v| side.call(v) == want || side.call(v) == 0 } &&
            mesh.face_vertices(f).any? { |v| side.call(v) == want }
        end
        delete_faces(mesh, doomed)
      end
      created.select { |v| mesh.vertex?(v) }
    end

    # Point-in-polygon test in the polygon's plane (even-odd rule).
    def self.inside_polygon?(points : Array(V3), normal : V3, p : V3) : Bool
      u = normal.perpendicular
      w = normal.cross(u)
      px, py = p.dot(u), p.dot(w)
      inside = false
      n = points.size
      n.times do |i|
        ax, ay = points[i].dot(u), points[i].dot(w)
        bx, by = points[(i + 1) % n].dot(u), points[(i + 1) % n].dot(w)
        if (ay > py) != (by > py)
          x = ax + (py - ay) / (by - ay) * (bx - ax)
          inside = !inside if px < x
        end
      end
      inside
    end

    # Joins two closed boundary loops (selected by any of their edges) with
    # a ring of quads. Both loops need the same vertex count; the rotation
    # that minimizes the summed squared distance is used, plus *twist*.
    # Returns the new faces.
    def self.bridge_loops(mesh : Mesh, edges : Enumerable(Int32), twist : Int32 = 0) : Array(Int32)
      loops = boundary_loops(mesh, edges)
      raise Error.new("Bridge needs edges from exactly two boundary loops", "invalid_operation") unless loops.size == 2
      a, b = loops
      raise Error.new("Bridged loops need the same vertex count (#{a.size} vs #{b.size})", "invalid_operation") unless a.size == b.size
      raise Error.new("Bridged loops must not share vertices", "invalid_operation") unless (a & b).empty?
      n = a.size
      best = 0
      best_cost = Float64::INFINITY
      n.times do |off|
        cost = 0.0
        n.times { |i| cost += (mesh.position(a[i]) - mesh.position(b[(off - i) % n])).length_squared }
        if cost < best_cost - 1e-12
          best_cost = cost
          best = off
        end
      end
      off = best + twist
      attr_of = ->(v : Int32) do
        f = mesh.vertex_faces(v)[0]
        mesh.corner_attr(f, mesh.corner_index!(f, v))
      end
      material = mesh.material(mesh.vertex_faces(a[0])[0])
      (0...n).map do |i|
        verts = [a[i], a[(i + 1) % n], b[(off - i - 1) % n], b[(off - i) % n]]
        mesh.add_face(verts, verts.map { |v| attr_of.call(v) }, material: material)
      end
    end
  end
end
