module Garnet::MeshEdit
  # A 3x4 affine transform in double precision (rows of a 4x4 matrix
  # without the last row).
  struct Affine
    getter m : StaticArray(Float64, 12)

    def initialize(@m : StaticArray(Float64, 12))
    end

    def self.identity : Affine
      new(StaticArray[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0])
    end

    def self.translation(t : V3) : Affine
      new(StaticArray[1.0, 0.0, 0.0, t.x, 0.0, 1.0, 0.0, t.y, 0.0, 0.0, 1.0, t.z])
    end

    def self.scale(s : V3, pivot : V3 = V3.zero) : Affine
      translation(pivot) * new(StaticArray[s.x, 0.0, 0.0, 0.0, 0.0, s.y, 0.0, 0.0, 0.0, 0.0, s.z, 0.0]) * translation(-pivot)
    end

    def self.rotation(axis : V3, angle : Float64, pivot : V3 = V3.zero) : Affine
      a = axis.normalize
      raise Error.new("Rotation axis must be nonzero", "invalid_value") if a.length_squared == 0
      cols = {V3.new(1.0, 0.0, 0.0), V3.new(0.0, 1.0, 0.0), V3.new(0.0, 0.0, 1.0)}.map(&.rotate(a, angle))
      r = new(StaticArray[cols[0].x, cols[1].x, cols[2].x, 0.0, cols[0].y, cols[1].y, cols[2].y, 0.0,
        cols[0].z, cols[1].z, cols[2].z, 0.0])
      translation(pivot) * r * translation(-pivot)
    end

    def *(other : Affine) : Affine
      r = StaticArray(Float64, 12).new(0.0)
      3.times do |i|
        4.times do |j|
          v = 0.0
          3.times { |k| v += m[i * 4 + k] * other.m[k * 4 + j] }
          v += m[i * 4 + 3] if j == 3
          r[i * 4 + j] = v
        end
      end
      Affine.new(r)
    end

    def apply(p : V3) : V3
      V3.new(m[0] * p.x + m[1] * p.y + m[2] * p.z + m[3],
        m[4] * p.x + m[5] * p.y + m[6] * p.z + m[7],
        m[8] * p.x + m[9] * p.y + m[10] * p.z + m[11])
    end

    def determinant : Float64
      m[0] * (m[5] * m[10] - m[6] * m[9]) - m[1] * (m[4] * m[10] - m[6] * m[8]) + m[2] * (m[4] * m[9] - m[5] * m[8])
    end

    def finite? : Bool
      m.all?(&.finite?)
    end
  end

  # Topology-editing algorithms. Each runs inside an open
  # `Mesh#transaction` and raises `Error` on unsuitable input; the
  # transaction then rolls everything back.
  module Tools
    # Vertices referenced by a mixed element set.
    def self.vertices_of(mesh : Mesh, vertices : Enumerable(Int32) = [] of Int32, edges : Enumerable(Int32) = [] of Int32,
                         faces : Enumerable(Int32) = [] of Int32) : Array(Int32)
      set = Set(Int32).new
      vertices.each { |v| mesh.check_vertex!(v); set << v }
      edges.each do |e|
        mesh.check_edge!(e)
        a, b = mesh.edge_vertices(e)
        set << a << b
      end
      faces.each { |f| mesh.check_face!(f); mesh.face_vertices(f).each { |v| set << v } }
      set.to_a.sort!
    end

    def self.transform(mesh : Mesh, vertices : Enumerable(Int32), affine : Affine) : Nil
      raise Error.new("Transform must be finite", "invalid_value") unless affine.finite?
      set = vertices.to_set
      set.each { |v| mesh.set_position(v, affine.apply(mesh.position(v))) }
      return unless affine.determinant < 0
      # A mirroring transform turns faces inside out; flip the faces it
      # moved entirely so they keep facing outward.
      faces = set.flat_map { |v| mesh.vertex_faces(v) }.uniq!.select! { |f| mesh.face_vertices(f).all? { |v| set.includes?(v) } }
      flip(mesh, faces)
    end

    # Deletes faces and any vertex left without faces.
    def self.delete_faces(mesh : Mesh, faces : Enumerable(Int32)) : Nil
      list = faces.to_a.uniq.sort!
      list.each { |f| mesh.check_face!(f) }
      touched = Set(Int32).new
      list.each do |f|
        mesh.face_vertices(f).each { |v| touched << v }
        mesh.remove_face(f)
      end
      touched.to_a.sort!.each { |v| mesh.remove_vertex(v) if mesh.vertex_use_count(v) == 0 }
    end

    def self.delete_edges(mesh : Mesh, edges : Enumerable(Int32)) : Nil
      faces = edges.flat_map { |e| mesh.check_edge!(e); mesh.edge_faces(e) }
      delete_faces(mesh, faces)
    end

    def self.delete_vertices(mesh : Mesh, vertices : Enumerable(Int32)) : Nil
      list = vertices.to_a.uniq.sort!
      list.each { |v| mesh.check_vertex!(v) }
      delete_faces(mesh, list.flat_map { |v| mesh.vertex_faces(v) })
      list.each { |v| mesh.remove_vertex(v) if mesh.vertex?(v) }
    end

    # Replaces vertices per *mapping* (source => target) in every face,
    # collapses repeated corners, splits pinched faces and removes faces
    # that collapse below three corners. Source vertices are deleted. Edge
    # flags carry over to the merged edges (seams and hard edges are or-ed,
    # creases take the maximum).
    def self.merge_vertices(mesh : Mesh, mapping : Hash(Int32, Int32)) : Nil
      return if mapping.empty?
      resolve = ->(v : Int32) { mapping[v]? || v }
      flags = {} of Tuple(Int32, Int32) => Tuple(Bool, Bool, Float32)
      affected = mapping.keys.flat_map { |v| mesh.vertex_faces(v) }.uniq!.sort!
      affected.each do |f|
        mesh.face_edges(f).each do |e|
          a, b = mesh.edge_vertices(e)
          ra, rb = resolve.call(a), resolve.call(b)
          next if ra == rb
          key = ra < rb ? {ra, rb} : {rb, ra}
          old = flags[key]? || {false, false, 0_f32}
          flags[key] = {old[0] || mesh.seam?(e), old[1] || mesh.hard?(e), {old[2], mesh.crease(e)}.max}
        end
      end
      affected.each do |f|
        verts = mesh.face_vertices(f).map { |v| resolve.call(v) }
        attrs = mesh.face_attrs(f)
        loops = clean_loop(verts, attrs)
        material, smooth = mesh.material(f), mesh.smooth?(f)
        if loops.empty?
          mesh.remove_face(f)
        else
          mesh.set_face(f, loops[0][0], loops[0][1])
          loops[1..].each { |(vs, at)| mesh.add_face(vs, at, material: material, smooth: smooth) }
        end
      end
      flags.each do |(a, b), (seam, hard, crease)|
        next unless e = mesh.edge_between(a, b)
        mesh.set_seam(e, true) if seam && !mesh.seam?(e)
        mesh.set_hard(e, true) if hard && !mesh.hard?(e)
        mesh.set_crease(e, crease) if crease > mesh.crease(e)
      end
      mapping.keys.sort!.each { |v| mesh.remove_vertex(v) if mesh.vertex?(v) && mesh.vertex_use_count(v) == 0 }
    end

    # Splits a cyclic corner list into simple loops of three or more
    # distinct vertices.
    protected def self.clean_loop(verts : Array(Int32), attrs : Array(CornerAttr)) : Array(Tuple(Array(Int32), Array(CornerAttr)))
      vs = [] of Int32
      at = [] of CornerAttr
      verts.each_with_index do |v, i|
        next if !vs.empty? && vs[-1] == v
        vs << v
        at << attrs[i]
      end
      while vs.size > 1 && vs[0] == vs[-1]
        vs.pop
        at.pop
      end
      return [] of Tuple(Array(Int32), Array(CornerAttr)) if vs.size < 3
      seen = {} of Int32 => Int32
      vs.each_with_index do |v, i|
        if j = seen[v]?
          inner_v, inner_a = vs[j...i], at[j...i]
          outer_v, outer_a = vs[i..] + vs[...j], at[i..] + at[...j]
          return clean_loop(inner_v, inner_a) + clean_loop(outer_v, outer_a)
        end
        seen[v] = i
      end
      [{vs, at}]
    end

    # Welds vertices closer than *distance*. Vertices are visited in id
    # order; each unclaimed vertex claims every unclaimed vertex within
    # *distance* of it. With *center*, the survivor moves to the cluster's
    # average. Returns the number of vertices removed.
    def self.merge_by_distance(mesh : Mesh, vertices : Enumerable(Int32), distance : Float64, center : Bool = false) : Int32
      raise Error.new("Merge distance must be finite and nonnegative", "out_of_range") unless distance.finite? && distance >= 0
      list = vertices.to_a.uniq.sort!
      list.each { |v| mesh.check_vertex!(v) }
      cell = distance > 0 ? distance : 1e-12
      grid = {} of Tuple(Int64, Int64, Int64) => Array(Int32)
      key = ->(p : V3) { {(p.x / cell).floor.to_i64, (p.y / cell).floor.to_i64, (p.z / cell).floor.to_i64} }
      list.each { |v| (grid[key.call(mesh.position(v))] ||= [] of Int32) << v }
      claimed = Set(Int32).new
      mapping = {} of Int32 => Int32
      clusters = {} of Int32 => Array(Int32)
      list.each do |v|
        next if claimed.includes?(v)
        claimed << v
        p = mesh.position(v)
        k = key.call(p)
        members = [v]
        (-1..1).each do |dx|
          (-1..1).each do |dy|
            (-1..1).each do |dz|
              grid[{k[0] + dx, k[1] + dy, k[2] + dz}]?.try &.each do |w|
                next if claimed.includes?(w)
                if (mesh.position(w) - p).length <= distance
                  members << w
                end
              end
            end
          end
        end
        members[1..].sort!.each do |w|
          claimed << w
          mapping[w] = v
        end
        clusters[v] = members if members.size > 1
      end
      if center
        clusters.each do |v, members|
          sum = V3.zero
          members.each { |w| sum += mesh.position(w) }
          mesh.set_position(v, sum / members.size)
        end
      end
      merge_vertices(mesh, mapping)
      mapping.size
    end

    # Merges *vertices* into one. *at* is `"center"`, `"first"` or
    # `"last"`; the survivor is the first vertex listed.
    def self.merge_at(mesh : Mesh, vertices : Array(Int32), at : String = "center") : Int32
      raise Error.new("Merging needs at least two vertices", "invalid_value") if vertices.uniq.size < 2
      vertices.each { |v| mesh.check_vertex!(v) }
      list = vertices.uniq
      target = list[0]
      position = case at
                 when "first" then mesh.position(list[0])
                 when "last"  then mesh.position(list[-1])
                 when "center"
                   sum = V3.zero
                   list.each { |v| sum += mesh.position(v) }
                   sum / list.size
                 else
                   raise Error.new("Merge target must be center, first or last", "invalid_value")
                 end
      mesh.set_position(target, position)
      merge_vertices(mesh, list[1..].to_h { |v| {v, target} })
      target
    end

    # Boundary loop of a face region as `{vertex, corner attr}` pairs in the
    # region's winding. Raises unless the region has exactly one simple
    # boundary loop.
    protected def self.region_loop(mesh : Mesh, faces : Array(Int32)) : Array(Tuple(Int32, CornerAttr))
      region = faces.to_set
      outgoing = {} of Int32 => Tuple(Int32, CornerAttr)
      count = 0
      faces.each do |f|
        verts = mesh.face_vertices(f)
        edges = mesh.face_edges(f)
        verts.size.times do |i|
          inside = mesh.edge_faces(edges[i]).count { |g| region.includes?(g) }
          next if inside >= 2
          from = verts[i]
          if outgoing.has_key?(from)
            raise Error.new("Face region boundary touches itself at vertex #{from}", "non_manifold")
          end
          outgoing[from] = {verts[(i + 1) % verts.size], mesh.corner_attr(f, i)}
          count += 1
        end
      end
      raise Error.new("Face region has no boundary", "invalid_operation") if count == 0
      start = outgoing.keys.min
      loop_list = [] of Tuple(Int32, CornerAttr)
      v = start
      loop do
        nxt, attr = outgoing[v]? || raise Error.new("Face region boundary is open", "non_manifold")
        loop_list << {v, attr}
        v = nxt
        break if v == start
        raise Error.new("Face region boundary is not a simple loop", "non_manifold") if loop_list.size > count
      end
      raise Error.new("Face region has holes or several boundaries", "invalid_operation") unless loop_list.size == count
      loop_list
    end

    # Merges a connected face region into one n-gon (kept under the lowest
    # face id) and deletes vertices left inside. Returns the face id.
    def self.merge_region(mesh : Mesh, faces : Array(Int32), drop : Set(Int32)? = nil) : Int32
      list = faces.uniq.sort!
      list.each { |f| mesh.check_face!(f) }
      return list[0] if list.size == 1 && drop.nil?
      boundary = region_loop(mesh, list)
      boundary = boundary.reject { |(v, _)| drop.includes?(v) } if drop
      inner = list.flat_map { |f| mesh.face_vertices(f) }.uniq!
      keep = list[0]
      list[1..].each { |f| mesh.remove_face(f) }
      if boundary.size < 3
        mesh.remove_face(keep)
        keep = -1
      else
        mesh.set_face(keep, boundary.map(&.[0]), boundary.map(&.[1]))
      end
      inner.sort!.each { |v| mesh.remove_vertex(v) if mesh.vertex?(v) && mesh.vertex_use_count(v) == 0 }
      keep
    end

    # Groups *items* into connected components with a union-find.
    protected def self.components(items : Array(Int32), & : Int32 -> Array(Int32)) : Array(Array(Int32))
      index = items.each_with_index.to_h
      parent = (0...items.size).to_a
      find = uninitialized Proc(Int32, Int32)
      find = ->(i : Int32) do
        while parent[i] != i
          parent[i] = parent[parent[i]]
          i = parent[i]
        end
        i
      end
      items.each_with_index do |item, i|
        (yield item).each do |other|
          next unless j = index[other]?
          a, b = find.call(i), find.call(j)
          parent[{a, b}.max] = {a, b}.min if a != b
        end
      end
      groups = {} of Int32 => Array(Int32)
      items.each_with_index { |item, i| (groups[find.call(i)] ||= [] of Int32) << item }
      groups.keys.sort!.map { |k| groups[k] }
    end

    # Dissolves face regions into single n-gons, one per connected region.
    def self.dissolve_faces(mesh : Mesh, faces : Enumerable(Int32)) : Array(Int32)
      list = faces.to_a.uniq.sort!
      list.each { |f| mesh.check_face!(f) }
      groups = components(list) { |f| mesh.face_edges(f).flat_map { |e| mesh.edge_faces(e) } }
      groups.map { |g| merge_region(mesh, g) }
    end

    # Removes edges by merging the faces on either side.
    def self.dissolve_edges(mesh : Mesh, edges : Enumerable(Int32)) : Array(Int32)
      list = edges.to_a.uniq.sort!
      list.each do |e|
        mesh.check_edge!(e)
        raise Error.new("Edge #{e} needs two faces to dissolve", "non_manifold") unless mesh.edge_face_count(e) == 2
      end
      selected = list.to_set
      faces = list.flat_map { |e| mesh.edge_faces(e) }.uniq!.sort!
      groups = components(faces) do |f|
        mesh.face_edges(f).select { |e| selected.includes?(e) }.flat_map { |e| mesh.edge_faces(e) }
      end
      groups.map { |g| merge_region(mesh, g) }.reject(&.< 0)
    end

    # Removes vertices, merging the faces around each into one n-gon.
    def self.dissolve_vertices(mesh : Mesh, vertices : Enumerable(Int32)) : Array(Int32)
      list = vertices.to_a.uniq.sort!
      list.each { |v| mesh.check_vertex!(v) }
      drop = list.to_set
      faces = list.flat_map { |v| mesh.vertex_faces(v) }.uniq!.sort!
      groups = components(faces) do |f|
        mesh.face_vertices(f).select { |v| drop.includes?(v) }.flat_map { |v| mesh.vertex_faces(v) }
      end
      result = groups.map { |g| merge_region(mesh, g, drop) }.reject(&.< 0)
      list.each { |v| mesh.remove_vertex(v) if mesh.vertex?(v) && mesh.vertex_use_count(v) == 0 }
      result
    end

    # Boundary loops (as vertex lists in hole winding, ready to become a
    # face) through each boundary edge in *edges*.
    def self.boundary_loops(mesh : Mesh, edges : Enumerable(Int32)) : Array(Array(Int32))
      done = Set(Int32).new
      loops = [] of Array(Int32)
      edges.to_a.uniq.sort!.each do |e|
        mesh.check_edge!(e)
        next if done.includes?(e)
        raise Error.new("Edge #{e} is not a boundary edge", "invalid_operation") unless mesh.boundary_edge?(e)
        a, b = mesh.edge_direction_in(mesh.edge_faces(e)[0], e)
        verts = [a]
        v = b
        current = e
        done << e
        while v != a
          verts << v
          nxt = mesh.vertex_edges(v).select { |x| x != current && mesh.boundary_edge?(x) && mesh.edge_direction_in(mesh.edge_faces(x)[0], x)[0] == v }
          raise Error.new("Boundary at vertex #{v} is ambiguous or open", "non_manifold") unless nxt.size == 1
          current = nxt[0]
          done << current
          v = mesh.edge_other(current, v)
          raise Error.new("Boundary loop does not close", "non_manifold") if verts.size > mesh.edge_slots
        end
        loops << verts.reverse
      end
      loops
    end

    # Fills the holes bounded by the boundary loops through *edges* with one
    # n-gon each, copying corner attributes from the neighbouring faces.
    def self.fill_holes(mesh : Mesh, edges : Enumerable(Int32), material : Int32? = nil) : Array(Int32)
      boundary_loops(mesh, edges).map do |verts|
        attrs = verts.map do |v|
          f = mesh.vertex_faces(v)[0]
          mesh.corner_attr(f, mesh.corner_index!(f, v))
        end
        mat = material || mesh.material(mesh.vertex_faces(verts[0])[0])
        mesh.add_face(verts, attrs, material: mat)
      end
    end

    # Reverses the winding of *faces*.
    def self.flip(mesh : Mesh, faces : Enumerable(Int32)) : Nil
      faces.to_a.uniq.each do |f|
        mesh.check_face!(f)
        mesh.set_face(f, mesh.face_vertices(f).reverse, mesh.face_attrs(f).reverse)
      end
    end

    # Makes winding consistent across each connected group of *faces* and
    # points it outward (or inward with *inside*). Closed groups use their
    # signed volume; open ones keep the orientation covering most area.
    # Returns the faces that were flipped.
    def self.recalculate_normals(mesh : Mesh, faces : Enumerable(Int32), inside : Bool = false) : Array(Int32)
      list = faces.to_a.uniq.sort!
      list.each { |f| mesh.check_face!(f) }
      region = list.to_set
      flipped = {} of Int32 => Bool
      groups = [] of Array(Int32)
      list.each do |seed|
        next if flipped.has_key?(seed)
        flipped[seed] = false
        group = [seed]
        queue = Deque{seed}
        while f = queue.shift?
          mesh.face_edges(f).each do |e|
            adjacent = mesh.edge_faces(e)
            next unless adjacent.size == 2
            g = adjacent[0] == f ? adjacent[1] : adjacent[0]
            next if !region.includes?(g) || flipped.has_key?(g)
            same = mesh.edge_direction_in(f, e) == mesh.edge_direction_in(g, e)
            flipped[g] = same ? !flipped[f] : flipped[f]
            group << g
            queue << g
          end
        end
        groups << group
      end
      result = [] of Int32
      groups.each do |group|
        volume = 0.0
        area_kept = 0.0
        area_flipped = 0.0
        center = V3.zero
        group.each { |f| center += mesh.face_center(f) }
        center = center / group.size
        group.each do |f|
          pts = mesh.face_vertices(f).map { |v| mesh.position(v) - center }
          pts = pts.reverse if flipped[f]
          tris = Triangulator.triangulate(pts)
          (tris.size // 3).times do |t|
            volume += pts[tris[t * 3]].dot(pts[tris[t * 3 + 1]].cross(pts[tris[t * 3 + 2]]))
          end
          if flipped[f]
            area_flipped += mesh.face_area(f)
          else
            area_kept += mesh.face_area(f)
          end
        end
        lo, hi = bounds_of(mesh, group)
        extent = (hi - lo).length
        flip_all = if volume.abs > 1e-9 * extent ** 3
                     (volume < 0) != inside
                   else
                     area_flipped > area_kept
                   end
        group.each do |f|
          result << f if flipped[f] != flip_all
        end
      end
      result.sort!
      flip(mesh, result)
      result
    end

    protected def self.bounds_of(mesh : Mesh, faces : Array(Int32)) : Tuple(V3, V3)
      lo = V3.new(Float64::INFINITY, Float64::INFINITY, Float64::INFINITY)
      hi = -lo
      faces.each do |f|
        mesh.face_vertices(f).each do |v|
          p = mesh.position(v)
          lo = V3.new({lo.x, p.x}.min, {lo.y, p.y}.min, {lo.z, p.z}.min)
          hi = V3.new({hi.x, p.x}.max, {hi.y, p.y}.max, {hi.z, p.z}.max)
        end
      end
      {lo, hi}
    end

    # Mirrors *faces* across the plane `axis = pivot[axis]`.
    #
    # With *duplicate* the mirrored copy is added and vertices within
    # *merge_distance* of the plane are shared, welding the halves; with
    # *mirror_u* the copy's UV set 0 is mirrored around u = 0.5. Without
    # *duplicate* the faces are reflected in place (winding flipped to stay
    # outward). Returns the new (or reflected) faces.
    def self.mirror(mesh : Mesh, faces : Enumerable(Int32), axis : Int32, pivot : V3 = V3.zero, duplicate : Bool = true,
                    merge_distance : Float64 = 1e-4, mirror_u : Bool = false) : Array(Int32)
      raise Error.new("Mirror axis must be 0, 1 or 2", "out_of_range") unless 0 <= axis <= 2
      list = faces.to_a.uniq.sort!
      list.each { |f| mesh.check_face!(f) }
      plane = pivot[axis]
      verts = list.flat_map { |f| mesh.face_vertices(f) }.uniq!.sort!
      reflect = ->(p : V3) { p.with(axis, 2 * plane - p[axis]) }
      unless duplicate
        verts.each { |v| mesh.set_position(v, reflect.call(mesh.position(v))) }
        flip(mesh, list)
        return list
      end
      image = {} of Int32 => Int32
      verts.each do |v|
        p = mesh.position(v)
        image[v] = (p[axis] - plane).abs <= merge_distance ? v : mesh.add_vertex(reflect.call(p))
      end
      result = list.map do |f|
        attrs = mesh.face_attrs(f)
        attrs = attrs.map { |a| mesh.uv_set_count > 0 ? a.with_uv(0, 1.0 - a.u(0), a.v(0)) : a } if mirror_u
        nf = mesh.add_face(mesh.face_vertices(f).map { |v| image[v] }.reverse!, attrs.reverse,
          material: mesh.material(f), smooth: mesh.smooth?(f))
        mesh.face_edges(f).each do |e|
          a, b = mesh.edge_vertices(e)
          if (me = mesh.edge_between(image[a], image[b])) && me != e
            mesh.copy_edge_flags(e, me)
          end
        end
        nf
      end
      result
    end

    # Splits each face into triangles (ear clipping). The first triangle
    # keeps the face id. *quad_method* `"beauty"` splits quads along the
    # shorter valid diagonal; `"fixed"` always uses corners 0-2.
    def self.triangulate(mesh : Mesh, faces : Enumerable(Int32), quad_method : String = "beauty") : Array(Int32)
      raise Error.new("Quad method must be beauty or fixed", "invalid_value") unless {"beauty", "fixed"}.includes?(quad_method)
      result = [] of Int32
      faces.to_a.uniq.sort!.each do |f|
        mesh.check_face!(f)
        verts = mesh.face_vertices(f)
        next result << f if verts.size == 3
        attrs = mesh.face_attrs(f)
        tris = if verts.size == 4 && quad_method == "fixed"
                 [0, 1, 2, 0, 2, 3]
               else
                 Triangulator.triangulate(verts.map { |v| mesh.position(v) })
               end
        material, smooth = mesh.material(f), mesh.smooth?(f)
        (tris.size // 3).times do |t|
          ids = {tris[t * 3], tris[t * 3 + 1], tris[t * 3 + 2]}
          tv = ids.map { |i| verts[i] }.to_a
          ta = ids.map { |i| attrs[i] }.to_a
          if t == 0
            mesh.set_face(f, tv, ta)
            result << f
          else
            result << mesh.add_face(tv, ta, material: material, smooth: smooth)
          end
        end
      end
      result
    end

    # Collapses edges shorter than *distance*, deletes faces whose area is
    # at most *area* (after collapsing) and deletes loose vertices. Returns
    # `{collapsed vertices, removed faces, removed loose vertices}`.
    def self.remove_degenerates(mesh : Mesh, distance : Float64 = 1e-6, area : Float64 = 1e-12) : Tuple(Int32, Int32, Int32)
      parent = {} of Int32 => Int32
      find = uninitialized Proc(Int32, Int32)
      find = ->(v : Int32) do
        while (p = parent[v]?) && p != v
          v = p
        end
        v
      end
      mesh.edges.each do |e|
        next unless mesh.edge_length(e) <= distance
        a, b = mesh.edge_vertices(e)
        ra, rb = find.call(a), find.call(b)
        parent[{ra, rb}.max] = {ra, rb}.min if ra != rb
      end
      mapping = {} of Int32 => Int32
      parent.each_key do |v|
        r = find.call(v)
        mapping[v] = r if r != v
      end
      merge_vertices(mesh, mapping)
      tiny = mesh.faces.select { |f| mesh.face_area(f) <= area }
      delete_faces(mesh, tiny)
      loose = mesh.vertices.select { |v| mesh.vertex_use_count(v) == 0 }
      loose.each { |v| mesh.remove_vertex(v) }
      {mapping.size, tiny.size, loose.size}
    end
  end
end
