module Garnet::MeshEdit
  # A mesh quality problem found by `Mesh#validate`. *kind* is `"vertex"`,
  # `"edge"` or `"face"`.
  record Issue, code : String, kind : String, id : Int32, message : String do
    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "code", code
        json.field "kind", kind
        json.field "id", id
        json.field "message", message
      end
    end
  end

  class Mesh
    # Reports modelling problems (none of which break the data structure):
    #
    # - `non_manifold_edge`: an edge used by more than two faces;
    # - `inconsistent_orientation`: two faces traverse a shared edge in the
    #   same direction;
    # - `non_manifold_vertex`: the faces around a vertex form several fans;
    # - `degenerate_face`: a face with (near) zero area (below *area*);
    # - `zero_length_edge`: an edge shorter than *distance*;
    # - `loose_vertex`: a vertex used by no face.
    def validate(area : Float64 = 1e-12, distance : Float64 = 1e-9) : Array(Issue)
      issues = [] of Issue
      edges.each do |e|
        faces = edge_faces(e)
        if faces.size > 2
          issues << Issue.new("non_manifold_edge", "edge", e, "Edge #{e} is used by #{faces.size} faces")
        elsif faces.size == 2 && edge_direction_in(faces[0], e) == edge_direction_in(faces[1], e)
          issues << Issue.new("inconsistent_orientation", "edge", e, "Faces #{faces[0]} and #{faces[1]} disagree on winding")
        end
        if edge_length(e) < distance
          issues << Issue.new("zero_length_edge", "edge", e, "Edge #{e} has zero length")
        end
      end
      vertices.each do |v|
        if @vertex_uses[v] == 0
          issues << Issue.new("loose_vertex", "vertex", v, "Vertex #{v} is not used by any face")
        elsif !manifold_vertex?(v)
          issues << Issue.new("non_manifold_vertex", "vertex", v, "Faces around vertex #{v} do not form one fan")
        end
      end
      faces.each do |f|
        if face_area(f) <= area
          issues << Issue.new("degenerate_face", "face", f, "Face #{f} has no area")
        end
      end
      issues
    end

    # True when every edge has one or two consistently oriented faces and
    # every used vertex has a single fan.
    def manifold? : Bool
      validate.none? { |i| {"non_manifold_edge", "inconsistent_orientation", "non_manifold_vertex"}.includes?(i.code) }
    end

    # Euler characteristic V - E + F over used vertices.
    def euler_characteristic : Int32
      vertices.count { |v| @vertex_uses[v] > 0 } - edge_count + face_count
    end

    # Verifies internal consistency, raising `Error` (`corrupt_mesh`) on the
    # first broken invariant: faces of three or more distinct live vertices
    # whose corner edges match the edge table; every live edge used by at
    # least one face and indexed by its vertex pair; use counts matching;
    # finite positions. Used by specs after every operation.
    def check_invariants! : Nil
      fail = ->(msg : String) { raise Error.new(msg, "corrupt_mesh") }
      uses_v = Array(Int32).new(vertex_slots, 0)
      uses_e = Array(Int32).new(edge_slots, 0)
      each_face do |f|
        verts = face_vertices(f)
        es = face_edges(f)
        fail.call("Face #{f} has #{verts.size} corners") if verts.size < 3
        fail.call("Face #{f} repeats a vertex") unless verts.uniq.size == verts.size
        verts.each_with_index do |v, i|
          fail.call("Face #{f} uses dead vertex #{v}") unless vertex?(v)
          e = es[i]
          fail.call("Face #{f} uses dead edge #{e}") unless edge?(e)
          a, b = edge_vertices(e)
          w = verts[(i + 1) % verts.size]
          fail.call("Face #{f} corner #{i} edge mismatch") unless {a, b} == {v, w} || {a, b} == {w, v}
          uses_v[v] += 1
          uses_e[e] += 1
          fail.call("Corner pool of face #{f} is out of sync") unless @c_face[@face_first[f] + i] == f
        end
      end
      vertex_slots.times do |v|
        next unless @vertex_alive[v]
        fail.call("Vertex #{v} use count #{@vertex_uses[v]} != #{uses_v[v]}") unless @vertex_uses[v] == uses_v[v]
        fail.call("Vertex #{v} position is not finite") unless position(v).finite?
      end
      lookup = 0
      edge_slots.times do |e|
        next unless edge?(e)
        lookup += 1
        a, b = edge_vertices(e)
        fail.call("Edge #{e} joins a dead vertex") unless vertex?(a) && vertex?(b)
        fail.call("Edge #{e} is not indexed") unless edge_between(a, b) == e
        fail.call("Edge #{e} use count #{@edge_uses[e]} != #{uses_e[e]}") unless @edge_uses[e] == uses_e[e]
        fail.call("Edge #{e} is used by no face") if uses_e[e] == 0
        fail.call("Edge #{e} crease is out of range") unless 0 <= @edge_crease[e] <= 1
      end
      fail.call("Edge index holds stale entries") unless lookup == @edge_lookup.size
      @uv_set_names.each_index do |s|
        fail.call("UV layer #{s} is out of sync") unless @c_uv[s].size == @c_vert.size * 2
      end
      fail.call("Colour layer is out of sync") unless @c_color.size == @c_vert.size * 4
    end
  end
end
