require "./spec_helper"

private def modelled : Document
  doc = Document.new
  doc.apply_json(ops(%([{"op":"add_primitive","type":"box","segments":[2,1,1]},{"op":"add_primitive","type":"cylinder","center":[2,0,0],"segments":[8]}])))
  doc.apply_json(ops(%([{"op":"select","mode":"face","query":{"normal":[0,1,0]}},{"op":"extrude","faces":"@selection","distance":0.3},{"op":"bevel","edges":[0,1],"width":0.05,"segments":2}])))
  doc.apply_json(ops(%([{"op":"unwrap","faces":#{doc.mesh.faces}},{"op":"set_material","faces":[0,1],"material":2},{"op":"set_smooth","faces":#{doc.mesh.faces.first(5)},"smooth":true}])))
  doc.apply_json(ops(%([{"op":"add_uv_set","name":"Lightmap"},{"op":"project_uvs","faces":#{doc.mesh.faces},"set":1},{"op":"set_color","faces":[3],"color":[1,0,0,1]},{"op":"set_edges","edges":[#{doc.mesh.edges.last}],"hard":true,"crease":0.5}])))
  doc
end

private def total_area(mesh : Mesh) : Float64
  mesh.faces.sum { |f| mesh.face_area(f) }
end

# Area of the render triangles (non-planar faces differ from their n-gon
# area).
private def render_area(mesh : Mesh) : Float64
  RenderMesh.build(mesh).primitives.sum do |p|
    point = ->(i : UInt32) { V3.new(p.positions[i * 3].to_f64, p.positions[i * 3 + 1].to_f64, p.positions[i * 3 + 2].to_f64) }
    (0...p.triangle_count).sum do |t|
      a, b, c = point.call(p.indices[t * 3]), point.call(p.indices[t * 3 + 1]), point.call(p.indices[t * 3 + 2])
      (b - a).cross(c - a).length * 0.5
    end
  end
end

describe RenderMesh do
  it "triangulates per material with welded vertices and unit tangents" do
    doc = modelled
    render = RenderMesh.build(doc.mesh)
    render.primitives.map(&.material).should eq([0, 2])
    render.uv_set_names.should eq(["UVMap", "Lightmap"])
    expected = doc.mesh.faces.sum { |f| doc.mesh.face_size(f) - 2 }
    render.triangle_count.should eq(expected)
    render.primitives.each do |p|
      p.indices.max.should be < p.vertex_count
      p.vertex_count.should be < p.indices.size
      p.uvs.size.should eq(2)
      p.colors.try(&.size).should eq(p.vertex_count * 4)
      p.vertex_count.times do |i|
        t = V3.new(p.tangents[i * 4].to_f64, p.tangents[i * 4 + 1].to_f64, p.tangents[i * 4 + 2].to_f64)
        n = V3.new(p.normals[i * 3].to_f64, p.normals[i * 3 + 1].to_f64, p.normals[i * 3 + 2].to_f64)
        t.length.should be_close(1.0, 1e-4)
        n.length.should be_close(1.0, 1e-5)
        t.dot(n).abs.should be < 1e-4
        p.tangents[i * 4 + 3].abs.should eq(1_f32)
      end
    end
  end

  it "converts to a Model asset and back" do
    doc = modelled
    asset = RenderMesh.build(doc.mesh).to_model_asset(name: "thing")
    asset.nodes.size.should eq(1)
    back = Mesh.from_model(asset)
    back.check_invariants!
    back.face_count.should eq(RenderMesh.build(doc.mesh).triangle_count)
    total_area(back).should be_close(render_area(doc.mesh), 1e-4)
    back.faces.map { |f| back.material(f) }.uniq!.sort!.should eq([0, 1])
  end

  it "applies node transforms when flattening a model" do
    doc = box_doc
    mesh3d = RenderMesh.build(doc.mesh).primitives[0].to_mesh3d
    node = Garnet::Model::Node.new("n", nil, [Garnet::Model::Primitive.new(mesh3d)],
      Garnet::Math::Transform3D.new(Garnet::Math::Vec3.new(5_f32, 0_f32, 0_f32), Garnet::Math::Quaternion.new, Garnet::Math::Vec3.new(-2_f32, 1_f32, 1_f32)))
    mesh = Mesh.from_model(Garnet::Model::Asset.new([node]))
    mesh.check_invariants!
    lo, hi = mesh.bounds
    lo.x.should be_close(4.0, 1e-6)
    hi.x.should be_close(6.0, 1e-6)
    # The mirroring scale keeps faces outward.
    mesh.transaction { Tools.recalculate_normals(mesh, mesh.faces).should be_empty }
    Mesh.from_mesh3d(mesh3d).face_count.should eq(12)
  end

  it "welds triangles back into a manifold mesh with seams and hard edges" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"sphere","segments":[12],"rings":6}])))
    doc.apply_json(ops(%([{"op":"set_smooth","faces":#{doc.mesh.faces},"smooth":true}])))
    p = RenderMesh.build(doc.mesh).primitives[0]
    mesh = Mesh.from_triangles(p.positions, p.indices, normals: p.normals, uvs: [p.uvs[0].as(Indexable(Float32))])
    mesh.check_invariants!
    mesh.manifold?.should be_true
    mesh.euler_characteristic.should eq(2)
    mesh.faces.all? { |f| mesh.smooth?(f) }.should be_true
    mesh.edges.count { |e| mesh.seam?(e) }.should be > 0
    mesh.edges.count { |e| mesh.hard?(e) }.should eq(0)
  end
end

describe GLB do
  it "round-trips the editable cage exactly" do
    doc = modelled
    bytes = GLB.to_bytes(doc.mesh, name: "prop", material_names: {2 => "Trim"})
    String.new(bytes[0, 4]).should eq("glTF")
    back = GLB.read(bytes)
    back.should eq(doc.mesh)
    back.to_bytes.should eq(doc.mesh.to_bytes)
  end

  it "imports the render triangles when ignoring the cage" do
    doc = modelled
    back = GLB.read(GLB.to_bytes(doc.mesh), use_cage: false)
    back.check_invariants!
    back.face_count.should eq(RenderMesh.build(doc.mesh).triangle_count)
    total_area(back).should be_close(render_area(doc.mesh), 1e-4)
    back.uv_set_names.size.should eq(2)
    back.colors_enabled?.should be_true
    plain = GLB.read(GLB.to_bytes(doc.mesh, include_cage: false))
    plain.to_bytes.should eq(back.to_bytes)
  end

  it "writes a standard glTF document" do
    doc = modelled
    bytes = GLB.to_bytes(doc.mesh, material_names: {2 => "Trim"})
    json_length = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[12, 4])
    gltf = JSON.parse(String.new(bytes[20, json_length]))
    gltf["asset"]["version"].should eq("2.0")
    prims = gltf["meshes"][0]["primitives"].as_a
    prims.size.should eq(2)
    attributes = prims[0]["attributes"].as_h.keys.sort!
    attributes.should eq(%w[COLOR_0 NORMAL POSITION TANGENT TEXCOORD_0 TEXCOORD_1])
    gltf["materials"].as_a.map(&.["name"].as_s).should contain("Trim")
    position = gltf["accessors"][prims[0]["attributes"]["POSITION"].as_i]
    position["min"].as_a.size.should eq(3)
  end

  it "writes files atomically and reads them back" do
    doc = box_doc
    path = File.tempname("mesh-edit", ".glb")
    begin
      GLB.write(doc.mesh, path)
      GLB.read(path).should eq(doc.mesh)
    ensure
      File.delete?(path)
    end
  end

  it "rejects malformed files" do
    expect_raises(Error) { GLB.read("nope".to_slice) }
    bytes = GLB.to_bytes(box_doc.mesh)
    expect_raises(Error) { GLB.read(bytes[0, bytes.size - 10]) }
  end
end
