require "./spec_helper"

private def quad_mesh : Mesh
  mesh = Mesh.new
  mesh.transaction do
    v = [{0, 0}, {1, 0}, {1, 1}, {0, 1}].map { |(x, z)| mesh.add_vertex(V3.new(x.to_f, 0.0, z.to_f)) }
    mesh.add_face(v)
  end
  mesh
end

describe Mesh do
  it "stores n-gons with integer ids and an edge table" do
    mesh = quad_mesh
    mesh.vertex_count.should eq(4)
    mesh.edge_count.should eq(4)
    mesh.face_count.should eq(1)
    mesh.face_vertices(0).should eq([0, 1, 2, 3])
    mesh.edge_between(2, 1).should eq(mesh.face_edges(0)[1])
    mesh.boundary_edge?(0).should be_true
    mesh.face_area(0).should be_close(1.0, 1e-12)
    mesh.check_invariants!
    mesh.validate.should be_empty
  end

  it "requires a transaction for edits and refuses nesting" do
    mesh = quad_mesh
    expect_raises(Error, /transaction/) { mesh.add_vertex(V3.zero) }
    expect_raises(Error, /nest/) { mesh.transaction { mesh.transaction { } } }
    mesh.check_invariants!
  end

  it "rejects invalid faces" do
    mesh = quad_mesh
    mesh.transaction do
      expect_raises(Error) { mesh.add_face([0, 1]) }
      expect_raises(Error) { mesh.add_face([0, 1, 1]) }
      expect_raises(Error) { mesh.add_face([0, 1, 99]) }
      expect_raises(Error) { mesh.add_vertex(V3.new(Float64::NAN, 0.0, 0.0)) }
    end
    mesh.check_invariants!
  end

  it "rolls back a transaction that raises" do
    mesh = quad_mesh
    before = mesh.to_bytes
    expect_raises(Exception, "boom") do
      mesh.transaction do
        v = mesh.add_vertex(V3.new(2.0, 0.0, 0.0))
        mesh.add_face([1, v, 2])
        mesh.set_position(0, V3.new(5.0, 5.0, 5.0))
        mesh.remove_face(0)
        raise "boom"
      end
    end
    mesh.to_bytes.should eq(before)
    mesh.check_invariants!
  end

  it "records invertible patches that survive JSON" do
    mesh = quad_mesh
    before = mesh.to_bytes
    patch = mesh.transaction do
      v = mesh.add_vertex(V3.new(2.0, 0.0, 0.0))
      mesh.add_face([1, v, 2])
      mesh.set_seam(0, true)
      mesh.add_uv_set("Second")
    end
    after = mesh.to_bytes
    mesh.apply_patch(patch.inverse)
    mesh.to_bytes.should eq(before)
    mesh.check_invariants!
    decoded = Patch.from_json(JSON.parse(patch.to_json))
    mesh.apply_patch(decoded)
    mesh.to_bytes.should eq(after)
    mesh.check_invariants!
    expect_raises(Error, /does not apply/) { mesh.apply_patch(decoded) }
  end

  it "patches only the chunks it touches" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"box","segments":[20,20,20]}])))
    patch = doc.mesh.transaction { doc.mesh.set_position(0, V3.new(-1.0, -1.0, -1.0)) }
    patch.byte_size.should be < doc.mesh.to_bytes.size // 8
  end

  it "round-trips bytes exactly, including dead slots" do
    doc = box_doc
    doc.apply_json(ops(%([{"op":"delete","faces":[2]},{"op":"set_color","faces":[0],"color":[0.5,0.25,1,1]},{"op":"set_edges","edges":[0],"crease":0.25,"hard":true}])))
    mesh = doc.mesh
    copy = Mesh.from_bytes(mesh.to_bytes)
    copy.should eq(mesh)
    copy.face_slots.should eq(mesh.face_slots)
    copy.face?(2).should be_false
    copy.crease(0).should eq(0.25_f32)
    copy.check_invariants!
    mesh.clone.should eq(mesh)
  end

  it "rejects corrupt bytes" do
    bytes = box_doc.mesh.to_bytes
    expect_raises(Error) { Mesh.from_bytes(bytes[0, bytes.size - 7]) }
    expect_raises(Error) { Mesh.from_bytes("nope".to_slice) }
  end

  it "compacts its corner pool without changing state" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"sphere","segments":[32],"rings":16}])))
    20.times { doc.apply_json(ops(%([{"op":"triangulate"}]))); doc.undo; doc.redo; doc.undo }
    20.times { doc.apply_json(ops(%([{"op":"subdivide","smooth":false}]))); doc.undo }
    doc.mesh.check_invariants!
    doc.mesh.clone.should eq(doc.mesh)
  end

  it "manages uv sets and colours" do
    mesh = quad_mesh
    mesh.uv_set_names.should eq(["UVMap"])
    mesh.transaction do
      mesh.add_uv_set("Lightmap").should eq(1)
      expect_raises(Error) { mesh.add_uv_set("Lightmap") }
      mesh.set_corner_attr(0, 1, mesh.corner_attr(0, 1).with_uv(1, 0.25, 0.75))
      mesh.colors_enabled = true
    end
    mesh.corner_attr(0, 1).u(1).should eq(0.25)
    mesh.corner_attr(0, 1).color.should eq(CornerAttr::WHITE)
    mesh.transaction { mesh.remove_uv_set(0) }
    mesh.uv_set_names.should eq(["Lightmap"])
    mesh.corner_attr(0, 1).v(0).should eq(0.75)
    mesh.check_invariants!
  end

  it "reports modelling issues" do
    mesh = Mesh.new
    mesh.transaction do
      v = (0...7).map { |i| mesh.add_vertex(V3.new(i.to_f, (i % 2).to_f, 0.0)) }
      mesh.add_face([v[0], v[1], v[2]])
      mesh.add_face([v[1], v[2], v[3]])
      mesh.add_face([v[2], v[3], v[4]])
      mesh.add_face([v[1], v[2], v[5]])
      mesh.add_vertex(V3.new(9.0, 9.0, 9.0))
    end
    codes = mesh.validate.map(&.code).uniq!
    codes.should contain("non_manifold_edge")
    codes.should contain("inconsistent_orientation")
    codes.should contain("loose_vertex")
    mesh.manifold?.should be_false
  end

  it "detects non-manifold vertices (bow ties)" do
    mesh = Mesh.new
    mesh.transaction do
      c = mesh.add_vertex(V3.zero)
      a = [mesh.add_vertex(V3.new(1.0, 0.0, 0.0)), mesh.add_vertex(V3.new(1.0, 1.0, 0.0))]
      b = [mesh.add_vertex(V3.new(-1.0, 0.0, 0.0)), mesh.add_vertex(V3.new(-1.0, -1.0, 0.0))]
      mesh.add_face([c, a[0], a[1]])
      mesh.add_face([c, b[0], b[1]])
    end
    mesh.manifold_vertex?(0).should be_false
    mesh.validate.map(&.code).should contain("non_manifold_vertex")
  end

  it "computes split normals from hard edges and smoothing" do
    doc = box_doc
    mesh = doc.mesh
    doc.apply_json(ops(%([{"op":"set_smooth","faces":#{mesh.faces},"smooth":true}])))
    to_v = ->(flat : Array(Float64)) { (0...flat.size // 3).map { |i| V3.new(flat[i * 3], flat[i * 3 + 1], flat[i * 3 + 2]) } }
    axis_aligned = ->(n : V3) { [n.x.abs, n.y.abs, n.z.abs].max.should be_close(1.0, 1e-9) }
    normals = to_v.call(mesh.corner_normals)
    # Smooth box: every corner normal is a unit diagonal.
    normals.each do |n|
      n.length.should be_close(1.0, 1e-9)
      n.x.abs.should be_close(n.y.abs, 1e-9)
    end
    to_v.call(mesh.corner_normals(auto_smooth_angle: 0.5)).each { |n| axis_aligned.call(n) }
    doc.apply_json(ops(%([{"op":"set_edges","edges":#{mesh.edges},"hard":true}])))
    to_v.call(mesh.corner_normals).each { |n| axis_aligned.call(n) }
  end
end
