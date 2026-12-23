import CoreGraphics
import Metal
import QuartzCore

/// A few thousand iron filings lying in the shape of Tuff's mark, each held to its place by a spring.
/// They're moved and drawn on the GPU.
@MainActor
final class Filings {
    /// One filing, laid out as the shader's `Filing`.
    struct Filing {
        var position: SIMD2<Float>
        var velocity = SIMD2<Float>.zero
        var home: SIMD2<Float>
        var angle: Float
        var turning: Float = 0
        var homeAngle: Float
        var stiffness: Float
        var shade: Float
        var length: Float
    }

    /// The shader's `Frame`.
    private struct Frame {
        var finger: SIMD2<Float>
        var sweep: SIMD2<Float>
        var size: SIMD2<Float>
        var top: Float
        var bottom: Float
        var press: Float
        var pulse: Float
        var scale: Float
        var steps: UInt32
    }

    static let step: CFTimeInterval = 1 / 240

    var finger = SIMD2<Float>(-1000, -1000)
    /// The finger's speed, which drags filings along.
    var sweep = SIMD2<Float>.zero
    /// How much of the finger is there: 0 gone, 1 down.
    var press: Float = 0
    /// A knock where the finger is, for the next step only.
    var pulse: Float = 0

    private let shaders: FilingsShaders
    private let buffer: MTLBuffer
    let count: Int
    private let outline: CGPath
    private let near: CGPath
    private let box: CGRect

    /// `gathering`: they start strewn about and find their places.
    init?(shaders: FilingsShaders, room: CGSize, gathering: Bool) {
        self.shaders = shaders
        let scale = min(room.width * 0.46, 220) / LogoMark.size.width
        let size = CGSize(width: LogoMark.size.width * scale, height: LogoMark.size.height * scale)
        let box = CGRect(x: (room.width - size.width) / 2, y: (room.height - size.height) / 2, width: size.width, height: size.height)
        self.box = box
        var place = CGAffineTransform(translationX: box.minX, y: box.minY)
        outline = LogoMark.path(scale: scale).copy(using: &place)!
        near = outline.copy(strokingWithWidth: 36, lineCap: .round, lineJoin: .round, miterLimit: 1)
        let filings = Self.lay(in: outline, corners: LogoMark.corners.map {
            SIMD2(Float($0.x * scale + box.minX), Float($0.y * scale + box.minY))
        }, box: box, gathering: gathering)
        count = filings.count
        guard let buffer = shaders.device.makeBuffer(bytes: filings, length: MemoryLayout<Filing>.stride * filings.count, options: .storageModeShared)
        else { return nil }
        self.buffer = buffer
    }

    /// On the mark, or as near as a finger means it.
    func covers(_ point: CGPoint) -> Bool { outline.contains(point) || near.contains(point) }

