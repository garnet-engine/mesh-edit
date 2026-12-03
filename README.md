# Garnet Mesh Edit

`garnet-mesh-edit` is the headless polygon modelling core for Garnet's
modelling, props, surface-paint, rigging and blockout editor modes. It has
no UI and no renderer. It provides:

- **`MeshEdit::Mesh`:** an editable n-gon mesh with integer vertex, edge
  and face ids. Corners are half-edges stored as struct-of-arrays. Each
  corner carries any number of UV sets and an optional RGBA colour. Edges
  carry seam, hard and crease flags; faces carry a material id and a
  smooth flag.
- **Typed operations:** about 35 JSON-serializable operations, from
  primitives and transforms through extrude, inset, bevel, loop cut,
  knife, bridge, merge, dissolve, fill, mirror, Catmull-Clark subdivision
  and triangulation to UV projection, LSCM unwrapping, packing and texel
  density. Every one is invertible and deterministic.
- **`MeshEdit::Document`:** the model behind a mesh
  `SceneData::AssetDocument`. It applies batches of operations
  atomically, returns their inverse operations, and provides undo, redo,
  revisions and a replayable log.
- **`MeshEdit::Selection`:** vertex, edge and face selections with
  grow, shrink, linked, invert, edge loops, edge rings, face loops and
  pick by normal.
- **`MeshEdit::MikkTSpace`:** a faithful port of the reference
  `mikktspace.c`. The specs check it against the C implementation's
  output.
- **Conversion:** `RenderMesh` gives triangulated, welded vertex streams
  (split normals, tangents, every UV set, colours) and converts to
  `Graphics::Mesh3D` and `Model::Asset`. `Mesh.from_model`,
  `Mesh.from_mesh3d` and `Mesh.from_triangles` convert the other way.
- **GLB:** `GLB.write` exports a standard glTF 2.0 binary as a side file
  and embeds the editable cage. `GLB.read` restores the cage exactly, or
  imports any GLB's triangles as a welded mesh.

Everything is deterministic and runs without a window or GPU. There is no
global state: all state lives on a `Mesh` or `Document` instance, so
several headless worlds can edit meshes in one process.

## Installation

```yaml
dependencies:
  garnet-mesh-edit:
    github: garnet-engine/mesh-edit
    branch: main
```

## Usage

```crystal
require "garnet-mesh-edit"
include Garnet::MeshEdit

doc = Document.new
inverse = doc.apply_json(JSON.parse(<<-JSON).as_a)
  [{"op": "add_primitive", "type": "box", "size": [2, 1, 1]},
   {"op": "select", "mode": "face", "query": {"normal": [0, 1, 0]}},
   {"op": "extrude", "faces": "@selection", "distance": 0.5},
   {"op": "inset", "faces": "@selection", "thickness": 0.1},
   {"op": "bevel", "edges": [0, 1], "width": 0.05, "segments": 3},
   {"op": "unwrap"}]
  JSON

doc.mesh.face_count  # => 20
doc.validate         # => [] (raises on structural corruption)
doc.undo             # back to the empty mesh
doc.redo

GLB.write(doc.mesh, "crate.glb", name: "crate", material_names: {0 => "Wood"})
same = GLB.read("crate.glb") # the exact editable cage
same == doc.mesh             # => true

render = RenderMesh.build(doc.mesh, auto_smooth_angle: ::Math::PI / 6)
asset = render.to_model_asset # Model::Asset for the runtime
```

Tools can also be called directly inside a transaction:

```crystal
mesh = Mesh.new
patch = mesh.transaction do
  faces = Primitives.cylinder(mesh, radius: 0.5, depth: 2.0, segments: 12)
  Tools.subdivide(mesh)
end
mesh.apply_patch(patch.inverse) # undo
```

## Mesh model

- **Ids.** Vertex, edge and face ids are stable integers. Deleting an
  element leaves a dead slot and new elements take fresh ids, so ids held
  by selections, logs and other systems stay valid. The specs check
  `Mesh#check_invariants!` after every operation.
