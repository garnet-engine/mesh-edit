module Garnet::MeshEdit
  # An editable mesh with a selection, revisions, undo/redo and an
  # operation log. It is the model behind a mesh `SceneData::AssetDocument`:
  # `#apply_json` takes a batch of JSON operations, applies it atomically
  # and returns the inverse operations as JSON.
  #
  # Undo strategy: chunked copy-on-write. Every operation runs inside
  # `Mesh#transaction`, which records before/after images of only the
  # chunks of `Mesh::CHUNK` elements it touched (`Patch`). Undo applies the
  # before images, redo the after images; neither replays geometry code.
  # Inverse operations are `apply_patch` operations carrying those images,
  # plus a `select` restoring the previous selection. Because operations
  # are deterministic and `@selection` is resolved to explicit ids when
  # recorded, replaying `#log` on the starting mesh rebuilds the same mesh
  # byte for byte; the patches are only a cache that makes undo fast.
  class Document
    private record Step, patches : Array(Patch), selection_before : Selection, selection_after : Selection,
      operations : Array(Operation)

    getter mesh : Mesh
    getter selection : Selection
    getter revision : UInt64 = 0_u64
    @undo = [] of Step
    @redo = [] of Step
    # Maximum undo steps kept (older steps are dropped).
    property history_limit : Int32 = 256

    def initialize(@mesh : Mesh = Mesh.new, @selection : Selection = Selection.new)
    end

    def kind : String
      "mesh"
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end

    # Applies *operations* as one atomic, undoable step and returns each
    # operation's result (ids of what it created, counts, ...). On error
    # nothing changes.
    def apply(operations : Array(Operation), expected_revision : UInt64? = nil) : Array(JSON::Any)
      if expected = expected_revision
        raise Error.new("Expected revision #{expected}, document is at #{@revision}", "revision_conflict") unless expected == @revision
      end
      patches = [] of Patch
      recorded = [] of Operation
      results = [] of JSON::Any
      before = @selection
      begin
        operations.each do |op|
          resolved = op.resolve(@mesh, @selection)
          result = JSON::Any.new(nil)
          if resolved.name == "apply_patch"
            patch = Patch.from_json(resolved.to_json_any)
            @mesh.apply_patch(patch)
            patches << patch
          else
            patches << @mesh.transaction { result = Executor.run(@mesh, self, resolved) }
          end
          @selection = @selection.prune(@mesh)
          recorded << resolved
          results << result
        end
      rescue error
        patches.reverse_each { |patch| @mesh.apply_patch(patch.inverse) }
        @selection = before
        raise error
      end
      @undo << Step.new(patches, before, @selection, recorded)
      @undo.shift if @undo.size > @history_limit
      @redo.clear
      @revision += 1
      results
    end

    # Replaces the selection directly (not undoable; `select` operations are).
    def selection=(selection : Selection) : Selection
      @selection = selection
    end

    # `AssetDocument#apply_json`: applies a JSON operation array atomically
    # and returns the inverse operations.
    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      ops = operations.map { |o| Operation.parse(o) }
      apply(ops, expected_revision)
      inverse_of(@undo.last)
    end

    # The inverse operations (JSON) of the most recent undoable step, or an
    # empty array when there is none.
    def last_inverse : Array(JSON::Any)
      step = @undo.last? || return [] of JSON::Any
      inverse_of(step)
    end

    private def inverse_of(step : Step) : Array(JSON::Any)
      result = step.patches.reverse.reject(&.empty?).map { |p| JSON.parse(p.inverse.to_json) }
      result << JSON.parse(select_json(step.selection_before)) if step.selection_before != step.selection_after
      result
    end

    private def select_json(sel : Selection) : String
      ids = sel.ids
      JSON.build do |json|
        json.object do
          json.field "op", "select"
          json.field "action", "set"
          json.field "mode", sel.mode.to_s.downcase
          json.field "ids", ids
        end
      end
    end

    def undo : Bool
      step = @undo.pop? || return false
      step.patches.reverse_each { |p| @mesh.apply_patch(p.inverse) }
      @selection = step.selection_before
      @redo << step
      @revision += 1
      true
    end

    def redo : Bool
      step = @redo.pop? || return false
      step.patches.each { |p| @mesh.apply_patch(p) }
      @selection = step.selection_after
      @undo << step
      @revision += 1
      true
    end

    # The resolved operations behind the current state, oldest first
    # (undone steps excluded; steps beyond `history_limit` are dropped).
    def log : Array(Operation)
      @undo.flat_map(&.operations)
    end

    # Replays *operations* on *mesh* (one step each) and returns the
    # document.
    def self.replay(operations : Enumerable(Operation), mesh : Mesh = Mesh.new) : Document
      doc = new(mesh)
      operations.each { |op| doc.apply([op]) }
      doc
    end

    # Bytes held by the undo and redo history.
    def history_bytes : Int64
      (@undo + @redo).sum(0_i64) { |s| s.patches.sum(0_i64, &.byte_size) }
    end

    # Summary tree (counts, layers, selection) for CLI and MCP responses.
    def tree : JSON::Any
      JSON.parse(JSON.build do |json|
        json.object do
          json.field "kind", kind
          json.field "revision", @revision
          json.field "vertices", @mesh.vertex_count
          json.field "edges", @mesh.edge_count
          json.field "faces", @mesh.face_count
          json.field "uv_sets", @mesh.uv_set_names
          json.field "colors", @mesh.colors_enabled?
          json.field "selection" { @selection.to_json(json) }
        end
      end)
    end

    # Raises `Error` on structural corruption and returns modelling issues.
    def validate : Array(Issue)
      @mesh.check_invariants!
      @mesh.validate
    end

    def self.operations_schema : JSON::Any
      Operation.schema
    end
  end

  # Runs one resolved operation against a mesh inside a transaction.
  module Executor
    def self.run(mesh : Mesh, doc : Document, op : Operation) : JSON::Any
      case op.name
      when "add_primitive" then ids_result("faces", add_primitive(mesh, op))
      when "select"        then run_select(mesh, doc, op)
      when "translate", "rotate", "scale"
        verts = Tools.vertices_of(mesh, op.ids("vertices"), op.ids("edges"), op.ids("faces"))
        Tools.transform(mesh, verts, affine(mesh, op, verts))
        ids_result("vertices", verts)
      when "extrude"
        ids_result("faces", Tools.extrude_faces(mesh, op.ids("faces"), op.float("distance", 0.0), op.str("mode", "region"), op.vec3?("direction")))
      when "extrude_edges"
        ids_result("faces", Tools.extrude_edges(mesh, op.ids("edges"), op.vec3("offset", V3.zero), op.str("mode", "region")))
      when "inset"
        ids_result("faces", Tools.inset(mesh, op.ids("faces"), op.float("thickness", 0.0), op.float("depth", 0.0), op.str("mode", "region")))
      when "bevel"
        width = op.float("width", 0.0)
        segments = op.int("segments", 1)
        if op.has?("vertices") && !op.has?("edges")
          ids_result("faces", Tools.bevel_vertices(mesh, op.ids("vertices"), width, segments))
        else
          ids_result("faces", Tools.bevel_edges(mesh, op.ids("edges"), width, segments))
        end
      when "loop_cut"
        ids_result("faces", Tools.loop_cut(mesh, op.id("edge"), op.int("cuts", 1), op.float("factor", 0.0)))
      when "knife"
        ids_result("vertices", Tools.knife_plane(mesh, op.ids("faces"), op.vec3("point", V3.zero), op.vec3("normal", V3.zero), op.str("clear", "none")))
      when "bridge"
        ids_result("faces", Tools.bridge_loops(mesh, op.ids("edges"), op.int("twist", 0)))
      when "merge"
        ids_result("vertices", [Tools.merge_at(mesh, op.ids("vertices"), op.str("at", "center"))])
      when "merge_by_distance"
        verts = op.has?("vertices") ? op.ids("vertices") : mesh.vertices
        count_result("removed", Tools.merge_by_distance(mesh, verts, op.float("distance", 1e-4), op.bool("center", false)))
      when "dissolve"
        faces = if op.has?("faces")
                  Tools.dissolve_faces(mesh, op.ids("faces"))
                elsif op.has?("edges")
                  Tools.dissolve_edges(mesh, op.ids("edges"))
                else
                  Tools.dissolve_vertices(mesh, op.ids("vertices"))
                end
        ids_result("faces", faces)
      when "delete"
        Tools.delete_faces(mesh, op.ids("faces")) if op.has?("faces")
        Tools.delete_edges(mesh, op.ids("edges").select { |e| mesh.edge?(e) }) if op.has?("edges")
        Tools.delete_vertices(mesh, op.ids("vertices").select { |v| mesh.vertex?(v) }) if op.has?("vertices")
        JSON::Any.new(nil)
      when "fill_holes"
        ids_result("faces", Tools.fill_holes(mesh, op.ids("edges"), op.has?("material") ? op.int("material", 0) : nil))
      when "flip_normals"
        Tools.flip(mesh, op.ids("faces"))
        ids_result("faces", op.ids("faces"))
      when "recalculate_normals"
        faces = op.has?("faces") ? op.ids("faces") : mesh.faces
        ids_result("flipped", Tools.recalculate_normals(mesh, faces, op.bool("inside", false)))
      when "mirror"
        faces = op.has?("faces") ? op.ids("faces") : mesh.faces
        axis = {"x" => 0, "y" => 1, "z" => 2}[op.str("axis", "x")]
        ids_result("faces", Tools.mirror(mesh, faces, axis, op.vec3("pivot", V3.zero), op.bool("duplicate", true),
          op.float("merge_distance", 1e-4), op.bool("mirror_u", false)))
      when "subdivide"
        ids_result("faces", Tools.subdivide(mesh, op.bool("smooth", true)))
      when "triangulate"
        faces = op.has?("faces") ? op.ids("faces") : mesh.faces
        ids_result("faces", Tools.triangulate(mesh, faces, op.str("quad_method", "beauty")))
      when "remove_degenerates"
        merged, faces, loose = Tools.remove_degenerates(mesh, op.float("distance", 1e-6), op.float("area", 1e-12))
        JSON.parse({"collapsed" => merged, "faces" => faces, "loose" => loose}.to_json)
      when "set_edges"
        op.ids("edges").each do |e|
          seam = op.bool?("seam")
          hard = op.bool?("hard")
          mesh.set_seam(e, seam) unless seam.nil?
          mesh.set_hard(e, hard) unless hard.nil?
          mesh.set_crease(e, op.float("crease", 0.0)) if op.has?("crease")
          mesh.check_edge!(e)
        end
        ids_result("edges", op.ids("edges"))
      when "mark_seam"
        seam = op.bool("seam", true)
        op.ids("edges").each { |e| mesh.set_seam(e, seam) }
        ids_result("edges", op.ids("edges"))
      when "set_material"
        material = op.int("material", 0)
        op.ids("faces").each { |f| mesh.set_material(f, material) }
        ids_result("faces", op.ids("faces"))
      when "set_smooth"
        smooth = op.bool("smooth", true)
        op.ids("faces").each { |f| mesh.set_smooth(f, smooth) }
        ids_result("faces", op.ids("faces"))
      when "set_color"
        c = op.numbers("color", 4)
        color = StaticArray(Float32, 4).new { |i| c[i].to_f32 }
        mesh.colors_enabled = true unless mesh.colors_enabled?
        op.ids("faces").each do |f|
          mesh.check_face!(f)
          mesh.face_size(f).times { |i| mesh.set_corner_attr(f, i, mesh.corner_attr(f, i).with_color(color)) }
        end
        op.ids("vertices").each do |v|
          mesh.check_vertex!(v)
          mesh.vertex_faces(v).each do |f|
            i = mesh.corner_index!(f, v)
            mesh.set_corner_attr(f, i, mesh.corner_attr(f, i).with_color(color))
          end
        end
        JSON::Any.new(nil)
      when "set_uvs"
        f = op.id("face")
        set = op.int("set", 0)
        mesh.check_face!(f)
        UV.check_set(mesh, set)
        uvs = op.params["uvs"].as_a? || raise Error.new("set_uvs.uvs must be an array", "invalid_value")
        raise Error.new("set_uvs needs one [u, v] per corner", "invalid_value") unless uvs.size == mesh.face_size(f)
        uvs.each_with_index do |pair, i|
          values = pair.as_a?.try(&.compact_map { |x| x.as_f? || x.as_i?.try(&.to_f64) }) || [] of Float64
          raise Error.new("set_uvs.uvs[#{i}] must be [u, v]", "invalid_value") unless values.size == 2 && pair.as_a.size == 2 && values.all?(&.finite?)
          mesh.set_corner_attr(f, i, mesh.corner_attr(f, i).with_uv(set, values[0], values[1]))
        end
        JSON::Any.new(nil)
      when "add_uv_set"
        count_result("set", mesh.add_uv_set(op.str("name", "")))
      when "remove_uv_set"
        mesh.remove_uv_set(op.int("set", 0))
        JSON::Any.new(nil)
      when "project_uvs"
        UV.project(mesh, op.ids("faces"), op.int("set", 0), op.str("method", "box"), op.vec3?("axis"), op.float("scale", 1.0))
        JSON::Any.new(nil)
      when "unwrap"
        method = op.str("method", "conformal")
        margin = op.float("margin", 0.01)
        if method == "conformal"
          count_result("charts", UV.unwrap(mesh, op.ids("faces"), op.int("set", 0), margin))
        else
          UV.project(mesh, op.ids("faces"), op.int("set", 0), method)
          UV.pack(mesh, op.ids("faces"), op.int("set", 0), margin)
          JSON::Any.new(nil)
        end
      when "pack_uvs"
        resolution = op.int("resolution", 1024)
        margin = op.has?("padding_px") ? op.float("padding_px", 0.0) / resolution : op.float("margin", 0.01)
        scale = UV.pack(mesh, op.ids("faces"), op.int("set", 0), margin, op.bool("rotate", true), op.float?("texel_density"), resolution)
        JSON.parse({"scale" => scale}.to_json)
      when "normalize_texel_density"
        density = UV.normalize_density(mesh, op.ids("faces"), op.int("set", 0), op.float?("density"), op.int("resolution", 1024))
        JSON.parse({"density" => density}.to_json)
      else
        raise Error.new("Operation #{op.name} cannot run here", "unknown_operation")
      end
    end

    private def self.ids_result(key : String, ids : Array(Int32)) : JSON::Any
      JSON::Any.new({key => JSON::Any.new(ids.map { |i| JSON::Any.new(i.to_i64) })})
    end

    private def self.count_result(key : String, value : Int32) : JSON::Any
      JSON::Any.new({key => JSON::Any.new(value.to_i64)})
    end

    private def self.affine(mesh : Mesh, op : Operation, verts : Array(Int32)) : Affine
      center = V3.zero
      verts.each { |v| center += mesh.position(v) }
      center = verts.empty? ? center : center / verts.size
      case op.name
      when "translate"
        Affine.translation(op.vec3("offset", V3.zero))
      when "rotate"
        Affine.rotation(op.vec3("axis", V3.zero), op.float("angle", 0.0) * ::Math::PI / 180, op.vec3("pivot", center))
      else
        Affine.scale(op.scale_vec("factor", V3.new(1.0, 1.0, 1.0)), op.vec3("pivot", center))
      end
    end

    private def self.add_primitive(mesh : Mesh, op : Operation) : Array(Int32)
      center = op.vec3("center", V3.zero)
      material = op.int("material", 0)
      segs = op.int_list("segments")
      case op.str("type", "box")
      when "box"
        s = segs || [1, 1, 1]
        s = [s[0], s[0], s[0]] if s.size == 1
        raise Error.new("add_primitive.segments needs 1 or 3 counts for a box", "invalid_value") unless s.size == 3
        Primitives.box(mesh, op.scale_vec("size", V3.new(1.0, 1.0, 1.0)), {s[0], s[1], s[2]}, center, material)
      when "plane"
        s = segs || [1, 1]
        s = [s[0], s[0]] if s.size == 1
        size = op.scale_vec("size", V3.new(1.0, 1.0, 1.0))
        Primitives.plane(mesh, {size.x, size.z}, {s[0], s[1]}, center, material)
      when "cylinder", "cone"
        top = op.has?("top_radius") ? op.float("top_radius", 0.0) : nil
        top = 0.0 if op.str("type", "box") == "cone" && !op.has?("top_radius")
        Primitives.cylinder(mesh, op.float("radius", 0.5), op.float("depth", 1.0), (segs || [16])[0], op.int("rings", 1),
          op.str("caps", "ngon"), top, center, material)
      when "sphere"
        Primitives.sphere(mesh, op.float("radius", 0.5), (segs || [16])[0], op.int("rings", 8), center, material)
      when "torus"
        Primitives.torus(mesh, op.float("major_radius", 0.5), op.float("minor_radius", 0.15), op.int("major_segments", 24),
          op.int("minor_segments", 12), center, material)
      else
        Primitives.stairs(mesh, op.int("steps", 4), op.float("width", 1.0), op.float("step_height", 0.2),
          op.float("step_depth", 0.3), center, material)
      end
    end

    private def self.run_select(mesh : Mesh, doc : Document, op : Operation) : JSON::Any
      current = doc.selection
      mode = op.has?("mode") ? Selection.parse_mode(op.str("mode", "vertex")) : current.mode
      ids = op.ids("ids")
      check = ->(list : Array(Int32)) do
        list.each do |i|
          case mode
          in .vertex? then mesh.check_vertex!(i)
          in .edge?   then mesh.check_edge!(i)
          in .face?   then mesh.check_face!(i)
          end
        end
        list
      end
      action = op.str("action", "set")
      if q = op.params["query"]?
        normal = q["normal"]?.try { |n| V3.from(n.as_a.map { |x| x.as_f? || x.as_i.to_f64 }) } || raise Error.new("select.query needs a normal", "invalid_value")
        tolerance = q["tolerance"]?.try { |t| t.as_f? || t.as_i.to_f64 } || 0.1
        result = Selection.by_normal(mesh, normal, tolerance, mode)
      else
        result = case action
                 when "set"    then Selection.of(mode, check.call(ids))
                 when "add"    then merge_sel(current.convert(mesh, mode).dup, mode, check.call(ids), true)
                 when "remove" then merge_sel(current.convert(mesh, mode).dup, mode, check.call(ids), false)
                 when "all"    then Selection.all(mesh, mode)
                 when "none"   then Selection.new(mode)
                 when "invert" then current.convert(mesh, mode).invert(mesh)
                 when "grow"   then current.convert(mesh, mode).grow(mesh)
                 when "shrink" then current.convert(mesh, mode).shrink(mesh)
                 when "linked" then current.convert(mesh, mode).linked(mesh, op.bool("delimit_seams", false))
                 when "loop"   then Selection.of(SelectMode::Edge, Selection.edge_loop(mesh, op.id("edge")))
                 when "ring"   then Selection.of(SelectMode::Edge, Selection.edge_ring(mesh, op.id("edge")))
                 when "face_loop"
                   Selection.of(SelectMode::Face, Selection.face_loop(mesh, op.id("edge")))
                 else
                   n = op.vec3("normal", V3.new(0.0, 1.0, 0.0))
                   Selection.by_normal(mesh, n, op.float("tolerance", 0.1), mode)
                 end
      end
      doc.selection = result
      ids_result(result.mode.to_s.downcase, result.ids)
    end

    private def self.merge_sel(sel : Selection, mode : SelectMode, ids : Array(Int32), add : Bool) : Selection
      set = case mode
            in .vertex? then sel.vertices
            in .edge?   then sel.edges
            in .face?   then sel.faces
            end
      ids.each { |i| add ? set.add(i) : set.delete(i) }
      Selection.of(mode, set)
    end
  end
end