    /// Evenly strewn, none on a grid. Those at an edge lie along it, so the mark's outline is clean;
    /// further in they lie every way, more or less along the pull between the mark's ends.
    private static func lay(in outline: CGPath, corners: [SIMD2<Float>], box: CGRect, gathering: Bool) -> [Filing] {
        var random = SystemRandomNumberGenerator()
        var filings: [Filing] = []
        filings.reserveCapacity(5500)
        let gap: CGFloat = 1.6
        // The outline's rounded corners swell a hair past the straight edges the filings lie along.
        let straight = CGMutablePath()
        straight.addLines(between: corners.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) })
        straight.closeSubpath()
        for y in stride(from: box.minY, to: box.maxY, by: gap) {
            for x in stride(from: box.minX, to: box.maxX, by: gap) {
                let point = CGPoint(x: x + .random(in: -0.8...0.8, using: &random), y: y + .random(in: -0.8...0.8, using: &random))
                guard outline.contains(point), straight.contains(point) else { continue }
                var home = SIMD2<Float>(Float(point.x), Float(point.y))
                var nearest = Float.infinity, along = SIMD2<Float>.zero, foot = home
                for index in corners.indices {
                    let a = corners[index], b = corners[(index + 1) % corners.count], edge = b - a
                    let part = min(1, max(0, ((home - a) * edge).sum() / (edge * edge).sum()))
                    let on = a + edge * part, off = home - on, distance = (off * off).sum().squareRoot()
                    if distance < nearest { (nearest, along, foot) = (distance, edge, on) }
                }
                // Not over the edge, thick as they are.
                if nearest < 1, nearest > 0.01 { home = foot + (home - foot) / nearest }
                let edgeAngle = atan2(along.y, along.x)
                let flow = 1.05 + 0.5 * sin(home.x * 0.045) + 0.4 * cos(home.y * 0.06) + Float.random(in: -0.55...0.55, using: &random)
                // The turn to the edge's direction, the short way: a filing has no front.
                let turn = remainder(edgeAngle - flow, Float.pi)
                let edgeward = max(0, 1 - max(0, nearest - 1.6) / 4)
                let angle = flow + turn * edgeward + Float.random(in: -0.07...0.07, using: &random)
                var filing = Filing(position: home, home: home, angle: angle, homeAngle: angle,
                                    stiffness: .random(in: 75...150, using: &random),
                                    shade: .random(in: 0...1, using: &random),
                                    length: .random(in: 3.4...5.8, using: &random) * (1 - 0.25 * edgeward))
                if gathering {
                    let way = Float.random(in: 0...(2 * .pi), using: &random), far = Float.random(in: 15...85, using: &random)
                    filing.position += SIMD2(cos(way), sin(way)) * far
                    filing.angle += .random(in: -1.5...1.5, using: &random)
                }
                filings.append(filing)
            }
        }
        // In no order, so that none of the rows shows in how they overlap.
        filings.shuffle(using: &random)
        return filings
    }

    /// Moves them on, then draws them. Without a drawable to present, it's done when this returns.
    func draw(steps: Int, in texture: MTLTexture, scale: Float, presenting drawable: CAMetalDrawable? = nil) {
        guard let commands = shaders.queue.makeCommandBuffer() else { return }
        var frame = Frame(finger: finger, sweep: sweep, size: SIMD2(Float(texture.width), Float(texture.height)) / scale,
                          top: Float(box.minY), bottom: Float(box.maxY), press: press, pulse: steps > 0 ? pulse : 0,
                          scale: scale, steps: UInt32(steps))
        if steps > 0, let encoder = commands.makeComputeCommandEncoder() {
            pulse = 0
            encoder.setComputePipelineState(shaders.move)
            encoder.setBuffer(buffer, offset: 0, index: 0)
            encoder.setBytes(&frame, length: MemoryLayout<Frame>.stride, index: 1)
            encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: shaders.move.threadExecutionWidth, height: 1, depth: 1))
            encoder.endEncoding()
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
            encoder.setRenderPipelineState(shaders.draw)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&frame, length: MemoryLayout<Frame>.stride, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
            encoder.endEncoding()
        }
        if let drawable { commands.present(drawable) }
        commands.commit()
        if drawable == nil { commands.waitUntilCompleted() }
    }

    /// Where they are now, for the tests.
    var current: [Filing] {
        Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: Filing.self), count: count))
    }
}

/// The filings' shaders, compiled once, on the device and off the main thread (building the app then
/// needs no Metal toolchain).
final class FilingsShaders: Sendable {
    static let shared = Task.detached(priority: .userInitiated) { FilingsShaders() }

    let device: MTLDevice
    let queue: MTLCommandQueue
    let move: MTLComputePipelineState
    let draw: MTLRenderPipelineState

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        do {
            let library = try device.makeLibrary(source: Self.source, options: nil)
            let render = MTLRenderPipelineDescriptor()
            render.vertexFunction = library.makeFunction(name: "filingVertex")
            render.fragmentFunction = library.makeFunction(name: "filingFragment")
            let target = render.colorAttachments[0]!
            target.pixelFormat = .bgra8Unorm
            target.isBlendingEnabled = true
            target.sourceRGBBlendFactor = .one
            target.sourceAlphaBlendFactor = .one
            target.destinationRGBBlendFactor = .oneMinusSourceAlpha
            target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            draw = try device.makeRenderPipelineState(descriptor: render)
            move = try device.makeComputePipelineState(function: library.makeFunction(name: "moveFilings")!)
        } catch {
            assertionFailure("The filings' shaders don't compile: \(error)")
            return nil
        }
        self.device = device
        self.queue = queue
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Filing {
        float2 position, velocity, home;
        float angle, turning, homeAngle, stiffness, shade, length;
    };
    struct Frame {
        float2 finger, sweep, size;
        float top, bottom, press, pulse, scale;
        uint steps;
    };

