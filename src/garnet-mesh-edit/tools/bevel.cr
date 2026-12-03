module Garnet::MeshEdit
  module Tools
    # Point on the conic arc from *l* to *r* tangent to the lines through
    # the corner *c* (a circle when |cl| = |cr|), at parameter *t*.
    def self.profile_point(l : V3, r : V3, c : V3, t : Float64) : V3
      a = (l - c).normalize
      b = (r - c).normalize
      return l.lerp(r, t) if a.length_squared == 0 || b.length_squared == 0
      alpha = ::Math.acos(a.dot(b).clamp(-1.0, 1.0))
      w = ::Math.sin(alpha * 0.5)
      b0 = (1 - t) ** 2
      b1 = 2 * t * (1 - t) * w
      b2 = t ** 2
      (l * b0 + c * b1 + r * b2) / (b0 + b1 + b2)
    end

    private record Sector, faces : Array(Int32), out_edge : Int32, in_edge : Int32, inner : Array(Int32)

    private class BevelState
      getter bv = {} of Tuple(Int32, Int32) => Int32
      getter inserts = {} of Tuple(Int32, Int32) => Array(Tuple(Int32, Int32))
      getter chains = {} of Tuple(Int32, Int32, Int32) => Array(Int32)
      getter caps = [] of Tuple(Int32, Array(Tuple(Int32, Int32)))
      getter terminals = [] of Tuple(Int32, Int32, Int32, Int32, Int32)
      getter snapshot = {} of Int32 => Tuple(Array(V3), Array(CornerAttr))
      # Terminal vertices whose two slid vertices lie in line with them (a
      # flat or straight strip end): their chain is straight and passes
      # through the vertex itself instead of closing with a filler face.
      getter straight = Set(Int32).new

      def initialize(@mesh : Mesh, @segments : Int32)
      end

      def snap(f : Int32) : Nil
        @snapshot[f] ||= {@mesh.face_vertices(f).map { |v| @mesh.position(v) }, @mesh.face_attrs(f)}
      end

      def attr_at(f : Int32, p : V3) : CornerAttr
        pts, attrs = @snapshot[f]
        Tools.interpolate_attr(pts, attrs, p)
      end

      # Vertices from boundvert *from* to *to* around corner vertex *v*.
      def chain(v : Int32, corner : V3, from : Int32, to : Int32) : Array(Int32)
        lo, hi = from < to ? {from, to} : {to, from}
        ids = @chains[{v, lo, hi}] ||= begin
          l = @mesh.position(lo)
          r = @mesh.position(hi)
          list = [lo]
          if @straight.includes?(v)
            (1...@segments).each do |j|
              list << (2 * j == @segments ? v : @mesh.add_vertex(l.lerp(r, j / @segments)))
            end
          else
            (1...@segments).each { |j| list << @mesh.add_vertex(Tools.profile_point(l, r, corner, j / @segments)) }
          end
          list << hi
          list
        end
        from == lo ? ids : ids.reverse
      end
    end

    # Bevels manifold *edges* by *width* with *segments* profile segments.
    #
    # Around each affected vertex the faces split into sectors at bevelled
    # edges; each sector gets one new vertex, placed where the offset lines
    # meet (single-face sectors) or slid along an unbevelled edge. A vertex
    # where only one bevelled edge ends slides two vertices along the
    # neighbouring edges and closes the strip end with a filler face (merged
    # into the opposite face at valence three). Where three or more bevelled
    # edges meet, the hole is closed with one n-gon. Width is not clamped:
    # widths beyond the adjacent edges overlap. Returns the new faces.
    def self.bevel_edges(mesh : Mesh, edges : Enumerable(Int32), width : Float64, segments : Int32 = 1) : Array(Int32)
      raise Error.new("Bevel width must be positive and finite", "out_of_range") unless width.finite? && width > 0
      raise Error.new("Bevel segments must be within 1..64", "out_of_range") unless 1 <= segments <= 64
      list = edges.to_a.uniq.sort!
      raise Error.new("Bevel needs at least one edge", "invalid_value") if list.empty?
      list.each do |e|
        mesh.check_edge!(e)
        faces = mesh.edge_faces(e)
        unless faces.size == 2 && mesh.edge_direction_in(faces[0], e) != mesh.edge_direction_in(faces[1], e)
          raise Error.new("Edge #{e} must be manifold and consistently oriented to bevel", "non_manifold")
        end
      end
      beveled = list.to_set
      verts = list.flat_map { |e| mesh.edge_vertices(e).to_a }.uniq!.sort!
      state = BevelState.new(mesh, segments)
      corners = {} of Int32 => V3
      verts.each do |v|
        corners[v] = mesh.position(v)
        mesh.vertex_faces(v).each { |f| state.snap(f) }
      end
      strips = list.map do |e|
        f0, f1 = mesh.edge_faces(e)
        v0, v1 = mesh.edge_direction_in(f0, e)
        {f0, f1, v0, v1}
      end
      verts.each { |v| plan_bevel_vertex(mesh, state, v, beveled, width) }
      new_faces = [] of Int32
      # Rewrite every face around the bevelled vertices.
      affected = verts.flat_map { |v| mesh.vertex_faces(v) }.uniq!.sort!
      affected.each do |f|
        fv = mesh.face_vertices(f)
        fa = mesh.face_attrs(f)
        nv = [] of Int32
        na = [] of CornerAttr
        n = fv.size
        n.times do |i|
          u = fv[i]
          ins = state.inserts[{f, u}]? || [] of Tuple(Int32, Int32)
          ins.each do |(b, x)|
            if fv[(i - 1) % n] == x
              nv << b
              na << state.attr_at(f, mesh.position(b))
            end
          end
          if b = state.bv[{u, f}]?
            nv << b
            na << state.attr_at(f, mesh.position(b))
          else
            nv << u
            na << fa[i]
          end
          ins.each do |(b, x)|
            if fv[(i + 1) % n] == x
              nv << b
              na << state.attr_at(f, mesh.position(b))
            end
          end
        end
        mesh.set_face(f, nv, na)
      end
      # Strips.
      strips.each do |(a_face, b_face, v0, v1)|
        p0 = state.chain(v0, corners[v0], state.bv[{v0, a_face}], state.bv[{v0, b_face}])
        p1 = state.chain(v1, corners[v1], state.bv[{v1, a_face}], state.bv[{v1, b_face}])
        a0 = state.attr_at(a_face, mesh.position(p0[0]))
        b0 = state.attr_at(b_face, mesh.position(p0[-1]))
        a1 = state.attr_at(a_face, mesh.position(p1[0]))
        b1 = state.attr_at(b_face, mesh.position(p1[-1]))
        segments.times do |j|
          t0 = j / segments
          t1 = (j + 1) / segments
          new_faces << mesh.add_face([p1[j], p0[j], p0[j + 1], p1[j + 1]],
            [a1.lerp(b1, t0), a0.lerp(b0, t0), a0.lerp(b0, t1), a1.lerp(b1, t1)],
            material: mesh.material(a_face), smooth: mesh.smooth?(a_face))
        end
      end
      # Caps where three or more bevelled edges meet.
      state.caps.each do |(v, pairs)|
        ring = [] of Int32
        ring_attrs = [] of CornerAttr
        pairs.each do |(b_face, a_face)|
          chain = state.chain(v, corners[v], state.bv[{v, b_face}], state.bv[{v, a_face}])
          ab = state.attr_at(b_face, mesh.position(chain[0]))
          aa = state.attr_at(a_face, mesh.position(chain[-1]))
          chain[0...-1].each_with_index do |id, j|
            ring << id
            ring_attrs << ab.lerp(aa, j / segments)
          end
        end
        new_faces << mesh.add_face(ring, ring_attrs, material: mesh.material(pairs[0][1]), smooth: mesh.smooth?(pairs[0][1]))
      end
      # Strip ends where a single bevelled edge stops.
      state.terminals.each do |(v, f_before, f_after, opposite, valence)|
        chain = state.chain(v, corners[v], state.bv[{v, f_before}], state.bv[{v, f_after}])
        if state.straight.includes?(v)
          close_straight_terminal(mesh, v, chain, segments)
          next
        end
        ring = chain + [v]
        a0 = state.attr_at(f_before, mesh.position(chain[0]))
        a1 = state.attr_at(f_after, mesh.position(chain[-1]))
        attrs = ring.map_with_index do |id, j|
          id == v ? state.attr_at(opposite, corners[v]) : a0.lerp(a1, j / segments)
        end
        filler = mesh.add_face(ring, attrs, material: mesh.material(opposite), smooth: mesh.smooth?(opposite))
        if valence == 3
          merge_region(mesh, [opposite, filler], Set{v})
        else
          new_faces << filler
        end
      end
      verts.each { |v| mesh.remove_vertex(v) if mesh.vertex?(v) && mesh.vertex_use_count(v) == 0 }
      new_faces.select { |f| mesh.face?(f) }
    end

    # Joins straight terminal *v* into the strip end: the end edge runs
    # through *v* in line with the faces on either side, so *v* goes into
    # the middle strip face (odd *segments*) and the chain points go into
    # the side faces' edges, keeping the surface closed without a filler.
    private def self.close_straight_terminal(mesh : Mesh, v : Int32, chain : Array(Int32), segments : Int32) : Nil
      k = segments // 2
      path = segments.odd? ? chain[0..k] + [v] + chain[(k + 1)..] : chain
      split_edge_path(mesh, [chain[k], v, chain[k + 1]]) if segments.odd?
      vi = path.index!(v)
      split_edge_path(mesh, path[0..vi])
      split_edge_path(mesh, path[vi..])
    end

    # Inserts `path[1...-1]` into every face using the edge between the
    # path's ends, interpolating corner attributes along the edge.
    private def self.split_edge_path(mesh : Mesh, path : Array(Int32)) : Nil
      return if path.size <= 2
      a, b = path[0], path[-1]
      e = mesh.edge_between(a, b) || return
      inner = path[1...-1]
      mesh.edge_faces(e).each do |f|
        verts = mesh.face_vertices(f)
        attrs = mesh.face_attrs(f)
        n = verts.size
        i = (0...n).find! { |j| {verts[j], verts[(j + 1) % n]}.in?({a, b}, {b, a}) }
        from, to = verts[i], verts[(i + 1) % n]
        ids = from == a ? inner : inner.reverse
        pa, pb = mesh.position(from), mesh.position(to)
        len = {(pb - pa).length, 1e-300}.max
        new_attrs = ids.map { |id| attrs[i].lerp(attrs[(i + 1) % n], (mesh.position(id) - pa).length / len) }
        mesh.set_face(f, verts[0..i] + ids + verts[(i + 1)..], attrs[0..i] + new_attrs + attrs[(i + 1)..])
      end
    end

    private def self.plan_bevel_vertex(mesh : Mesh, state : BevelState, v : Int32, beveled : Set(Int32), width : Float64) : Nil
      fan = mesh.vertex_fan(v)
      m = fan.size
      fan_faces = fan.map(&.[0])
      e_in = fan.map { |(f, i)| mesh.face_edges(f)[(i - 1) % mesh.face_size(f)] }
      e_out = fan.map { |(f, i)| mesh.face_edges(f)[i] }
      closed = m > 1 && e_in[m - 1] == e_out[0] && mesh.edge_face_count(e_out[0]) == 2
      bev = (0...m).select { |k| beveled.includes?(e_in[k]) }
      p = mesh.position(v)
      dir = ->(e : Int32) { (mesh.position(mesh.edge_other(e, v)) - p).normalize }
      sin_between = ->(a : Int32, b : Int32) { {dir.call(a).cross(dir.call(b)).length, 0.05}.max }
      if closed && bev.size == 1
        b = bev[0]
        raise Error.new("Vertex #{v} needs three faces to end a bevel", "invalid_operation") if m < 3
        fa = fan_faces[b]
        fb = fan_faces[(b + 1) % m]
        ea = e_in[(b - 1) % m]
        eb = e_in[(b + 1) % m]
        eb_bev = e_in[b]
        ba = mesh.add_vertex(p + dir.call(ea) * (width / sin_between.call(eb_bev, ea)))
        bb = mesh.add_vertex(p + dir.call(eb) * (width / sin_between.call(eb_bev, eb)))
        state.bv[{v, fa}] = ba
        state.bv[{v, fb}] = bb
        ga = fan_faces[(b - 1) % m]
        gb = fan_faces[(b + 2) % m]
        (state.inserts[{ga, v}] ||= [] of Tuple(Int32, Int32)) << {ba, mesh.edge_other(ea, v)}
        (state.inserts[{gb, v}] ||= [] of Tuple(Int32, Int32)) << {bb, mesh.edge_other(eb, v)}
        state.snap(ga)
        state.snap(gb)
        state.terminals << {v, fa, fb, ga, m}
        state.straight << v if m > 3 && dir.call(ea).dot(dir.call(eb)) < -0.9999
        return
      end
      sectors = [] of Sector
      if closed
        bev.each_with_index do |b, i|
          nb = bev[(i + 1) % bev.size]
          count = (nb - b) % m
          count = m if count == 0
          idx = (1..count).map { |k| (b + k) % m }
          sectors << Sector.new(idx.map { |k| fan_faces[k] }, e_in[b], e_in[nb], idx[0...-1].map { |k| e_in[k] })
        end
      else
        start = 0
        (bev + [m - 1]).uniq.each do |b|
          idx = (start..b).to_a
          out_edge = start == 0 ? e_out[0] : e_in[start - 1]
          sectors << Sector.new(idx.map { |k| fan_faces[k] }, out_edge, e_in[b], idx[0...-1].map { |k| e_in[k] })
          start = b + 1
        end
      end
      sectors.each do |s|
        out_bev = beveled.includes?(s.out_edge)
        in_bev = beveled.includes?(s.in_edge)
        next unless out_bev || in_bev
        pos = if s.faces.size == 1 && out_bev && in_bev
                d1 = dir.call(s.out_edge)
                d2 = dir.call(s.in_edge)
                sn = d1.cross(d2).length
                if sn > 1e-6
                  p + (d1 + d2) * (width / sn)
                else
                  p + mesh.face_normal(s.faces[0]).cross(d1).normalize * width
                end
              else
                slide = if s.inner.empty?
                          out_bev ? s.in_edge : s.out_edge
                        elsif out_bev && in_bev
                          s.inner[(s.inner.size - 1) // 2]
                        elsif out_bev
                          s.inner[0]
                        else
                          s.inner[-1]
                        end
                sides = [] of Int32
                sides << s.out_edge if out_bev
                sides << s.in_edge if in_bev
                dist = sides.sum { |b| width / sin_between.call(slide, b) } / sides.size
                p + dir.call(slide) * dist
              end
        id = mesh.add_vertex(pos)
        s.faces.each { |f| state.bv[{v, f}] = id }
      end
      if closed && bev.size >= 3
        state.caps << {v, bev.map { |b| {fan_faces[b], fan_faces[(b + 1) % m]} }}
      end
    end

    # Bevels (chamfers) vertices: each incident edge is cut *width* from the
    # vertex, each face corner becomes a cut (curved with *segments* > 1),
    # and an n-gon closes the hole. Returns the cap faces.
    def self.bevel_vertices(mesh : Mesh, vertices : Enumerable(Int32), width : Float64, segments : Int32 = 1) : Array(Int32)
      raise Error.new("Bevel width must be positive and finite", "out_of_range") unless width.finite? && width > 0
      raise Error.new("Bevel segments must be within 1..64", "out_of_range") unless 1 <= segments <= 64
      list = vertices.to_a.uniq.sort!
      raise Error.new("Bevel needs at least one vertex", "invalid_value") if list.empty?
      list.each { |v| mesh.check_vertex!(v) }
      selected = list.to_set
      list.each do |v|
        mesh.vertex_edges(v).each do |e|
          limit = selected.includes?(mesh.edge_other(e, v)) ? mesh.edge_length(e) / 2 : mesh.edge_length(e)
          raise Error.new("Bevel width #{width} overlaps edge #{e}", "out_of_range") unless width < limit
        end
      end
      cut = {} of Tuple(Int32, Int32) => Int32
      plans = list.map do |v|
        fan = mesh.vertex_fan(v)
        raise Error.new("Vertex #{v} has no faces to bevel", "invalid_operation") if fan.empty?
        p = mesh.position(v)
        mesh.vertex_edges(v).each do |e|
          other = mesh.edge_other(e, v)
          cut[{v, e}] = mesh.add_vertex(p + (mesh.position(other) - p).normalize * width)
        end
        closed = fan_closed?(fan.map { |(f, i)| {mesh.face_vertices(f), i} })
        {v, p, fan, closed}
      end
      snapshot = {} of Int32 => Tuple(Array(V3), Array(CornerAttr))
      list.each { |v| mesh.vertex_faces(v).each { |f| snapshot[f] ||= {mesh.face_vertices(f).map { |u| mesh.position(u) }, mesh.face_attrs(f)} } }
      chains = {} of Tuple(Int32, Int32) => Array(Int32)
      plans.each do |(v, p, fan, _)|
        fan.each do |(f, i)|
          n = mesh.face_size(f)
          ein = mesh.face_edges(f)[(i - 1) % n]
          eout = mesh.face_edges(f)[i]
          qa, qb = cut[{v, ein}], cut[{v, eout}]
          ids = [qa]
          (1...segments).each { |j| ids << mesh.add_vertex(profile_point(mesh.position(qa), mesh.position(qb), p, j / segments)) }
          ids << qb
          chains[{v, f}] = ids
        end
      end
      affected = list.flat_map { |v| mesh.vertex_faces(v) }.uniq!.sort!
      affected.each do |f|
        pts, attrs = snapshot[f]
        nv = [] of Int32
        na = [] of CornerAttr
        mesh.face_vertices(f).each_with_index do |u, i|
          if chain = chains[{u, f}]?
            chain.each do |id|
              nv << id
              na << interpolate_attr(pts, attrs, mesh.position(id))
            end
          else
            nv << u
            na << attrs[i]
          end
        end
        mesh.set_face(f, nv, na)
      end
      caps = plans.map do |(v, _, fan, closed)|
        ring = [] of Int32
        ring_attrs = [] of CornerAttr
        fan.each_with_index do |(f, _), k|
          pts, attrs = snapshot[f]
          chain = chains[{v, f}].reverse
          chain = chain[0...-1] if closed || k < fan.size - 1
          chain.each do |id|
            ring << id
            ring_attrs << interpolate_attr(pts, attrs, mesh.position(id))
          end
        end
        mesh.remove_vertex(v)
        f0 = fan[0][0]
        mesh.add_face(ring, ring_attrs, material: mesh.material(f0), smooth: mesh.smooth?(f0))
      end
      caps
    end

    # True when a vertex fan (taken before editing) wraps all the way round.
    private def self.fan_closed?(fan_verts : Array(Tuple(Array(Int32), Int32))) : Bool
      return false if fan_verts.size < 3
      first_v, first_i = fan_verts[0]
      last_v, last_i = fan_verts[-1]
      first_v[(first_i + 1) % first_v.size] == last_v[(last_i - 1) % last_v.size]
    end
  end
end
