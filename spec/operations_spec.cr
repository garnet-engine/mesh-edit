require "./spec_helper"

private UP = V3.new(0.0, 1.0, 0.0)

describe "operations" do
  describe "add_primitive" do
    {
      %({"op":"add_primitive","type":"box","segments":[2,3,1]})                       => {2, 0},
      %({"op":"add_primitive","type":"plane","segments":[3,2]})                       => {1, 1},
      %({"op":"add_primitive","type":"cylinder","segments":[12],"rings":2})           => {2, 0},
      %({"op":"add_primitive","type":"cylinder","segments":[8],"caps":"fan"})         => {2, 0},
      %({"op":"add_primitive","type":"cylinder","segments":[8],"caps":"none"})        => {0, 2},
      %({"op":"add_primitive","type":"cone","segments":[10]})                         => {2, 0},
      %({"op":"add_primitive","type":"cylinder","segments":[10],"top_radius":0.2})    => {2, 0},
      %({"op":"add_primitive","type":"sphere","segments":[12],"rings":6})             => {2, 0},
      %({"op":"add_primitive","type":"torus","major_segments":12,"minor_segments":6}) => {0, 0},
      %({"op":"add_primitive","type":"stairs","steps":5})                             => {2, 0},
    }.each do |json, (euler, holes)|
      it "builds #{JSON.parse(json)["type"]} with consistent topology" do
        doc = Document.new
        edit(doc, "[#{json}]")
        doc.mesh.euler_characteristic.should eq(euler)
        holes(doc.mesh).size.should eq(holes)
        doc.mesh.validate.select { |i| i.code == "degenerate_face" }.should be_empty
        doc.mesh.faces.each { |f| doc.mesh.face_normal(f).length.should be_close(1.0, 1e-9) }
      end
    end

    it "orients closed primitives outward" do
      %w[box cylinder sphere torus stairs cone].each do |type|
        doc = Document.new
        doc.apply_json(ops(%([{"op":"add_primitive","type":"#{type}"}])))
        Tools.recalculate_normals(doc.mesh.clone, doc.mesh.faces).should be_empty
        doc.mesh.transaction { Tools.recalculate_normals(doc.mesh, doc.mesh.faces).should be_empty }
      end
    end

    it "rejects invalid parameters without changing the document" do
      doc = box_doc
      before = doc.mesh.to_bytes
      expect_raises(Error) { doc.apply_json(ops(%([{"op":"add_primitive","type":"sphere","segments":[2]}]))) }
      expect_raises(Error) { doc.apply_json(ops(%([{"op":"add_primitive","type":"box","size":[0,1,1]}]))) }
      doc.mesh.to_bytes.should eq(before)
      doc.revision.should eq(1)
    end
  end

  describe "transforms" do
    it "translates, rotates and scales the selection" do
      doc = box_doc
      top = faces_facing(doc.mesh, UP)
      edit(doc, %([{"op":"translate","faces":#{top},"offset":[0,1,0]}]))
      doc.mesh.vertices.max_of { |v| doc.mesh.position(v).y }.should be_close(1.5, 1e-12)
      edit(doc, %([{"op":"rotate","faces":#{top},"axis":[0,1,0],"angle":90}]))
      edit(doc, %([{"op":"scale","faces":#{top},"factor":2}]))
      xs = doc.mesh.vertices.map { |v| doc.mesh.position(v).x }
      xs.max.should be_close(1.0, 1e-12)
    end

    it "flips winding when a scale mirrors" do
      doc = box_doc
      edit(doc, %([{"op":"scale","faces":#{doc.mesh.faces},"factor":[-1,1,1],"pivot":[0,0,0]}]))
      doc.mesh.transaction { Tools.recalculate_normals(doc.mesh, doc.mesh.faces).should be_empty }
    end
  end

  describe "extrude" do
    it "extrudes a region along its normal" do
      doc = box_doc
      top = faces_facing(doc.mesh, UP)
      edit(doc, %([{"op":"extrude","faces":#{top},"distance":0.5}]))
      doc.mesh.face_count.should eq(10)
      doc.mesh.vertices.max_of { |v| doc.mesh.position(v).y }.should be_close(1.0, 1e-12)
      doc.mesh.euler_characteristic.should eq(2)
    end

    it "extrudes faces individually" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"box","segments":[2,1,2]}])))
      top = faces_facing(doc.mesh, UP)
      top.size.should eq(4)
      edit(doc, %([{"op":"extrude","faces":#{top},"distance":0.25,"mode":"individual"}]))
      doc.mesh.face_count.should eq(16 + 4 * 4)
    end

    it "extrudes boundary edges of an open mesh" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"plane"}])))
      boundary = doc.mesh.edges
      edit(doc, %([{"op":"extrude_edges","edges":#{boundary.first(1)},"offset":[0,1,0]}]))
      doc.mesh.face_count.should eq(2)
    end

    it "extrudes the selection with @selection" do
      doc = box_doc
      edit(doc, %([{"op":"select","mode":"face","query":{"normal":[0,1,0]}},{"op":"extrude","faces":"@selection","distance":1}]))
      doc.log.last.params["faces"].as_a.size.should eq(1)
    end
  end

  describe "inset" do
    it "insets a region and individual faces" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"box","segments":[2,1,2]}])))
      top = faces_facing(doc.mesh, UP)
      edit(doc, %([{"op":"inset","faces":#{top},"thickness":0.1}]))
      doc.mesh.face_count.should eq(16 + 8)
      doc.undo
      edit(doc, %([{"op":"inset","faces":#{top},"thickness":0.05,"depth":-0.05,"mode":"individual"}]))
      doc.mesh.face_count.should eq(16 + 16)
    end
  end

  describe "bevel" do
    it "bevels one edge of a box with segments" do
      [1, 2, 4].each do |segments|
        doc = box_doc
        top = faces_facing(doc.mesh, UP).first
        front = faces_facing(doc.mesh, V3.new(0.0, 0.0, 1.0)).first
        e = (doc.mesh.face_edges(top) & doc.mesh.face_edges(front)).first
        edit(doc, %([{"op":"bevel","edges":[#{e}],"width":0.1,"segments":#{segments}}]))
        doc.mesh.euler_characteristic.should eq(2)
        doc.mesh.validate.select { |i| i.code == "degenerate_face" }.should be_empty
      end
    end

    it "bevels all box edges" do
      [1, 3].each do |segments|
        doc = box_doc
        edit(doc, %([{"op":"bevel","edges":#{doc.mesh.edges},"width":0.1,"segments":#{segments}}]))
        doc.mesh.euler_characteristic.should eq(2)
        doc.mesh.validate.select { |i| i.code == "degenerate_face" }.should be_empty
        # Corners stay within the original box.
        doc.mesh.vertices.each { |v| doc.mesh.position(v).x.abs.should be <= 0.5 + 1e-9 }
      end
    end

    it "bevels a loop of edges and a chain of two" do
      doc = box_doc
      top = faces_facing(doc.mesh, UP).first
      edit(doc, %([{"op":"bevel","edges":#{doc.mesh.face_edges(top)},"width":0.1,"segments":2}]))
      doc = box_doc
      top = faces_facing(doc.mesh, UP).first
      edit(doc, %([{"op":"bevel","edges":#{doc.mesh.face_edges(top).first(2)},"width":0.1,"segments":2}]))
    end

    it "bevels vertices" do
      [1, 2].each do |segments|
        doc = box_doc
        edit(doc, %([{"op":"bevel","vertices":[0],"width":0.2,"segments":#{segments}}]))
        doc.mesh.euler_characteristic.should eq(2)
      end
    end

    it "bevels flat edges that end inside a grid" do
      [1, 2, 3, 4].each do |segments|
        doc = Document.new
        doc.apply_json(ops(%([{"op":"add_primitive","type":"plane","segments":[4,4]}])))
        mesh = doc.mesh
        flat = mesh.edges.select do |e|
          a, b = mesh.edge_vertices(e)
          mesh.edge_face_count(e) == 2 && mesh.position(a).z.abs < 1e-9 && mesh.position(b).z.abs < 1e-9 &&
            mesh.position(a).x.abs < 0.3 && mesh.position(b).x.abs < 0.3
        end
        flat.size.should eq(2)
        edit(doc, %([{"op":"bevel","edges":#{flat},"width":0.05,"segments":#{segments}}]))
        holes(doc.mesh).size.should eq(1)
        doc.mesh.faces.sum { |f| doc.mesh.face_area(f) }.should be_close(1.0, 1e-9)
      end
    end

    it "bevels a chain mixing sharp and flat edges" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"box","segments":[2,1,1]},{"op":"select","mode":"face","query":{"normal":[0,1,0]}},{"op":"extrude","faces":"@selection","distance":0.3}])))
      edit(doc, %([{"op":"bevel","edges":[0,1],"width":0.05,"segments":2}]))
    end

    it "bevels an edge on a plane boundary" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"plane","segments":[2,1]}])))
      inner = doc.mesh.edges.find! { |e| doc.mesh.edge_face_count(e) == 2 }
      edit(doc, %([{"op":"bevel","edges":[#{inner}],"width":0.1,"segments":2}]))
    end
  end

  describe "cuts" do
    it "loop cuts a box" do
      doc = box_doc
      edit(doc, %([{"op":"loop_cut","edge":0,"cuts":3}]))
      doc.mesh.face_count.should eq(6 + 3 * 4)
      doc.mesh.euler_characteristic.should eq(2)
    end

    it "loop cuts an open cylinder side" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"cylinder","segments":[8],"caps":"none"}])))
      vertical = doc.mesh.edges.find! do |e|
        a, b = doc.mesh.edge_vertices(e)
        (doc.mesh.position(a).y - doc.mesh.position(b).y).abs > 0.5
      end
      edit(doc, %([{"op":"loop_cut","edge":#{vertical},"cuts":1,"factor":0.25}]))
      doc.mesh.face_count.should eq(16)
    end

    it "knife-cuts with a plane and clears one side" do
      doc = box_doc
      edit(doc, %([{"op":"knife","faces":#{doc.mesh.faces},"point":[0,0.1,0],"normal":[0,1,0]}]))
      doc.mesh.face_count.should eq(10)
      doc = box_doc
      edit(doc, %([{"op":"knife","faces":#{doc.mesh.faces},"point":[0,0,0],"normal":[1,1,0],"clear":"above"}]), manifold: true)
      doc.mesh.vertices.each { |v| (doc.mesh.position(v).x + doc.mesh.position(v).y).should be <= 1e-9 }
    end

    it "bridges two loops" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"cylinder","segments":[8],"caps":"none"}])))
      doc.mesh.transaction { Tools.delete_faces(doc.mesh, doc.mesh.faces.first(0)) }
      # Delete the side band to leave two rings of boundary edges, then add
      # a second band with bridge.
      doc.apply_json(ops(%([{"op":"delete","faces":#{doc.mesh.faces}}])))
      doc.mesh.face_count.should eq(0)
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"cylinder","segments":[8],"rings":3,"caps":"none"}])))
      middle = doc.mesh.faces.select { |f| doc.mesh.face_center(f).y.abs < 0.1 }
      doc.apply_json(ops(%([{"op":"delete","faces":#{middle}}])))
      holes(doc.mesh).size.should eq(4)
      boundary = doc.mesh.edges.select do |e|
        a, b = doc.mesh.edge_vertices(e)
        doc.mesh.edge_face_count(e) == 1 && doc.mesh.position(a).y.abs < 0.4 && doc.mesh.position(b).y.abs < 0.4
      end
      edit(doc, %([{"op":"bridge","edges":#{boundary}}]))
      doc.mesh.face_count.should eq(24)
      holes(doc.mesh).size.should eq(2)
    end
  end

  describe "merge, dissolve, delete, fill" do
    it "merges vertices at the center" do
      doc = box_doc
      top = faces_facing(doc.mesh, UP).first
      verts = doc.mesh.face_vertices(top)
      edit(doc, %([{"op":"merge","vertices":#{verts}}]))
      doc.mesh.vertex_count.should eq(5)
      doc.mesh.face_count.should eq(5)
      doc.mesh.euler_characteristic.should eq(2)
    end

    it "welds coincident vertices by distance" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"plane"},{"op":"add_primitive","type":"plane","center":[1,0,0]}])))
      doc.mesh.vertex_count.should eq(8)
      results = edit(doc, %([{"op":"merge_by_distance","distance":0.001}]))
      results[0]["removed"].should eq(2)
      doc.mesh.vertex_count.should eq(6)
      holes(doc.mesh).size.should eq(1)
    end

    it "dissolves edges, vertices and faces" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"box","segments":[2,2,2]}])))
      top = faces_facing(doc.mesh, UP)
      edit(doc, %([{"op":"dissolve","faces":#{top}}]))
      faces_facing(doc.mesh, UP).size.should eq(1)
      doc.undo
      center = doc.mesh.vertices.find! { |v| (doc.mesh.position(v) - V3.new(0.0, 0.5, 0.0)).length < 1e-9 }
      edit(doc, %([{"op":"dissolve","vertices":[#{center}]}]))
      faces_facing(doc.mesh, UP).size.should eq(1)
      doc.undo
      inner = doc.mesh.edges.select do |e|
        a, b = doc.mesh.edge_vertices(e)
        doc.mesh.position(a).y > 0.49 && doc.mesh.position(b).y > 0.49 &&
          doc.mesh.edge_faces(e).all? { |f| doc.mesh.face_normal(f).y > 0.99 }
      end
      inner.size.should eq(4)
      edit(doc, %([{"op":"dissolve","edges":#{inner.first(2)}}]))
      faces_facing(doc.mesh, UP).size.should eq(2)
    end

    it "deletes and fills holes" do
      doc = box_doc
      top = faces_facing(doc.mesh, UP)
      edit(doc, %([{"op":"delete","faces":#{top}}]))
      holes(doc.mesh).size.should eq(1)
      boundary = doc.mesh.edges.select { |e| doc.mesh.edge_face_count(e) == 1 }
      edit(doc, %([{"op":"fill_holes","edges":#{boundary}}]))
      doc.mesh.face_count.should eq(6)
      doc.mesh.transaction { Tools.recalculate_normals(doc.mesh, doc.mesh.faces).should be_empty }
      edit(doc, %([{"op":"delete","vertices":[0]}]))
      doc.mesh.face_count.should eq(3)
      edit(doc, %([{"op":"delete","edges":[#{doc.mesh.edges.first}]}]))
    end
  end

  describe "normals" do
    it "flips and recalculates normals" do
      doc = box_doc
      top = faces_facing(doc.mesh, UP)
      edit(doc, %([{"op":"flip_normals","faces":#{top}}]), manifold: false)
      doc.mesh.manifold?.should be_false
      results = edit(doc, %([{"op":"recalculate_normals"}]))
      results[0]["flipped"].as_a.size.should eq(1)
      faces_facing(doc.mesh, UP).should eq(top)
      results = edit(doc, %([{"op":"recalculate_normals","inside":true}]))
      results[0]["flipped"].as_a.size.should eq(6)
    end
  end

  describe "mirror" do
    it "mirrors half a box into a closed box" do
      doc = box_doc
      edit(doc, %([{"op":"knife","faces":#{doc.mesh.faces},"point":[0,0,0],"normal":[1,0,0],"clear":"above"}]))
      edit(doc, %([{"op":"mirror","axis":"x"}]))
      doc.mesh.euler_characteristic.should eq(2)
      holes(doc.mesh).should be_empty
      doc.mesh.transaction { Tools.recalculate_normals(doc.mesh, doc.mesh.faces).should be_empty }
    end
  end

  describe "subdivide" do
    it "subdivides a box toward a sphere-like shape" do
      doc = box_doc
      edit(doc, %([{"op":"subdivide"}]))
      doc.mesh.face_count.should eq(24)
      doc.mesh.vertex_count.should eq(26)
      doc.mesh.euler_characteristic.should eq(2)
      # Catmull-Clark: corner vertices of a unit cube move to (5/18)·(±1).
      corner = doc.mesh.position(0)
      corner.x.abs.should be_close(5.0 / 18.0, 1e-12)
      edit(doc, %([{"op":"subdivide"}]))
      doc.mesh.face_count.should eq(96)
    end

    it "keeps creased and boundary edges sharp" do
      doc = box_doc
      edit(doc, %([{"op":"set_edges","edges":#{doc.mesh.edges},"crease":1}]))
      edit(doc, %([{"op":"subdivide"}]))
      doc.mesh.position(0).x.abs.should be_close(0.5, 1e-12)
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"plane"}])))
      edit(doc, %([{"op":"subdivide"}]))
      doc.mesh.vertices.max_of { |v| doc.mesh.position(v).x }.should be_close(0.5, 1e-12)
    end

    it "subdivides linearly" do
      doc = box_doc
      edit(doc, %([{"op":"subdivide","smooth":false}]))
      doc.mesh.position(0).x.abs.should be_close(0.5, 1e-12)
    end
  end

  describe "triangulate" do
    it "triangulates all faces" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"stairs","steps":3},{"op":"add_primitive","type":"cylinder","center":[3,0,0]}])))
      edit(doc, %([{"op":"triangulate"}]))
      doc.mesh.faces.all? { |f| doc.mesh.face_size(f) == 3 }.should be_true
      doc.mesh.validate.select { |i| i.code == "degenerate_face" }.should be_empty
    end
  end

  describe "attributes" do
    it "sets edges, materials, smoothing and colours" do
      doc = box_doc
      edit(doc, %([{"op":"set_edges","edges":[0,1],"seam":true,"hard":true,"crease":0.5}]))
      doc.mesh.seam?(0).should be_true
      doc.mesh.hard?(1).should be_true
      doc.mesh.crease(0).should eq(0.5_f32)
      edit(doc, %([{"op":"mark_seam","edges":[0],"seam":false}]))
      doc.mesh.seam?(0).should be_false
      edit(doc, %([{"op":"set_material","faces":[0],"material":3},{"op":"set_smooth","faces":[0],"smooth":false}]))
      doc.mesh.material(0).should eq(3)
      doc.mesh.smooth?(0).should be_false
      edit(doc, %([{"op":"set_color","faces":[0],"color":[1,0,0,1]}]))
      doc.mesh.colors_enabled?.should be_true
      doc.mesh.corner_attr(0, 0).color[0].should eq(1_f32)
    end

    it "manages uv sets" do
      doc = box_doc
      results = edit(doc, %([{"op":"add_uv_set","name":"Lightmap"}]))
      results[0]["set"].should eq(1)
      edit(doc, %([{"op":"set_uvs","face":0,"set":1,"uvs":[[0,0],[1,0],[1,1],[0,1]]}]))
      doc.mesh.corner_attr(0, 2).uv[2..3].should eq([1.0, 1.0])
      edit(doc, %([{"op":"remove_uv_set","set":0}]))
      doc.mesh.uv_set_names.should eq(["Lightmap"])
    end

    it "removes degenerate geometry" do
      doc = box_doc
      top = faces_facing(doc.mesh, UP).first
      v = doc.mesh.face_vertices(top)
      doc.apply_json(ops(%([{"op":"translate","vertices":[#{v[0]}],"offset":#{(doc.mesh.position(v[1]) - doc.mesh.position(v[0])).to_a}}])))
      results = edit(doc, %([{"op":"remove_degenerates"}]))
      results[0]["collapsed"].should eq(1)
      doc.mesh.vertex_count.should eq(7)
    end
  end

  describe "variants" do
    it "mirrors in place and mirrors UVs on the copy" do
      doc = box_doc
      top = faces_facing(doc.mesh, UP)
      edit(doc, %([{"op":"mirror","axis":"y","faces":#{top},"duplicate":false,"pivot":[0,1,0]}]), manifold: false)
      doc.mesh.vertices.max_of { |v| doc.mesh.position(v).y }.should be_close(1.5, 1e-12)
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"plane","center":[1,0,0]}])))
      edit(doc, %([{"op":"mirror","axis":"x","mirror_u":true}]))
      doc.mesh.face_count.should eq(2)
      us = doc.mesh.faces.map { |f| (0...4).sum { |i| doc.mesh.corner_attr(f, i).u(0) } }
      us.sum.should be_close(4.0, 1e-12)
    end

    it "merges at the first or last vertex" do
      doc = box_doc
      top = faces_facing(doc.mesh, UP).first
      verts = doc.mesh.face_vertices(top)
      target = doc.mesh.position(verts[-1])
      edit(doc, %([{"op":"merge","vertices":#{verts.first(2)},"at":"first"}]))
      edit(doc, %([{"op":"merge","vertices":[#{verts[2]},#{verts[3]}],"at":"last"}]))
      doc.mesh.vertices.any? { |v| (doc.mesh.position(v) - target).length < 1e-12 }.should be_true
      doc.mesh.euler_characteristic.should eq(2)
    end

    it "bridges loops with a twist" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"cylinder","segments":[6],"rings":3,"caps":"none"}])))
      middle = doc.mesh.faces.select { |f| doc.mesh.face_center(f).y.abs < 0.1 }
      doc.apply_json(ops(%([{"op":"delete","faces":#{middle}}])))
      boundary = doc.mesh.edges.select do |e|
        a, b = doc.mesh.edge_vertices(e)
        doc.mesh.edge_face_count(e) == 1 && doc.mesh.position(a).y.abs < 0.4 && doc.mesh.position(b).y.abs < 0.4
      end
      edit(doc, %([{"op":"bridge","edges":#{boundary},"twist":1}]))
      doc.mesh.face_count.should eq(18)
    end

    it "knife-cuts a subset and keeps the far side" do
      doc = box_doc
      front = faces_facing(doc.mesh, V3.new(0.0, 0.0, 1.0))
      edit(doc, %([{"op":"knife","faces":#{front},"point":[0,0,0],"normal":[1,0,0]}]))
      doc.mesh.face_count.should eq(7)
      doc = box_doc
      edit(doc, %([{"op":"knife","point":[0,0.2,0],"normal":[0,1,0],"clear":"below"}]))
      doc.mesh.vertices.each { |v| doc.mesh.position(v).y.should be >= 0.2 - 1e-12 }
    end

    it "extrudes edges individually and loop cuts off centre" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"plane"}])))
      edit(doc, %([{"op":"extrude_edges","edges":#{doc.mesh.edges.first(2)},"offset":[0,0.5,0],"mode":"individual"}]), manifold: false)
      doc.mesh.check_invariants!
      doc = box_doc
      edit(doc, %([{"op":"loop_cut","edge":0,"cuts":1,"factor":0.5}]))
      doc.mesh.face_count.should eq(10)
    end

    it "unwraps with a projection method" do
      doc = box_doc
      edit(doc, %([{"op":"unwrap","method":"box","margin":0.02}]))
      doc.mesh.faces.each do |f|
        doc.mesh.face_attrs(f).each { |a| (0.0..1.0).includes?(a.u(0)).should be_true }
      end
    end
  end

  describe "document" do
    it "rolls back a failing batch atomically" do
      doc = box_doc
      before = doc.mesh.to_bytes
      expect_raises(Error) do
        doc.apply_json(ops(%([{"op":"translate","faces":[0],"offset":[1,0,0]},{"op":"extrude","faces":[999],"distance":1}])))
      end
      doc.mesh.to_bytes.should eq(before)
      doc.revision.should eq(1)
      doc.mesh.check_invariants!
    end

    it "rejects stale revisions" do
      doc = box_doc
      error = expect_raises(Error) { doc.apply_json(ops(%([{"op":"subdivide"}])), expected_revision: 0_u64) }
      error.code.should eq("revision_conflict")
      doc.apply_json(ops(%([{"op":"subdivide"}])), expected_revision: 1_u64)
      doc.revision.should eq(2)
    end

    it "rejects unknown operations and bad parameters" do
      doc = box_doc
      expect_raises(Error, /unknown/i) { doc.apply_json(ops(%([{"op":"explode"}]))) }
      expect_raises(Error) { doc.apply_json(ops(%([{"op":"extrude","faces":"nope"}]))) }
      expect_raises(Error) { doc.apply_json(ops(%([{"op":"translate","faces":[0],"offset":[1,0]}]))) }
      expect_raises(Error) { doc.apply_json(ops(%([{"op":"project_uvs","faces":[0],"method":"magic"}]))) }
    end

    it "replays its log byte for byte" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"box","segments":[2,2,2]}])))
      doc.apply_json(ops(%([{"op":"select","mode":"face","query":{"normal":[0,1,0]}},{"op":"extrude","faces":"@selection","distance":0.5}])))
      doc.apply_json(ops(%([{"op":"inset","faces":"@selection","thickness":0.05}])))
      doc.apply_json(ops(%([{"op":"bevel","edges":[0,1],"width":0.05,"segments":2},{"op":"subdivide"}])))
      doc.apply_json(ops(%([{"op":"unwrap","faces":#{doc.mesh.faces}}])))
      doc.apply_json(ops(%([{"op":"subdivide"}])))
      doc.undo
      log = doc.log.map { |o| Operation.parse(JSON.parse(o.to_json)) }
      replayed = Document.replay(log)
      replayed.mesh.to_bytes.should eq(doc.mesh.to_bytes)
      replayed.selection.should eq(doc.selection)
    end

    it "keeps history small with chunked patches" do
      doc = Document.new
      doc.apply_json(ops(%([{"op":"add_primitive","type":"sphere","segments":[64],"rings":32}])))
      base = doc.history_bytes
      doc.apply_json(ops(%([{"op":"translate","vertices":[0],"offset":[0,0.1,0]}])))
      (doc.history_bytes - base).should be < doc.mesh.to_bytes.size // 4
      doc.undo
      doc.redo
      doc.apply_json(ops(%([{"op":"set_material","faces":[0],"material":1}])))
      doc.can_redo?.should be_false
    end

    it "parses operation text and records resolved selections" do
      expect_raises(Error, /Invalid operation JSON/) { Operation.parse("[{") }
      expect_raises(Error, /no parameter/) { Operation.parse(%([{"op":"subdivide","levels":2}])) }
      list = Operation.parse(%([{"op":"translate","faces":"@selection","offset":[1,0,0]}]))
      doc = box_doc
      doc.apply_json(ops(%([{"op":"select","mode":"face","ids":[2]}])))
      doc.apply(list)
      doc.log.last.params["faces"].should eq(JSON.parse("[2]"))
      Operation.parse(doc.log.last.to_json.try { |j| "[#{j}]" }).first.params.should eq(doc.log.last.params)
    end

    it "reports its tree and schema" do
      doc = box_doc
      doc.tree["faces"].should eq(6)
      names = Document.operations_schema["oneOf"].as_a.map(&.["properties"].["op"].["const"].as_s)
      names.should contain("bevel")
      names.should contain("apply_patch")
      Operation::SPECS.keys.sort!.should eq(names.sort)
    end
  end
end
