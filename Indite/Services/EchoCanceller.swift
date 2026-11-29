import Accelerate

/// Takes the call out of the microphone when a meeting is heard on loudspeakers.
///
/// On speakers the microphone hears the call as well as the person at the Mac, about
/// 50 ms after it plays and nearly as loud. The microphone's recognizer then wrote every
/// remote line a second time, and its speaker separation counted the echoes as extra
/// people. Measured on a 95-minute call through a MacBook's speakers: of 661 runs the
/// recognizer heard on five minutes of the microphone, nearly all were the call; after
/// this filter it heard 58, nearly all of them the person at the Mac.
///
/// The call arrives as its own channel, the exact sound the speakers played, so the echo
/// can be predicted from it and subtracted. Two stages:
/// - An adaptive filter learns how the call sounds by the time it reaches the
///   microphone (the speakers, the room, the delay) and subtracts that prediction. It
///   removed about 14 dB on that call. It is a partitioned-block frequency-domain NLMS
///   filter, 256 ms long, which covers the delay and the room's tail.
/// - A suppressor then quiets each frequency where the predicted echo still outweighs
///   what is left, which takes the total to about 29 dB. The voice at the Mac lost
///   nothing measurable where it spoke alone. Leaning on the prediction twice as hard
///   (2) let one of the other side's sentences through whole; eight times as hard
///   began to clip the voice at the Mac.
///
/// With headphones the microphone hears no call, the filter learns nothing, and the
/// microphone passes through unchanged.
///
/// The output lags the input by two blocks, about 43 ms at 48 kHz. Not thread-safe:
/// one capture loop owns one instance.
final class EchoCanceller {

    /// How many samples the output trails the input by.
    var latency: Int { block * 2 }

    /// Samples per block. Twice this is the transform size.
    private let block: Int
    private let size: Int
    /// Blocks in the filter, which together span about 256 ms.
    private let partitions: Int

    /// How fast the filter learns. Larger learned no faster on the recorded call and
    /// diverged at twice the length.
    private let stepSize: Float = 0.25
    /// How hard the suppressor leans on the predicted echo, and the least it lets through.
    private let overSubtraction: Float = 4
    private let suppressionFloor: Float = 0.01

    private let forward: OpaquePointer
    private let inverse: OpaquePointer

    // Filter state: one spectrum per partition, and the call's last spectra, newest
    // at `newest`.
    private var weightsReal: [[Float]]
    private var weightsImag: [[Float]]
    private var callReal: [[Float]]
    private var callImag: [[Float]]
    private var newest = 0
    private var callPower: [Float]
    private var previousCall: [Float]

    // Suppressor state: the previous block of each signal, the window, and the tail
    // that the next block's output overlaps.
    private var previousResidual: [Float]
    private var previousEcho: [Float]
    private var overlap: [Float]
    private let window: [Float]

    // Samples waiting for a full block, and cleaned samples waiting to go out.
    private var pendingMicrophone: [Float] = []
    private var pendingCall: [Float] = []
    private var ready: [Float]