- **Storage.** Every container is a numeric array: positions are
  `Float64`, and UVs, colours and flags are flat arrays. Edges are keyed
  by their vertex pair, packed into a `UInt64`. Nothing is keyed by
  `object_id`. Adjacency (vertex → corners, edge → corners) is a lazily
  rebuilt CSR cache.
- **Faces.** A face has three or more distinct vertices. The mesh may be
  non-manifold. `Mesh#validate` reports non-manifold edges and vertices,
  inconsistent winding, degenerate faces, zero-length edges and loose
  vertices without failing.
- **Normals.** `Mesh#corner_normals` returns split normals. Flat faces
  use their face normal. Smooth faces average across edges that are not
  hard (and, with `auto_smooth_angle`, not sharper than that angle).
- **Canonical bytes.** `Mesh#to_bytes` / `Mesh.from_bytes` is an exact,
  versioned binary encoding that includes dead slots. Two meshes are equal
  when their bytes are equal.

## Undo strategy

Undo uses **chunked copy-on-write patches**. A mesh changes only inside
`Mesh#transaction`. The first write to an element captures that element's
256-element chunk of vertex, edge or face records, and the commit captures
the same chunks again. The resulting `Patch` holds before and after images
of only the touched chunks, plus element counts and layer metadata. For
example, moving one vertex of a 2,000-vertex sphere records about 13 KB, not the
whole mesh.

- **Undo and redo** apply the before or after images. No geometry code runs
  again, so they are exact and O(touched chunks).
- **Inverse operations** returned by `Document#apply_json` are
  `apply_patch` operations, which carry the images as base64, plus a
  `select` that restores the previous selection. This is the shape an
  `AssetDocument` returns.
- **Atomicity.** If an operation raises, its transaction rolls back. If an
  operation fails part-way through a batch, the patches already applied in
  that batch are reverted.
- **Replay.** Operations are deterministic, and `@selection` arguments are
  recorded as explicit ids. So `Document.replay(doc.log)` rebuilds the
  same mesh byte for byte. The patches are only a cache that makes undo
  fast.

## Operations

Operations are JSON objects `{"op": name, ...params}`. Element parameters
take id arrays or `"@selection"`. Angles are in degrees. Required
parameters are in bold. `Document.operations_schema` returns the full
JSON Schema.

