require "./spec_helper"

private def grid(n = 6) : Document
  doc = Document.new
  doc.apply_json(ops(%([{"op":"add_primitive","type":"plane","segments":[#{n},#{n}]}])))
  doc
end

private def vertex_at(mesh : Mesh, x : Float64, z : Float64) : Int32
  mesh.vertices.find! { |v| (mesh.position(v) - V3.new(x, 0.0, z)).length < 1e-9 }
end

describe Selection do
  it "grows and shrinks faces on a grid" do
    doc = grid
    center = vertex_at(doc.mesh, 0.0, 0.0)
    sel = Selection.of(SelectMode::Vertex, [center])
    sel.grow(doc.mesh).vertices.size.should eq(9)
    sel.grow(doc.mesh).grow(doc.mesh).vertices.size.should eq(25)
    sel.grow(doc.mesh).grow(doc.mesh).shrink(doc.mesh).vertices.size.should eq(9)
    faces = sel.convert(doc.mesh, SelectMode::Face)
    faces.faces.should be_empty
    grown = Selection.of(SelectMode::Vertex, [center]).grow(doc.mesh).convert(doc.mesh, SelectMode::Face)
    grown.faces.size.should eq(4)
    grown.grow(doc.mesh).faces.size.should eq(16)
    grown.grow(doc.mesh).shrink(doc.mesh).faces.size.should eq(4)
  end

  it "converts between modes" do
    doc = box_doc
    top = faces_facing(doc.mesh, V3.new(0.0, 1.0, 0.0))
    sel = Selection.of(SelectMode::Face, top)
    sel.convert(doc.mesh, SelectMode::Vertex).vertices.size.should eq(4)
    sel.convert(doc.mesh, SelectMode::Edge).edges.size.should eq(4)
    sel.convert(doc.mesh, SelectMode::Edge).convert(doc.mesh, SelectMode::Face).faces.to_a.should eq(top)
  end

  it "inverts and selects all and linked" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"box"},{"op":"add_primitive","type":"box","center":[3,0,0]}])))
    all = Selection.all(doc.mesh, SelectMode::Face)
    all.faces.size.should eq(12)
    Selection.of(SelectMode::Face, [0]).invert(doc.mesh).faces.size.should eq(11)
    Selection.of(SelectMode::Face, [0]).linked(doc.mesh).faces.size.should eq(6)
  end

  it "delimits linked picking at seams" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"cylinder","segments":[8]}])))
    side = doc.mesh.faces.find! { |f| doc.mesh.face_size(f) == 4 }
    Selection.of(SelectMode::Face, [side]).linked(doc.mesh).faces.size.should eq(10)
    Selection.of(SelectMode::Face, [side]).linked(doc.mesh, delimit_seams: true).faces.size.should eq(8)
  end

  it "walks edge loops and rings" do
    doc = Document.new
    doc.apply_json(ops(%([{"op":"add_primitive","type":"sphere","segments":[8],"rings":4}])))
    mesh = doc.mesh
    equator = mesh.edges.find! do |e|
      a, b = mesh.edge_vertices(e)
      mesh.position(a).y.abs < 1e-9 && mesh.position(b).y.abs < 1e-9
    end
    Selection.edge_loop(mesh, equator).size.should eq(8)
    meridian = mesh.edges.find! do |e|
      a, b = mesh.edge_vertices(e)
      (mesh.position(a).y.abs < 1e-9) ^ (mesh.position(b).y.abs < 1e-9) &&
        mesh.edge_faces(e).all? { |f| mesh.face_size(f) == 4 }
    end
    # Meridian loops stop at the poles (valence 8).
    Selection.edge_loop(mesh, meridian).size.should eq(4)
    Selection.edge_ring(mesh, equator).size.should eq(3)
    Selection.edge_ring(mesh, meridian).size.should eq(8)
    Selection.face_loop(mesh, meridian).size.should eq(8)
  end

  it "walks boundary loops on a grid" do
    doc = grid(3)
    mesh = doc.mesh
    border = mesh.edges.find! { |e| mesh.boundary_edge?(e) }
    Selection.edge_loop(mesh, border).size.should eq(3)
    inner = mesh.edges.find! { |e| !mesh.boundary_edge?(e) }
    Selection.edge_loop(mesh, inner).size.should eq(3)
    Selection.edge_ring(mesh, inner).size.should eq(4)
  end

  it "selects by normal" do
    doc = box_doc
    Selection.by_normal(doc.mesh, V3.new(0.0, 2.0, 0.0), 0.1).faces.size.should eq(1)
    Selection.by_normal(doc.mesh, V3.new(0.0, 1.0, 0.0), 0.1, SelectMode::Edge).edges.size.should eq(4)
  end

  it "round-trips JSON and prunes deleted elements" do
    doc = box_doc
    sel = Selection.new(SelectMode::Edge, [1, 2], [3], [4])
    Selection.from_json(JSON.parse(sel.to_json)).should eq(sel)
    doc.apply_json(ops(%([{"op":"delete","faces":[4]}])))
    sel.prune(doc.mesh).faces.should be_empty
  end

  it "drives selection through document operations, undoably" do
    doc = grid
    v = vertex_at(doc.mesh, 0.0, 0.0)
    edit(doc, %([{"op":"select","mode":"vertex","ids":[#{v}]},{"op":"select","action":"grow"}]))
    doc.selection.vertices.size.should eq(9)
    edit(doc, %([{"op":"select","action":"add","ids":[0]}]))
    doc.selection.vertices.size.should eq(10)
    edit(doc, %([{"op":"select","action":"remove","ids":[0]},{"op":"select","mode":"face","action":"shrink"}]))
    doc.selection.mode.should eq(SelectMode::Face)
    edit(doc, %([{"op":"select","action":"loop","edge":0}]))
    doc.selection.mode.should eq(SelectMode::Edge)
    edit(doc, %([{"op":"select","action":"invert"},{"op":"select","action":"none"}]))
    doc.selection.empty?.should be_true
    expect_raises(Error) { doc.apply_json(ops(%([{"op":"select","mode":"face","ids":[999]}]))) }
  end
end
