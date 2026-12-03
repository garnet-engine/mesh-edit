require "./spec_helper"

private def signed_uv_area(mesh : Mesh, f : Int32, set = 0) : Float64
  n = mesh.face_size(f)
  a = 0.0
  n.times do |i|
    p = mesh.corner_attr(f, i)
    q = mesh.corner_attr(f, (i + 1) % n)
    a += p.u(set) * q.v(set) - q.u(set) * p.v(set)
  end
  a * 0.5
end

private def chart_boxes(mesh : Mesh, set = 0) : Array(Tuple(Float64, Float64, Float64, Float64))
  UV.uv_charts(mesh, mesh.faces, set).map do |chart|
    us = chart.faces.flat_map { |f| (0...mesh.face_size(f)).map { |i| mesh.corner_attr(f, i).u(set) } }
    vs = chart.faces.flat_map { |f| (0...mesh.face_size(f)).map { |i| mesh.corner_attr(f, i).v(set) } }
    {us.min, vs.min, us.max, vs.max}
  end
end

# Every UV inside [margin, 1 - margin], charts' boxes at least *margin*
# apart, and no chart turned inside out.
private def check_packed(mesh : Mesh, margin : Float64, set = 0) : Nil
  boxes = chart_boxes(mesh, set)
  boxes.each do |(u0, v0, u1, v1)|
    u0.should be >= margin - 1e-9
    v0.should be >= margin - 1e-9
    u1.should be <= 1 - margin + 1e-9
    v1.should be <= 1 - margin + 1e-9
  end
  boxes.each_with_index do |a, i|
    boxes.each_with_index do |b, j|
      next unless i < j
      apart = a[2] + margin <= b[0] + 1e-9 || b[2] + margin <= a[0] + 1e-9 ||
              a[3] + margin <= b[1] + 1e-9 || b[3] + margin <= a[1] + 1e-9
      apart.should be_true
    end
  end
  mesh.faces.each { |f| signed_uv_area(mesh, f, set).should be >= -1e-12 }
end

# Ratio of UV edge length to 3D edge length over the faces' edges.
private def stretch(mesh : Mesh, faces : Array(Int32), set = 0) : Array(Float64)
  faces.flat_map do |f|
    n = mesh.face_size(f)
    verts = mesh.face_vertices(f)
    (0...n).map do |i|
      a = mesh.corner_attr(f, i)
      b = mesh.corner_attr(f, (i + 1) % n)
      uv = ::Math.hypot(a.u(set) - b.u(set), a.v(set) - b.v(set))
      uv / (mesh.position(verts[i]) - mesh.position(verts[(i + 1) % n])).length
    end
  end
end

