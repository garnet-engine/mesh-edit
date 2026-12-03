module Garnet::MeshEdit
  # Raised when an operation or input is invalid. *code* is a stable
  # machine-readable identifier (`invalid_operation`, `unknown_element`,
  # `non_manifold`, `invalid_value`, `invalid_glb`, ...).
  class Error < Garnet::Error
    getter code : String

    def initialize(message : String, @code : String = "invalid_operation", cause : Exception? = nil)
      super(message, cause: cause)
    end
  end

  # Double-precision 3D vector used for editing math. Runtime meshes use
  # `Float32`; editing keeps `Float64` so repeated operations stay exact.
  struct V3
    getter x : Float64, y : Float64, z : Float64

    def initialize(@x : Float64 = 0.0, @y : Float64 = 0.0, @z : Float64 = 0.0)
    end

    def self.zero : V3
      new(0.0, 0.0, 0.0)
    end

    def self.from(values : Indexable(Number)) : V3
      raise Error.new("Expected three numbers", "invalid_value") unless values.size == 3
      new(values[0].to_f64, values[1].to_f64, values[2].to_f64)
    end

    def +(other : V3) : V3
      V3.new(x + other.x, y + other.y, z + other.z)
    end

    def -(other : V3) : V3
      V3.new(x - other.x, y - other.y, z - other.z)
    end

    def - : V3
      V3.new(-x, -y, -z)
    end

    def *(other : Number) : V3
      V3.new(x * other, y * other, z * other)
    end

    def /(other : Number) : V3
      V3.new(x / other, y / other, z / other)
    end

    def mul(o : V3) : V3
      V3.new(x * o.x, y * o.y, z * o.z)
    end

    def dot(o : V3) : Float64
      x * o.x + y * o.y + z * o.z
    end

    def cross(o : V3) : V3
      V3.new(y * o.z - z * o.y, z * o.x - x * o.z, x * o.y - y * o.x)
    end

    def length_squared : Float64
      dot(self)
    end

    def length : Float64
      ::Math.sqrt(length_squared)
    end

    def normalize : V3
      l = length
      l > 1e-300 ? self / l : V3.zero
    end

    def lerp(o : V3, t : Float64) : V3
      self + (o - self) * t
    end

    def [](axis : Int32) : Float64
      case axis
      when 0 then x
      when 1 then y
      else        z
      end
    end

    def with(axis : Int32, value : Float64) : V3
      case axis
      when 0 then V3.new(value, y, z)
      when 1 then V3.new(x, value, z)
      else        V3.new(x, y, value)
      end
    end

    def finite? : Bool
      x.finite? && y.finite? && z.finite?
    end

    def to_a : Array(Float64)
      [x, y, z]
    end

    # Any unit vector perpendicular to this one.
    def perpendicular : V3
      axis = x.abs < 0.9 ? V3.new(1.0, 0.0, 0.0) : V3.new(0.0, 1.0, 0.0)
      cross(axis).normalize
    end

    # Rotates by *angle* radians about the unit *axis* (Rodrigues' formula).
    def rotate(axis : V3, angle : Float64) : V3
      c = ::Math.cos(angle)
      s = ::Math.sin(angle)
      self * c + axis.cross(self) * s + axis * (axis.dot(self) * (1.0 - c))
    end
  end
end
