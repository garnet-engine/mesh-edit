require "./spec_helper"

private def area2d(xs, ys, a, b, c) : Float64
  ((xs[b] - xs[a]) * (ys[c] - ys[a]) - (ys[b] - ys[a]) * (xs[c] - xs[a])) * 0.5
end

private def polygon_area(xs, ys) : Float64
  n = xs.size
  (0...n).sum { |i| xs[i] * ys[(i + 1) % n] - xs[(i + 1) % n] * ys[i] } * 0.5
end

# Checks a triangulation: n - 2 triangles, every triangle counter-clockwise
# (non-negative area), each index used, and total area equal to the polygon.
private def check(xs : Array(Float64), ys : Array(Float64)) : Array(Int32)
  tris = Triangulator.triangulate_2d(xs, ys)
  n = xs.size
  tris.size.should eq((n - 2) * 3)
  tris.uniq.sort!.should eq((0...n).to_a)
  total = 0.0
  (tris.size // 3).times do |t|
    a = area2d(xs, ys, tris[t * 3], tris[t * 3 + 1], tris[t * 3 + 2])
    a.should be >= -1e-12
    total += a
  end
  total.should be_close(polygon_area(xs, ys), 1e-9)
  tris
end

describe Triangulator do
  it "splits a convex quad along the shorter diagonal" do
    Triangulator.triangulate_2d([0.0, 4.0, 5.0, 0.0], [0.0, 0.0, 1.0, 1.0]).should eq([1, 2, 3, 1, 3, 0])
    check([0.0, 1.0, 1.0, 0.0], [0.0, 0.0, 1.0, 1.0])
  end

  it "triangulates a concave quad (dart)" do
    check([0.0, 2.0, 0.5, 0.0], [0.0, 0.0, 0.5, 2.0])
  end

  it "triangulates concave polygons (L, comb, star)" do
    check([0.0, 2.0, 2.0, 1.0, 1.0, 0.0], [0.0, 0.0, 1.0, 1.0, 2.0, 2.0])
    xs = [] of Float64
    ys = [] of Float64
    xs << 0.0 << 7.0
    ys << 0.0 << 0.0
    3.downto(0) do |i|
      xs << i * 2.0 + 1.0 << i * 2.0 + 0.5 << i * 2.0
      ys << 3.0 << 1.0 << 3.0
    end
    xs.pop
    ys.pop
    xs.pop
    ys.pop
    xs << 0.0
    ys << 3.0
    check(xs, ys)
    sx = [] of Float64
    sy = [] of Float64
    10.times do |i|
      r = i.even? ? 2.0 : 0.7
      a = ::Math::PI * 2 * i / 10
      sx << r * ::Math.cos(a)
      sy << r * ::Math.sin(a)
    end
    check(sx, sy)
  end

  it "handles collinear corners left by cuts" do
    check([0.0, 0.5, 1.0, 1.0, 1.0, 0.5, 0.0, 0.0], [0.0, 0.0, 0.0, 0.5, 1.0, 1.0, 1.0, 0.5])
    check([0.0, 1.0, 2.0, 3.0, 1.5], [0.0, 0.0, 0.0, 0.0, 1.0])
  end

  it "avoids slivers on regular polygons" do
    n = 12
    xs = (0...n).map { |i| ::Math.cos(2 * ::Math::PI * i / n) }
    ys = (0...n).map { |i| ::Math.sin(2 * ::Math::PI * i / n) }
    tris = check(xs, ys)
    min = (0...tris.size // 3).min_of do |t|
      a, b, c = tris[t * 3], tris[t * 3 + 1], tris[t * 3 + 2]
      area2d(xs, ys, a, b, c)
    end
    min.should be > 0.05
  end

  it "always finishes on degenerate input" do
    tris = Triangulator.triangulate_2d([0.0, 1.0, 2.0, 3.0], [0.0, 0.0, 0.0, 0.0])
    tris.size.should eq(6)
    # Self-intersecting bow tie.
    Triangulator.triangulate_2d([0.0, 1.0, 0.0, 1.0, 0.5], [0.0, 1.0, 1.0, 0.0, -1.0]).size.should eq(9)
  end

  it "projects 3D polygons onto their plane" do
    points = [V3.new(0.0, 0.0, 0.0), V3.new(0.0, 2.0, 0.0), V3.new(0.0, 2.0, 2.0), V3.new(0.0, 1.0, 1.0), V3.new(0.0, 0.0, 2.0)]
    tris = Triangulator.triangulate(points)
    tris.size.should eq(9)
    (tris.size // 3).times do |t|
      a, b, c = points[tris[t * 3]], points[tris[t * 3 + 1]], points[tris[t * 3 + 2]]
      (b - a).cross(c - a).dot(V3.new(1.0, 0.0, 0.0)).should be >= 0
    end
    expect_raises(Error) { Triangulator.triangulate([V3.zero, V3.zero]) }
  end

  it "triangulates a stairs side n-gon in the mesh" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"stairs","steps":6}])))
    side = doc.mesh.faces.max_by { |f| doc.mesh.face_size(f) }
    area = doc.mesh.face_area(side)
    doc.apply_json(ops(%([{"op":"triangulate","faces":[#{side}]}])))
    tris = doc.mesh.faces.select { |f| doc.mesh.face_normal(f).dot(V3.new(1.0, 0.0, 0.0)).abs > 0.99 && doc.mesh.face_size(f) == 3 }
    tris.sum { |f| doc.mesh.face_area(f) }.should be_close(area, 1e-9)
    doc.mesh.manifold?.should be_true
  end
end