    // A filing has no front: the turn from one direction to another is at most a quarter.
    static float turnTo(float from, float to) {
        float turn = to - from;
        return turn - M_PI_F * round(turn / M_PI_F);
    }

    kernel void moveFilings(device Filing *filings [[buffer(0)]], constant Frame &frame [[buffer(1)]], uint id [[thread_position_in_grid]]) {
        Filing f = filings[id];
        const float dt = 1.0 / 240, reach = 78;
        for (uint i = 0; i < frame.steps; i++) {
            float2 away = f.position - frame.finger;
            float distance = length(away);
            float2 out = distance > 0.5 ? away / distance : float2(cos(f.shade * 40), sin(f.shade * 40));
            float hold = saturate(1 - distance / reach);
            hold *= hold * frame.press;
            float2 push = (f.home - f.position) * f.stiffness - f.velocity * (1.55 * sqrt(f.stiffness));
            // Uneven, or the pile round the finger would be a perfect ring.
            push += out * hold * (6500 + 6500 * f.shade);
            push += (frame.sweep - f.velocity) * hold * 9;
            f.velocity += push * dt;
            if (i == 0) { f.velocity += out * frame.pulse * (420 + 300 * f.shade) * exp(-distance / 45); }
            f.position += f.velocity * dt;

            // Near the finger they point at it, as at a magnet's pole.
            float pull = saturate(hold * 5);
            float wanted = turnTo(f.angle, f.homeAngle) * (1 - pull) + turnTo(f.angle, atan2(out.y, out.x)) * pull;
            f.turning += (wanted * 260 - f.turning * 24) * dt;
            f.angle += f.turning * dt;
        }
        filings[id] = f;
    }

    struct Corner {
        float4 position [[position]];
        float2 at;
        float2 half_ [[flat]];
        float light [[flat]];
        float alpha [[flat]];
        float scale [[flat]];
    };

    vertex Corner filingVertex(const device Filing *filings [[buffer(0)]], constant Frame &frame [[buffer(1)]],
                               uint corner [[vertex_id]], uint id [[instance_id]]) {
        Filing f = filings[id];
        Corner out;
        float2 along = float2(cos(f.angle), sin(f.angle)), across = float2(-along.y, along.x);
        out.half_ = float2(f.length / 2, 0.5 + 0.18 * f.shade);
        float2 reach = out.half_ + 1;
        out.at = float2(corner & 1 ? reach.x : -reach.x, corner & 2 ? reach.y : -reach.y);
        float2 point = f.position + along * out.at.x + across * out.at.y;
        out.position = float4(point.x / frame.size.x * 2 - 1, 1 - point.y / frame.size.y * 2, 0, 1);
        // Light from the upper left: a filing glints as it turns its side to it. Darker down the mark, as in the icon.
        float facing = abs(dot(across, normalize(float2(-0.45, -1))));
        float down = saturate((f.home.y - frame.top) / (frame.bottom - frame.top));
        out.light = (0.4 + 0.5 * f.shade * f.shade + 0.5 * pow(facing, 6)) * mix(1.05, 0.7, down);
        // Strewn far from its place, it's fainter.
        out.alpha = 1 - 0.75 * smoothstep(20.0, 80.0, distance(f.position, f.home));
        out.scale = frame.scale;
        return out;
    }

    fragment float4 filingFragment(Corner in [[stage_in]]) {
        // How far inside the rounded sliver, in points.
        float2 past = abs(in.at) - in.half_ + in.half_.y;
        float inside = in.half_.y - length(max(past, 0.0));
        float metal = saturate(inside * in.scale + 0.5);
        // A thin dark edge sets each apart from those under it.
        float edge = saturate((inside + 0.5) * in.scale * 0.8) * 0.55;
        float alpha = max(metal, edge) * in.alpha;
        float3 colour = float3(0.98, 0.99, 1.0) * saturate(in.light) * metal;
        return float4(colour * in.alpha, alpha);
    }
    """
}
