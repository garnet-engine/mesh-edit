# A faithful Crystal port of Morten S. Mikkelsen's reference MikkTSpace
# implementation (`mikktspace.c`, 2011, zlib license). It is altered only to
# fit Crystal: the C callback interface is replaced by flat per-corner input
# arrays, and allocation-failure fallbacks are dropped. Arithmetic is done in
# `Float32` in the same order as the reference, including its vertex weld,
# its seeded quicksorts and its degenerate-triangle handling, so tangents
# match those of bakers and exporters that use the reference code.
#
# Original notice:
#
#   Copyright (C) 2011 by Morten S. Mikkelsen
#
#   This software is provided 'as-is', without any express or implied
#   warranty.  In no event will the authors be held liable for any damages
#   arising from the use of this software.
#
#   Permission is granted to anyone to use this software for any purpose,
#   including commercial applications, and to alter it and redistribute it
#   freely, subject to the following restrictions:
#
#   1. The origin of this software must not be misrepresented; you must not
#      claim that you wrote the original software. If you use this software
#      in a product, an acknowledgment in the product documentation would be
#      appreciated but is not required.
#   2. Altered source versions must be plainly marked as such, and must not be
#      misrepresented as being the original software.
#   3. This notice may not be removed or altered from any source distribution.
module Garnet::MeshEdit::MikkTSpace
  private MARK_DEGENERATE    =            1
  private QUAD_ONE_DEGEN_TRI =            2
  private GROUP_WITH_ANY     =            4
  private ORIENT_PRESERVING  =            8
  private RND_SORT_SEED      = 39871946_u32
  private CELLS              =         2048

  private record SVec3, x : Float32, y : Float32, z : Float32 do
    def +(other : SVec3) : SVec3
      SVec3.new(x + other.x, y + other.y, z + other.z)
    end

    def -(other : SVec3) : SVec3
      SVec3.new(x - other.x, y - other.y, z - other.z)
    end

    def scale(s : Float32) : SVec3
      SVec3.new(s * x, s * y, s * z)
    end

    def dot(other : SVec3) : Float32
      x * other.x + y * other.y + z * other.z
    end

    def length_squared : Float32
      x * x + y * y + z * z
    end

    def length : Float32
      ::Math.sqrt(length_squared)
    end

    def normalize : SVec3
      scale(1_f32 / length)
    end

    def not_zero? : Bool
      MikkTSpace.not_zero?(x) || MikkTSpace.not_zero?(y) || MikkTSpace.not_zero?(z)
    end
  end

  # :nodoc:
  def self.not_zero?(value : Float32) : Bool
    value.abs > Float32::MIN_POSITIVE
  end

  private ZERO = SVec3.new(0_f32, 0_f32, 0_f32)

  private struct TSpace
    property os : SVec3 = SVec3.new(1_f32, 0_f32, 0_f32)
    property mag_s : Float32 = 1_f32
    property ot : SVec3 = SVec3.new(0_f32, 1_f32, 0_f32)
    property mag_t : Float32 = 1_f32
    property counter : Int32 = 0
    property? orient : Bool = false

    def initialize
    end

    def initialize(@os, @mag_s, @ot, @mag_t)
    end
  end

  # One generated tangent per input corner: `xyz` and the bitangent sign
  # `w` (+1 or -1), as glTF's `TANGENT` attribute stores it. Faces that are
  # neither triangles nor quads get zero tangents.
  struct Result
    getter tangents : Array(Float32)

    def initialize(@tangents)
    end

    def tangent(corner : Int32) : Tuple(Float32, Float32, Float32, Float32)
      o = corner * 4
      {@tangents[o], @tangents[o + 1], @tangents[o + 2], @tangents[o + 3]}
    end
  end

  # Generates tangents for faces of 3 or 4 corners.
  #
  # *face_sizes* lists each face's corner count. *positions* and *normals*
  # hold three floats and *texcoords* two floats per corner, in face order.
  # *angular_threshold* (degrees) is the reference's `fAngularThreshold`;
  # 180 is `genTangSpaceDefault`.
  def self.generate(face_sizes : Indexable(Int32), positions : Indexable(Float32), normals : Indexable(Float32),
                    texcoords : Indexable(Float32), angular_threshold : Float32 = 180_f32) : Result
    corners = face_sizes.sum
    unless face_sizes.all? { |s| s >= 0 } && positions.size == corners * 3 && normals.size == corners * 3 && texcoords.size == corners * 2
      raise ArgumentError.new("MikkTSpace input needs 3 position, 3 normal and 2 texcoord floats per corner")
    end
    Generator.new(face_sizes.to_a, positions, normals, texcoords).run(angular_threshold)
  end

  private class Generator
    @offsets : Array(Int32)
    @total_corners : Int32
    @tri_list = [] of Int32
    @tri_face = [] of Int32
    @tri_neighbors = [] of Int32
    @tri_groups = [] of Int32
    @tri_os = [] of SVec3
    @tri_ot = [] of SVec3
    @tri_mag_s = [] of Float32
    @tri_mag_t = [] of Float32
    @tri_flag = [] of Int32
    @tri_offs = [] of Int32
    @tri_vert_num = [] of UInt8
    @group_rep = [] of Int32
    @group_orient = [] of Bool
    @group_faces = [] of Array(Int32)

    def initialize(@sizes : Array(Int32), @positions : Indexable(Float32), @normals : Indexable(Float32),
                   @texcoords : Indexable(Float32))
      @offsets = Array(Int32).new(@sizes.size, 0)
      total = 0
      @sizes.each_with_index do |size, face|
        @offsets[face] = total
        total += size
      end
      @total_corners = total
    end

    private def make_index(face : Int32, vert : Int32) : Int32
      (face << 2) | (vert & 3)
    end

    private def corner(index : Int32) : Int32
      @offsets[index >> 2] + (index & 3)
    end

    private def position(index : Int32) : SVec3
      c = corner(index) * 3
      SVec3.new(@positions[c].to_f32, @positions[c + 1].to_f32, @positions[c + 2].to_f32)
    end

    private def normal(index : Int32) : SVec3
      c = corner(index) * 3
      SVec3.new(@normals[c].to_f32, @normals[c + 1].to_f32, @normals[c + 2].to_f32)
    end

    private def texcoord(index : Int32) : SVec3
      c = corner(index) * 2
      SVec3.new(@texcoords[c].to_f32, @texcoords[c + 1].to_f32, 1_f32)
    end

    def run(angular_threshold : Float32) : Result
      output = Array(Float32).new(@total_corners * 4, 0_f32)
      thres_cos = ::Math.cos(((angular_threshold * ::Math::PI.to_f32) / 180_f32).to_f64).to_f32
      tris_in = @sizes.sum { |v| v == 3 ? 1 : (v == 4 ? 2 : 0) }
      return Result.new(output) if tris_in <= 0

      @tri_list = Array(Int32).new(tris_in * 3, 0)
      @tri_face = Array(Int32).new(tris_in, 0)
      @tri_offs = Array(Int32).new(tris_in, 0)
      @tri_vert_num = Array(UInt8).new(tris_in * 4, 0_u8)
      @tri_flag = Array(Int32).new(tris_in, 0)
      @tri_neighbors = Array(Int32).new(tris_in * 3, -1)
      @tri_groups = Array(Int32).new(tris_in * 3, -1)
      @tri_os = Array(SVec3).new(tris_in, ZERO)
      @tri_ot = Array(SVec3).new(tris_in, ZERO)
      @tri_mag_s = Array(Float32).new(tris_in, 0_f32)
      @tri_mag_t = Array(Float32).new(tris_in, 0_f32)

      nr_tspaces = generate_initial_vertices_index_list(tris_in)
      generate_shared_vertices_index_list(tris_in)

      tot_tris = tris_in
      degen = 0
      tot_tris.times do |t|
        p0 = position(@tri_list[t * 3])
        p1 = position(@tri_list[t * 3 + 1])
        p2 = position(@tri_list[t * 3 + 2])
        if p0 == p1 || p0 == p2 || p1 == p2
          @tri_flag[t] |= MARK_DEGENERATE
          degen += 1
        end
      end
      tris_in = tot_tris - degen

      degen_prologue(tris_in, tot_tris)
      init_tri_info(tris_in)
      build_4_rule_groups(tris_in)

      tspaces = Array(TSpace).new(nr_tspaces) { TSpace.new }
      generate_tspaces(tspaces, thres_cos)
      degen_epilogue(tspaces, tris_in, tot_tris)

      index = 0
      @sizes.each_with_index do |verts, face|
        next unless verts == 3 || verts == 4
        verts.times do |i|
          ts = tspaces[index]
          o = (@offsets[face] + i) * 4
          output[o] = ts.os.x
          output[o + 1] = ts.os.y
          output[o + 2] = ts.os.z
          output[o + 3] = ts.orient? ? 1_f32 : -1_f32
          index += 1
        end
      end
      Result.new(output)
    end

    private def generate_initial_vertices_index_list(tris_in : Int32) : Int32
      tspaces_offs = 0
      dst = 0
      @sizes.each_with_index do |verts, f|
        next unless verts == 3 || verts == 4
        @tri_face[dst] = f
        @tri_offs[dst] = tspaces_offs
        if verts == 3
          set_vert_num(dst, 0, 1, 2)
          @tri_list[dst * 3] = make_index(f, 0)
          @tri_list[dst * 3 + 1] = make_index(f, 1)
          @tri_list[dst * 3 + 2] = make_index(f, 2)
          dst += 1
        else
          @tri_face[dst + 1] = f
          @tri_offs[dst + 1] = tspaces_offs
          i0, i1, i2, i3 = make_index(f, 0), make_index(f, 1), make_index(f, 2), make_index(f, 3)
          t0, t1, t2, t3 = texcoord(i0), texcoord(i1), texcoord(i2), texcoord(i3)
          dist_02 = (t2 - t0).length_squared
          dist_13 = (t3 - t1).length_squared
          diag_02 = if dist_02 < dist_13
                      true
                    elsif dist_13 < dist_02
                      false
                    else
                      p0, p1, p2, p3 = position(i0), position(i1), position(i2), position(i3)
                      !((p3 - p1).length_squared < (p2 - p0).length_squared)
                    end
          if diag_02
            set_vert_num(dst, 0, 1, 2)
            set_tri(dst, i0, i1, i2)
            dst += 1
            set_vert_num(dst, 0, 2, 3)
            set_tri(dst, i0, i2, i3)
            dst += 1
          else
            set_vert_num(dst, 0, 1, 3)
            set_tri(dst, i0, i1, i3)
            dst += 1
            set_vert_num(dst, 1, 2, 3)
            set_tri(dst, i1, i2, i3)
            dst += 1
          end
        end
        tspaces_offs += verts
      end
      tris_in.times { |t| @tri_flag[t] = 0 }
      tspaces_offs
    end

    private def set_vert_num(t : Int32, a : Int32, b : Int32, c : Int32) : Nil
      @tri_vert_num[t * 4] = a.to_u8
      @tri_vert_num[t * 4 + 1] = b.to_u8
      @tri_vert_num[t * 4 + 2] = c.to_u8
    end

    private def set_tri(t : Int32, a : Int32, b : Int32, c : Int32) : Nil
      @tri_list[t * 3] = a
      @tri_list[t * 3 + 1] = b
      @tri_list[t * 3 + 2] = c
    end

    private def find_grid_cell(min : Float32, max : Float32, value : Float32) : Int32
      index = CELLS.to_f32 * ((value - min) / (max - min))
      return 0 if index.nan? || index < 0
      return CELLS - 1 if index >= CELLS
      i = index.to_i
      i < CELLS ? (i >= 0 ? i : 0) : CELLS - 1
    end

    private def channel_value(p : SVec3, channel : Int32) : Float32
      channel == 0 ? p.x : (channel == 1 ? p.y : p.z)
    end

    private def generate_shared_vertices_index_list(tris_in : Int32) : Nil
      vmin = position(0)
      vmax = vmin
      minx, miny, minz = vmin.x, vmin.y, vmin.z
      maxx, maxy, maxz = vmax.x, vmax.y, vmax.z
      (1...(tris_in * 3)).each do |i|
        p = position(@tri_list[i])
        if minx > p.x
          minx = p.x
        elsif maxx < p.x
          maxx = p.x
        end
        if miny > p.y
          miny = p.y
        elsif maxy < p.y
          maxy = p.y
        end
        if minz > p.z
          minz = p.z
        elsif maxz < p.z
          maxz = p.z
        end
      end
      dx, dy, dz = maxx - minx, maxy - miny, maxz - minz
      channel = 0
      fmin, fmax = minx, maxx
      if dy > dx && dy > dz
        channel = 1
        fmin, fmax = miny, maxy
      elsif dz > dx
        channel = 2
        fmin, fmax = minz, maxz
      end

      count = tris_in * 3
      hash_table = Array(Int32).new(count, 0)
      hash_count = Array(Int32).new(CELLS, 0)
      hash_offsets = Array(Int32).new(CELLS, 0)
      hash_count2 = Array(Int32).new(CELLS, 0)
      count.times do |i|
        cell = find_grid_cell(fmin, fmax, channel_value(position(@tri_list[i]), channel))
        hash_count[cell] += 1
      end
      (1...CELLS).each { |k| hash_offsets[k] = hash_offsets[k - 1] + hash_count[k - 1] }
      count.times do |i|
        cell = find_grid_cell(fmin, fmax, channel_value(position(@tri_list[i]), channel))
        hash_table[hash_offsets[cell] + hash_count2[cell]] = i
        hash_count2[cell] += 1
      end
      max_count = hash_count.max
      tmp_vert = Array(Tuple(SVec3, Int32)).new(max_count, {ZERO, 0})
      CELLS.times do |k|
        entries = hash_count[k]
        next if entries < 2
        base = hash_offsets[k]
        entries.times do |e|
          i = hash_table[base + e]
          tmp_vert[e] = {position(@tri_list[i]), i}
        end
        merge_verts_fast(tmp_vert, 0, entries - 1)
      end
    end

    private def component(v : SVec3, c : Int32) : Float32
      c == 0 ? v.x : (c == 1 ? v.y : v.z)
    end

    private def merge_verts_fast(tmp : Array(Tuple(SVec3, Int32)), l_in : Int32, r_in : Int32) : Nil
      vmin = StaticArray(Float32, 3).new { |c| component(tmp[l_in][0], c) }
      vmax = vmin
      ((l_in + 1)..r_in).each do |l|
        3.times do |c|
          value = component(tmp[l][0], c)
          vmin[c] = value if vmin[c] > value
          vmax[c] = value if vmax[c] < value
        end
      end
      dx, dy, dz = vmax[0] - vmin[0], vmax[1] - vmin[1], vmax[2] - vmin[2]
      channel = 0
      if dy > dx && dy > dz
        channel = 1
      elsif dz > dx
        channel = 2
      end
      sep = 0.5_f32 * (vmax[channel] + vmin[channel])
      return unless sep.finite?

      if sep >= vmax[channel] || sep <= vmin[channel]
        (l_in..r_in).each do |l|
          i = tmp[l][1]
          index = @tri_list[i]
          p, n, t = position(index), normal(index), texcoord(index)
          found = false
          l2 = l_in
          i2rec = -1
          while l2 < l && !found
            i2 = tmp[l2][1]
            index2 = @tri_list[i2]
            i2rec = i2
            if p == position(index2) && n == normal(index2) && t == texcoord(index2)
              found = true
            else
              l2 += 1
            end
          end
          @tri_list[i] = @tri_list[i2rec] if found
        end
      else
        il, ir = l_in, r_in
        while il < ir
          ready_left = ready_right = false
          while !ready_left && il < ir
            ready_left = !(component(tmp[il][0], channel) < sep)
            il += 1 unless ready_left
          end
          while !ready_right && il < ir
            ready_right = component(tmp[ir][0], channel) < sep
            ir -= 1 unless ready_right
          end
          if ready_left && ready_right
            tmp[il], tmp[ir] = tmp[ir], tmp[il]
            il += 1
            ir -= 1
          end
        end
        if il == ir
          if component(tmp[ir][0], channel) < sep
            il += 1
          else
            ir -= 1
          end
        end
        merge_verts_fast(tmp, l_in, ir) if l_in < ir
        merge_verts_fast(tmp, il, r_in) if il < r_in
      end
    end

    private def calc_tex_area(t : Int32) : Float32
      t1 = texcoord(@tri_list[t * 3])
      t2 = texcoord(@tri_list[t * 3 + 1])
      t3 = texcoord(@tri_list[t * 3 + 2])
      t21x, t21y = t2.x - t1.x, t2.y - t1.y
      t31x, t31y = t3.x - t1.x, t3.y - t1.y
      area = t21x * t31y - t21y * t31x
      area < 0 ? -area : area
    end

    private def init_tri_info(tris_in : Int32) : Nil
      tris_in.times do |f|
        3.times do |i|
          @tri_neighbors[f * 3 + i] = -1
          @tri_groups[f * 3 + i] = -1
        end
        @tri_os[f] = ZERO
        @tri_ot[f] = ZERO
        @tri_mag_s[f] = 0_f32
        @tri_mag_t[f] = 0_f32
        @tri_flag[f] |= GROUP_WITH_ANY
      end

      tris_in.times do |f|
        v1 = position(@tri_list[f * 3])
        v2 = position(@tri_list[f * 3 + 1])
        v3 = position(@tri_list[f * 3 + 2])
        t1 = texcoord(@tri_list[f * 3])
        t2 = texcoord(@tri_list[f * 3 + 1])
        t3 = texcoord(@tri_list[f * 3 + 2])
        t21x, t21y = t2.x - t1.x, t2.y - t1.y
        t31x, t31y = t3.x - t1.x, t3.y - t1.y
        d1 = v2 - v1
        d2 = v3 - v1
        signed_area = t21x * t31y - t21y * t31x
        vos = d1.scale(t31y) - d2.scale(t21y)
        vot = d1.scale(-t31x) + d2.scale(t21x)
        @tri_flag[f] |= (signed_area > 0 ? ORIENT_PRESERVING : 0)
        if MikkTSpace.not_zero?(signed_area)
          abs_area = signed_area.abs
          len_os = vos.length
          len_ot = vot.length
          s = (@tri_flag[f] & ORIENT_PRESERVING) == 0 ? -1_f32 : 1_f32
          @tri_os[f] = vos.scale(s / len_os) if MikkTSpace.not_zero?(len_os)
          @tri_ot[f] = vot.scale(s / len_ot) if MikkTSpace.not_zero?(len_ot)
          @tri_mag_s[f] = (len_os / abs_area).to_f32
          @tri_mag_t[f] = (len_ot / abs_area).to_f32
          if MikkTSpace.not_zero?(@tri_mag_s[f]) && MikkTSpace.not_zero?(@tri_mag_t[f])
            @tri_flag[f] &= ~GROUP_WITH_ANY
          end
        end
      end

      t = 0
      while t < tris_in - 1
        if @tri_face[t] == @tri_face[t + 1]
          deg_a = (@tri_flag[t] & MARK_DEGENERATE) != 0
          deg_b = (@tri_flag[t + 1] & MARK_DEGENERATE) != 0
          unless deg_a || deg_b
            orient_a = (@tri_flag[t] & ORIENT_PRESERVING) != 0
            orient_b = (@tri_flag[t + 1] & ORIENT_PRESERVING) != 0
            if orient_a != orient_b
              choose_first = false
              if (@tri_flag[t + 1] & GROUP_WITH_ANY) != 0
                choose_first = true
              elsif calc_tex_area(t) >= calc_tex_area(t + 1)
                choose_first = true
              end
              t0 = choose_first ? t : t + 1
              t1 = choose_first ? t + 1 : t
              @tri_flag[t1] &= ~ORIENT_PRESERVING
              @tri_flag[t1] |= (@tri_flag[t0] & ORIENT_PRESERVING)
            end
          end
          t += 2
        else
          t += 1
        end
      end

      build_neighbors_fast(tris_in)
    end

    # Edge record for neighbour matching: {i0, i1, f}.
    private def build_neighbors_fast(tris_in : Int32) : Nil
      entries = tris_in * 3
      edges = Array(StaticArray(Int32, 3)).new(entries) { StaticArray(Int32, 3).new(0) }
      tris_in.times do |f|
        3.times do |i|
          i0 = @tri_list[f * 3 + i]
          i1 = @tri_list[f * 3 + (i < 2 ? i + 1 : 0)]
          edges[f * 3 + i] = StaticArray[i0 < i1 ? i0 : i1, !(i0 < i1) ? i0 : i1, f]
        end
      end
      quick_sort_edges(edges, 0, entries - 1, 0, RND_SORT_SEED)
      start = 0
      (1...entries).each do |i|
        if edges[start][0] != edges[i][0]
          quick_sort_edges(edges, start, i - 1, 1, RND_SORT_SEED)
          start = i
        end
      end
      start = 0
      (1...entries).each do |i|
        if edges[start][0] != edges[i][0] || edges[start][1] != edges[i][1]
          quick_sort_edges(edges, start, i - 1, 2, RND_SORT_SEED)
          start = i
        end
      end

      entries.times do |i|
        i0, i1, f = edges[i][0], edges[i][1], edges[i][2]
        i0_a, i1_a, edgenum_a = get_edge(f, i0, i1)
        next unless @tri_neighbors[f * 3 + edgenum_a] == -1
        j = i + 1
        found = false
        edgenum_b = 0
        while j < entries && i0 == edges[j][0] && i1 == edges[j][1] && !found
          t = edges[j][2]
          i1_b, i0_b, edgenum_b = get_edge(t, edges[j][0], edges[j][1])
          unassigned_b = @tri_neighbors[t * 3 + edgenum_b] == -1
          if i0_a == i0_b && i1_a == i1_b && unassigned_b
            found = true
          else
            j += 1
          end
        end
        if found
          t = edges[j][2]
          @tri_neighbors[f * 3 + edgenum_a] = t
          @tri_neighbors[t * 3 + edgenum_b] = f
        end
      end
    end

    private def get_edge(t : Int32, i0_in : Int32, i1_in : Int32) : Tuple(Int32, Int32, Int32)
      a, b, c = @tri_list[t * 3], @tri_list[t * 3 + 1], @tri_list[t * 3 + 2]
      if a == i0_in || a == i1_in
        if b == i0_in || b == i1_in
          {a, b, 0}
        else
          {c, a, 2}
        end
      else
        {b, c, 1}
      end
    end

    private def next_seed(seed : UInt32) : UInt32
      t = seed & 31
      t = t == 0 ? (seed | seed) : ((seed << t) | (seed >> (32 - t)))
      seed &+ t &+ 3
    end

    private def quick_sort_edges(buffer : Array(StaticArray(Int32, 3)), left : Int32, right : Int32, channel : Int32, seed : UInt32) : Nil
      elems = right - left + 1
      return if elems < 2
      if elems == 2
        if buffer[left][channel] > buffer[right][channel]
          buffer[left], buffer[right] = buffer[right], buffer[left]
        end
        return
      end
      seed = next_seed(seed)
      il, ir = left, right
      n = (ir - il) + 1
      index = (seed % n.to_u32).to_i
      mid = buffer[index + il][channel]
      loop do
        while buffer[il][channel] < mid
          il += 1
        end
        while buffer[ir][channel] > mid
          ir -= 1
        end
        if il <= ir
          buffer[il], buffer[ir] = buffer[ir], buffer[il]
          il += 1
          ir -= 1
        end
        break unless il <= ir
      end
      quick_sort_edges(buffer, left, ir, channel, seed) if left < ir
      quick_sort_edges(buffer, il, right, channel, seed) if il < right
    end

    private def quick_sort(buffer : Array(Int32), left : Int32, right : Int32, seed : UInt32) : Nil
      seed = next_seed(seed)
      il, ir = left, right
      n = (ir - il) + 1
      index = (seed % n.to_u32).to_i
      mid = buffer[index + il]
      loop do
        while buffer[il] < mid
          il += 1
        end
        while buffer[ir] > mid
          ir -= 1
        end
        if il <= ir
          buffer[il], buffer[ir] = buffer[ir], buffer[il]
          il += 1
          ir -= 1
        end
        break unless il <= ir
      end
      quick_sort(buffer, left, ir, seed) if left < ir
      quick_sort(buffer, il, right, seed) if il < right
    end

    private def build_4_rule_groups(tris_in : Int32) : Nil
      tris_in.times do |f|
        3.times do |i|
          next unless (@tri_flag[f] & GROUP_WITH_ANY) == 0 && @tri_groups[f * 3 + i] == -1
          vert_index = @tri_list[f * 3 + i]
          group = @group_rep.size
          @group_rep << vert_index
          @group_orient << ((@tri_flag[f] & ORIENT_PRESERVING) != 0)
          @group_faces << [] of Int32
          @tri_groups[f * 3 + i] = group
          @group_faces[group] << f
          left = @tri_neighbors[f * 3 + i]
          right = @tri_neighbors[f * 3 + (i > 0 ? i - 1 : 2)]
          assign_recur(left, group) if left >= 0
          assign_recur(right, group) if right >= 0
        end
      end
    end

    private def assign_recur(tri : Int32, group : Int32) : Bool
      rep = @group_rep[group]
      i = if @tri_list[tri * 3] == rep
            0
          elsif @tri_list[tri * 3 + 1] == rep
            1
          elsif @tri_list[tri * 3 + 2] == rep
            2
          else
            -1
          end
      raise "MikkTSpace group lost its representative vertex" if i < 0
      assigned = @tri_groups[tri * 3 + i]
      return true if assigned == group
      return false if assigned != -1
      if (@tri_flag[tri] & GROUP_WITH_ANY) != 0
        if @tri_groups[tri * 3] == -1 && @tri_groups[tri * 3 + 1] == -1 && @tri_groups[tri * 3 + 2] == -1
          @tri_flag[tri] &= ~ORIENT_PRESERVING
          @tri_flag[tri] |= (@group_orient[group] ? ORIENT_PRESERVING : 0)
        end
      end
      return false if ((@tri_flag[tri] & ORIENT_PRESERVING) != 0) != @group_orient[group]
      @group_faces[group] << tri
      @tri_groups[tri * 3 + i] = group
      left = @tri_neighbors[tri * 3 + i]
      right = @tri_neighbors[tri * 3 + (i > 0 ? i - 1 : 2)]
      assign_recur(left, group) if left >= 0
      assign_recur(right, group) if right >= 0
      true
    end

    private def project(n : SVec3, v : SVec3) : SVec3
      r = v - n.scale(n.dot(v))
      r.not_zero? ? r.normalize : r
    end

    private def generate_tspaces(tspaces : Array(TSpace), thres_cos : Float32) : Nil
      @group_rep.size.times do |g|
        faces = @group_faces[g]
        unique_members = [] of Array(Int32)
        unique_spaces = [] of TSpace
        faces.each do |f|
          index = if @tri_groups[f * 3] == g
                    0
                  elsif @tri_groups[f * 3 + 1] == g
                    1
                  else
                    2
                  end
          vert_index = @tri_list[f * 3 + index]
          n = normal(vert_index)
          vos = project(n, @tri_os[f])
          vot = project(n, @tri_ot[f])
          of1 = @tri_face[f]
          members = [] of Int32
          faces.each do |t|
            of2 = @tri_face[t]
            vos2 = project(n, @tri_os[t])
            vot2 = project(n, @tri_ot[t])
            any = ((@tri_flag[f] | @tri_flag[t]) & GROUP_WITH_ANY) != 0
            same = of1 == of2
            cos_s = vos.dot(vos2)
            cos_t = vot.dot(vot2)
            members << t if any || same || (cos_s > thres_cos && cos_t > thres_cos)
          end
          quick_sort(members, 0, members.size - 1, RND_SORT_SEED) if members.size > 1
          l = unique_members.index(members)
          unless l
            l = unique_members.size
            unique_members << members
            unique_spaces << eval_tspace(members, @group_rep[g])
          end
          offs = @tri_offs[f]
          vert = @tri_vert_num[f * 4 + index].to_i
          ts_out = tspaces[offs + vert]
          if ts_out.counter == 1
            ts_out = avg_tspace(ts_out, unique_spaces[l])
            ts_out.counter = 2
          else
            ts_out = unique_spaces[l]
            ts_out.counter = 1
          end
          ts_out.orient = @group_orient[g]
          tspaces[offs + vert] = ts_out
        end
      end
    end

    private def avg_tspace(a : TSpace, b : TSpace) : TSpace
      if a.mag_s == b.mag_s && a.mag_t == b.mag_t && a.os == b.os && a.ot == b.ot
        TSpace.new(a.os, a.mag_s, a.ot, a.mag_t)
      else
        os = a.os + b.os
        ot = a.ot + b.ot
        os = os.normalize if os.not_zero?
        ot = ot.normalize if ot.not_zero?
        TSpace.new(os, 0.5_f32 * (a.mag_s + b.mag_s), ot, 0.5_f32 * (a.mag_t + b.mag_t))
      end
    end

    private def eval_tspace(faces : Array(Int32), rep : Int32) : TSpace
      os = ZERO
      ot = ZERO
      mag_s = 0_f32
      mag_t = 0_f32
      angle_sum = 0_f32
      faces.each do |f|
        next unless (@tri_flag[f] & GROUP_WITH_ANY) == 0
        i = if @tri_list[3 * f] == rep
              0
            elsif @tri_list[3 * f + 1] == rep
              1
            else
              2
            end
        n = normal(@tri_list[3 * f + i])
        vos = project(n, @tri_os[f])
        vot = project(n, @tri_ot[f])
        i2 = @tri_list[3 * f + (i < 2 ? i + 1 : 0)]
        i1 = @tri_list[3 * f + i]
        i0 = @tri_list[3 * f + (i > 0 ? i - 1 : 2)]
        p0, p1, p2 = position(i0), position(i1), position(i2)
        v1 = project(n, p0 - p1)
        v2 = project(n, p2 - p1)
        cos = v1.dot(v2)
        cos = cos > 1 ? 1_f32 : (cos < -1 ? -1_f32 : cos)
        angle = ::Math.acos(cos.to_f64).to_f32
        os = os + vos.scale(angle)
        ot = ot + vot.scale(angle)
        mag_s += angle * @tri_mag_s[f]
        mag_t += angle * @tri_mag_t[f]
        angle_sum += angle
      end
      os = os.normalize if os.not_zero?
      ot = ot.normalize if ot.not_zero?
      if angle_sum > 0
        mag_s /= angle_sum
        mag_t /= angle_sum
      end
      TSpace.new(os, mag_s, ot, mag_t)
    end

    private def swap_tris(t0 : Int32, t1 : Int32) : Nil
      3.times do |i|
        @tri_list[t0 * 3 + i], @tri_list[t1 * 3 + i] = @tri_list[t1 * 3 + i], @tri_list[t0 * 3 + i]
      end
      @tri_face[t0], @tri_face[t1] = @tri_face[t1], @tri_face[t0]
      @tri_offs[t0], @tri_offs[t1] = @tri_offs[t1], @tri_offs[t0]
      @tri_flag[t0], @tri_flag[t1] = @tri_flag[t1], @tri_flag[t0]
      4.times do |i|
        @tri_vert_num[t0 * 4 + i], @tri_vert_num[t1 * 4 + i] = @tri_vert_num[t1 * 4 + i], @tri_vert_num[t0 * 4 + i]
      end
    end

    private def degen_prologue(tris_in : Int32, tot_tris : Int32) : Nil
      t = 0
      while t < tot_tris - 1
        if @tri_face[t] == @tri_face[t + 1]
          deg_a = (@tri_flag[t] & MARK_DEGENERATE) != 0
          deg_b = (@tri_flag[t + 1] & MARK_DEGENERATE) != 0
          if deg_a ^ deg_b
            @tri_flag[t] |= QUAD_ONE_DEGEN_TRI
            @tri_flag[t + 1] |= QUAD_ONE_DEGEN_TRI
          end
          t += 2
        else
          t += 1
        end
      end

      next_good = 1
      t = 0
      still_finding = true
      while t < tris_in && still_finding
        if (@tri_flag[t] & MARK_DEGENERATE) == 0
          next_good = t + 2 if next_good < t + 2
        else
          just_degenerate = true
          while just_degenerate && next_good < tot_tris
            if (@tri_flag[next_good] & MARK_DEGENERATE) == 0
              just_degenerate = false
            else
              next_good += 1
            end
          end
          t0 = t
          t1 = next_good
          next_good += 1
          if just_degenerate
            still_finding = false
          else
            swap_tris(t0, t1)
          end
        end
        t += 1 if still_finding
      end
    end

    private def degen_epilogue(tspaces : Array(TSpace), tris_in : Int32, tot_tris : Int32) : Nil
      (tris_in...tot_tris).each do |t|
        next if (@tri_flag[t] & QUAD_ONE_DEGEN_TRI) != 0
        3.times do |i|
          index1 = @tri_list[t * 3 + i]
          j = (0...(3 * tris_in)).find { |k| @tri_list[k] == index1 }
          next unless j
          tri = j // 3
          vert = j % 3
          src = @tri_offs[tri] + @tri_vert_num[tri * 4 + vert]
          dst = @tri_offs[t] + @tri_vert_num[t * 4 + i]
          tspaces[dst] = tspaces[src]
        end
      end

      tris_in.times do |t|
        next unless (@tri_flag[t] & QUAD_ONE_DEGEN_TRI) != 0
        pv = {@tri_vert_num[t * 4].to_i, @tri_vert_num[t * 4 + 1].to_i, @tri_vert_num[t * 4 + 2].to_i}
        flag = (1 << pv[0]) | (1 << pv[1]) | (1 << pv[2])
        missing = 0
        if (flag & 2) == 0
          missing = 1
        elsif (flag & 4) == 0
          missing = 2
        elsif (flag & 8) == 0
          missing = 3
        end
        org = @tri_face[t]
        dst_p = position(make_index(org, missing))
        pv.each do |vert|
          if position(make_index(org, vert)) == dst_p
            offs = @tri_offs[t]
            tspaces[offs + missing] = tspaces[offs + vert]
            break
          end
        end
      end
    end
  end
end
