module Garnet::MeshEdit
  # UV tools: seam-based charts, projections, least-squares conformal
  # unwrapping, chart packing and texel density.
  module UV
    # A chart: faces plus, per face corner, the index of its UV vertex
    # ("wedge"). Corners of one vertex share a wedge unless a seam or the
    # chart border separates them.
    class Chart
      getter faces : Array(Int32)
      getter wedges : Hash(Tuple(Int32, Int32), Int32)
      getter wedge_vertex : Array(Int32)

      def initialize(@faces, @wedges, @wedge_vertex)
      end
    end

    def self.check_set(mesh : Mesh, set : Int32) : Nil
      raise Error.new("Unknown UV set #{set}", "unknown_element") unless 0 <= set < mesh.uv_set_count
    end

    private def self.selected(mesh : Mesh, faces : Enumerable(Int32)) : Array(Int32)
      list = faces.to_a.uniq.sort!
      list = mesh.faces if list.empty?
      list.each { |f| mesh.check_face!(f) }
      list
    end

    # Charts of *faces* cut along seams (and where the face set ends).
    def self.seam_charts(mesh : Mesh, faces : Enumerable(Int32)) : Array(Chart)
      list = selected(mesh, faces)
      region = list.to_set
      groups = Tools.components(list) do |f|
        mesh.face_edges(f).reject { |e| mesh.seam?(e) }.flat_map { |e| mesh.edge_faces(e) }.select { |g| region.includes?(g) }
      end
      groups.map { |g| build_chart(mesh, g) { |e| mesh.seam?(e) } }
    end

    # Charts of *faces* as currently laid out in UV set *set*: faces join
    # across edges whose two sides have matching UVs.
    def self.uv_charts(mesh : Mesh, faces : Enumerable(Int32), set : Int32) : Array(Chart)
      check_set(mesh, set)
      list = selected(mesh, faces)
      region = list.to_set
      split = ->(e : Int32) { uv_split?(mesh, e, set) }
      groups = Tools.components(list) do |f|
        mesh.face_edges(f).reject { |e| split.call(e) }.flat_map { |e| mesh.edge_faces(e) }.select { |g| region.includes?(g) }
      end
      groups.map { |g| build_chart(mesh, g) { |e| split.call(e) } }
    end

    protected def self.uv_split?(mesh : Mesh, e : Int32, set : Int32) : Bool
      adjacent = mesh.edge_faces(e)
      return true unless adjacent.size == 2
      a, b = mesh.edge_vertices(e)
      f0, f1 = adjacent
      uv_at(mesh, f0, a, set) != uv_at(mesh, f1, a, set) || uv_at(mesh, f0, b, set) != uv_at(mesh, f1, b, set)
    end

    protected def self.uv_at(mesh : Mesh, f : Int32, v : Int32, set : Int32) : Tuple(Float64, Float64)
      attr = mesh.corner_attr(f, mesh.corner_index!(f, v))
      {attr.u(set), attr.v(set)}
    end

    private def self.build_chart(mesh : Mesh, faces : Array(Int32), & : Int32 -> Bool) : Chart
      region = faces.to_set
      keys = [] of Tuple(Int32, Int32)
      faces.each { |f| mesh.face_size(f).times { |i| keys << {f, i} } }
      index = keys.each_with_index.to_h
      parent = (0...keys.size).to_a
      find = uninitialized Proc(Int32, Int32)
      find = ->(i : Int32) do
        while parent[i] != i
          parent[i] = parent[parent[i]]
          i = parent[i]
        end
        i
      end
      faces.each do |f|
        verts = mesh.face_vertices(f)
        edges = mesh.face_edges(f)
        n = verts.size
        n.times do |i|
          e = edges[i]
          next if yield e
          adjacent = mesh.edge_faces(e)
          next unless adjacent.size == 2
          g = adjacent[0] == f ? adjacent[1] : adjacent[0]
          next unless region.includes?(g)
          {verts[i], verts[(i + 1) % n]}.each do |v|
            j = mesh.corner_index!(g, v)
            a, b = find.call(index[{f, verts.index!(v)}]), find.call(index[{g, j}])
            parent[{a, b}.max] = {a, b}.min if a != b
          end
        end
      end
      wedge_of_root = {} of Int32 => Int32
      wedges = {} of Tuple(Int32, Int32) => Int32
      wedge_vertex = [] of Int32
      keys.each_with_index do |(f, i), k|
        root = find.call(k)
        w = wedge_of_root[root]? || begin
          wedge_vertex << mesh.face_vertices(f)[i]
          wedge_of_root[root] = wedge_vertex.size - 1
        end
        wedges[{f, i}] = w
      end
      Chart.new(faces, wedges, wedge_vertex)
    end

    # Writes UVs per corner from a wedge solution.
    private def self.write(mesh : Mesh, chart : Chart, set : Int32, us : Array(Float64), vs : Array(Float64)) : Nil
      chart.faces.each do |f|
        mesh.face_size(f).times do |i|
          w = chart.wedges[{f, i}]
          mesh.set_corner_attr(f, i, mesh.corner_attr(f, i).with_uv(set, us[w], vs[w]))
        end
      end
    end

    # Projects *faces* into UV set *set*. *method* is `"planar"` (along
    # *axis*, or the faces' average normal when nil), `"box"` (each face
    # along its dominant axis), `"cylindrical"` or `"spherical"` (around
    # *axis*, default Y, through the faces' bounds centre). Planar and box
    # UVs are world units times *scale*; cylindrical and spherical span 0..1.
    def self.project(mesh : Mesh, faces : Enumerable(Int32), set : Int32 = 0, method : String = "box",
                     axis : V3? = nil, scale : Float64 = 1.0) : Nil
      check_set(mesh, set)
      raise Error.new("UV scale must be positive and finite", "out_of_range") unless scale.finite? && scale > 0
      list = selected(mesh, faces)
      case method
      when "planar"
        n = axis.try(&.normalize) || begin
          sum = V3.zero
          list.each { |f| sum += mesh.face_normal(f) * mesh.face_area(f) }
          sum.normalize
        end
        raise Error.new("Planar projection axis is undefined", "invalid_value") if n.length_squared == 0
        u_axis, v_axis = plane_basis(n)
        list.each do |f|
          mesh.face_vertices(f).each_with_index do |v, i|
            p = mesh.position(v)
            mesh.set_corner_attr(f, i, mesh.corner_attr(f, i).with_uv(set, p.dot(u_axis) * scale, p.dot(v_axis) * scale))
          end
        end
      when "box"
        list.each do |f|
          n = mesh.face_normal(f)
          dominant = (0..2).max_by { |a| n[a].abs }
          dir = V3.zero.with(dominant, n[dominant] >= 0 ? 1.0 : -1.0)
          u_axis, v_axis = plane_basis(dir)
          mesh.face_vertices(f).each_with_index do |v, i|
            p = mesh.position(v)
            mesh.set_corner_attr(f, i, mesh.corner_attr(f, i).with_uv(set, p.dot(u_axis) * scale, p.dot(v_axis) * scale))
          end
        end
      when "cylindrical", "spherical"
        up = (axis || V3.new(0.0, 1.0, 0.0)).normalize
        raise Error.new("Projection axis must be nonzero", "invalid_value") if up.length_squared == 0
        lo, hi = Tools.bounds_of(mesh, list)
        center = (lo + hi) * 0.5
        side, front = plane_basis(up)
        height = {(hi - lo).dot(up).abs, 1e-12}.max
        list.each do |f|
          coords = mesh.face_vertices(f).map do |v|
            d = mesh.position(v) - center
            angle = ::Math.atan2(d.dot(front), d.dot(side))
            u = (angle / (2 * ::Math::PI)) + 0.5
            vv = if method == "cylindrical"
                   d.dot(up) / height + 0.5
                 else
                   r = d.length
                   r > 0 ? 1.0 - ::Math.acos((d.dot(up) / r).clamp(-1.0, 1.0)) / ::Math::PI : 0.5
                 end
            {u, vv}
          end
          if coords.max_of(&.[0]) - coords.min_of(&.[0]) > 0.5
            coords = coords.map { |(u, vv)| {u < 0.5 ? u + 1.0 : u, vv} }
          end
          coords.each_with_index do |(u, vv), i|
            mesh.set_corner_attr(f, i, mesh.corner_attr(f, i).with_uv(set, u, vv))
          end
        end
      else
        raise Error.new("Projection must be planar, box, cylindrical or spherical", "invalid_value")
      end
    end

    # An orthonormal (u, v) basis for the plane with normal *n*, chosen so
    # projections along the world axes come out upright and unmirrored.
    def self.plane_basis(n : V3) : Tuple(V3, V3)
      up = n.y.abs > 0.9 ? V3.new(0.0, 0.0, n.y > 0 ? -1.0 : 1.0) : V3.new(0.0, 1.0, 0.0)
      u = up.cross(n).normalize
      v = n.cross(u).normalize
      {u, v}
    end

    # Unwraps *faces* into UV set *set* with least-squares conformal maps,
    # one chart per seam-bounded island, then packs the charts into 0..1
    # with *margin*. Charts keep their world scale relative to each other.
    # Returns the number of charts.
    def self.unwrap(mesh : Mesh, faces : Enumerable(Int32), set : Int32 = 0, margin : Float64 = 0.01) : Int32
      check_set(mesh, set)
      charts = seam_charts(mesh, faces)
      charts.each do |chart|
        us, vs = lscm(mesh, chart)
        write(mesh, chart, set, us, vs)
      end
      pack(mesh, charts.flat_map(&.faces), set, margin)
      charts.size
    end

    # Least-squares conformal map of a chart (Lévy et al. 2002) with its two
    # most distant vertices pinned at their 3D distance apart. Returns
    # per-wedge `{us, vs}`.
    def self.lscm(mesh : Mesh, chart : Chart) : Tuple(Array(Float64), Array(Float64))
      nw = chart.wedge_vertex.size
      tris = [] of Tuple(Int32, Int32, Int32)
      chart.faces.each do |f|
        verts = mesh.face_vertices(f)
        local = Triangulator.triangulate(verts.map { |v| mesh.position(v) })
        (local.size // 3).times do |t|
          tris << {chart.wedges[{f, local[t * 3]}], chart.wedges[{f, local[t * 3 + 1]}], chart.wedges[{f, local[t * 3 + 2]}]}
        end
      end
      pos = chart.wedge_vertex.map { |v| mesh.position(v) }
      # Pins: extremes along the longest bounding-box axis.
      lo = V3.new(Float64::INFINITY, Float64::INFINITY, Float64::INFINITY)
      hi = -lo
      pos.each do |p|
        lo = V3.new({lo.x, p.x}.min, {lo.y, p.y}.min, {lo.z, p.z}.min)
        hi = V3.new({hi.x, p.x}.max, {hi.y, p.y}.max, {hi.z, p.z}.max)
      end
      axis = (0..2).max_by { |a| hi[a] - lo[a] }
      pin_a = (0...nw).min_by { |w| {pos[w][axis], w} }
      pin_b = (0...nw).max_by { |w| {pos[w][axis], -w} }
      us = Array(Float64).new(nw, 0.0)
      vs = Array(Float64).new(nw, 0.0)
      return {us, vs} if nw < 3 || pin_a == pin_b || tris.empty?
      us[pin_b] = (pos[pin_b] - pos[pin_a]).length
      free = Array(Int32).new(nw, -1)
      count = 0
      nw.times do |w|
        next if w == pin_a || w == pin_b
        free[w] = count
        count += 1
      end
      size = count * 2
      rows = Array(Hash(Int32, Float64)).new(size) { {} of Int32 => Float64 }
      rhs = Array(Float64).new(size, 0.0)
      tris.each do |(a, b, c)|
        ids = {a, b, c}
        p0, p1, p2 = pos[a], pos[b], pos[c]
        e1 = p1 - p0
        e2 = p2 - p0
        normal = e1.cross(e2)
        area = normal.length * 0.5
        next if area <= 1e-300
        x_axis = e1.normalize
        y_axis = normal.normalize.cross(x_axis)
        local = { {0.0, 0.0}, {e1.length, 0.0}, {e2.dot(x_axis), e2.dot(y_axis)} }
        coef = 1.0 / (2.0 * ::Math.sqrt(area))
        # Two Cauchy-Riemann residual rows over (u_j, v_j).
        row1 = [] of Tuple(Int32, Float64, Float64)
        row2 = [] of Tuple(Int32, Float64, Float64)
        3.times do |j|
          k = (j + 1) % 3
          l = (j + 2) % 3
          ex = local[l][0] - local[k][0]
          ey = local[l][1] - local[k][1]
          row1 << {ids[j], -ey * coef, -ex * coef}
          row2 << {ids[j], ex * coef, -ey * coef}
        end
        {row1, row2}.each do |row|
          known = 0.0
          entries = [] of Tuple(Int32, Float64)
          row.each do |(w, cu, cv)|
            if free[w] < 0
              known += cu * us[w] + cv * vs[w]
            else
              entries << {free[w] * 2, cu}
              entries << {free[w] * 2 + 1, cv}
            end
          end
          entries.each do |(i, ci)|
            rhs[i] -= ci * known
            entries.each do |(j, cj)|
              rows[i][j] = (rows[i][j]? || 0.0) + ci * cj
            end
          end
        end
      end
      x = conjugate_gradient(rows, rhs)
      nw.times do |w|
        next if free[w] < 0
        us[w] = x[free[w] * 2]
        vs[w] = x[free[w] * 2 + 1]
      end
      {us, vs}
    end

    # Solves the symmetric positive (semi)definite system with Jacobi
    # preconditioned conjugate gradients.
    def self.conjugate_gradient(rows : Array(Hash(Int32, Float64)), b : Array(Float64), tolerance : Float64 = 1e-14) : Array(Float64)
      n = b.size
      cols = rows.map(&.keys.sort!)
      vals = rows.map_with_index { |r, i| cols[i].map { |j| r[j] } }
      diag = (0...n).map { |i| d = rows[i][i]? || 0.0; d.abs > 1e-300 ? d : 1.0 }
      multiply = ->(v : Array(Float64)) do
        Array(Float64).new(n) do |i|
          s = 0.0
          cols[i].each_with_index { |j, k| s += vals[i][k] * v[j] }
          s
        end
      end
      x = Array(Float64).new(n, 0.0)
      r = b.dup
      z = (0...n).map { |i| r[i] / diag[i] }
      p = z.dup
      rz = (0...n).sum { |i| r[i] * z[i] }
      norm_b = ::Math.sqrt(b.sum { |v| v * v })
      return x if norm_b == 0
      (n * 4 + 100).times do
        ap = multiply.call(p)
        pap = (0...n).sum { |i| p[i] * ap[i] }
        break if pap.abs <= 1e-300
        alpha = rz / pap
        n.times do |i|
          x[i] += alpha * p[i]
          r[i] -= alpha * ap[i]
        end
        break if ::Math.sqrt(r.sum { |v| v * v }) <= tolerance * norm_b
        n.times { |i| z[i] = r[i] / diag[i] }
        rz_new = (0...n).sum { |i| r[i] * z[i] }
        beta = rz_new / rz
        rz = rz_new
        n.times { |i| p[i] = z[i] + beta * p[i] }
      end
      x
    end

    private record Island, chart : Chart, us : Array(Float64), vs : Array(Float64), width : Float64, height : Float64

    # Packs the UV charts of *faces* in set *set* into the unit square with
    # *margin* between charts and around the border. Each chart is rotated
    # to its minimum-area bounding rectangle (with *rotate*); all charts
    # share one scale, the largest that fits, unless *texel_density* (texels
    # per world unit at *resolution*) fixes it, which raises when the
    # charts don't fit. Returns the scale applied.
    def self.pack(mesh : Mesh, faces : Enumerable(Int32), set : Int32 = 0, margin : Float64 = 0.01,
                  rotate : Bool = true, texel_density : Float64? = nil, resolution : Int32 = 1024) : Float64
      check_set(mesh, set)
      raise Error.new("Pack margin must be within 0..0.25", "out_of_range") unless margin.finite? && 0 <= margin <= 0.25
      charts = uv_charts(mesh, faces, set)
      return 1.0 if charts.empty?
      islands = charts.map { |chart| island(mesh, chart, set, rotate) }
      fixed = texel_density.try do |density|
        raise Error.new("Texel density and resolution must be positive", "out_of_range") unless density > 0 && resolution > 0
        current = density_of(mesh, charts.flat_map(&.faces), set, resolution)
        raise Error.new("Charts have no UV area", "invalid_operation") if current <= 0
        density / current
      end
      scale = fixed || begin
        lo = 0.0
        hi = 1.0 / {islands.max_of(&.width), islands.max_of(&.height), 1e-300}.max
        unless shelf(islands, hi, margin)
          60.times do
            mid = (lo + hi) * 0.5
            if shelf(islands, mid, margin)
              lo = mid
            else
              hi = mid
            end
          end
          hi = lo
        end
        hi
      end
      slots = shelf(islands, scale, margin) || raise Error.new("UV charts do not fit the unit square at this texel density", "out_of_range")
      islands.each_with_index do |isl, k|
        ox, oy = slots[k]
        us = isl.us.map { |u| ox + u * scale }
        vs = isl.vs.map { |v| oy + v * scale }
        write(mesh, isl.chart, set, us, vs)
      end
      scale
    end

    # Chart wedge UVs rotated to a minimum-area rectangle and moved to start
    # at the origin.
    private def self.island(mesh : Mesh, chart : Chart, set : Int32, rotate : Bool) : Island
      n = chart.wedge_vertex.size
      us = Array(Float64).new(n, 0.0)
      vs = Array(Float64).new(n, 0.0)
      chart.faces.each do |f|
        mesh.face_size(f).times do |i|
          a = mesh.corner_attr(f, i)
          w = chart.wedges[{f, i}]
          us[w] = a.u(set)
          vs[w] = a.v(set)
        end
      end
      if rotate && n >= 3
        angle = min_area_angle(us, vs)
        c, s = ::Math.cos(angle), ::Math.sin(angle)
        n.times do |i|
          u, v = us[i], vs[i]
          us[i] = u * c - v * s
          vs[i] = u * s + v * c
        end
      end
      min_u, max_u = us.min, us.max
      min_v, max_v = vs.min, vs.max
      if max_v - min_v > max_u - min_u && rotate
        n.times do |i|
          u, v = us[i], vs[i]
          us[i] = v
          vs[i] = -u
        end
        min_u, max_u = us.min, us.max
        min_v, max_v = vs.min, vs.max
      end
      Island.new(chart, us.map(&.-(min_u)), vs.map(&.-(min_v)), max_u - min_u, max_v - min_v)
    end

    # Rotation (radians) that aligns the convex hull edge giving the
    # smallest bounding rectangle with the u axis.
    private def self.min_area_angle(us : Array(Float64), vs : Array(Float64)) : Float64
      pts = (0...us.size).map { |i| {us[i], vs[i]} }.uniq!.sort!
      return 0.0 if pts.size < 3
      cross = ->(o : Tuple(Float64, Float64), a : Tuple(Float64, Float64), b : Tuple(Float64, Float64)) do
        (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])
      end
      lower = [] of Tuple(Float64, Float64)
      pts.each do |p|
        while lower.size >= 2 && cross.call(lower[-2], lower[-1], p) <= 0
          lower.pop
        end
        lower << p
      end
      upper = [] of Tuple(Float64, Float64)
      pts.reverse_each do |p|
        while upper.size >= 2 && cross.call(upper[-2], upper[-1], p) <= 0
          upper.pop
        end
        upper << p
      end
      hull = lower[0...-1] + upper[0...-1]
      best = 0.0
      best_area = Float64::INFINITY
      hull.size.times do |i|
        a = hull[i]
        b = hull[(i + 1) % hull.size]
        theta = -::Math.atan2(b[1] - a[1], b[0] - a[0])
        c, s = ::Math.cos(theta), ::Math.sin(theta)
        xs = hull.map { |p| p[0] * c - p[1] * s }
        ys = hull.map { |p| p[0] * s + p[1] * c }
        area = (xs.max - xs.min) * (ys.max - ys.min)
        if area < best_area - 1e-15
          best_area = area
          best = theta
        end
      end
      best
    end

    # Shelf packing; returns per-island origins or nil when they overflow.
    private def self.shelf(islands : Array(Island), scale : Float64, margin : Float64) : Array(Tuple(Float64, Float64))?
      order = (0...islands.size).to_a.sort_by! { |i| {-islands[i].height, -islands[i].width, i} }
      slots = Array(Tuple(Float64, Float64)).new(islands.size, {0.0, 0.0})
      x = margin
      y = margin
      row = 0.0
      order.each do |i|
        w = islands[i].width * scale
        h = islands[i].height * scale
        return if w + 2 * margin > 1.0 + 1e-12 || h + 2 * margin > 1.0 + 1e-12
        if x + w + margin > 1.0 + 1e-12
          y += row + margin
          x = margin
          row = 0.0
        end
        return if y + h + margin > 1.0 + 1e-12
        slots[i] = {x, y}
        x += w + margin
        row = {row, h}.max
      end
      slots
    end

    # Texels per world unit of *faces* in UV set *set* at *resolution*:
    # `sqrt(uv area / world area) * resolution`.
    def self.density_of(mesh : Mesh, faces : Enumerable(Int32), set : Int32 = 0, resolution : Int32 = 1024) : Float64
      check_set(mesh, set)
      uv_area = 0.0
      world = 0.0
      faces.each do |f|
        world += mesh.face_area(f)
        uv_area += uv_area_of(mesh, f, set)
      end
      world > 0 ? ::Math.sqrt(uv_area / world) * resolution : 0.0
    end

    def self.uv_area_of(mesh : Mesh, f : Int32, set : Int32) : Float64
      n = mesh.face_size(f)
      a = 0.0
      n.times do |i|
        p = mesh.corner_attr(f, i)
        q = mesh.corner_attr(f, (i + 1) % n)
        a += p.u(set) * q.v(set) - q.u(set) * p.v(set)
      end
      (a * 0.5).abs
    end

    # Scales each UV chart of *faces* about its centre so its texel density
    # is *density* (texels per world unit at *resolution*); without a
    # density, all charts take their average. Returns the density used.
    def self.normalize_density(mesh : Mesh, faces : Enumerable(Int32), set : Int32 = 0, density : Float64? = nil,
                               resolution : Int32 = 1024) : Float64
      check_set(mesh, set)
      raise Error.new("Resolution must be positive", "out_of_range") unless resolution > 0
      charts = uv_charts(mesh, faces, set)
      target = density || density_of(mesh, charts.flat_map(&.faces), set, resolution)
      raise Error.new("Texel density must be positive", "out_of_range") unless target.finite? && target > 0
      charts.each do |chart|
        current = density_of(mesh, chart.faces, set, resolution)
        next if current <= 0
        k = target / current
        n = chart.wedge_vertex.size
        us = Array(Float64).new(n, 0.0)
        vs = Array(Float64).new(n, 0.0)
        chart.faces.each do |f|
          mesh.face_size(f).times do |i|
            a = mesh.corner_attr(f, i)
            w = chart.wedges[{f, i}]
            us[w] = a.u(set)
            vs[w] = a.v(set)
          end
        end
        cu = (us.min + us.max) * 0.5
        cv = (vs.min + vs.max) * 0.5
        write(mesh, chart, set, us.map { |u| cu + (u - cu) * k }, vs.map { |v| cv + (v - cv) * k })
      end
      target
    end
  end
end
