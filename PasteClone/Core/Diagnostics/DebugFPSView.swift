#if DEBUG
import SwiftUI

/// Debug-only FPS 显示。挂在 HUDRootView 右上角,只在 DEBUG 构建里显示。
/// 用一个 1/60s 的 timer 数过去 1 秒触发了多少次 → fps 估算值。
struct DebugFPSView: View {
    @State private var fps: Double = 0
    @State private var bucket: Int = 0
    @State private var lastTick: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private let timer = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(String(format: "%.0f fps", fps))
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.black.opacity(0.6)))
            .onReceive(timer) { _ in
                bucket += 1
                let now = CFAbsoluteTimeGetCurrent()
                let elapsed = now - lastTick
                if elapsed >= 1.0 {
                    fps = Double(bucket) / elapsed
                    bucket = 0
                    lastTick = now
                }
            }
    }
}
#endif
