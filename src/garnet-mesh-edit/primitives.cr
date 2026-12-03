module Garnet::MeshEdit
  # Parametric primitive generators. Each adds closed (or, for planes,
  # open), consistently outward-wound geometry with UV set 0 laid out per
  # part, marks seams where the UV layout is cut, and returns the new face
  # ids. Call them inside `Mesh#transaction`.
  module Primitives
    private class Builder
      getter faces = [] of Int32

      def initialize(@mesh : Mesh, @center : V3, @material : Int32)
      end

      def vert(p : V3) : Int32
        @mesh.add_vertex(p + @center)
      end

      # Adds a face, flipping it when its normal points against *outward*.
      def face(verts : Array(Int32), uvs : Array(Tuple(Float64, Float64)), outward : V3? = nil) : Int32
        attrs = uvs.map do |(u, v)|
          a = CornerAttr.blank(@mesh.uv_set_count)
          @mesh.uv_set_count > 0 ? a.with_uv(0, u, v) : a
        end
        if outward
          normal = @mesh.newell(verts.map { |v| @mesh.position(v) })
          if normal.dot(outward) < 0
            verts = verts.reverse
            attrs = attrs.reverse
          end
        end
        f = @mesh.add_face(verts, attrs, material: @material)
        @faces << f
        f
      end

      def seam(a : Int32, b : Int32) : Nil
        if e = @mesh.edge_between(a, b)
          @mesh.set_seam(e, true)
        end
      end
    end

    private def self.check_positive(name : String, *values : Number) : Nil
      unless values.all? { |v| v.finite? && v > 0 }
        raise Error.new("#{name} must be positive and finite", "out_of_range")
      end
    end

    private def self.check_segments(name : String, value : Int32, min : Int32, max : Int32 = 4096) : Nil
      raise Error.new("#{name} must be within #{min}..#{max}", "out_of_range") unless min <= value <= max
    end

    # Axis-aligned box of *size* centred on *center*, with *segments* cuts
    # along x, y and z. Each side is UV-mapped to the full 0..1 square.
    def self.box(mesh : Mesh, size : V3 = V3.new(1.0, 1.0, 1.0), segments : Tuple(Int32, Int32, Int32) = {1, 1, 1},
                 center : V3 = V3.zero, material : Int32 = 0) : Array(Int32)
      check_positive("Box size", size.x, size.y, size.z)
      segments.each { |s| check_segments("Box segments", s, 1, 256) }
      b = Builder.new(mesh, center, material)
      sx, sy, sz = segments
      counts = {sx, sy, sz}
      lattice = {} of Tuple(Int32, Int32, Int32) => Int32
      at = ->(i : Int32, j : Int32, k : Int32) do
        lattice[{i, j, k}] ||= b.vert(V3.new(size.x * (i / sx - 0.5), size.y * (j / sy - 0.5), size.z * (k / sz - 0.5)))
      end
      3.times do |axis|
        {0, counts[axis]}.each do |level|
          ua = (axis + 1) % 3
          va = (axis + 2) % 3
          outward = V3.zero.with(axis, level == 0 ? -1.0 : 1.0)
          counts[ua].times do |p|
            counts[va].times do |q|
              coords = [{p, q}, {p + 1, q}, {p + 1, q + 1}, {p, q + 1}]
              verts = coords.map do |(cu, cv)|
                idx = [0, 0, 0]
                idx[axis] = level
                idx[ua] = cu
                idx[va] = cv
                at.call(idx[0], idx[1], idx[2])
              end
              uvs = coords.map { |(cu, cv)| {cu / counts[ua], cv / counts[va]} }
              b.face(verts, uvs, outward)
            end
          end
        end
      end
      mark_seams_by_uv(mesh, b.faces)
      b.faces
    end

    # Flat XZ plane facing +Y with *segments* cuts along x and z.
    def self.plane(mesh : Mesh, size : Tuple(Float64, Float64) = {1.0, 1.0}, segments : Tuple(Int32, Int32) = {1, 1},
                   center : V3 = V3.zero, material : Int32 = 0) : Array(Int32)
      check_positive("Plane size", size[0], size[1])
      segments.each { |s| check_segments("Plane segments", s, 1, 1024) }
      b = Builder.new(mesh, center, material)
      nx, nz = segments
      grid = Array(Array(Int32)).new(nx + 1) do |i|
        Array(Int32).new(nz + 1) { |k| b.vert(V3.new(size[0] * (i / nx - 0.5), 0.0, size[1] * (k / nz - 0.5))) }
      end
      up = V3.new(0.0, 1.0, 0.0)
      nx.times do |i|
        nz.times do |k|
          verts = [grid[i][k], grid[i + 1][k], grid[i + 1][k + 1], grid[i][k + 1]]
          uvs = [{i / nx, k / nz}, {(i + 1) / nx, k / nz}, {(i + 1) / nx, (k + 1) / nz}, {i / nx, (k + 1) / nz}]
          b.face(verts, uvs, up)
        end
      end
      b.faces
    end

    # Cylinder (or cone/frustum when *top_radius* differs) along Y with
    # *segments* around and *rings* height divisions. *caps* is `"ngon"`,
    # `"fan"` or `"none"`. A top radius of zero makes a cone with an apex.
    def self.cylinder(mesh : Mesh, radius : Float64 = 0.5, depth : Float64 = 1.0, segments : Int32 = 16, rings : Int32 = 1,
                      caps : String = "ngon", top_radius : Float64? = nil, center : V3 = V3.zero,
                      material : Int32 = 0) : Array(Int32)
      top = top_radius || radius
      check_positive("Cylinder radius and depth", radius, depth)
      raise Error.new("Top radius must be finite and nonnegative", "out_of_range") unless top.finite? && top >= 0
      check_segments("Cylinder segments", segments, 3)
      check_segments("Cylinder rings", rings, 1)
      raise Error.new("Caps must be ngon, fan or none", "invalid_value") unless {"ngon", "fan", "none"}.includes?(caps)
      b = Builder.new(mesh, center, material)
      apex = top == 0
      levels = apex ? rings - 1 : rings
      ringv = (0..levels).map do |r|
        t = r / rings
        y = depth * (t - 0.5)
        rad = radius + (top - radius) * t
        Array(Int32).new(segments) do |i|
          a = 2 * ::Math::PI * i / segments
          b.vert(V3.new(rad * ::Math.cos(a), y, -rad * ::Math.sin(a)))
        end
      end
      tip = b.vert(V3.new(0.0, depth * 0.5, 0.0)) if apex
      side_out = ->(i : Int32) { a = 2 * ::Math::PI * (i + 0.5) / segments; V3.new(::Math.cos(a), 0.0, -::Math.sin(a)) }
      levels.times do |r|
        segments.times do |i|
          j = (i + 1) % segments
          verts = [ringv[r][i], ringv[r][j], ringv[r + 1][j], ringv[r + 1][i]]
          uvs = [{i / segments, r / rings}, {(i + 1) / segments, r / rings}, {(i + 1) / segments, (r + 1) / rings}, {i / segments, (r + 1) / rings}]
          b.face(verts, uvs, side_out.call(i))
        end
      end
      if t = tip
        segments.times do |i|
          j = (i + 1) % segments
          b.face([ringv[levels][i], ringv[levels][j], t],
            [{i / segments, levels / rings}, {(i + 1) / segments, levels / rings}, {(i + 0.5) / segments, 1.0}], side_out.call(i))
        end
      end
      cap(b, mesh, ringv[0], segments, caps, V3.new(0.0, -1.0, 0.0), V3.new(0.0, -depth * 0.5, 0.0))
      cap(b, mesh, ringv[levels], segments, caps, V3.new(0.0, 1.0, 0.0), V3.new(0.0, depth * 0.5, 0.0)) unless apex
      mark_seams_by_uv(mesh, b.faces)
      b.faces
    end

    private def self.cap(b : Builder, mesh : Mesh, ring : Array(Int32), segments : Int32, caps : String, outward : V3, middle : V3) : Nil
      uv = ->(i : Int32) { a = 2 * ::Math::PI * i / segments; {0.5 + 0.5 * ::Math.cos(a), 0.5 + 0.5 * ::Math.sin(a)} }
      case caps
      when "ngon"
        b.face(ring.dup, (0...segments).map { |i| uv.call(i) }, outward)
      when "fan"
        c = b.vert(middle)
        segments.times do |i|
          j = (i + 1) % segments
          b.face([ring[i], ring[j], c], [uv.call(i), uv.call(j), {0.5, 0.5}], outward)
        end
      end
    end

    # UV sphere with *segments* around and *rings* latitude bands.
    def self.sphere(mesh : Mesh, radius : Float64 = 0.5, segments : Int32 = 16, rings : Int32 = 8,
                    center : V3 = V3.zero, material : Int32 = 0) : Array(Int32)
      check_positive("Sphere radius", radius)
      check_segments("Sphere segments", segments, 3)
      check_segments("Sphere rings", rings, 2)
      b = Builder.new(mesh, center, material)
      bottom = b.vert(V3.new(0.0, -radius, 0.0))
      bands = (1...rings).map do |r|
        phi = ::Math::PI * r / rings
        y = -radius * ::Math.cos(phi)
        rad = radius * ::Math.sin(phi)
        Array(Int32).new(segments) do |i|
          a = 2 * ::Math::PI * i / segments
          b.vert(V3.new(rad * ::Math.cos(a), y, -rad * ::Math.sin(a)))
        end
      end
      top = b.vert(V3.new(0.0, radius, 0.0))
      outward = ->(verts : Array(Int32)) do
        sum = V3.zero
        verts.each { |v| sum += mesh.position(v) - center }
        sum
      end
      segments.times do |i|
        j = (i + 1) % segments
        u0, u1 = i / segments, (i + 1) / segments
        verts = [bands[0][i], bottom, bands[0][j]]
        b.face(verts, [{u0, 1.0 / rings}, {(u0 + u1) * 0.5, 0.0}, {u1, 1.0 / rings}], outward.call(verts))
        (rings - 2).times do |r|
          verts = [bands[r][i], bands[r][j], bands[r + 1][j], bands[r + 1][i]]
          v0, v1 = (r + 1) / rings, (r + 2) / rings
          b.face(verts, [{u0, v0}, {u1, v0}, {u1, v1}, {u0, v1}], outward.call(verts))
        end
        verts = [bands[-1][i], bands[-1][j], top]
        b.face(verts, [{u0, (rings - 1) / rings}, {u1, (rings - 1) / rings}, {(u0 + u1) * 0.5, 1.0}], outward.call(verts))
      end
      mark_seams_by_uv(mesh, b.faces)
      b.faces
    end

    # Torus in the XZ plane: *major_radius* to the tube centre, *minor_radius*
    # for the tube, with *major_segments* around and *minor_segments* across.
    def self.torus(mesh : Mesh, major_radius : Float64 = 0.5, minor_radius : Float64 = 0.15, major_segments : Int32 = 24,
                   minor_segments : Int32 = 12, center : V3 = V3.zero, material : Int32 = 0) : Array(Int32)
      check_positive("Torus radii", major_radius, minor_radius)
      raise Error.new("Torus minor radius must be below the major radius", "out_of_range") unless minor_radius < major_radius
      check_segments("Torus major segments", major_segments, 3)
      check_segments("Torus minor segments", minor_segments, 3)
      b = Builder.new(mesh, center, material)
      grid = Array(Array(Int32)).new(major_segments) do |i|
        a = 2 * ::Math::PI * i / major_segments
        dir = V3.new(::Math.cos(a), 0.0, -::Math.sin(a))
        Array(Int32).new(minor_segments) do |j|
          t = 2 * ::Math::PI * j / minor_segments
          b.vert(dir * (major_radius + minor_radius * ::Math.cos(t)) + V3.new(0.0, minor_radius * ::Math.sin(t), 0.0))
        end
      end
      major_segments.times do |i|
        ni = (i + 1) % major_segments
        minor_segments.times do |j|
          nj = (j + 1) % minor_segments
          verts = [grid[i][j], grid[ni][j], grid[ni][nj], grid[i][nj]]
          mid_a = 2 * ::Math::PI * (i + 0.5) / major_segments
          ring_center = V3.new(::Math.cos(mid_a), 0.0, -::Math.sin(mid_a)) * major_radius
          sum = V3.zero
          verts.each { |v| sum += mesh.position(v) - center - ring_center }
          u0, u1 = i / major_segments, (i + 1) / major_segments
          v0, v1 = j / minor_segments, (j + 1) / minor_segments
          b.face(verts, [{u0, v0}, {u1, v0}, {u1, v1}, {u0, v1}], sum)
        end
      end
      mark_seams_by_uv(mesh, b.faces)
      b.faces
    end

    # Straight stairs climbing toward +Z: *steps* steps of *step_height*
    # and *step_depth*, *width* wide along X, as a closed solid whose two
    # side faces are concave n-gons.
    def self.stairs(mesh : Mesh, steps : Int32 = 4, width : Float64 = 1.0, step_height : Float64 = 0.2,
                    step_depth : Float64 = 0.3, center : V3 = V3.zero, material : Int32 = 0) : Array(Int32)
      check_segments("Stair steps", steps, 1, 1024)
      check_positive("Stair dimensions", width, step_height, step_depth)
      b = Builder.new(mesh, center, material)
      # Profile in (z, y), starting at the bottom front.
      profile = [{0.0, 0.0}]
      steps.times do |s|
        profile << {s * step_depth, (s + 1) * step_height}
        profile << {(s + 1) * step_depth, (s + 1) * step_height}
      end
      profile << {steps * step_depth, 0.0}
      area = 0.0
      profile.size.times do |i|
        a, c = profile[i], profile[(i + 1) % profile.size]
        area += a[0] * c[1] - c[0] * a[1]
      end
      profile.reverse! if area < 0
      half = width * 0.5
      left = profile.map { |(z, y)| b.vert(V3.new(-half, y, z)) }
      right = profile.map { |(z, y)| b.vert(V3.new(half, y, z)) }
      span = {steps * step_depth, steps * step_height}.max
      side_uv = profile.map { |(z, y)| {z / span, y / span} }
      b.face(left.dup, side_uv, V3.new(-1.0, 0.0, 0.0))
      b.face(right.dup, side_uv, V3.new(1.0, 0.0, 0.0))
      lengths = [0.0]
      profile.size.times do |i|
        a, c = profile[i], profile[(i + 1) % profile.size]
        lengths << lengths[-1] + ::Math.sqrt((c[0] - a[0]) ** 2 + (c[1] - a[1]) ** 2)
      end
      total = lengths[-1]
      profile.size.times do |i|
        j = (i + 1) % profile.size
        dz = profile[j][0] - profile[i][0]
        dy = profile[j][1] - profile[i][1]
        outward = V3.new(0.0, -dz, dy)
        v0, v1 = lengths[i] / total, lengths[i + 1] / total
        b.face([left[i], left[j], right[j], right[i]], [{0.0, v0}, {0.0, v1}, {1.0, v1}, {1.0, v0}], outward)
      end
      mark_seams_by_uv(mesh, b.faces)
      b.faces
    end

    # Marks seams on edges among *faces* whose two sides disagree on UV set 0.
    def self.mark_seams_by_uv(mesh : Mesh, faces : Array(Int32)) : Nil
      return if mesh.uv_set_count == 0
      faces.flat_map { |f| mesh.face_edges(f) }.uniq!.each do |e|
        adjacent = mesh.edge_faces(e)
        next unless adjacent.size == 2
        a, c = mesh.edge_vertices(e)
        f0, f1 = adjacent
        if uv_at(mesh, f0, a) != uv_at(mesh, f1, a) || uv_at(mesh, f0, c) != uv_at(mesh, f1, c)
          mesh.set_seam(e, true)
        end
      end
    end

    private def self.uv_at(mesh : Mesh, f : Int32, v : Int32) : Tuple(Float64, Float64)
      attr = mesh.corner_attr(f, mesh.corner_index!(f, v))
      {attr.u(0), attr.v(0)}
    end
  end
end
