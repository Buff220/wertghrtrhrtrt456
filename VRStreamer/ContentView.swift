import SwiftUI

struct ContentView: View {
    @StateObject private var receiver = UDPReceiver()

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let img = receiver.currentFrame {
                    // Render both eye views from the same CGImage – no extra decode
                    HStack(spacing: 0) {
                        EyeView(image: img, width: geo.size.width / 2, height: geo.size.height)
                        EyeView(image: img, width: geo.size.width / 2, height: geo.size.height)
                    }
                } else {
                    HStack(spacing: 0) {
                        PlaceholderView(receiver: receiver, width: geo.size.width / 2, height: geo.size.height)
                        PlaceholderView(receiver: receiver, width: geo.size.width / 2, height: geo.size.height)
                    }
                }
            }
        }
        .edgesIgnoringSafeArea(.all)
        .statusBar(hidden: true)
        .onAppear  { receiver.startListening() }
        .onDisappear { receiver.stopListening() }
    }
}

// ── Eye view – lightweight wrapper that avoids UIImage init on every frame ──
private struct EyeView: View {
    let image:  CGImage
    let width:  CGFloat
    let height: CGFloat

    var body: some View {
        Image(decorative: image, scale: 1, orientation: .downMirrored)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: width, height: height)
            .clipped()
    }
}

// ── Placeholder shown while waiting for first frame ──────────────────────────
private struct PlaceholderView: View {
    @ObservedObject var receiver: UDPReceiver
    let width:  CGFloat
    let height: CGFloat

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "eyes.inverse")
                .font(.system(size: 44))
                .foregroundColor(.green)

            Text("WAITING FOR ESP32-CAM")
                .font(.system(.subheadline, design: .monospaced))
                .bold()
                .foregroundColor(.white)

            Text("PORT: \(receiver.port)")
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)

            Text("Status: \(receiver.connectionStatus)")
                .font(.system(.caption2, design: .monospaced))
                .foregroundColor(.blue)
        }
        .frame(width: width, height: height)
        .background(Color.black)
    }
}