    init(sampleRate: Double) {
        // About 21 ms: 1024 samples at 48 kHz, 256 at 16 kHz.
        var block = 64
        while Double(block * 2) <= sampleRate * 0.0214 { block *= 2 }
        self.block = block
        size = block * 2
        partitions = max(1, Int((sampleRate * 0.256 / Double(block)).rounded()))

        forward = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .FORWARD)!
        inverse = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .INVERSE)!

        let zeros = [Float](repeating: 0, count: size)
        weightsReal = Array(repeating: zeros, count: partitions)
        weightsImag = Array(repeating: zeros, count: partitions)
        callReal = Array(repeating: zeros, count: partitions)
        callImag = Array(repeating: zeros, count: partitions)
        callPower = [Float](repeating: 1e-6, count: size)
        previousCall = [Float](repeating: 0, count: block)
        previousResidual = [Float](repeating: 0, count: block)
        previousEcho = [Float](repeating: 0, count: block)
        overlap = [Float](repeating: 0, count: block)
        // Square root of a periodic Hann window, applied before and after, so frames
        // half a frame apart add back to the signal.
        let frameSize = Float(block * 2)
        window = (0..<(block * 2)).map { sqrt(0.5 - 0.5 * cos(2 * .pi * Float($0) / frameSize)) }
        ready = [Float](repeating: 0, count: block)
    }

    deinit {
        vDSP_DFT_DestroySetup(forward)
        vDSP_DFT_DestroySetup(inverse)
    }

    /// Take the call out of `microphone`, in place.
    func process(microphone: UnsafeMutablePointer<Float>, call: UnsafePointer<Float>, count: Int) {
        pendingMicrophone.append(contentsOf: UnsafeBufferPointer(start: microphone, count: count))
        pendingCall.append(contentsOf: UnsafeBufferPointer(start: call, count: count))
        while pendingMicrophone.count >= block {
            ready += cancel(microphone: Array(pendingMicrophone[..<block]), call: Array(pendingCall[..<block]))
            pendingMicrophone.removeFirst(block)
            pendingCall.removeFirst(block)
        }
        microphone.update(from: ready, count: count)
        ready.removeFirst(count)
    }

    private func cancel(microphone: [Float], call: [Float]) -> [Float] {
        let zeros = [Float](repeating: 0, count: size)

        // The call's newest spectrum, from this block and the one before.
        var (frameReal, frameImag) = transform(previousCall + call, zeros, forward)
        previousCall = call
        newest = (newest + partitions - 1) % partitions
        callReal[newest] = frameReal
        callImag[newest] = frameImag

        // The echo the filter predicts, and what is left once it is subtracted.
        var predictedReal = zeros
        var predictedImag = zeros
        for partition in 0..<partitions {
            let index = (newest + partition) % partitions
            multiplyAdd(callReal[index], callImag[index], weightsReal[partition], weightsImag[partition],
                        into: &predictedReal, &predictedImag)
        }
        let echo = Array(realPart(predictedReal, predictedImag)[block...])
        var residual = zip(microphone, echo).map { $0 - $1 }

        guard residual.allSatisfy(\.isFinite) else {
            // A diverged filter would silence the microphone's transcript for the rest
            // of the meeting. Start learning again and pass this block through.
            Log.meetings.error("Echo filter diverged; starting over")
            reset()
            return microphone
        }

        // Learn: step each partition toward the error, scaled by the call's power in
        // each frequency, and keep each partition one block long.
        for bin in 0..<size {
            callPower[bin] = 0.9 * callPower[bin] + 0.1 * (frameReal[bin] * frameReal[bin] + frameImag[bin] * frameImag[bin])
        }
        var (errorReal, errorImag) = transform([Float](repeating: 0, count: block) + residual, zeros, forward)
        for bin in 0..<size {
            let scale = stepSize / Float(partitions) / (callPower[bin] + 1e-3)
            errorReal[bin] *= scale
            errorImag[bin] *= scale
        }
        for partition in 0..<partitions {
            let index = (newest + partition) % partitions
            var gradientReal = zeros
            var gradientImag = zeros
            multiplyAdd(callReal[index], callImag[index].map { -$0 }, errorReal, errorImag,
                        into: &gradientReal, &gradientImag)
            var gradient = realPart(gradientReal, gradientImag)
            for i in block..<size { gradient[i] = 0 }
            let (stepReal, stepImag) = transform(gradient, zeros, forward)
            vDSP.add(weightsReal[partition], stepReal, result: &weightsReal[partition])
            vDSP.add(weightsImag[partition], stepImag, result: &weightsImag[partition])
        }

        // Suppress: quiet each frequency where the predicted echo outweighs what is left.
        (frameReal, frameImag) = transform(vDSP.multiply(previousResidual + residual, window), zeros, forward)
        let (echoReal, echoImag) = transform(vDSP.multiply(previousEcho + echo, window), zeros, forward)
        previousResidual = residual
        previousEcho = echo
        for bin in 0..<size {
            let left = frameReal[bin] * frameReal[bin] + frameImag[bin] * frameImag[bin]
            let predicted = echoReal[bin] * echoReal[bin] + echoImag[bin] * echoImag[bin]
            let gain = min(1, max(suppressionFloor, 1 - overSubtraction * predicted / (left + 1e-12)))
            frameReal[bin] *= gain
            frameImag[bin] *= gain
        }
        let frame = vDSP.multiply(realPart(frameReal, frameImag), window)
        residual = vDSP.add(overlap, frame[..<block])
        overlap = Array(frame[block...])
        return residual
    }

    private func reset() {
        let zeros = [Float](repeating: 0, count: size)
        weightsReal = Array(repeating: zeros, count: partitions)
        weightsImag = Array(repeating: zeros, count: partitions)
        callPower = [Float](repeating: 1e-6, count: size)
    }

    private func transform(_ real: [Float], _ imag: [Float], _ setup: OpaquePointer) -> ([Float], [Float]) {
        var outReal = [Float](repeating: 0, count: size)
        var outImag = [Float](repeating: 0, count: size)
        vDSP_DFT_Execute(setup, real, imag, &outReal, &outImag)
        return (outReal, outImag)
    }

    /// The real part of the inverse transform, scaled back to the signal.
    private func realPart(_ real: [Float], _ imag: [Float]) -> [Float] {
        vDSP.multiply(1 / Float(size), transform(real, imag, inverse).0)
    }

    /// `result += a × b`, bin by bin, as complex numbers.
    private func multiplyAdd(_ aReal: [Float], _ aImag: [Float], _ bReal: [Float], _ bImag: [Float],
                             into resultReal: inout [Float], _ resultImag: inout [Float]) {
        for bin in 0..<size {
            resultReal[bin] += aReal[bin] * bReal[bin] - aImag[bin] * bImag[bin]
            resultImag[bin] += aReal[bin] * bImag[bin] + aImag[bin] * bReal[bin]
        }
    }
}
