require "base64"
require "json"

module Garnet::MeshEdit
  # Attributes stored per face corner: one UV pair per UV set and a linear
  # RGBA colour.
  struct CornerAttr
    WHITE = StaticArray[1_f32, 1_f32, 1_f32, 1_f32]

    getter uv : Array(Float64)
    getter color : StaticArray(Float32, 4)

    def initialize(@uv : Array(Float64), @color : StaticArray(Float32, 4) = WHITE)
    end

    def self.blank(uv_sets : Int32) : CornerAttr
      new(Array(Float64).new(uv_sets * 2, 0.0))
    end

    def u(set : Int32) : Float64
      @uv[set * 2]
    end

    def v(set : Int32) : Float64
      @uv[set * 2 + 1]
    end

    def with_uv(set : Int32, u : Float64, v : Float64) : CornerAttr
      uv = @uv.dup
      uv[set * 2] = u
      uv[set * 2 + 1] = v
      CornerAttr.new(uv, @color)
    end

    def with_color(color : StaticArray(Float32, 4)) : CornerAttr
      CornerAttr.new(@uv, color)
    end

    def lerp(other : CornerAttr, t : Float64) : CornerAttr
      CornerAttr.blend([self, other], [1.0 - t, t])
    end

    # Weighted blend of *attrs* (weights should sum to one).
    def self.blend(attrs : Indexable(CornerAttr), weights : Indexable(Float64)) : CornerAttr
      first = attrs[0]
      uv = Array(Float64).new(first.uv.size, 0.0)
      color = StaticArray(Float32, 4).new(0_f32)
      attrs.each_with_index do |attr, i|
        w = weights[i]
        uv.size.times { |k| uv[k] += attr.uv[k] * w }
        4.times { |k| color[k] += (attr.color[k] * w).to_f32 }
      end
      new(uv, color)
    end
  end

  # Element counts captured by a transaction, and the slot sizes after it.
  record Sizes, vertices : Int32, edges : Int32, faces : Int32

  # Before and after images of the element chunks one transaction touched.
  #
  # This is the copy-on-write undo record: elements are grouped into chunks
  # of `Mesh::CHUNK` consecutive ids, and a patch stores only the chunks an
  # operation modified, before and after. Applying a patch writes its after
  # images; `#inverse` swaps the two sides, so undo and redo are both "apply
  # a patch". Patches serialize to JSON (`apply_patch` operations) with the
  # chunk images base64-encoded.
  class Patch
    getter before_sizes : Sizes, after_sizes : Sizes
    getter before_meta : Bytes, after_meta : Bytes
    getter before_chunks : Hash(String, Hash(Int32, Bytes))
    getter after_chunks : Hash(String, Hash(Int32, Bytes))

    KINDS = {"vertices", "edges", "faces"}

    def initialize(@before_sizes, @after_sizes, @before_meta, @after_meta, @before_chunks, @after_chunks)
    end

    def inverse : Patch
      Patch.new(@after_sizes, @before_sizes, @after_meta, @before_meta, @after_chunks, @before_chunks)
    end

    # True when the patch changes nothing.
    def empty? : Bool
      @before_sizes == @after_sizes && @before_meta == @after_meta &&
        KINDS.all? { |kind| chunks_equal?(@before_chunks[kind], @after_chunks[kind]) }
    end

    private def chunks_equal?(a : Hash(Int32, Bytes), b : Hash(Int32, Bytes)) : Bool
      a.size == b.size && a.all? { |k, v| b[k]? == v }
    end

    # Total bytes held by the chunk images.
    def byte_size : Int64
      total = 0_i64
      {@before_chunks, @after_chunks}.each { |side| side.each_value { |h| h.each_value { |b| total += b.size } } }
      total
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "op", "apply_patch"
        json.field "before" { side_json(json, @before_sizes, @before_meta, @before_chunks) }
        json.field "after" { side_json(json, @after_sizes, @after_meta, @after_chunks) }
      end
    end

    private def side_json(json, sizes, meta, chunks) : Nil
      json.object do
        json.field "sizes", [sizes.vertices, sizes.edges, sizes.faces]
        json.field "meta", Base64.strict_encode(meta)
        KINDS.each do |kind|
          json.field kind do
            json.object do
              chunks[kind].keys.sort!.each { |k| json.field k.to_s, Base64.strict_encode(chunks[kind][k]) }
            end
          end
        end
      end
    end

    def self.from_json(value : JSON::Any) : Patch
      b_sizes, b_meta, b_chunks = parse_side(value["before"])
      a_sizes, a_meta, a_chunks = parse_side(value["after"])
      new(b_sizes, a_sizes, b_meta, a_meta, b_chunks, a_chunks)
    rescue error : KeyError | TypeCastError | IndexError | Base64::Error
      raise Error.new("Malformed apply_patch operation: #{error.message}", "invalid_value", error)
    end

    private def self.parse_side(side : JSON::Any)
      s = side["sizes"].as_a.map(&.as_i)
      raise Error.new("Patch sizes need three counts", "invalid_value") unless s.size == 3 && s.all? { |n| n >= 0 }
      chunks = {} of String => Hash(Int32, Bytes)
      KINDS.each do |kind|
        h = {} of Int32 => Bytes
        side[kind].as_h.each { |k, v| h[k.to_i] = Base64.decode(v.as_s) }
        chunks[kind] = h
      end
      {Sizes.new(s[0], s[1], s[2]), Base64.decode(side["meta"].as_s), chunks}
    end
  end

  # An editable polygon mesh.
  #
  # Faces are n-gons (three or more distinct vertices). Each face corner is
  # a half-edge: corner *i* of a face runs from its vertex to the vertex of
  # corner *i + 1*, and carries the corner's UVs and colour. Undirected
  # edges are explicit records keyed by their vertex pair and carry seam,
  # hard and crease flags; the faces using an edge are its radial set, so
  # a manifold edge has two opposite half-edges and a boundary edge one.
  #
  # Vertices, edges and faces are addressed by integer ids that stay stable
  # across edits. New elements get fresh ids, and ids of deleted elements
  # are not reused unless an undo truncates them away (so replaying the
  # same operations allocates the same ids).
  #
  # Storage is struct-of-arrays of numbers (atomic for the conservative GC);
  # face corners live in one pool with per-layer arrays. Adjacency (corners
  # per vertex and per edge) is derived lazily and cached until the next
  # change.
  class Mesh
    # Elements per copy-on-write chunk.
    CHUNK = 256

    private EDGE_ALIVE  = 1_u8
    private EDGE_SEAM   = 2_u8
    private EDGE_HARD   = 4_u8
    private FACE_SMOOTH = 1_u8

    @positions = [] of Float64
    @vertex_alive = [] of Bool
    @vertex_uses = [] of Int32

    @edge_verts = [] of Int32
    @edge_flags = [] of UInt8
    @edge_crease = [] of Float32
    @edge_uses = [] of Int32
    @edge_lookup = {} of UInt64 => Int32

    @face_first = [] of Int32
    @face_size = [] of Int32
    @face_material = [] of Int32
    @face_flags = [] of UInt8

    @c_vert = [] of Int32
    @c_edge = [] of Int32
    @c_face = [] of Int32
    @c_uv = [] of Array(Float64)
    @c_color = [] of Float32
    @pool_garbage = 0

    @uv_set_names = [] of String
    @colors_enabled = false

    @mutations = 0_u64
    @topo_at = UInt64::MAX
    @vc_offsets = [] of Int32
    @vc_list = [] of Int32
    @ec_offsets = [] of Int32
    @ec_list = [] of Int32

    @tx_open = false
    @tx_sizes = Sizes.new(0, 0, 0)
    @tx_meta = Bytes.empty
    @tx_chunks = {} of String => Hash(Int32, Bytes)
    @tx_dead_edges = [] of Int32

    # Creates an empty mesh with the given UV sets.
    def initialize(uv_sets : Enumerable(String) = ["UVMap"])
      uv_sets.each do |name|
        @uv_set_names << name
        @c_uv << [] of Float64
      end
    end

    # Changes performed so far, for cache invalidation by callers.
    def mutations : UInt64
      @mutations
    end

    def uv_set_names : Array(String)
      @uv_set_names.dup
    end

    def uv_set_count : Int32
      @uv_set_names.size
    end

    def colors_enabled? : Bool
      @colors_enabled
    end

    def sizes : Sizes
      Sizes.new(@vertex_alive.size, @edge_flags.size, @face_size.size)
    end

    # ---------------------------------------------------------------- ids

    def vertex_slots : Int32
      @vertex_alive.size
    end

    def edge_slots : Int32
      @edge_flags.size
    end

    def face_slots : Int32
      @face_size.size
    end

    def vertex?(v : Int32) : Bool
      0 <= v < @vertex_alive.size && @vertex_alive[v]
    end

    def edge?(e : Int32) : Bool
      0 <= e < @edge_flags.size && (@edge_flags[e] & EDGE_ALIVE) != 0
    end

    def face?(f : Int32) : Bool
      0 <= f < @face_size.size && @face_size[f] > 0
    end

    def vertices : Array(Int32)
      (0...vertex_slots).select { |v| @vertex_alive[v] }
    end

    def edges : Array(Int32)
      (0...edge_slots).select { |e| (@edge_flags[e] & EDGE_ALIVE) != 0 }
    end

    def faces : Array(Int32)
      (0...face_slots).select { |f| @face_size[f] > 0 }
    end

    def vertex_count : Int32
      @vertex_alive.count(true)
    end

    def edge_count : Int32
      @edge_flags.count { |flag| (flag & EDGE_ALIVE) != 0 }
    end

    def face_count : Int32
      @face_size.count(&.> 0)
    end

    def each_face(& : Int32 ->) : Nil
      face_slots.times { |f| yield f if @face_size[f] > 0 }
    end

    def check_vertex!(v : Int32) : Nil
      raise Error.new("Unknown vertex #{v}", "unknown_element") unless vertex?(v)
    end

    def check_edge!(e : Int32) : Nil
      raise Error.new("Unknown edge #{e}", "unknown_element") unless edge?(e)
    end

    def check_face!(f : Int32) : Nil
      raise Error.new("Unknown face #{f}", "unknown_element") unless face?(f)
    end

    # ----------------------------------------------------------- queries

    def position(v : Int32) : V3
      V3.new(@positions[v * 3], @positions[v * 3 + 1], @positions[v * 3 + 2])
    end

    def edge_vertices(e : Int32) : Tuple(Int32, Int32)
      {@edge_verts[e * 2], @edge_verts[e * 2 + 1]}
    end

    def edge_other(e : Int32, v : Int32) : Int32
      a, b = edge_vertices(e)
      a == v ? b : a
    end

    def seam?(e : Int32) : Bool
      (@edge_flags[e] & EDGE_SEAM) != 0
    end

    def hard?(e : Int32) : Bool
      (@edge_flags[e] & EDGE_HARD) != 0
    end

    def crease(e : Int32) : Float32
      @edge_crease[e]
    end

    def material(f : Int32) : Int32
      @face_material[f]
    end

    def smooth?(f : Int32) : Bool
      (@face_flags[f] & FACE_SMOOTH) != 0
    end

    def face_size(f : Int32) : Int32
      @face_size[f]
    end

    # Vertex ids of face *f* in winding order (counter-clockwise seen from
    # the front).
    def face_vertices(f : Int32) : Array(Int32)
      first = @face_first[f]
      Array(Int32).new(@face_size[f]) { |i| @c_vert[first + i] }
    end

    # Edge ids of face *f*; edge *i* joins corners *i* and *i + 1*.
    def face_edges(f : Int32) : Array(Int32)
      first = @face_first[f]
      Array(Int32).new(@face_size[f]) { |i| @c_edge[first + i] }
    end

    def corner_attr(f : Int32, i : Int32) : CornerAttr
      corner_attr_at(@face_first[f] + i)
    end

    def face_attrs(f : Int32) : Array(CornerAttr)
      first = @face_first[f]
      Array(CornerAttr).new(@face_size[f]) { |i| corner_attr_at(first + i) }
    end

    protected def corner_attr_at(c : Int32) : CornerAttr
      uv = Array(Float64).new(@c_uv.size * 2, 0.0)
      @c_uv.each_with_index do |layer, s|
        uv[s * 2] = layer[c * 2]
        uv[s * 2 + 1] = layer[c * 2 + 1]
      end
      color = StaticArray(Float32, 4).new { |k| @c_color[c * 4 + k] }
      CornerAttr.new(uv, color)
    end

    # Local corner index of vertex *v* in face *f*, or nil.
    def corner_index(f : Int32, v : Int32) : Int32?
      first = @face_first[f]
      @face_size[f].times { |i| return i if @c_vert[first + i] == v }
      nil
    end

    # The index of vertex *v* among face *f*'s corners; raises `Error`
    # when *f* doesn't use *v*.
    def corner_index!(f : Int32, v : Int32) : Int32
      corner_index(f, v) || raise Error.new("Face #{f} does not use vertex #{v}", "corrupt_mesh")
    end

    def edge_between(a : Int32, b : Int32) : Int32?
      @edge_lookup[edge_key(a, b)]?
    end

    # The edge joining *a* and *b*; raises `Error` when there is none.
    def edge_between!(a : Int32, b : Int32) : Int32
      edge_between(a, b) || raise Error.new("No edge joins vertices #{a} and #{b}", "corrupt_mesh")
    end

    private def edge_key(a : Int32, b : Int32) : UInt64
      lo, hi = a < b ? {a, b} : {b, a}
      (lo.to_u64 << 32) | hi.to_u64
    end

    # Faces using edge *e*, in ascending id order.
    def edge_faces(e : Int32) : Array(Int32)
      topology
      Array(Int32).new(@ec_offsets[e + 1] - @ec_offsets[e]) { |i| @c_face[@ec_list[@ec_offsets[e] + i]] }
    end

    def edge_face_count(e : Int32) : Int32
      @edge_uses[e]
    end

    def boundary_edge?(e : Int32) : Bool
      @edge_uses[e] == 1
    end

    # Faces using vertex *v*, ascending.
    def vertex_faces(v : Int32) : Array(Int32)
      topology
      Array(Int32).new(@vc_offsets[v + 1] - @vc_offsets[v]) { |i| @c_face[@vc_list[@vc_offsets[v] + i]] }
    end

    # Edges incident to vertex *v*, ascending.
    def vertex_edges(v : Int32) : Array(Int32)
      topology
      result = [] of Int32
      (@vc_offsets[v]...@vc_offsets[v + 1]).each do |k|
        c = @vc_list[k]
        result << @c_edge[c]
        result << @c_edge[prev_corner(c)]
      end
      result.uniq!.sort!
    end

    def vertex_neighbors(v : Int32) : Array(Int32)
      vertex_edges(v).map { |e| edge_other(e, v) }
    end

    def vertex_valence(v : Int32) : Int32
      vertex_edges(v).size
    end

    def boundary_vertex?(v : Int32) : Bool
      vertex_edges(v).any? { |e| @edge_uses[e] != 2 }
    end

    # Direction of edge *e* as traversed by face *f* (`{from, to}`).
    def edge_direction_in(f : Int32, e : Int32) : Tuple(Int32, Int32)
      first = @face_first[f]
      @face_size[f].times do |i|
        if @c_edge[first + i] == e
          return {@c_vert[first + i], @c_vert[first + (i + 1) % @face_size[f]]}
        end
      end
      raise Error.new("Edge #{e} is not in face #{f}", "unknown_element")
    end

    # ------------------------------------------------------------ geometry

    # Newell normal of face *f* (unit length, or zero for degenerate faces).
    def face_normal(f : Int32) : V3
      newell(face_vertices(f).map { |v| position(v) }).normalize
    end

    # Area of face *f* (half the Newell vector length).
    def face_area(f : Int32) : Float64
      newell(face_vertices(f).map { |v| position(v) }).length * 0.5
    end

    def face_center(f : Int32) : V3
      verts = face_vertices(f)
      sum = V3.zero
      verts.each { |v| sum += position(v) }
      sum / verts.size
    end

    def edge_length(e : Int32) : Float64
      a, b = edge_vertices(e)
      (position(b) - position(a)).length
    end

    def edge_center(e : Int32) : V3
      a, b = edge_vertices(e)
      (position(a) + position(b)) * 0.5
    end

    def newell(points : Indexable(V3)) : V3
      nx = ny = nz = 0.0
      points.size.times do |i|
        a = points[i]
        b = points[(i + 1) % points.size]
        nx += (a.y - b.y) * (a.z + b.z)
        ny += (a.z - b.z) * (a.x + b.x)
        nz += (a.x - b.x) * (a.y + b.y)
      end
      V3.new(nx, ny, nz)
    end

    # Angle-weighted average of the normals of the faces around *v*.
    def vertex_normal(v : Int32) : V3
      sum = V3.zero
      vertex_faces(v).each do |f|
        verts = face_vertices(f)
        i = verts.index!(v)
        p = position(v)
        a = (position(verts[(i - 1) % verts.size]) - p).normalize
        b = (position(verts[(i + 1) % verts.size]) - p).normalize
        angle = ::Math.acos(a.dot(b).clamp(-1.0, 1.0))
        sum += face_normal(f) * angle
      end
      sum.normalize
    end

    def bounds : Tuple(V3, V3)
      lo = V3.new(Float64::INFINITY, Float64::INFINITY, Float64::INFINITY)
      hi = -lo
      vertices.each do |v|
        p = position(v)
        lo = V3.new({lo.x, p.x}.min, {lo.y, p.y}.min, {lo.z, p.z}.min)
        hi = V3.new({hi.x, p.x}.max, {hi.y, p.y}.max, {hi.z, p.z}.max)
      end
      {lo, hi}
    end

    # ------------------------------------------------------ half-edge walk

    protected def topology : Nil
      return if @topo_at == @mutations
      nv = vertex_slots
      ne = edge_slots
      @vc_offsets = Array(Int32).new(nv + 1, 0)
      @ec_offsets = Array(Int32).new(ne + 1, 0)
      each_face do |f|
        first = @face_first[f]
        @face_size[f].times do |i|
          @vc_offsets[@c_vert[first + i] + 1] += 1
          @ec_offsets[@c_edge[first + i] + 1] += 1
        end
      end
      nv.times { |v| @vc_offsets[v + 1] += @vc_offsets[v] }
      ne.times { |e| @ec_offsets[e + 1] += @ec_offsets[e] }
      @vc_list = Array(Int32).new(@vc_offsets[nv], 0)
      @ec_list = Array(Int32).new(@ec_offsets[ne], 0)
      vfill = @vc_offsets[0, nv].dup
      efill = @ec_offsets[0, ne].dup
      each_face do |f|
        first = @face_first[f]
        @face_size[f].times do |i|
          c = first + i
          @vc_list[vfill[@c_vert[c]]] = c
          vfill[@c_vert[c]] += 1
          @ec_list[efill[@c_edge[c]]] = c
          efill[@c_edge[c]] += 1
        end
      end
      @topo_at = @mutations
    end

    protected def next_corner(c : Int32) : Int32
      f = @c_face[c]
      first = @face_first[f]
      first + (c - first + 1) % @face_size[f]
    end

    protected def prev_corner(c : Int32) : Int32
      f = @c_face[c]
      first = @face_first[f]
      first + (c - first - 1) % @face_size[f]
    end

    # The opposite half-edge of corner *c* across a manifold, consistently
    # oriented edge, or -1.
    protected def twin_corner(c : Int32) : Int32
      topology
      e = @c_edge[c]
      return -1 unless @ec_offsets[e + 1] - @ec_offsets[e] == 2
      a = @ec_list[@ec_offsets[e]]
      b = @ec_list[@ec_offsets[e] + 1]
      other = a == c ? b : a
      @c_vert[other] == @c_vert[next_corner(c)] ? other : -1
    end

    # Faces around vertex *v* in order, as `{face, local corner}` pairs,
    # walking from a boundary when there is one. Raises `Error`
    # (`non_manifold`) when the faces around *v* do not form one fan.
    def vertex_fan(v : Int32) : Array(Tuple(Int32, Int32))
      topology
      corners = (@vc_offsets[v]...@vc_offsets[v + 1]).map { |k| @vc_list[k] }
      return [] of Tuple(Int32, Int32) if corners.empty?
      # On a boundary, start at the face whose outgoing half-edge has no
      # twin, so the walk (across each face's incoming edge) ends at the
      # other boundary.
      start = corners.find { |c| twin_corner(c) < 0 } || corners.min
      fan = [] of Int32
      c = start
      loop do
        fan << c
        t = twin_corner(prev_corner(c))
        break if t < 0
        c = t
        break if c == start
        raise Error.new("Vertex #{v} is non-manifold", "non_manifold") if fan.size > corners.size
      end
      raise Error.new("Vertex #{v} is non-manifold", "non_manifold") unless fan.size == corners.size
      fan.map { |k| {@c_face[k], k - @face_first[@c_face[k]]} }
    end

    # True when the faces around *v* form a single fan (disk or half-disk).
    def manifold_vertex?(v : Int32) : Bool
      vertex_fan(v)
      true
    rescue Error
      false
    end

    # ----------------------------------------------------------- mutation

    # Runs the block as one atomic transaction and returns its `Patch`.
    # When the block raises, every change is rolled back first.
    def transaction(& : ->) : Patch
      raise Error.new("Mesh transactions cannot nest") if @tx_open
      @tx_open = true
      @tx_sizes = sizes
      @tx_meta = encode_meta
      @tx_chunks = {"vertices" => {} of Int32 => Bytes, "edges" => {} of Int32 => Bytes, "faces" => {} of Int32 => Bytes}
      @tx_dead_edges = [] of Int32
      begin
        yield
        collect_dead_edges
      rescue error
        rollback
        raise error
      end
      after = {} of String => Hash(Int32, Bytes)
      @tx_chunks.each do |kind, chunks|
        after[kind] = chunks.keys.to_h { |k| {k, capture(kind, k)} }
      end
      patch = Patch.new(@tx_sizes, sizes, @tx_meta, encode_meta, @tx_chunks, after)
      @tx_open = false
      compact_pool if @pool_garbage > 4096 && @pool_garbage > @c_vert.size // 2
      patch
    end

    private def rollback : Nil
      chunks = @tx_chunks
      @tx_open = false
      restore(@tx_sizes, @tx_meta, chunks)
    end

    # Applies the after side of *patch*. Raises `Error` when the mesh's
    # element counts do not match the patch's before side.
    def apply_patch(patch : Patch) : Nil
      raise Error.new("Cannot apply a patch inside a transaction") if @tx_open
      unless sizes == patch.before_sizes
        raise Error.new("Patch does not apply to this mesh state", "revision_conflict")
      end
      restore(patch.after_sizes, patch.after_meta, patch.after_chunks)
    end

    private def require_tx! : Nil
      raise Error.new("Mesh edits must run inside Mesh#transaction") unless @tx_open
    end

    private def touch(kind : String, id : Int32) : Nil
      require_tx!
      k = id // CHUNK
      chunks = @tx_chunks[kind]
      chunks[k] = capture(kind, k) unless chunks.has_key?(k)
    end

    def add_vertex(p : V3) : Int32
      raise Error.new("Vertex position must be finite", "invalid_value") unless p.finite?
      id = vertex_slots
      touch("vertices", id)
      @positions << p.x << p.y << p.z
      @vertex_alive << true
      @vertex_uses << 0
      @mutations += 1
      id
    end

    def set_position(v : Int32, p : V3) : Nil
      check_vertex!(v)
      raise Error.new("Vertex position must be finite", "invalid_value") unless p.finite?
      touch("vertices", v)
      @positions[v * 3] = p.x
      @positions[v * 3 + 1] = p.y
      @positions[v * 3 + 2] = p.z
      @mutations += 1
    end

    # Deletes vertex *v*, which no face may use.
    def remove_vertex(v : Int32) : Nil
      check_vertex!(v)
      raise Error.new("Vertex #{v} is still used by faces") unless @vertex_uses[v] == 0
      touch("vertices", v)
      @vertex_alive[v] = false
      @mutations += 1
    end

    def vertex_use_count(v : Int32) : Int32
      @vertex_uses[v]
    end

    # Adds a face over *verts* (at least three distinct, live vertices) and
    # returns its id. *attrs* gives per-corner attributes (blank when nil).
    def add_face(verts : Indexable(Int32), attrs : Indexable(CornerAttr)? = nil, *,
                 material : Int32 = 0, smooth : Bool = false) : Int32
      check_face_input(verts, attrs)
      id = face_slots
      touch("faces", id)
      @face_first << 0
      @face_size << 0
      @face_material << material
      @face_flags << (smooth ? FACE_SMOOTH : 0_u8)
      write_run(id, verts, attrs)
      id
    end

    # Replaces the corners of face *f*.
    def set_face(f : Int32, verts : Indexable(Int32), attrs : Indexable(CornerAttr)? = nil) : Nil
      check_face!(f)
      check_face_input(verts, attrs)
      touch("faces", f)
      release_run(f)
      write_run(f, verts, attrs)
    end

    def remove_face(f : Int32) : Nil
      check_face!(f)
      touch("faces", f)
      release_run(f)
      @face_size[f] = 0
      @mutations += 1
    end

    def set_material(f : Int32, material : Int32) : Nil
      check_face!(f)
      raise Error.new("Material ids must be nonnegative", "invalid_value") if material < 0
      touch("faces", f)
      @face_material[f] = material
      @mutations += 1
    end

    def set_smooth(f : Int32, smooth : Bool) : Nil
      check_face!(f)
      touch("faces", f)
      @face_flags[f] = smooth ? (@face_flags[f] | FACE_SMOOTH) : (@face_flags[f] & ~FACE_SMOOTH)
      @mutations += 1
    end

    def set_corner_attr(f : Int32, i : Int32, attr : CornerAttr) : Nil
      check_face!(f)
      raise Error.new("Corner #{i} is outside face #{f}", "unknown_element") unless 0 <= i < @face_size[f]
      touch("faces", f)
      write_corner_attr(@face_first[f] + i, attr)
      @mutations += 1
    end

    def set_seam(e : Int32, value : Bool) : Nil
      set_edge_flag(e, EDGE_SEAM, value)
    end

    def set_hard(e : Int32, value : Bool) : Nil
      set_edge_flag(e, EDGE_HARD, value)
    end

    def set_crease(e : Int32, value : Number) : Nil
      check_edge!(e)
      value = value.to_f32
      raise Error.new("Crease must be within 0..1", "out_of_range") unless 0 <= value <= 1
      touch("edges", e)
      @edge_crease[e] = value
      @mutations += 1
    end

    # Copies seam/hard/crease from edge *src* onto edge *dst*.
    def copy_edge_flags(src : Int32, dst : Int32) : Nil
      check_edge!(src)
      check_edge!(dst)
      set_seam(dst, seam?(src)) if seam?(dst) != seam?(src)
      set_hard(dst, hard?(src)) if hard?(dst) != hard?(src)
      set_crease(dst, crease(src)) if crease(dst) != crease(src)
    end

    private def set_edge_flag(e : Int32, flag : UInt8, value : Bool) : Nil
      check_edge!(e)
      touch("edges", e)
      @edge_flags[e] = value ? (@edge_flags[e] | flag) : (@edge_flags[e] & ~flag)
      @mutations += 1
    end

    # Adds a UV set filled with zeros and returns its index.
    def add_uv_set(name : String) : Int32
      raise Error.new("UV set #{name} already exists", "invalid_value") if @uv_set_names.includes?(name)
      touch_all_faces
      @uv_set_names << name
      @c_uv << Array(Float64).new(@c_vert.size * 2, 0.0)
      @mutations += 1
      @uv_set_names.size - 1
    end

    def remove_uv_set(index : Int32) : Nil
      raise Error.new("Unknown UV set #{index}", "unknown_element") unless 0 <= index < @uv_set_names.size
      touch_all_faces
      @uv_set_names.delete_at(index)
      @c_uv.delete_at(index)
      @mutations += 1
    end

    def colors_enabled=(value : Bool) : Bool
      require_tx!
      @colors_enabled = value
      @mutations += 1
      value
    end

    private def touch_all_faces : Nil
      require_tx!
      return if face_slots == 0
      (0..(face_slots - 1) // CHUNK).each { |k| touch("faces", k * CHUNK) }
    end

    private def check_face_input(verts : Indexable(Int32), attrs : Indexable(CornerAttr)?) : Nil
      raise Error.new("A face needs at least three vertices", "invalid_value") if verts.size < 3
      verts.each { |v| check_vertex!(v) }
      if verts.to_a.uniq.size != verts.size
        raise Error.new("A face cannot repeat a vertex", "invalid_value")
      end
      if attrs
        raise Error.new("Expected one attribute set per corner", "invalid_value") unless attrs.size == verts.size
        attrs.each do |attr|
          raise Error.new("Corner UVs must match the mesh's UV sets", "invalid_value") unless attr.uv.size == @c_uv.size * 2
        end
      end
    end

    private def write_run(f : Int32, verts : Indexable(Int32), attrs : Indexable(CornerAttr)?) : Nil
      first = @c_vert.size
      n = verts.size
      n.times do |i|
        a = verts[i]
        b = verts[(i + 1) % n]
        e = edge_for(a, b)
        @c_vert << a
        @c_edge << e
        @c_face << f
        @c_uv.each { |layer| layer << 0.0 << 0.0 }
        4.times { @c_color << 1_f32 }
        write_corner_attr(first + i, attrs[i]) if attrs
        @vertex_uses[a] += 1
        @edge_uses[e] += 1
      end
      @face_first[f] = first
      @face_size[f] = n
      @mutations += 1
    end

    private def write_corner_attr(c : Int32, attr : CornerAttr) : Nil
      @c_uv.each_with_index do |layer, s|
        layer[c * 2] = attr.uv[s * 2]
        layer[c * 2 + 1] = attr.uv[s * 2 + 1]
      end
      4.times { |k| @c_color[c * 4 + k] = attr.color[k] }
    end

    private def release_run(f : Int32) : Nil
      first = @face_first[f]
      @face_size[f].times do |i|
        c = first + i
        @vertex_uses[@c_vert[c]] -= 1
        e = @c_edge[c]
        @edge_uses[e] -= 1
        @tx_dead_edges << e if @edge_uses[e] == 0
      end
      @pool_garbage += @face_size[f]
      @mutations += 1
    end

    private def edge_for(a : Int32, b : Int32) : Int32
      key = edge_key(a, b)
      if e = @edge_lookup[key]?
        return e
      end
      e = edge_slots
      touch("edges", e)
      lo, hi = a < b ? {a, b} : {b, a}
      @edge_verts << lo << hi
      @edge_flags << EDGE_ALIVE
      @edge_crease << 0_f32
      @edge_uses << 0
      @edge_lookup[key] = e
      e
    end

    private def collect_dead_edges : Nil
      @tx_dead_edges.uniq.each do |e|
        next unless edge?(e) && @edge_uses[e] == 0
        touch("edges", e)
        @edge_flags[e] = 0_u8
        @edge_crease[e] = 0_f32
        a, b = edge_vertices(e)
        @edge_lookup.delete(edge_key(a, b))
        @mutations += 1
      end
      @tx_dead_edges.clear
    end

    private def compact_pool : Nil
      live = @c_vert.size - @pool_garbage
      vert = Array(Int32).new(live)
      edge = Array(Int32).new(live)
      face = Array(Int32).new(live)
      uv = @c_uv.map { Array(Float64).new(live * 2) }
      color = Array(Float32).new(live * 4)
      face_slots.times do |f|
        size = @face_size[f]
        next if size == 0
        first = @face_first[f]
        @face_first[f] = vert.size
        size.times do |i|
          c = first + i
          vert << @c_vert[c]
          edge << @c_edge[c]
          face << f
          @c_uv.each_with_index { |layer, s| uv[s] << layer[c * 2] << layer[c * 2 + 1] }
          4.times { |k| color << @c_color[c * 4 + k] }
        end
      end
      @c_vert, @c_edge, @c_face, @c_uv, @c_color = vert, edge, face, uv, color
      @pool_garbage = 0
      @mutations += 1
    end

    # ---------------------------------------------------- serialization

    private LE = IO::ByteFormat::LittleEndian

    private def encode_meta : Bytes
      io = IO::Memory.new
      io.write_bytes(@uv_set_names.size, LE)
      @uv_set_names.each do |name|
        io.write_bytes(name.bytesize, LE)
        io << name
      end
      io.write_byte(@colors_enabled ? 1_u8 : 0_u8)
      io.to_slice
    end

    private def decode_meta(bytes : Bytes) : Nil
      io = IO::Memory.new(bytes)
      count = io.read_bytes(Int32, LE)
      names = Array(String).new(count) { io.read_string(io.read_bytes(Int32, LE)) }
      @colors_enabled = io.read_byte == 1
      return if names == @uv_set_names
      @uv_set_names = names
      @c_uv = names.map { Array(Float64).new(@c_vert.size * 2, 0.0) }
    end

    private def capture(kind : String, k : Int32) : Bytes
      io = IO::Memory.new
      start = k * CHUNK
      case kind
      when "vertices"
        stop = {start + CHUNK, vertex_slots}.min
        (start...stop).each do |v|
          io.write_byte(@vertex_alive[v] ? 1_u8 : 0_u8)
          3.times { |a| io.write_bytes(@positions[v * 3 + a], LE) }
        end
      when "edges"
        stop = {start + CHUNK, edge_slots}.min
        (start...stop).each do |e|
          io.write_byte(@edge_flags[e])
          io.write_bytes(@edge_crease[e], LE)
          io.write_bytes(@edge_verts[e * 2], LE)
          io.write_bytes(@edge_verts[e * 2 + 1], LE)
        end
      else
        stop = {start + CHUNK, face_slots}.min
        (start...stop).each { |f| write_face_record(io, f) }
      end
      io.to_slice
    end

    private def write_face_record(io : IO, f : Int32) : Nil
      size = @face_size[f]
      io.write_bytes(size, LE)
      io.write_bytes(@face_material[f], LE)
      io.write_byte(@face_flags[f])
      first = @face_first[f]
      size.times do |i|
        c = first + i
        io.write_bytes(@c_vert[c], LE)
        @c_uv.each do |layer|
          io.write_bytes(layer[c * 2], LE)
          io.write_bytes(layer[c * 2 + 1], LE)
        end
        4.times { |q| io.write_bytes(@c_color[c * 4 + q], LE) }
      end
    end

    private def restore(target : Sizes, meta : Bytes, chunks : Hash(String, Hash(Int32, Bytes))) : Nil
      decode_meta(meta)
      resize_vertices(target.vertices)
      chunks["vertices"].each do |k, bytes|
        io = IO::Memory.new(bytes)
        v = k * CHUNK
        until io.pos == bytes.size
          @vertex_alive[v] = io.read_byte == 1
          3.times { |a| @positions[v * 3 + a] = io.read_bytes(Float64, LE) }
          v += 1
        end
      end
      resize_edges(target.edges)
      chunks["edges"].each do |k, bytes|
        io = IO::Memory.new(bytes)
        e = k * CHUNK
        until io.pos == bytes.size
          @edge_flags[e] = io.read_bytes(UInt8)
          @edge_crease[e] = io.read_bytes(Float32, LE)
          @edge_verts[e * 2] = io.read_bytes(Int32, LE)
          @edge_verts[e * 2 + 1] = io.read_bytes(Int32, LE)
          e += 1
        end
      end
      @edge_lookup.clear
      edge_slots.times do |e|
        next unless (@edge_flags[e] & EDGE_ALIVE) != 0
        @edge_lookup[edge_key(@edge_verts[e * 2], @edge_verts[e * 2 + 1])] = e
      end
      resize_faces(target.faces)
      chunks["faces"].each do |k, bytes|
        io = IO::Memory.new(bytes)
        f = k * CHUNK
        until io.pos == bytes.size
          read_face_record(io, f)
          f += 1
        end
      end
      recount_uses
      @mutations += 1
    end

    private def read_face_record(io : IO, f : Int32) : Nil
      size = io.read_bytes(Int32, LE)
      @face_material[f] = io.read_bytes(Int32, LE)
      @face_flags[f] = io.read_bytes(UInt8)
      @pool_garbage += @face_size[f]
      @face_size[f] = size
      first = @c_vert.size
      @face_first[f] = first
      verts = Array(Int32).new(size) { 0 }
      size.times do |i|
        verts[i] = io.read_bytes(Int32, LE)
        @c_vert << verts[i]
        @c_face << f
        @c_uv.each { |layer| layer << io.read_bytes(Float64, LE) << io.read_bytes(Float64, LE) }
        4.times { @c_color << io.read_bytes(Float32, LE) }
      end
      size.times do |i|
        e = @edge_lookup[edge_key(verts[i], verts[(i + 1) % size])]? ||
            raise Error.new("Corrupt mesh data: face #{f} uses a missing edge", "invalid_value")
        @c_edge << e
      end
    end

    private def resize_vertices(n : Int32) : Nil
      while vertex_slots > n
        @vertex_alive.pop
        3.times { @positions.pop }
      end
      while vertex_slots < n
        @vertex_alive << false
        3.times { @positions << 0.0 }
      end
    end

    private def resize_edges(n : Int32) : Nil
      while edge_slots > n
        @edge_flags.pop
        @edge_crease.pop
        2.times { @edge_verts.pop }
      end
      while edge_slots < n
        @edge_flags << 0_u8
        @edge_crease << 0_f32
        @edge_verts << 0 << 0
      end
    end

    private def resize_faces(n : Int32) : Nil
      while face_slots > n
        @pool_garbage += @face_size.pop
        @face_first.pop
        @face_material.pop
        @face_flags.pop
      end
      while face_slots < n
        @face_size << 0
        @face_first << 0
        @face_material << 0
        @face_flags << 0_u8
      end
    end

    private def recount_uses : Nil
      @vertex_uses = Array(Int32).new(vertex_slots, 0)
      @edge_uses = Array(Int32).new(edge_slots, 0)
      each_face do |f|
        first = @face_first[f]
        @face_size[f].times do |i|
          @vertex_uses[@c_vert[first + i]] += 1
          @edge_uses[@c_edge[first + i]] += 1
        end
      end
    end

    # Canonical binary encoding of the whole mesh (every slot, live or
    # dead). Two meshes with equal bytes are in exactly the same state.
    def to_bytes : Bytes
      io = IO::Memory.new
      io << "GMSH"
      io.write_bytes(1_i32, LE)
      meta = encode_meta
      io.write_bytes(meta.size, LE)
      io.write(meta)
      s = sizes
      io.write_bytes(s.vertices, LE)
      io.write_bytes(s.edges, LE)
      io.write_bytes(s.faces, LE)
      {"vertices", "edges", "faces"}.each do |kind|
        count = kind == "vertices" ? s.vertices : (kind == "edges" ? s.edges : s.faces)
        next if count == 0
        (0..(count - 1) // CHUNK).each { |k| io.write(capture(kind, k)) }
      end
      io.to_slice
    end

    # Decodes `#to_bytes` output.
    def self.from_bytes(bytes : Bytes) : Mesh
      io = IO::Memory.new(bytes)
      raise Error.new("Not a mesh-edit cage", "invalid_value") unless bytes.size >= 8 && io.read_string(4) == "GMSH"
      version = io.read_bytes(Int32, LE)
      raise Error.new("Unsupported mesh-edit cage version #{version}", "invalid_value") unless version == 1
      mesh = new([] of String)
      mesh.load_bytes(io)
      mesh
    rescue error : IO::EOFError | IndexError | ArgumentError
      raise Error.new("Truncated mesh-edit cage", "invalid_value", error)
    end

    protected def load_bytes(io : IO::Memory) : Nil
      meta = Bytes.new(io.read_bytes(Int32, LE))
      io.read_fully(meta)
      nv = io.read_bytes(Int32, LE)
      ne = io.read_bytes(Int32, LE)
      nf = io.read_bytes(Int32, LE)
      chunks = {"vertices" => {} of Int32 => Bytes, "edges" => {} of Int32 => Bytes, "faces" => {} of Int32 => Bytes}
      # Vertex and edge records have fixed sizes; face records are parsed
      # straight from the stream after vertices and edges are restored.
      vbytes = Bytes.new(nv * 25)
      io.read_fully(vbytes)
      ebytes = Bytes.new(ne * 13)
      io.read_fully(ebytes)
      split_fixed(vbytes, 25, chunks["vertices"])
      split_fixed(ebytes, 13, chunks["edges"])
      restore(Sizes.new(nv, ne, 0), meta, chunks)
      resize_faces(nf)
      nf.times { |f| read_face_record(io, f) }
      validate_loaded!
      recount_uses
      @mutations += 1
    end

    private def split_fixed(bytes : Bytes, record : Int32, into : Hash(Int32, Bytes)) : Nil
      count = bytes.size // record
      return if count == 0
      (0..(count - 1) // CHUNK).each do |k|
        start = k * CHUNK * record
        into[k] = bytes[start, {CHUNK * record, bytes.size - start}.min]
      end
    end

    private def validate_loaded! : Nil
      each_face do |f|
        face_vertices(f).each do |v|
          raise Error.new("Corrupt mesh data: face #{f} uses dead vertex #{v}", "invalid_value") unless vertex?(v)
        end
      end
    end

    def ==(other : Mesh) : Bool
      to_bytes == other.to_bytes
    end

    # A deep copy.
    def clone : Mesh
      Mesh.from_bytes(to_bytes)
    end
  end
end
