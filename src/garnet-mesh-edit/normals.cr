module Garnet::MeshEdit
  class Mesh
    # Offsets of each face's corners in flat per-corner arrays, indexed by
    # face id (dead faces have no corners). Element `face_slots` is the
    # total corner count.
    def corner_offsets : Array(Int32)
      offsets = Array(Int32).new(face_slots + 1, 0)
      face_slots.times { |f| offsets[f + 1] = offsets[f] + @face_size[f] }
      offsets
    end

    # Split normals per corner, flat `xyz` in `#corner_offsets` order.
    #
    # Flat faces use their face normal. Around each vertex, the corners of
    # smooth faces are grouped across edges that are manifold, not hard,
    # shared by two smooth faces and (with *auto_smooth_angle*, in radians)
    # bend less than that angle; each group gets the angle-weighted average
    # of its face normals. Boundaries and hard edges therefore split normals.
    def corner_normals(auto_smooth_angle : Float64? = nil) : Array(Float64)
      offsets = corner_offsets
      result = Array(Float64).new(offsets[-1] * 3, 0.0)
      normals = Array(V3).new(face_slots) { |f| face?(f) ? face_normal(f) : V3.zero }
      cos_limit = auto_smooth_angle.try { |a| ::Math.cos(a) }
      each_face do |f|
        next if smooth?(f)
        n = normals[f]
        @face_size[f].times do |i|
          put(result, offsets[f] + i, n)
        end
      end
      topology
      vertex_slots.times do |v|
        corners = (@vc_offsets[v]...@vc_offsets[v + 1]).map { |k| @vc_list[k] }.select { |c| smooth?(@c_face[c]) }
        next if corners.empty?
        parent = Array(Int32).new(corners.size) { |i| i }
        find = uninitialized Proc(Int32, Int32)
        find = ->(i : Int32) do
          while parent[i] != i
            parent[i] = parent[parent[i]]
            i = parent[i]
          end
          i
        end
        index_of = {} of Int32 => Int32
        corners.each_with_index { |c, i| index_of[@c_face[c]] = i }
        corners.each do |c|
          f = @c_face[c]
          {@c_edge[c], @c_edge[prev_corner(c)]}.each do |e|
            next if hard?(e) || @edge_uses[e] != 2
            g = (@ec_offsets[e]...@ec_offsets[e + 1]).map { |k| @c_face[@ec_list[k]] }.find { |x| x != f }
            next unless g && (j = index_of[g]?)
            if limit = cos_limit
              next if normals[f].dot(normals[g]) < limit
            end
            a, b = find.call(index_of[f]), find.call(j)
            parent[a] = b if a != b
          end
        end
        sums = {} of Int32 => V3
        p = position(v)
        corners.each_with_index do |c, i|
          a = (position(@c_vert[prev_corner(c)]) - p).normalize
          b = (position(@c_vert[next_corner(c)]) - p).normalize
          angle = ::Math.acos(a.dot(b).clamp(-1.0, 1.0))
          root = find.call(i)
          sums[root] = (sums[root]? || V3.zero) + normals[@c_face[c]] * angle
        end
        corners.each_with_index do |c, i|
          n = sums[find.call(i)].normalize
          n = normals[@c_face[c]] if n.length_squared == 0
          f = @c_face[c]
          put(result, offsets[f] + (c - @face_first[f]), n)
        end
      end
      result
    end

    private def put(flat : Array(Float64), corner : Int32, n : V3) : Nil
      flat[corner * 3] = n.x
      flat[corner * 3 + 1] = n.y
      flat[corner * 3 + 2] = n.z
    end
  end
end
