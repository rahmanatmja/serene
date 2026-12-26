import SwiftUI
import MetalKit
import CoreImage

/// Live viewfinder: draws the newest camera frame through the film pipeline with Metal.
struct FilmPreview: UIViewRepresentable {
    let camera: CameraModel

    func makeCoordinator() -> Coordinator { Coordinator(camera: camera) }

    func makeUIView(context: Context) -> MTKView {
        let device = MTLCreateSystemDefaultDevice()
        let view = MTKView(frame: .zero, device: device)
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.preferredFramesPerSecond = 60
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.isOpaque = true
        view.delegate = context.coordinator
        if let device { context.coordinator.setup(device: device) }
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}

    final class Coordinator: NSObject, MTKViewDelegate {
        let camera: CameraModel
        private var ciContext: CIContext?
        private var queue: MTLCommandQueue?
        private var frameNumber = 0
        private var lastSerial = -1
        private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

        init(camera: CameraModel) { self.camera = camera }

        func setup(device: MTLDevice) {
            ciContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
            queue = device.makeCommandQueue()
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            // Follows the camera's own frame rate: nothing new, nothing to draw.
            let serial = camera.frameSerial
            let changingLens = camera.lens.isActive && !camera.dualLive
            guard serial != lastSerial || changingLens else { return }
            // 4K and 60 fps recording need the graphics chip more: the viewfinder takes every other frame.
            if serial > lastSerial && serial - lastSerial < camera.previewStep { return }
            guard let ciContext, let queue,
                  let latest = camera.latestFrame,
                  let drawable = view.currentDrawable,
                  let buffer = queue.makeCommandBuffer() else { return }

            let target = view.drawableSize
            guard target.width > 0, target.height > 0 else { return }

            let frame = changingLens ? camera.lens.image(latest: latest) : latest
            // Aspect-fill: scale first, so the filters run at screen resolution.
            let e = frame.extent
            var s = max(target.width / e.width, target.height / e.height)
            // Moon: the viewfinder is a magnifier.
            if camera.moonMode && camera.captureMode == .photo { s *= camera.cropFactor }
            let place = CGAffineTransform(translationX: -e.midX, y: -e.midY)
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: target.width / 2, y: target.height / 2))
            var img = frame.transformed(by: place).cropped(to: CGRect(origin: .zero, size: target))
            // Portrait: the background blur you will get.
            if !changingLens, let p = camera.portraitPreview {
                let depth = Portrait.fit(p.image, to: e).transformed(by: place).cropped(to: CGRect(origin: .zero, size: target))
                img = Portrait.live(img, depth: depth, cells: Int(CGFloat(p.cells) * target.width / (e.width * s)), focus: p.focus, scale: p.scale, amount: p.amount,
                                    outline: p.outline.map { Portrait.fit($0, to: e).transformed(by: place).cropped(to: CGRect(origin: .zero, size: target)) })
            }

            if let inset = camera.dualInset { img = DualComposer.compose(back: img, front: inset) }
            lastSerial = serial
            frameNumber &+= 1
            let (look, settings) = camera.renderState
            img = FilmPipeline.apply(img, look: look, settings: settings,
                                     grainSeed: CGFloat(frameNumber % 97) * 53,
                                     effectSeed: camera.effectSeed)
            if camera.showHistogram && frameNumber % 6 == 0,
               let bins = PreviewAids.histogram(img, context: ciContext) {
                DispatchQueue.main.async { self.camera.histogram = bins }
            }
            if camera.peakingActive { img = PreviewAids.peaking(img) }
            // Border preview: the photo area wrapped in its border, fitted into the viewfinder.
            if camera.captureMode == .photo, let b = camera.border.flatMap(FilmBorder.init(rawValue:)) {
                let rect = camera.previewPhotoRect(in: target).integral.intersection(img.extent)
                var framed = b.apply(to: img.cropped(to: rect),
                                     info: camera.borderInfo ? camera.borderCaption : nil)
                // Fit into the space between the badges (top) and the lens / EV buttons (bottom).
                let fe = framed.extent
                let top = target.height * 0.07, bottom = target.height * 0.16
                let room = CGSize(width: target.width * 0.94, height: target.height - top - bottom)
                let k = min(room.width / fe.width, room.height / fe.height)
                framed = framed.transformed(by: CGAffineTransform(scaleX: k, y: k))
                framed = framed.transformed(by: CGAffineTransform(
                    translationX: (target.width - framed.extent.width) / 2 - framed.extent.minX,
                    y: bottom + (room.height - framed.extent.height) / 2 - framed.extent.minY))
                img = framed.composited(over: CIImage(color: CIColor(red: 0.05, green: 0.05, blue: 0.05))
                    .cropped(to: CGRect(origin: .zero, size: target)))
            }
            if camera.showZebra { img = PreviewAids.zebra(img, phase: CGFloat(frameNumber % 28)) }

            ciContext.render(img, to: drawable.texture, commandBuffer: buffer,
                             bounds: CGRect(origin: .zero, size: target), colorSpace: colorSpace)
            buffer.present(drawable)
            buffer.commit()
        }
    }
}
