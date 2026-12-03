module Garnet::MeshEdit
  enum SelectMode
    Vertex
    Edge
    Face
  end

  # Selected vertices, edges and faces of a mesh, with the active
  # element mode. Selections are plain id sets: they don't change the mesh
  # and are not part of its undo patches. `Document` records selection
  # changes separately so they undo too.
  class Selection
    getter mode : SelectMode
    getter vertices : Set(Int32)
    getter edges : Set(Int32)
    getter faces : Set(Int32)

    def initialize(@mode : SelectMode = SelectMode::Vertex, vertices : Enumerable(Int32) = [] of Int32,
                   edges : Enumerable(Int32) = [] of Int32, faces : Enumerable(Int32) = [] of Int32)
      @vertices = vertices.to_set
      @edges = edges.to_set
      @faces = faces.to_set
    end

    def self.of(mode : SelectMode, ids : Enumerable(Int32)) : Selection
      case mode
      in .vertex? then new(mode, vertices: ids)
      in .edge?   then new(mode, edges: ids)
      in .face?   then new(mode, faces: ids)
      end
    end

    # Ids in the active mode, ascending.
    def ids : Array(Int32)
      case @mode
      in .vertex? then @vertices.to_a.sort!
      in .edge?   then @edges.to_a.sort!
      in .face?   then @faces.to_a.sort!
      end
    end

    def empty? : Bool
      @vertices.empty? && @edges.empty? && @faces.empty?
    end

    def ==(other : Selection) : Bool
      @mode == other.mode && @vertices == other.vertices && @edges == other.edges && @faces == other.faces
    end

    def dup : Selection
      Selection.new(@mode, @vertices, @edges, @faces)
    end

    # Drops ids of elements that no longer exist.
    def prune(mesh : Mesh) : Selection
      Selection.new(@mode, @vertices.select { |v| mesh.vertex?(v) }, @edges.select { |e| mesh.edge?(e) },
        @faces.select { |f| mesh.face?(f) })
    end

    # Every vertex touched by the selection (in any mode).
    def touched_vertices(mesh : Mesh) : Set(Int32)
      set = @vertices.select { |v| mesh.vertex?(v) }.to_set
      @edges.each { |e| mesh.edge_vertices(e).each { |v| set << v } if mesh.edge?(e) }
      @faces.each { |f| mesh.face_vertices(f).each { |v| set << v } if mesh.face?(f) }
      set
    end

    # Converts to *mode*: vertices to the edges and faces they fully cover,
    # and edges or faces to their vertices.
    def convert(mesh : Mesh, mode : SelectMode) : Selection
      verts = touched_vertices(mesh)
      Selection.from_vertices(mesh, mode, verts)
    end

    def self.from_vertices(mesh : Mesh, mode : SelectMode, verts : Set(Int32)) : Selection
      case mode
      in .vertex? then new(mode, vertices: verts)
      in .edge?
        new(mode, vertices: verts, edges: mesh.edges.select { |e| a, b = mesh.edge_vertices(e); verts.includes?(a) && verts.includes?(b) })
      in .face?
        faces = mesh.faces.select { |f| mesh.face_vertices(f).all? { |v| verts.includes?(v) } }
        new(mode, vertices: verts, faces: faces)
      end
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "mode", @mode.to_s.downcase
        json.field "vertices", @vertices.to_a.sort!
        json.field "edges", @edges.to_a.sort!
        json.field "faces", @faces.to_a.sort!
      end
    end

    def self.from_json(value : JSON::Any) : Selection
      new(parse_mode(value["mode"]?.try(&.as_s) || "vertex"),
        value["vertices"]?.try(&.as_a.map(&.as_i)) || [] of Int32,
        value["edges"]?.try(&.as_a.map(&.as_i)) || [] of Int32,
        value["faces"]?.try(&.as_a.map(&.as_i)) || [] of Int32)
    end

    def self.parse_mode(name : String) : SelectMode
      case name
      when "vertex", "vertices" then SelectMode::Vertex
      when "edge", "edges"      then SelectMode::Edge
      when "face", "faces"      then SelectMode::Face
      else                           raise Error.new("Unknown selection mode #{name}", "invalid_value")
      end
    end

    # ------------------------------------------------------------ queries

    # Everything in *mode*.
    def self.all(mesh : Mesh, mode : SelectMode) : Selection
      from_vertices(mesh, mode, mesh.vertices.to_set)
    end

    def invert(mesh : Mesh) : Selection
      case @mode
      in .vertex? then Selection.of(@mode, mesh.vertices.reject { |v| @vertices.includes?(v) })
      in .edge?   then Selection.of(@mode, mesh.edges.reject { |e| @edges.includes?(e) })
      in .face?   then Selection.of(@mode, mesh.faces.reject { |f| @faces.includes?(f) })
      end
    end

    # Grows by one step: every vertex of a face touching the selection.
    def grow(mesh : Mesh) : Selection
      verts = touched_vertices(mesh)
      grown = verts.dup
      verts.each { |v| mesh.vertex_faces(v).each { |f| mesh.face_vertices(f).each { |u| grown << u } } }
      Selection.from_vertices(mesh, @mode, grown)
    end

    # Shrinks by one step: keeps vertices whose surrounding faces are fully
    # selected (mesh boundary vertices of a fully selected area stay).
    def shrink(mesh : Mesh) : Selection
      verts = touched_vertices(mesh)
      kept = verts.select do |v|
        mesh.vertex_faces(v).all? { |f| mesh.face_vertices(f).all? { |u| verts.includes?(u) } }
      end
      Selection.from_vertices(mesh, @mode, kept.to_set)
    end

    # Faces reachable from the selection across edges (not crossing seams
    # when *delimit_seams*), in the current mode. In face mode the search
    # starts from the selected faces, otherwise from every face touching a
    # selected vertex.
    def linked(mesh : Mesh, delimit_seams : Bool = false) : Selection
      seeds = if @mode.face?
                @faces.select { |f| mesh.face?(f) }
              else
                touched_vertices(mesh).flat_map { |v| mesh.vertex_faces(v) }.uniq!
              end
      seen = seeds.to_set
      queue = Deque(Int32).new(seeds)
      while f = queue.shift?
        mesh.face_edges(f).each do |e|
          next if delimit_seams && mesh.seam?(e)
          mesh.edge_faces(e).each { |g| queue << g if seen.add?(g) }
        end
      end
      verts = seen.flat_map { |g| mesh.face_vertices(g) }.to_set
      return Selection.new(@mode, vertices: verts, faces: seen) if @mode.face?
      Selection.from_vertices(mesh, @mode, verts)
    end

    # Faces whose normal is within *tolerance* (vector distance) of *normal*.
    def self.by_normal(mesh : Mesh, normal : V3, tolerance : Float64, mode : SelectMode = SelectMode::Face) : Selection
      n = normal.normalize
      faces = mesh.faces.select { |f| (mesh.face_normal(f) - n).length <= tolerance }
      sel = Selection.new(SelectMode::Face, faces: faces)
      mode.face? ? Selection.new(mode, vertices: sel.touched_vertices(mesh), faces: faces) : sel.convert(mesh, mode)
    end

    # The edge loop through *edge*: continues straight through valence-4
    # vertices (and along the boundary through boundary vertices of
    # valence 3), stopping at poles or when the loop closes.
    def self.edge_loop(mesh : Mesh, edge : Int32) : Array(Int32)
      mesh.check_edge!(edge)
      result = [edge]
      seen = Set{edge}
      a, b = mesh.edge_vertices(edge)
      {b, a}.each_with_index do |start, side|
        e = edge
        v = start
        loop do
          nxt = loop_step(mesh, e, v)
          break unless nxt
          break unless seen.add?(nxt)
          side == 0 ? result.push(nxt) : result.unshift(nxt)
          v = mesh.edge_other(nxt, v)
          e = nxt
        end
      end
      result
    end

    private def self.loop_step(mesh : Mesh, e : Int32, v : Int32) : Int32?
      fan = mesh.vertex_fan(v)
      edges = fan.map { |(f, i)| mesh.face_edges(f)[(i - 1) % mesh.face_size(f)] }
      first_out = fan.empty? ? -1 : mesh.face_edges(fan[0][0])[fan[0][1]]
      closed = !edges.empty? && edges[-1] == first_out
      if closed
        return unless edges.size == 4
        k = edges.index(e) || return
        edges[(k + 2) % 4]
      else
        return unless fan.size == 2 && mesh.boundary_edge?(e)
        e == first_out ? edges[-1] : (e == edges[-1] ? first_out : nil)
      end
    rescue Error
      nil
    end

    # The edge ring through *edge* (edges facing each other across quads).
    def self.edge_ring(mesh : Mesh, edge : Int32) : Array(Int32)
      Tools.edge_ring(mesh, edge)[0].map(&.[0])
    end

    # The quads crossed by the edge ring through *edge*.
    def self.face_loop(mesh : Mesh, edge : Int32) : Array(Int32)
      Tools.edge_ring(mesh, edge)[1]
    end
  end
end
