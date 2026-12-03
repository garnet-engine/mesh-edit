require "spec"
require "../src/garnet-mesh-edit"

include Garnet::MeshEdit

TOPOLOGY_ISSUES = {"non_manifold_edge", "inconsistent_orientation", "non_manifold_vertex", "degenerate_face", "zero_length_edge", "loose_vertex"}

def ops(json : String) : Array(JSON::Any)
  JSON.parse(json).as_a
end

# Applies *json* to *doc* and checks, around it: structural invariants,
# manifold consistent topology without degenerate faces, zero-length edges
# or loose vertices (unless *manifold* is false), that the
# returned inverse operations restore the exact previous bytes, and that
# undo/redo restore the exact before/after bytes.
def edit(doc : Document, json : String, manifold : Bool = true) : Array(JSON::Any)
  before = doc.mesh.to_bytes
  selection_before = doc.selection
  results = doc.apply(ops(json).map { |o| Operation.parse(o) })
  after = doc.mesh.to_bytes
  selection_after = doc.selection
  doc.mesh.check_invariants!
  if manifold
    issues = doc.mesh.validate.select { |i| TOPOLOGY_ISSUES.includes?(i.code) }
    issues.should eq([] of Issue)
  end
  doc.undo.should be_true
  doc.mesh.to_bytes.should eq(before)
  doc.selection.should eq(selection_before)
  doc.mesh.check_invariants!
  doc.redo.should be_true
  doc.mesh.to_bytes.should eq(after)
  doc.selection.should eq(selection_after)

  # The inverse JSON (what an AssetDocument returns) restores the bytes too.
  copy = Document.new(Mesh.from_bytes(after), selection_after)
  inverse = doc.last_inverse
  copy.apply_json(inverse)
  copy.mesh.to_bytes.should eq(before)
  copy.mesh.check_invariants!
  results
end

def box_doc : Document
  doc = Document.new
  doc.apply_json(ops(%([{"op":"add_primitive","type":"box"}])))
  doc
end

def faces_facing(mesh : Mesh, normal : V3, tolerance = 0.01) : Array(Int32)
  mesh.faces.select { |f| mesh.face_normal(f).dot(normal) > 1 - tolerance }
end

def approx(a : V3, b : V3, eps = 1e-9)
  (a - b).length.should be < eps
end

# Boundary loops (holes) of *mesh*.
def holes(mesh : Mesh) : Array(Array(Int32))
  Tools.boundary_loops(mesh, mesh.edges.select { |e| mesh.edge_face_count(e) == 1 })
end
