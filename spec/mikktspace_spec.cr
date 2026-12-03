require "./spec_helper"

private FIXTURES = Path[__DIR__, "fixtures", "mikktspace"]

private record Case, sizes : Array(Int32), positions : Array(Float32), normals : Array(Float32),
  texcoords : Array(Float32), expected : Array(Float32)

private def load_case(name : String) : Case
  tokens = File.read(FIXTURES / "#{name}.in").split
  count = tokens.shift.to_i
  sizes = tokens.shift(count).map(&.to_i)
  values = tokens.map(&.to_f32)
  positions = [] of Float32
  normals = [] of Float32
  texcoords = [] of Float32
  (values.size // 8).times do |i|
    positions.concat(values[i * 8, 3])
    normals.concat(values[i * 8 + 3, 3])
    texcoords.concat(values[i * 8 + 6, 2])
  end
  expected = File.read(FIXTURES / "#{name}.out").split.map(&.to_f32)
  Case.new(sizes, positions, normals, texcoords, expected)
end

describe MikkTSpace do
  {"sphere", "box_unwrapped", "torus_mirrored", "stairs_ngons", "degenerate", "random_soup"}.each do |name|
    it "matches the reference implementation on #{name}" do
      c = load_case(name)
      result = MikkTSpace.generate(c.sizes, c.positions, c.normals, c.texcoords)
      result.tangents.size.should eq(c.expected.size)
      worst = 0_f32
      c.expected.each_with_index do |want, i|
        worst = {worst, (result.tangents[i] - want).abs}.max
      end
      # Same Float32 operations in the same order: only printing (9
      # significant digits) separates the two.
      worst.should be <= 1e-6_f32
    end
  end

  it "flags mirrored UVs with a negative sign" do
    c = load_case("torus_mirrored")
    result = MikkTSpace.generate(c.sizes, c.positions, c.normals, c.texcoords)
    signs = (0...result.tangents.size // 4).map { |i| result.tangent(i)[3] }.uniq!.sort!
    signs.should eq([-1_f32, 1_f32])
  end

  it "rejects mismatched input" do
    expect_raises(ArgumentError) { MikkTSpace.generate([3], [0_f32] * 9, [0_f32] * 9, [0_f32] * 5) }
  end
end
