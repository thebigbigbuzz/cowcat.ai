import SwiftUI
import AppKit

/// Send + resend controls. Observes the composer directly so typing updates
/// the Send button's active state immediately (the panes stay untouched).
struct ComposerActions: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var composer: ChatModel.Composer

    private var canSend: Bool {
        !chat.isStreaming
            && !composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: 8) {
            Button { chat.send() } label: {
                Text("Send")
                    .font(AppTheme.Text.labelStrong)
                    .foregroundStyle(canSend ? AppTheme.accentOnDark
                                             : AppTheme.textTertiary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(canSend ? AppTheme.accent : AppTheme.elevated,
                                in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .stroke(canSend ? AppTheme.accent : AppTheme.controlBorder,
                                lineWidth: 1))
                    .shadow(color: canSend ? AppTheme.accent.opacity(0.35) : .clear,
                            radius: canSend ? 5 : 0)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: [.command])
            .disabled(!canSend)
            .help(canSend ? "Send message (Cmd+Return)" : "Type a message to send")
            .accessibilityIdentifier("send")
            // Resend sits next to Send on the right; hidden in an empty chat
            // (nothing to regenerate). While streaming it becomes Stop.
            if chat.isStreaming {
                ComposerIconButton(icon: "stop.fill", help: "Stop response",
                             identifier: "pane.stop") { chat.stop() }
            } else if !chat.messages.isEmpty {
                ComposerIconButton(icon: "arrow.counterclockwise", help: "Regenerate response",
                             identifier: "pane.regenerate") { chat.regenerate() }
            }
        }
    }
}

struct ComposerIconButton: View {
    let icon: String
    var title: String? = nil
    let help: String
    var badge: Color? = nil
    var identifier: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                HStack(spacing: 4) {
                    Image(systemName: icon)
                    if let title {
                        Text(title)
                            .font(AppTheme.Text.label)
                    }
                }
                .padding(.horizontal, title == nil ? 0 : 8)
                .frame(minWidth: AppTheme.hitTarget, minHeight: AppTheme.hitTarget)
                .contentShape(Rectangle())
                if let badge {
                    Circle()
                        .fill(badge)
                        .frame(width: 5, height: 5)
                        .offset(x: 4, y: -2)
                }
            }
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier(identifier ?? help)
    }
}

struct ResizeHandleView: View {
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void
    let onReset: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // A layer-level opacity guard keeps the handle fully invisible at rest
        // (child opacities alone could leave a faint grey line). Only the
        // (deliberately wider) invisible hit area stays live, so on hover just
        // a small centred grip fades in — no full-height line.
        ZStack {
            Capsule()
                .fill(AppTheme.focus.opacity(hovering ? 0.85 : 0))
                .frame(width: 3, height: 48)
            VStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(.white.opacity(hovering ? 0.80 : 0))
                        .frame(width: 2, height: 2)
                }
            }
        }
        .opacity(hovering ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        // A comfortably wide grab area even though the visible grip is small.
        .frame(width: 26)
        // One character of breathing room on either side of the divider so
        // pane content never butts against it; the rest fills the viewport.
        .padding(.horizontal, AppTheme.charWidth)
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        // A pane removed while hovered would otherwise leave the resize cursor
        // on the stack for the next view.
        .onDisappear {
            if hovering {
                NSCursor.pop()
                hovering = false
            }
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in onDrag(value.translation.width) }
                .onEnded { _ in onEnd() }
        )
        .onTapGesture(count: 2) { onReset() }
        .help("Drag to resize; double-click to reset")
        .accessibilityLabel("Resize activity panel")
    }
}
