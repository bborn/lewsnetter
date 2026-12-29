# frozen_string_literal: true

class BrandFromWebsite
  # A CSS color as [red, green, blue], each 0 to 1.
  Color = Struct.new(:r, :g, :b) do
    # Nil for anything that isn't a solid color.
    def self.parse(value)
      value = value.to_s.strip.downcase
      case value
      when "white" then new(1.0, 1.0, 1.0)
      when "black" then new(0.0, 0.0, 0.0)
      when /\A#(\h{3})\h?\z/ then from_bytes($1.chars.map { |c| (c * 2).hex })
      when /\A#(\h{6})(\h{2})?\z/ then from_bytes($1.scan(/../).map(&:hex)) if $2.nil? || $2.hex > 200
      when /\A(rgb|hsl|oklch)a?\(([^()]{1,80})\)\z/ then from_function($1, $2)
      end
    end

    def self.from_bytes(bytes) = new(*bytes.map { |v| v / 255.0 })

    def self.from_function(kind, inside)
      parts = inside.tr(",/", "  ").split
      return if parts.size < 3 || (parts[3] && number(parts[3], 1) < 0.8)

      case kind
      when "rgb" then new(*parts.first(3).map { |v| (number(v, 255) / 255.0).clamp(0, 1) })
      when "hsl" then from_hsl(parts[0].to_f, number(parts[1], 1), number(parts[2], 1))
      when "oklch" then from_oklch(number(parts[0], 1), number(parts[1], 0.4), parts[2].to_f)
      end
    end

    # "50%" is half of `full`.
    def self.number(text, full) = text.end_with?("%") ? text.to_f / 100 * full : text.to_f

    def self.from_hsl(hue, saturation, light)
      saturation, light = [saturation, light].map { |v| ((v > 1) ? v / 100 : v).clamp(0, 1) }
      a = saturation * [light, 1 - light].min
      new(*[0, 8, 4].map { |n|
        k = (n + hue / 30) % 12
        light - a * [k - 3, 9 - k, 1].min.clamp(-1, 1)
      })
    end

    # https://bottosson.github.io/posts/oklab/
    def self.from_oklch(light, chroma, hue)
      a, b = chroma * Math.cos(hue * Math::PI / 180), chroma * Math.sin(hue * Math::PI / 180)
      l, m, s = [[0.3963377774, 0.2158037573], [-0.1055613458, -0.0638541728], [-0.0894841775, -1.2914855480]].map { |x, y| (light + x * a + y * b)**3 }
      linear = [
        4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
        -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
        -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
      ]
      new(*linear.map { |v| ((v <= 0.0031308) ? 12.92 * v : 1.055 * v**(1 / 2.4) - 0.055).clamp(0, 1) })
    end

    def hex = "##{to_a.map { |v| (v * 255).round.to_s(16).rjust(2, "0") }.join}"

    def light = to_a.map { |v| (v <= 0.03928) ? v / 12.92 : ((v + 0.055) / 1.055)**2.4 }.zip([0.2126, 0.7152, 0.0722]).sum { |v, weight| v * weight }

    # How far from gray, 0 to 1.
    def strength = to_a.max - to_a.min

    def hue
      return 0 if strength.zero?
      (Math.atan2(Math.sqrt(3) * (g - b), 2 * r - g - b) * 180 / Math::PI) % 360
    end

    def colorful? = strength > 0.15 && light.between?(0.01, 0.9)

    # Two colors people would call different.
    def unlike?(other)
      apart = (hue - other.hue).abs
      [apart, 360 - apart].min > 25 || (light - other.light).abs > 0.35
    end

    def paler(share) = self.class.new(*to_a.map { |v| v + (1 - v) * share })
  end
end