| Operation | Parameters | Effect |
|---|---|---|
| `add_primitive` | **type**, size, segments, radius, top_radius, depth, rings, caps, major_radius, minor_radius, major_segments, minor_segments, steps, width, step_height, step_depth, center, material | Adds a primitive (box, plane, cylinder, cone, sphere, torus or stairs). Returns its faces. |
| `select` | action, mode, ids, edge, normal, tolerance, delimit_seams, query | Changes the selection. action: set (default), add, remove, all, none, invert, grow, shrink, linked, loop, ring, face_loop, by_normal. |
| `translate` | vertices, edges, faces, **offset** | Moves elements by offset. |
| `rotate` | vertices, edges, faces, **axis**, **angle**, pivot | Rotates elements by angle degrees about axis through pivot (default: their centre). |
| `scale` | vertices, edges, faces, **factor**, pivot | Scales elements by factor about pivot (default: their centre). |
| `extrude` | **faces**, **distance**, mode, direction | Extrudes faces by distance (mode region or individual; optional direction). Returns the side faces. |
| `extrude_edges` | **edges**, **offset**, mode | Extrudes boundary edges by offset. Returns the new faces. |
| `inset` | **faces**, **thickness**, depth, mode | Insets faces by thickness, lifting the inner faces by depth. Returns the rim faces. |
| `bevel` | edges, vertices, **width**, segments | Bevels edges (or vertices) by width with segments. |
| `loop_cut` | **edge**, cuts, factor | Cuts loops through the quad ring of edge. |
| `knife` | faces, **point**, **normal**, clear | Cuts faces (default all) along the plane through point with normal; clear: none, above or below. |
| `bridge` | **edges**, twist | Bridges two closed boundary loops given by their edges. |
| `merge` | **vertices**, at | Merges vertices into the first one, placed at center, first or last. |
| `merge_by_distance` | vertices, **distance**, center | Welds vertices (default all) closer than distance. |
| `dissolve` | vertices, edges, faces | Dissolves vertices, edges or faces into the surrounding n-gons. |
| `delete` | vertices, edges, faces | Deletes vertices, edges or faces (and faces using them). |
| `fill_holes` | **edges**, material | Fills the boundary loops through edges with n-gons. |
| `flip_normals` | **faces** | Reverses face winding. |
| `recalculate_normals` | faces, inside | Makes winding consistent and outward (or inward). |
| `mirror` | faces, **axis**, pivot, duplicate, merge_distance, mirror_u | Mirrors faces (default all) across axis through pivot. |
| `subdivide` | smooth | One level of Catmull-Clark (or linear, smooth: false) subdivision. |
| `triangulate` | faces, quad_method | Splits faces (default all) into triangles. |
| `remove_degenerates` | distance, area | Collapses short edges, deletes zero-area faces and loose vertices. |
| `set_edges` | **edges**, seam, hard, crease | Sets seam, hard and crease on edges. |
| `mark_seam` | **edges**, seam | Marks (or clears) UV seams. |
| `set_material` | **faces**, **material** | Assigns a material id to faces. |
| `set_smooth` | **faces**, **smooth** | Sets smooth or flat shading on faces. |
| `set_color` | faces, vertices, **color** | Paints corner colours on faces or on all corners of vertices (enables colours). |
| `set_uvs` | **face**, set, **uvs** | Sets one face's UVs in a set (one [u, v] per corner). |
| `add_uv_set` | **name** | Adds a UV set. |
| `remove_uv_set` | **set** | Removes a UV set. |
| `project_uvs` | faces, set, method, axis, scale | Projects faces (default all) into a UV set: planar, box (default), cylindrical or spherical. |
| `unwrap` | faces, set, method, margin | Unwraps faces (default all) along seams with conformal maps (or a projection method) and packs them. |
| `pack_uvs` | faces, set, margin, padding_px, resolution, rotate, texel_density | Packs UV charts into 0..1 with margin (or padding_px at resolution); optional texel_density. |
| `normalize_texel_density` | faces, set, density, resolution | Scales UV charts to one texel density (default: their average). |
| `apply_patch` | **before**, **after** | Applies a recorded change (inverse operations use this). |

## UVs

- **Charts** are split at seams (`UV.seam_charts`) or where neighbouring
  UVs disagree (`UV.uv_charts`). Primitives mark their seams.
- **Projection** can be planar, box, cylindrical or spherical.
- **Unwrapping** uses least-squares conformal maps (Lévy et al. 2002),
  solved with Jacobi-preconditioned conjugate gradients. Flat and
  developable charts unwrap without distortion.
- **Packing** rotates each chart to its minimum-area rectangle and
  shelf-packs the charts into the unit square with a margin or a pixel
  padding. It uses the largest scale that fits, or a fixed texel density.
- **Texel density** can be measured (`UV.density_of`) and made equal
  across charts (`normalize_texel_density`).

## Tangents

`RenderMesh.build` runs MikkTSpace on the triangulated mesh, using UV set
0 as stored (the glTF convention, as Blender's glTF exporter does). The
port keeps the reference code's `Float32` arithmetic, weld, seeded sorts
and degenerate handling. `spec/fixtures/mikktspace` holds reference
outputs generated with the upstream C code, and explains how to regenerate
them.

## Limitations

- Bevel width is not clamped. Widths larger than the neighbouring edges
  overlap. Edge bevels need manifold, consistently wound edges.
- Wire edges (edges with no faces) are not represented. Every edge belongs
  to a face.
- Level-of-detail generation and mesh simplification are out of scope.
- `GLB.read` without a cage imports triangles: n-gons, creases and the
  operation history are lost. Seams and hard edges are rebuilt where UVs
  or normals split.
- `Graphics::Mesh3D` has one UV stream and no tangents. The GLB export
  carries every UV set and tangents.

## Development

```sh
SHARDS_OVERRIDE=../shard.override.yml shards install   # inside the workspace
crystal spec
crystal tool format --check src spec
ameba
```
