require "../../../src/garnet-mesh-edit"
include Garnet::MeshEdit

OUT = ARGV[0]

def fmt(x) : String
  "%.9g" % x.to_f32
end

def dump(name : String, sizes : Array(Int32), data : Array(Float32))
  File.open(File.join(OUT, "#{name}.in"), "w") do |io|
    io.puts sizes.size
    io.puts sizes.join(" ")
    (data.size // 8).times { |i| io.puts data[i * 8, 8].map { |x| fmt(x) }.join(" ") }
  end
end

def from_mesh(name : String, mesh : Mesh, auto_smooth = nil)
  offsets = mesh.corner_offsets
  normals = mesh.corner_normals(auto_smooth)
  sizes = [] of Int32
  data = [] of Float32
  mesh.faces.each do |f|
    sizes << mesh.face_size(f)
    mesh.face_vertices(f).each_with_index do |v, i|
      p = mesh.position(v)
      o = (offsets[f] + i) * 3
      a = mesh.corner_attr(f, i)
      data.concat([p.x, p.y, p.z, normals[o], normals[o + 1], normals[o + 2], a.u(0), a.v(0)].map(&.to_f32))
    end
  end
  dump(name, sizes, data)
end

def doc(json : String) : Document
  d = Document.new
  d.apply_json(JSON.parse(json).as_a)
  d
end

def edit(d : Document, json : String) : Nil
  d.apply_json(JSON.parse(json).as_a)
end

sphere = doc(%([{"op":"add_primitive","type":"sphere","segments":[16],"rings":8}]))
edit(sphere, %([{"op":"set_smooth","faces":#{sphere.mesh.faces},"smooth":true}]))
from_mesh("sphere", sphere.mesh)

box = doc(%([{"op":"add_primitive","type":"box","segments":[2,1,1]}]))
edit(box, %([{"op":"unwrap","faces":#{box.mesh.faces}}]))
from_mesh("box_unwrapped", box.mesh)

torus = doc(%([{"op":"add_primitive","type":"torus","major_segments":12,"minor_segments":6}]))
half = torus.mesh.faces.select { |f| torus.mesh.face_center(f).x < 0 }
edit(torus, %([{"op":"delete","faces":#{half}}]))
edit(torus, %([{"op":"mirror","axis":"x"}]))
edit(torus, %([{"op":"set_smooth","faces":#{torus.mesh.faces},"smooth":true}]))
from_mesh("torus_mirrored", torus.mesh)

from_mesh("stairs_ngons", doc(%([{"op":"add_primitive","type":"stairs","steps":3}])).mesh, 0.5)

# Hand-built degenerate cases: zero-area UVs, coincident positions, a quad
# with one degenerate triangle, mirrored and flipped UVs, a pentagon (the
# reference ignores faces that are not triangles or quads).
sizes = [3, 3, 4, 4, 3, 5, 3]
data = [] of Float32
corner = ->(p : {Float64, Float64, Float64}, n : {Float64, Float64, Float64}, uv : {Float64, Float64}) do
  data.concat([p[0], p[1], p[2], n[0], n[1], n[2], uv[0], uv[1]].map(&.to_f32))
end
up = {0.0, 0.0, 1.0}
corner.call({0.0, 0.0, 0.0}, up, {0.0, 0.0}); corner.call({1.0, 0.0, 0.0}, up, {0.0, 0.0}); corner.call({0.0, 1.0, 0.0}, up, {0.0, 0.0})
corner.call({0.0, 0.0, 0.0}, up, {0.0, 0.0}); corner.call({0.0, 0.0, 0.0}, up, {1.0, 0.0}); corner.call({0.0, 1.0, 0.0}, up, {0.0, 1.0})
corner.call({1.0, 0.0, 0.0}, up, {0.0, 0.0}); corner.call({2.0, 0.0, 0.0}, up, {1.0, 0.0}); corner.call({2.0, 0.0, 0.0}, up, {1.0, 0.0}); corner.call({1.0, 1.0, 0.0}, up, {0.0, 1.0})
corner.call({0.0, 1.0, 0.0}, up, {1.0, 0.0}); corner.call({1.0, 1.0, 0.0}, up, {0.0, 0.0}); corner.call({1.0, 2.0, 0.0}, up, {0.0, 1.0}); corner.call({0.0, 2.0, 0.0}, up, {1.0, 1.0})
corner.call({1.0, 1.0, 0.0}, up, {0.0, 0.0}); corner.call({2.0, 0.0, 0.0}, up, {1.0, 0.0}); corner.call({2.0, 1.0, 0.0}, {0.0, 0.6, 0.8}, {1.0, 1.0})
5.times { |i| a = i * 2 * ::Math::PI / 5; corner.call({::Math.cos(a) + 5, ::Math.sin(a), 0.0}, up, {::Math.cos(a), ::Math.sin(a)}) }
corner.call({0.0, 0.0, 0.0}, {0.0, 0.0, -1.0}, {0.0, 0.0}); corner.call({0.0, 1.0, 0.0}, {0.0, 0.0, -1.0}, {0.0, 1.0}); corner.call({1.0, 0.0, 0.0}, {0.0, 0.0, -1.0}, {1.0, 0.0})
dump("degenerate", sizes, data)

# Random soup with shared corners: exercises the weld, grouping and sorting.
rng = Random.new(1234)
pool = (0...40).map { [rng.rand(-1.0..1.0), rng.rand(-1.0..1.0), rng.rand(-1.0..1.0), rng.rand(-1.0..1.0), rng.rand(-1.0..1.0), rng.rand(-1.0..1.0), rng.rand, rng.rand] }
sizes = [] of Int32
data = [] of Float32
120.times do
  n = rng.rand < 0.3 ? 4 : 3
  sizes << n
  n.times do
    c = pool[rng.rand(pool.size)]
    nl = ::Math.sqrt(c[3] ** 2 + c[4] ** 2 + c[5] ** 2)
    data.concat([c[0], c[1], c[2], c[3] / nl, c[4] / nl, c[5] / nl, c[6], c[7]].map(&.to_f32))
  end
end
dump("random_soup", sizes, data)
