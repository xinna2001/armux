import SwiftUI
import UIKit

// A real touch lifecycle, including system/gesture cancellation. Re-rendering
// the caption during the press must not recreate the target under the finger.
struct HoldDictationControl: UIViewRepresentable {
    final class Target: NSObject {
        @objc func down() {
            UIImpactFeedbackGenerator(style:.light).impactOccurred()
            HoldDictation.shared.begin()
        }
        @objc func up() { HoldDictation.shared.release() }
        @objc func cancel() { HoldDictation.shared.cancel(clearDraft:false) }
    }
    func makeCoordinator() -> Target { Target() }
    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type:.custom)
        button.accessibilityLabel = "按住说话，松开输入"
        button.addTarget(context.coordinator,action:#selector(Target.down),for:.touchDown)
        button.addTarget(context.coordinator,action:#selector(Target.up),for:.touchUpInside)
        button.addTarget(context.coordinator,action:#selector(Target.cancel),for:[.touchCancel,.touchUpOutside])
        return button
    }
    func updateUIView(_ uiView: UIButton, context: Context) {}
}

private typealias HoldControl = HoldDictationControl

struct VoiceEyeControls: View {
    @ObservedObject private var speech = HoldDictation.shared
    @ObservedObject private var eye = EyeCapture.shared
    @ObservedObject private var hub = SharedVoiceDesktopHub.shared
    private let mint = Color(red:0.44,green:0.95,blue:0.82)

    private func chip(_ text: String, icon: String, color: Color = .white) -> some View {
        HStack(spacing:5) {
            Image(systemName:icon)
            Text(text).lineLimit(1).minimumScaleFactor(0.72)
        }
        .font(.system(size:13,weight:.semibold))
        .foregroundColor(color)
        .padding(.horizontal,10)
        .frame(height:45)
        .background(Capsule().fill(color.opacity(0.105)))
        .overlay(Capsule().stroke(color.opacity(0.22),lineWidth:1))
    }
    var body: some View {
        VStack(alignment:.trailing, spacing:7) {
            if !hub.externalGlassesConnected && !hub.glassesToastText.isEmpty {
                Text(hub.glassesToastText).font(.footnote).foregroundColor(mint).padding(6)
            }
            HStack(spacing:7) {
                if eye.attached || eye.phase != .idle {
                    Button { eye.take(recording:false) } label: {
                        chip(eye.phase == .photo ? "取景中" : "拍照",icon:"camera")
                    }
                    .disabled(eye.phase != .idle || speech.mode != .idle)
                    if eye.canRecord || eye.running || eye.phase == .saving {
                        Button { eye.take(recording:true) } label: {
                            chip(eye.running ? "停止" : (eye.phase == .saving ? "保存中" : "虚实录屏"),
                                 icon:eye.running ? "stop.fill" : "video",color:eye.running ? .red : .white)
                        }
                        .disabled(!eye.running && (eye.phase != .idle || speech.mode != .idle))
                        .contextMenu {
                            if eye.phase == .idle {
                                ForEach(EyeComposition.Style.allCases, id:\.rawValue) { style in
                                    Button { eye.style = style } label: {
                                        Label(style.title,systemImage:eye.style == style ? "checkmark" : "rectangle")
                                    }
                                }
                            }
                        }
                    }
                }
                Spacer(minLength:0)
                if !speech.recovery.isEmpty && speech.mode == .idle {
                    Menu {
                        Button("插入当前输入框") { speech.begin(recover:true) }
                        Button("丢弃草稿",role:.destructive) { speech.discard() }
                    } label: { chip("草稿",icon:"doc.text",color:mint) }
                } else {
                    ZStack {
                        Capsule().fill(mint.opacity(speech.mode == .idle ? 0.14 : 0.30))
                        Capsule().stroke(mint.opacity(0.38),lineWidth:1)
                        Label(speech.label,systemImage:"waveform")
                            .font(.system(size:13,weight:.semibold))
                            .foregroundColor(mint).padding(.horizontal,6)
                            .lineLimit(1).minimumScaleFactor(0.65)
                        HoldControl()
                    }
                    .frame(minWidth:86,idealWidth:118,maxWidth:130,minHeight:45,maxHeight:45)
                }
            }.buttonStyle(.plain)
        }
        .padding(.horizontal,15)
        .padding(.bottom,9)
        .onAppear { eye.monitor(hub.externalGlassesConnected) }
        .onChange(of:hub.externalGlassesConnected) { eye.monitor($0) }
        .onDisappear { speech.cancel(); eye.monitor(false) }
    }
}

struct CaptureIndicator: View {
    @ObservedObject private var speech = HoldDictation.shared
    @ObservedObject private var eye = EyeCapture.shared
    var body: some View {
        VStack {
            HStack {
                if eye.phase != .idle {
                    HStack(spacing:7) {
                        Circle().fill(Color.red).frame(width:9,height:9)
                        switch eye.phase {
                        case .recording: Text(eye.since,style:.timer).monospacedDigit().fixedSize()
                        case .photo: Text(eye.activeMode.shortTitle)
                        case .saving: Text("保存中")
                        case .requesting: Text("等待相册权限")
                        default: Text("连接 Eye")
                        }
                    }
                    .padding(.horizontal,14).padding(.vertical,8)
                    .background(Capsule().fill(Color.black.opacity(0.82)))
                }
                Spacer()
            }
            Spacer()
            if speech.mode != .idle || !speech.recovery.isEmpty {
                VStack(spacing:6) {
                    Text(speech.mode == .idle ? "草稿待处理" : speech.label).foregroundColor(.mint)
                    let text = speech.mode == .idle ? speech.recovery : speech.draft
                    if !text.isEmpty { Text(String(text.suffix(84))).lineLimit(2) }
                }
                .padding(.horizontal,22).padding(.vertical,12)
                .background(RoundedRectangle(cornerRadius:18).fill(Color.black.opacity(0.85)))
            }
        }
        .font(.system(size:18,weight:.semibold))
        .foregroundColor(.white).padding(22).allowsHitTesting(false)
    }
}