describe UV do
  it "projects planar, box, cylindrical and spherical UVs" do
    doc = box_doc
    mesh = doc.mesh
    edit(doc, %([{"op":"project_uvs","faces":#{mesh.faces},"method":"box","scale":2}]))
    mesh.faces.each { |f| UV.uv_area_of(mesh, f, 0).should be_close(4.0, 1e-9) }
    mesh.faces.each { |f| signed_uv_area(mesh, f).should be > 0 }
    edit(doc, %([{"op":"project_uvs","faces":#{mesh.faces},"method":"planar","axis":[0,1,0]}]))
    top = faces_facing(mesh, V3.new(0.0, 1.0, 0.0)).first
    UV.uv_area_of(mesh, top, 0).should be_close(1.0, 1e-9)
    edit(doc, %([{"op":"project_uvs","faces":#{mesh.faces},"method":"spherical"}]))
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"cylinder","caps":"none","segments":[8]}])))
    doc.apply_json(ops(%([{"op":"project_uvs","faces":#{doc.mesh.faces},"method":"cylindrical"}])))
    us = doc.mesh.faces.flat_map { |f| (0...4).map { |i| doc.mesh.corner_attr(f, i).u(0) } }
    (us.max - us.min).should be_close(1.0, 1e-9)
    doc.mesh.faces.each { |f| UV.uv_area_of(doc.mesh, f, 0).should be_close(1.0 / 8, 1e-9) }
  end

  it "splits charts at seams" do
    doc = box_doc
    UV.seam_charts(doc.mesh, doc.mesh.faces).size.should eq(UV.uv_charts(doc.mesh, doc.mesh.faces, 0).size)
    doc.apply_json(ops(%([{"op":"mark_seam","edges":#{doc.mesh.edges},"seam":false}])))
    UV.seam_charts(doc.mesh, doc.mesh.faces).size.should eq(1)
    doc.apply_json(ops(%([{"op":"mark_seam","edges":#{doc.mesh.edges}}])))
    UV.seam_charts(doc.mesh, doc.mesh.faces).size.should eq(6)
  end

  it "unwraps a flat grid without distortion" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"plane","segments":[4,3],"size":[2,1,1.5]},{"op":"translate","vertices":[0],"offset":[0,0,0.1]}])))
    results = edit(doc, %([{"op":"unwrap","faces":#{doc.mesh.faces},"margin":0.02}]))
    results[0]["charts"].should eq(1)
    ratios = stretch(doc.mesh, doc.mesh.faces)
    (ratios.max - ratios.min).should be < 1e-6
    check_packed(doc.mesh, 0.02)
  end

  it "unwraps a cylinder side cut along its seam without distortion" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"cylinder","caps":"none","segments":[12],"rings":3}])))
    edit(doc, %([{"op":"unwrap","faces":#{doc.mesh.faces}}]))
    ratios = stretch(doc.mesh, doc.mesh.faces)
    (ratios.max / ratios.min).should be < 1.0 + 1e-6
    check_packed(doc.mesh, 0.01)
  end

  it "unwraps and packs closed shapes into the unit square" do
    %w[box sphere torus stairs].each do |type|
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"#{type}"}])))
      doc.apply_json(ops(%([{"op":"unwrap","faces":#{doc.mesh.faces},"margin":0.015}])))
      check_packed(doc.mesh, 0.015)
      if type == "box"
        # Flat charts unwrap without distortion.
        ratios = stretch(doc.mesh, doc.mesh.faces)
        (ratios.max / ratios.min).should be < 1.0 + 1e-6
      end
    end
  end

  it "packs to bounds with rotation and padding in pixels" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"box","segments":[1,3,1]},{"op":"mark_seam","edges":[]}])))
    doc.apply_json(ops(%([{"op":"project_uvs","faces":#{doc.mesh.faces},"method":"box"}])))
    results = edit(doc, %([{"op":"pack_uvs","faces":#{doc.mesh.faces},"padding_px":8,"resolution":512}]))
    results[0]["scale"].as_f.should be > 0
    check_packed(doc.mesh, 8.0 / 512)
    edit(doc, %([{"op":"pack_uvs","faces":#{doc.mesh.faces},"margin":0,"rotate":false}]))
    check_packed(doc.mesh, 0.0)
  end

  it "packs at a fixed texel density" do
    doc = box_doc
    doc.apply_json(ops(%([{"op":"project_uvs","faces":#{doc.mesh.faces},"method":"box"}])))
    edit(doc, %([{"op":"pack_uvs","faces":#{doc.mesh.faces},"texel_density":256,"resolution":1024}]))
    UV.density_of(doc.mesh, doc.mesh.faces, 0, 1024).should be_close(256.0, 1e-6)
    check_packed(doc.mesh, 0.01)
    error = expect_raises(Error) { doc.apply_json(ops(%([{"op":"pack_uvs","faces":#{doc.mesh.faces},"texel_density":4096}]))) }
    error.code.should eq("out_of_range")
  end

  it "normalizes texel density across charts" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"box"},{"op":"add_primitive","type":"box","center":[3,0,0],"size":[2,2,2]}])))
    doc.apply_json(ops(%([{"op":"project_uvs","faces":#{doc.mesh.faces},"method":"box"}])))
    small = doc.mesh.faces.select { |f| doc.mesh.face_center(f).x < 1.5 }
    doc.apply_json(ops(%([{"op":"project_uvs","faces":#{small},"method":"box","scale":3}])))
    results = edit(doc, %([{"op":"normalize_texel_density","faces":#{doc.mesh.faces},"resolution":512}]))
    density = results[0]["density"].as_f
    UV.uv_charts(doc.mesh, doc.mesh.faces, 0).each do |chart|
      UV.density_of(doc.mesh, chart.faces, 0, 512).should be_close(density, 1e-6)
    end
    edit(doc, %([{"op":"normalize_texel_density","faces":#{doc.mesh.faces},"density":100}]))
    UV.density_of(doc.mesh, doc.mesh.faces, 0, 1024).should be_close(100.0, 1e-6)
  end

  it "keeps UVs through topology edits" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"plane"}])))
    doc.apply_json(ops(%([{"op":"subdivide","smooth":false}])))
    doc.mesh.faces.sum { |f| UV.uv_area_of(doc.mesh, f, 0) }.should be_close(1.0, 1e-9)
    doc.apply_json(ops(%([{"op":"triangulate"}])))
    doc.mesh.faces.sum { |f| UV.uv_area_of(doc.mesh, f, 0) }.should be_close(1.0, 1e-9)
  end

  it "solves sparse systems with conjugate gradients" do
    rows = [{0 => 4.0, 1 => 1.0}, {0 => 1.0, 1 => 3.0}]
    x = UV.conjugate_gradient(rows, [1.0, 2.0])
    x[0].should be_close(1.0 / 11, 1e-10)
    x[1].should be_close(7.0 / 11, 1e-10)
  end
end
