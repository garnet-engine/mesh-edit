module Garnet::MeshEdit
  # Polygon triangulation by ear clipping.
  #
  # Polygons are projected onto their Newell plane. Each step clips the
  # valid ear (a convex corner whose triangle holds no other polygon point,
  # including points on its edges) with the largest minimum angle, which
  # avoids slivers. Concave polygons and collinear corners (left by loop
  # cuts and knife cuts) are handled; when no valid ear exists, because the
  # polygon is degenerate or self-intersecting, the least-bad corner is
  # clipped so triangulation always finishes with `n - 2` triangles.
  module Triangulator
    # Above this corner count only the first valid ear is taken per step.
    QUALITY_LIMIT = 64

    # Returns triangles as indices into *points*, three per triangle, in the
    # polygon's winding order.
    def self.triangulate(points : Indexable(V3)) : Array(Int32)
      n = points.size
      raise Error.new("A polygon needs at least three points", "invalid_value") if n < 3
      return [0, 1, 2] if n == 3
      normal = newell(points)
      if normal.length_squared <= 1e-300
        return fan(n)
      end
      normal = normal.normalize
      u = normal.perpendicular
      w = normal.cross(u)
      xs = points.map(&.dot(u))
      ys = points.map(&.dot(w))
      triangulate_2d(xs, ys)
    end

    # Triangulates a polygon given in 2D (counter-clockwise).
    def self.triangulate_2d(xs : Indexable(Float64), ys : Indexable(Float64)) : Array(Int32)
      n = xs.size
      return [0, 1, 2] if n == 3
      scale = 0.0
      n.times { |i| scale = {scale, xs[i].abs, ys[i].abs}.max }
      eps = (scale * scale) * 1e-12
      if n == 4
        if quad = quad_split(xs, ys, eps)
          return quad
        end
      end
      remaining = (0...n).to_a
      result = Array(Int32).new((n - 2) * 3)
      while remaining.size > 3
        m = remaining.size
        best = -1
        best_quality = -Float64::INFINITY
        m.times do |k|
          a, b, c = remaining[(k - 1) % m], remaining[k], remaining[(k + 1) % m]
          next unless cross(xs, ys, a, b, c) > eps
          next unless ear_empty?(xs, ys, remaining, a, b, c, eps)
          quality = min_angle(xs, ys, a, b, c)
          if quality > best_quality
            best_quality = quality
            best = k
          end
          break if m > QUALITY_LIMIT
        end
        if best < 0
          # Degenerate or self-intersecting: prefer the corner with the
          # largest signed area (collinear corners before reflex ones).
          best_area = -Float64::INFINITY
          m.times do |k|
            area = cross(xs, ys, remaining[(k - 1) % m], remaining[k], remaining[(k + 1) % m])
            if area > best_area
              best_area = area
              best = k
            end
          end
        end
        result << remaining[(best - 1) % m] << remaining[best] << remaining[(best + 1) % m]
        remaining.delete_at(best)
      end
      result << remaining[0] << remaining[1] << remaining[2]
      result
    end

    private def self.quad_split(xs, ys, eps) : Array(Int32)?
      d02 = (xs[2] - xs[0]) ** 2 + (ys[2] - ys[0]) ** 2
      d13 = (xs[3] - xs[1]) ** 2 + (ys[3] - ys[1]) ** 2
      ok02 = cross(xs, ys, 0, 1, 2) > eps && cross(xs, ys, 0, 2, 3) > eps
      ok13 = cross(xs, ys, 1, 2, 3) > eps && cross(xs, ys, 1, 3, 0) > eps
      if ok02 && (!ok13 || d02 <= d13)
        [0, 1, 2, 0, 2, 3]
      elsif ok13
        [1, 2, 3, 1, 3, 0]
      end
    end

    private def self.fan(n : Int32) : Array(Int32)
      result = [] of Int32
      (1...(n - 1)).each { |i| result << 0 << i << i + 1 }
      result
    end

    private def self.newell(points) : V3
      nx = ny = nz = 0.0
      points.size.times do |i|
        a = points[i]
        b = points[(i + 1) % points.size]
        nx += (a.y - b.y) * (a.z + b.z)
        ny += (a.z - b.z) * (a.x + b.x)
        nz += (a.x - b.x) * (a.y + b.y)
      end
      V3.new(nx, ny, nz)
    end

    private def self.cross(xs, ys, a, b, c) : Float64
      (xs[b] - xs[a]) * (ys[c] - ys[a]) - (ys[b] - ys[a]) * (xs[c] - xs[a])
    end

    private def self.ear_empty?(xs, ys, remaining, a, b, c, eps) : Bool
      remaining.each do |p|
        next if p == a || p == b || p == c
        px, py = xs[p], ys[p]
        next if same_point?(xs, ys, p, a) || same_point?(xs, ys, p, b) || same_point?(xs, ys, p, c)
        d1 = (xs[b] - xs[a]) * (py - ys[a]) - (ys[b] - ys[a]) * (px - xs[a])
        d2 = (xs[c] - xs[b]) * (py - ys[b]) - (ys[c] - ys[b]) * (px - xs[b])
        d3 = (xs[a] - xs[c]) * (py - ys[c]) - (ys[a] - ys[c]) * (px - xs[c])
        return false if d1 >= -eps && d2 >= -eps && d3 >= -eps
      end
      true
    end

    private def self.same_point?(xs, ys, p, q) : Bool
      xs[p] == xs[q] && ys[p] == ys[q]
    end

    private def self.min_angle(xs, ys, a, b, c) : Float64
      {angle(xs, ys, c, a, b), angle(xs, ys, a, b, c), angle(xs, ys, b, c, a)}.min
    end

    private def self.angle(xs, ys, p, q, r) : Float64
      ux, uy = xs[p] - xs[q], ys[p] - ys[q]
      vx, vy = xs[r] - xs[q], ys[r] - ys[q]
      ::Math.atan2((ux * vy - uy * vx).abs, ux * vx + uy * vy)
    end
  end
end
