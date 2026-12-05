enum MetalColorFunctions {
    static let paintVariationSource = """
        float3 rgbToHsv(float3 c) {
            float4 K = float4(0.0, -1.0 / 3.0, 2.0 / 3.0, -1.0);
            float4 p = mix(float4(c.bg, K.wz), float4(c.gb, K.xy), step(c.b, c.g));
            float4 q = mix(float4(p.xyw, c.r), float4(c.r, p.yzx), step(p.x, c.r));
            float d = q.x - min(q.w, q.y);
            float e = 1.0e-10;
            return float3(abs(q.z + (q.w - q.y) / (6.0 * d + e)), d / (q.x + e), q.x);
        }

        float3 hsvToRgb(float3 c) {
            float4 K = float4(1.0, 2.0 / 3.0, 1.0 / 3.0, 3.0);
            float3 p = abs(fract(c.xxx + K.xyz) * 6.0 - K.www);
            return c.z * mix(K.xxx, clamp(p - K.xxx, 0.0, 1.0), c.y);
        }

        float hash11(float value) {
            return fract(sin(value * 127.1) * 43758.5453123);
        }

        float2 hash22(float2 p) {
            float3 a = fract(p.xyx * float3(0.1031, 0.1030, 0.0973));
            a += dot(a, a.yzx + 33.33);
            return fract((a.xx + a.yz) * a.zy);
        }

        float valueNoise(float2 p) {
            float2 i = floor(p);
            float2 f = fract(p);
            float2 u = f * f * (3.0 - 2.0 * f);
            float a = hash22(i).x;
            float b = hash22(i + float2(1.0, 0.0)).x;
            float c = hash22(i + float2(0.0, 1.0)).x;
            float d = hash22(i + float2(1.0, 1.0)).x;
            return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
        }

        float2 noiseDistort(float2 pos, float amount) {
            if (amount <= 0.001) return pos;
            float frequency = 0.015;
            float strength = amount * 80.0;
            float2 p = pos * frequency;
            float dx = (valueNoise(p + float2(0.0, 137.0)) - 0.5) * 2.0 * strength;
            float dy = (valueNoise(p + float2(237.0, 0.0)) - 0.5) * 2.0 * strength;
            return pos + float2(dx, dy);
        }
        """

    /// Matches LinearPremultipliedColor and the brush shader. Render targets expect linear RGB.
    static let source = """
    float3 artflexSrgbToLinear(float3 color) {
        float3 v = abs(color);
        return sign(color) * select(pow((v + 0.055) / 1.055, float3(2.4)), v / 12.92, v <= 0.04045);
    }
    """
}

// Generate the two linear-primary matrices from the platform's calibrated spaces once.
// This keeps wide-color artistic adjustments in a bounded P3 domain without hand-tuned
// channel compensation. Existing in-gamut sRGB inputs retain their established formulas.
import CoreGraphics
extension MetalColorFunctions {
    static let gamutSource: String = {
        let srgb = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let p3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        func matrix(from source: CGColorSpace, to target: CGColorSpace) -> String {
            let columns = (0..<3).map { channel -> String in
                var components = [CGFloat](repeating: 0, count: 4); components[channel] = 1; components[3] = 1
                let converted = CGColor(colorSpace: source, components: components)!.converted(to: target, intent: .relativeColorimetric, options: nil)!.components!
                return "float3(\(Float(converted[0])), \(Float(converted[1])), \(Float(converted[2])))"
            }
            return "float3x3(\(columns.joined(separator: ", ")))"
        }
        return """
        float3 artflexLinearToP3(float3 c) { return \(matrix(from: srgb, to: p3)) * c; }
        float3 artflexP3ToLinear(float3 c) { return \(matrix(from: p3, to: srgb)) * c; }
        float3 artflexEncodeExtended(float3 c) {
            float3 v=abs(c); return sign(c)*select(1.055*pow(v,float3(1.0/2.4))-0.055, v*12.92, v<=0.0031308);
        }
        float3 artflexDecodeExtended(float3 c) {
            float3 v=abs(c); return sign(c)*select(pow((v+0.055)/1.055,float3(2.4)),v/12.92,v<=0.04045);
        }
        bool artflexIsWide(float3 c) { return any(c < 0.0) || any(c > 1.0); }
        float3 artflexEncodedToP3(float3 c) { return artflexEncodeExtended(artflexLinearToP3(artflexDecodeExtended(c))); }
        float3 artflexEncodedFromP3(float3 c) { return artflexEncodeExtended(artflexP3ToLinear(artflexDecodeExtended(c))); }
        """
    }()
}
